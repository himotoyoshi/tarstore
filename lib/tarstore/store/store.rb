require "date"

module TarStore

  #
  # A tree of directories in which some directories have been replaced by tar files.
  #
  #   The tar of a directory D is D.tar beside it, and the member names are
  #   paths seen from the parent of D.
  #
  #   root/cam/2026/01/02/0900.jpg     a loose file
  #   root/cam/2025.tar                holds 2025/01/02/0900.jpg, ...
  #   root/cam/2025.tar.repack         the new tar of 2025, only while repack works
  #
  # A path is looked up as a loose file first, then in the tars:
  # 2025.tar.repack if it is there, then 2025.tar.
  #
  # Only a tar with an index that fits it is read as a tar of the store.
  # The store never builds an index (that is for tarstore index and
  # index --fill-hash): a tar without one, at the level where tars stand in
  # for directories, is shown as a plain file NAME.tar instead. Whether a tar
  # has an index is learnt when the tars of a directory are listed, and that
  # is remembered for listing_ttl seconds; so an index made meanwhile is
  # taken in within that time.
  #
  # Symbolic links under the root are not part of the store: they are not
  # followed, not listed and not read (pack leaves them out as well). A
  # link could lead anywhere on the machine, and a store may be shown on
  # the Web. The root itself may be given through a link.
  #
  # With follow_links: true (for reading, as a server does), links to
  # files and directories are followed wherever they lead, except one that
  # leads back to a directory on its own way from the root: a loop, which
  # would make the tree endless for find, wget -r or rclone. A tar file
  # that is itself a link is still not opened.
  #
  class Store

    #
    #   source : :file or :tar
    #   path   : the loose file, or the tar file
    #   offset : where the content starts in that file
    #   member : the name inside the tar (nil for a loose file)
    #   name   : the path in the store
    #   device, inode : of the file as it was found (the loose file, or the tar)
    #   nsec   : the part of the time under one second, of a loose file (nil in a tar)
    #
    Location = Struct.new(:source, :path, :offset, :size, :mtime, :member, :name, :device, :inode, :nsec)

    #   dirs  : names of the subdirectories
    #   files : FileInfo of the files
    Listing  = Struct.new(:dirs, :files)

    # an open Archive and how many callers are using it right now
    Slot = Struct.new(:archive, :users)

    #
    #   name, size, mtime : of the file
    #   unindexed         : true for a tar without an index, shown as a
    #                       plain file in place of its directory (nil otherwise)
    #   nsec              : the part of the time under one second, of a loose
    #                       file (nil in a tar)
    #
    FileInfo = Struct.new(:name, :size, :mtime, :unindexed, :nsec)

    LISTING_LIMIT = 4096

    # how many times a look is made again after a remembered tar was found gone: each time
    # only when the listing changed, so a repack that removes and names tars one by one is
    # waited for; the limit only stops a directory that changes without end
    RELIST_LIMIT = 1000

    # with more components than this, a path is first compared with the directories on the disk
    DEEP_PATH = 32

    #
    # A tar taken from a remembered listing is gone, or its index is (the
    # tars of the directory were made into one, removed or given another
    # name meanwhile). Within the Store only: what leaves it is NotFound.
    #
    class GoneTar < NotFound
      attr_reader :tar
      def initialize (message, tar)
        super(message)
        @tar = tar
      end
    end
    private_constant :GoneTar

    attr_reader :root, :depth, :config

    #
    # The settings come from ROOT/tarstore.yml (see Config); an argument
    # given here wins over the file, but for depth and index_dir: those
    # fill what the file leaves out, and one that differs from the file is
    # an ArgumentError (the store would be read at the wrong level, or
    # with indexes from the wrong place).
    #
    #   depth        : at which level under the root directories become tars
    #                  (nil: every level is tried, from the deepest up)
    #   time_pattern : how a path tells its time, a strptime format matched
    #                  from the start of the path ("%Y/%m/%d/%H%M")
    #   time_skip    : how many leading path components the pattern skips
    #   time_zone    : the zone of those times ("+09:00"; default: local)
    #   index_dir    : where indexes go when they can not be beside the tar
    #   cache_size   : how many open tars are remembered
    #   listing_ttl  : for how many seconds "which tars are in this directory"
    #                  is remembered
    #   follow_links : follow symbolic links to files and directories (not to
    #                  a directory on the way to it); false by default
    #
    def initialize (root, depth: nil, time_pattern: nil, time_skip: nil, time_zone: nil,
                    index_dir: nil, cache_size: 64, listing_ttl: 60, follow_links: false)
      unless depth.nil? or ( depth.is_a?(Integer) and depth >= 1 )
        raise ArgumentError, "depth should be a positive integer"
      end
      unless time_skip.nil? or ( time_skip.is_a?(Integer) and time_skip >= 0 )
        raise ArgumentError, "time_skip should be a non-negative integer"
      end
      @root         = TarStore.name_text(root.to_s)
      @real_root    = nil
      @config       = Config.load(root)
      @depth        = depth || @config.depth
      unless depth.nil? or @config.depth.nil? or depth == @config.depth
        raise ArgumentError, "depth #{depth} was given, but #{@config.path} says #{@config.depth}"
      end
      @time_pattern = time_pattern || @config.time_pattern
      @time_skip    = time_skip || @config.time_skip
      @time_offset  = @config.time_zone
      unless time_zone.nil?
        @time_offset = Config.zone_offset(time_zone)
        if @time_offset.nil?
          raise ArgumentError, "time_zone should look like +09:00"
        end
      end
      @index_dir    = @config.index_dir_given(index_dir)
      @cache_size   = cache_size
      @listing_ttl  = listing_ttl
      @follow_links = ( follow_links ) ? true : false
      unless cache_size.is_a?(Integer) and cache_size >= 1
        raise ArgumentError, "cache_size should be a positive integer"
      end
      @archives    = {}
      @retired     = {}.compare_by_identity
      @listings    = {}
      @mutex       = Mutex.new
    end

    def close
      @mutex.synchronize {
        @archives.each_value { |slot| slot.archive.close }
        @retired.each_key { |archive| archive.close }
        @archives.clear
        @retired.clear
        @listings.clear
      }
      return nil
    end

    #
    # Where the content of a path is, or nil. A name that is a directory
    # (loose, or in a tar) is a directory, even if a tar has a file under
    # that name too: that file is not there.
    #
    def locate (path)
      parts = Names.split_path(path)
      if parts.nil? or reserved_parts?(parts[0, parts.size - 1])
        return nil
      end
      if reserved_at?(parts[-1], parts.size)
        return locate_unindexed_tar(parts)
      end
      loose = File.join(@root, *parts)
      begin
        stat = ( @follow_links ) ? File.stat(loose) : File.lstat(loose)
        if plain?(parts)
          if stat.directory?
            return nil
          end
          if stat.file?
            # a file under that name in some tar makes it a directory
            return ( directory_in_tars?(parts) ) ? nil : loose_location(loose, parts, stat)
          end
        end
      rescue SystemCallError
        # not there (or just removed): look in the tars
      end
      found = find_in_tars(parts)
      if found and directory_in_tars?(parts)
        return nil
      end
      return found
    end

    def include? (path)
      return ( not self.locate(path).nil? )
    end

    # :file, :tar or nil
    def source (path)
      location = self.locate(path)
      return ( location.nil? ) ? nil : location.source
    end

    # the content of a path as a binary String
    def read (path)
      location = self.locate(path)
      if location.nil?
        raise NotFound, "no such file: #{path}"
      end
      return self.read_range(location, 0, location.size)
    end

    #
    # A part of the content of a Location. If a loose file has been removed
    # since it was located (it was moved into a tar meanwhile), the tar is
    # read instead.
    #
    def read_range (location, start, length)
      if length == 0
        return "".b
      end
      if location.source == :file
        begin
          file = self.open_file(location)
          begin
            data = file.pread(length, start)
          ensure
            file.close
          end
        rescue NotFound, Errno::ESTALE, EOFError
          data = nil
        end
        # a file that became shorter meanwhile gives less than was asked
        if data and data.bytesize == length
          return data
        end
        location = self.locate_again(location)
      end
      2.times {
        begin
          data = use_archive(location.path) { |archive|
            ( archive.device == location.device and archive.inode == location.inode ) ?
              archive.pread(length, location.offset + start) : nil
          }
        rescue GoneTar
          data = nil
        end
        unless data.nil?
          return data
        end
        # the tar was made again, or made into another, since the path was located
        location = self.locate_again(location)
      }
      raise NotFound, "file changed while reading: #{location.name}"
    end

    #
    # The same content as a Location, found again in the tars, when the
    # file it points into is gone: a loose file moved into a tar (prune),
    # or a tar made again. The member must have the size and the time of
    # the Location; anything else is another content under the same name,
    # and raises NotFound.
    #
    def locate_again (location)
      found = find_in_tars(Names.split_path(location.name))
      unless found and found.size == location.size and found.mtime == location.mtime
        raise NotFound, "file disappeared or changed while reading: #{location.name}"
      end
      return found
    end

    #
    # The file that a Location points into, opened, and the Location that
    # holds for it: [file, location]. When that file is gone since the path
    # was located (a loose file moved into a tar by prune, or a tar made
    # again), the same content is looked for once in the tars
    # (locate_again), and the tar that holds it is opened.
    #
    def open_located (location)
      begin
        return [self.open_file(location), location]
      rescue NotFound, Errno::ESTALE
        location = self.locate_again(location)
        return [self.open_file(location), location]
      end
    end

    # the content of a path as a read-only IO
    def open (path)
      location = self.locate(path)
      if location.nil?
        raise NotFound, "no such file: #{path}"
      end
      io, location = self.open_located(location)
      if location.source == :tar
        # its own handle on the tar, so that it lives as long as the caller keeps it
        io = EntryIO.new(io, location.offset, location.size, true)
      end
      unless block_given?
        return io
      end
      begin
        return yield(io)
      ensure
        io.close
      end
    end

    #
    # Opens the file a Location points into: the loose file, or the tar.
    # A symbolic link is not followed, and a loose file must still be the
    # very file that was found: between the look and the open, the name
    # could have been given to a link that leads out of the store.
    #
    def open_file (location)
      # a loose file may be reached through a link when links are followed; a tar never
      flags = ( @follow_links and location.source == :file ) ? File::RDONLY : File::RDONLY | File::NOFOLLOW
      begin
        file = File.open(location.path, flags)
      rescue Errno::ENOENT, Errno::ELOOP, Errno::EMLINK, Errno::ENOTDIR
        raise NotFound, "no such file: #{location.name}"
      end
      file.binmode
      # the very file that was found: for a tar too, which may have been made again
      stat = file.stat
      unless stat.file? and stat.dev == location.device and stat.ino == location.inode
        file.close
        raise NotFound, "no such file: #{location.name}"
      end
      return file
    end

    #
    # One level of the tree: the subdirectories and the files directly under
    # a directory ("" for the root). nil if there is no such directory. Loose
    # files and tars are merged; a directory that exists only as a tar is
    # listed like any other.
    #
    def children (path = "")
      parts = directory_parts(path)
      if parts.nil?
        return nil
      end
      return merged(parts, false)
    end

    #
    # Yields the path and the content (a read-only IO) of every file under
    # a directory ("" for the whole store), at every depth: the files that
    # children lists, in the tars and not. The IO is open only during the
    # block. Without a block, an Enumerator.
    #
    # The order is the one that reads fastest, not the order of the names:
    # the files of a tar come in the order they lie in it, so that each tar
    # is read once from its start to its end, and the files that are not in
    # a tar come after them. In a store with a depth, a directory at the tar
    # level is taken as a whole: where its files are is first gathered in
    # memory (about 200 bytes for each file). Above that level, and in a
    # store without a depth, one directory is taken at a time.
    #
    # A file that is gone by the time it is read (removed, or its tar made
    # again without it) is left out.
    #
    # match: a pattern of the paths to give (see Glob), matched against
    # the whole path in the store, for example "2021/*/*.log" or
    # "**/*.csv". Only the files that match are read, and directories that
    # can not hold one are not listed. Without a directory, the pattern
    # tells where to start: "2021/10/*.log" lists only 2021/10.
    #
    def each (path = "", match: nil, &block)
      unless block_given?
        return enum_for(:each, path, match: match)
      end
      start, glob = walk_start(path, match)
      if start.nil?
        return self
      end
      # the files of one directory at the tar level and under it: [its components, Locations]
      unit = nil
      walk(start, glob) { |parts, locations|
        if @depth and parts.size >= @depth
          key = parts[0, [@depth, start.size].max]
          unless unit.nil? or unit[0] == key
            read_in_order(unit[1], &block)
            unit = nil
          end
          unit ||= [key, []]
          unit[1].concat(locations)
        else
          read_in_order(unit[1], &block) unless unit.nil?
          unit = nil
          read_in_order(locations, &block)
        end
      }
      read_in_order(unit[1], &block) unless unit.nil?
      return self
    end

    #
    # Yields the Location of every file under a directory, as each gives the
    # files, but reads nothing: where each file is (in a tar or not), its
    # size and its time. The files of one directory come together, in name
    # order, and the directories in name order, depth first. match: as for
    # each. Without a block, an Enumerator.
    #
    def each_location (path = "", match: nil)
      unless block_given?
        return enum_for(:each_location, path, match: match)
      end
      start, glob = walk_start(path, match)
      unless start.nil?
        walk(start, glob) { |_parts, locations| locations.each { |location| yield location } }
      end
      return self
    end

    #
    # One level of the tree, as children gives it. With locations, the files
    # are the Locations of their contents, in place of FileInfo.
    #
    def merged (parts, locations)
      lead = directory_prefix(parts)
      return again_if_tars_gone {
        child_level = parts.size + 1
        dirs   = {}
        files  = {}
        exists = parts.empty?

        # the tars that hold this directory, the weakest first
        tar_levels(parts.size, parts).each { |level|
          prefix = directory_prefix(parts[( level - 1 )..-1])
          tars_for(parts[0, level]).reverse_each { |tar|
            found_dirs, found_files, device, inode = use_archive(tar) { |archive|
              archive.children(prefix) + [archive.device, archive.inode]
            }
            exists = true unless found_dirs.empty? and found_files.empty?
            # a name with an empty part, "." or ".." (D//x, D/../x) can not be reached: not listed
            found_dirs.each { |name|
              dirs[name.b] = true unless Names::UNREACHABLE.include?(name.b) or reserved_at?(name, child_level)
            }
            found_files.each { |entry|
              name = entry.name.b[prefix.bytesize..-1]
              next if Names::UNREACHABLE.include?(name) or reserved_at?(name, child_level)
              files[name] = ( locations ) ?
                Location.new(:tar, tar, entry.offset, entry.size, entry.mtime, entry.name,
                             TarStore.name_text(lead + name), device, inode) :
                FileInfo.new(TarStore.name_text(name), entry.size, entry.mtime)
            }
          }
        }

        # the loose files and directories, and the tars that stand in for directories here
        loose = each_loose(parts) { |kind, name, stat, directory|
          case kind
          when :tar
            dirs[directory] = true
          when :unindexed, :file
            files[name.b] = ( locations ) ?
              loose_location(File.join(@root, *parts, name), parts + [name.b], stat) :
              FileInfo.new(name, stat.size, stat.mtime.to_i, ( kind == :unindexed ) ? true : nil,
                           stat.mtime.nsec)
          when :directory
            dirs[name.b] = true
          end
        }
        exists = true if loose

        unless exists
          # once: what is remembered now was read after the directory last changed
          next ( forget_old_tars(parts, parts.size) ) ? merged(parts, locations) : nil
        end
        # a name that is both: the directory
        Listing.new(dirs.keys.sort.map { |name| TarStore.name_text(name) },
                    files.keys.reject { |name| dirs.key?(name) }.sort.map { |name| files[name] })
      }
    end

    private :merged

    #
    # True if the path is a directory that children would list, without
    # listing it: a loose directory, or one some tar holds a file under.
    #
    def directory? (path)
      parts = directory_parts(path)
      if parts.nil?
        return false
      end
      if parts.empty? or ( plain?(parts) and File.directory?(File.join(@root, *parts)) )
        return true
      end
      return directory_in_tars?(parts)
    end

    # true if some tar holds a file under the directory of these components
    def directory_in_tars? (parts)
      return again_if_tars_gone {
        tar_levels(parts.size, parts).any? { |level|
          prefix = directory_prefix(parts[( level - 1 )..-1])
          tars_for(parts[0, level]).any? { |tar|
            use_archive(tar) { |archive| archive.directory?(prefix) }
          }
        }
      }
    end

    #
    # The paths of the store, loose files and tar members merged.
    #
    #   prefix   : only the paths that start with it; in byte order
    #   from, to : only the paths whose time (see time_of) is at or after
    #              from and before to; in order of time
    #
    # The names are gathered in memory before they are sorted: fine for a
    # day or a month, heavy for a whole tree of millions of files.
    #
    def names (prefix: nil, from: nil, to: nil)
      if from.nil? and to.nil?
        return names_under(prefix)
      end
      if @time_pattern.nil?
        raise ArgumentError, "the store has no time_pattern"
      end
      timed = []
      names_under(prefix || time_prefix(from, to)).each { |name|
        time = self.time_of(name)
        next if time.nil?
        next if from and time < from
        next if to and time >= to
        timed << [time, name.b, name]
      }
      return timed.sort.map { |_, _, name| name }
    end

    #
    # The time a path stands for, read from the path itself with the
    # time_pattern of the store. nil if the store has no pattern or the
    # path does not match it. What follows the pattern (an extension, a
    # suffix) is ignored.
    #
    def time_of (path)
      if @time_pattern.nil?
        return nil
      end
      parts = path.b.split("/")
      if parts.size <= @time_skip
        return nil
      end
      begin
        fields = Date._strptime(parts[@time_skip..-1].join("/"), @time_pattern)
      rescue ArgumentError, EncodingError
        return nil
      end
      if fields.nil?
        return nil
      end
      if fields[:seconds]
        return Time.at(fields[:seconds])
      end
      year = fields[:year]
      if year.nil?
        return nil
      end
      month = fields[:mon] || 1
      day   = fields[:mday] || 1
      begin
        if fields[:yday]
          date  = Date.ordinal(year, fields[:yday])
          month = date.mon
          day   = date.mday
        end
        return Time.new(year, month, day, fields[:hour] || 0, fields[:min] || 0, fields[:sec] || 0,
                        fields[:offset] || @time_offset)
      rescue ArgumentError
        return nil
      end
    end

    #
    # The last path in byte order, which is the newest one when names
    # follow time. Only one directory per level is listed.
    #
    def latest (path = "")
      listing = self.children(path)
      if listing.nil?
        return nil
      end
      lead  = ( path.empty? ) ? "" : path + "/"
      level = directory_parts(path).size + 1
      files = listing.files.reject { |file| reserved_at?(file.name, level) }
      names = listing.dirs.map { |name| [name.b, name, true] } +
              files.map { |file| [file.name.b, file.name, false] }
      names.sort_by { |key, _, _| key }.reverse_each { |_, name, directory|
        unless directory
          return TarStore.name_text(lead.b + name.b)
        end
        found = self.latest(lead + name)
        return found unless found.nil?
      }
      return nil
    end

    # every path that starts with the prefix, in byte order
    def names_under (prefix)
      prefix = ( prefix || "" ).b
      slash  = prefix.rindex("/")
      parts  = ( slash.nil? ) ? [] : Names.split_path(prefix[0, slash])
      if parts.nil? or reserved_parts?(parts)
        return []
      end
      found = again_if_tars_gone {
        found = {}
        # the tars that hold the directory the prefix points into
        tar_levels(parts.size, parts).each { |level|
          lead = directory_prefix(parts[0, level - 1])
          tars_for(parts[0, level]).each { |tar|
            use_archive(tar) { |archive| archive.names(prefix: prefix[lead.bytesize..-1]) }.each { |name|
              found[lead + name.b] = true if visible_member?(name, level - 1)
            }
          }
        }
        collect_names(parts, prefix, found)
        found
      }
      # a name that is a directory too (a file is under it) is the directory: not listed
      above = Names.directories_above(found.each_key)
      return found.keys.reject { |name| above.key?(name) }.sort.map { |name| TarStore.name_text(name) }
    end

    # Names.reserved_at? with the depth of this store
    def reserved_at? (name, level)
      return Names.reserved_at?(name, level, @depth)
    end

    # Names.reserved_parts? with the depth of this store
    def reserved_parts? (parts, offset = 0)
      return Names.reserved_parts?(parts, @depth, offset)
    end

    # Names.visible_member? with the depth of this store
    def visible_member? (name, offset = 0)
      return Names.visible_member?(name, @depth, offset)
    end

    private :names_under, :visible_member?, :directory_in_tars?

    private

    #
    # What every path between two times starts with, when the pattern
    # covers the whole path: the common start of the two times written
    # with the pattern. It only narrows the search; each name is still
    # checked against its own time.
    #
    def time_prefix (from, to)
      unless @time_skip == 0 and from and to and to > from
        return nil
      end
      first  = time_in_zone(from).strftime(@time_pattern)
      last   = time_in_zone(to - 1).strftime(@time_pattern)
      length = 0
      length += 1 while length < first.size and first[length] == last[length]
      return first[0, length]
    end

    def time_in_zone (time)
      return ( @time_offset.nil? ) ? time.getlocal : time.getlocal(@time_offset)
    end

    # at which levels a directory of that many components may be held by a tar
    #
    # Without a depth, every level may have a tar. A tar of level n is a
    # file in the directory of the first n - 1 components, so no level is
    # deeper than the directories that are on the disk, plus one. This is
    # looked at only for a path of many components (parts): then a path
    # that leads nowhere does not cost a look at each of its levels.
    #
    def tar_levels (size, parts = nil)
      if @depth.nil?
        if parts and size > DEEP_PATH
          size = [size, directories_on_disk(parts, size) + 1].min
        end
        return size.downto(1).to_a
      end
      return ( @depth <= size ) ? [@depth] : []
    end

    # how many of the first components (at most limit) are directories on the disk, one in the other
    def directories_on_disk (parts, limit)
      count     = 0
      directory = @root
      while count < limit and count < parts.size
        directory = File.join(directory, parts[count])
        unless File.directory?(directory)
          break
        end
        count += 1
      end
      return count
    end

    def tar_level? (level)
      return ( @depth.nil? or @depth == level )
    end

    def locate_in_tars (parts)
      tar_levels(parts.size - 1, parts).each { |level|
        member = parts[( level - 1 )..-1].join("/")
        tars_for(parts[0, level]).each { |tar|
          location = use_archive(tar) { |archive|
            entry = archive.stat(member)
            ( entry.nil? ) ? nil : Location.new(:tar, tar, entry.offset, entry.size, entry.mtime,
                                                member, parts.join("/"), archive.device, archive.inode)
          }
          unless location.nil?
            return location
          end
        }
      }
      return nil
    end

    #
    # A tar without an index, at the level of the tars, asked for as a
    # file: a Location of the whole tar, or nil.
    #
    def locate_unindexed_tar (parts)
      unless Names::TAR_PATTERN.match?(parts[-1].b) and tar_level?(parts.size)
        return nil
      end
      path = tars_in(parts[0, parts.size - 1])[1][parts[-1].b]
      if path.nil?
        return nil
      end
      stat = TarStore.link_stat(path)
      unless stat and stat.file? and plain?(parts)
        return nil
      end
      return loose_location(path, parts, stat)
    end

    # the Location of a file that is not in a tar (or of a tar without an index)
    def loose_location (path, parts, stat)
      return Location.new(:file, path, 0, stat.size, stat.mtime.to_i, nil,
                          TarStore.name_text(parts.map { |part| part.b }.join("/")),
                          stat.dev, stat.ino, stat.mtime.nsec)
    end

    #
    # The Location of a path in the tars, looked for again once if a tar it
    # was remembered in is gone. Also when it was found: a D.tar.repack made
    # since the tars were listed (by repack, then prune) holds a newer
    # content, which must not be passed over for listing_ttl. A stat and an
    # lstat of the directory of the tars tell (forget_old_tars).
    #
    def find_in_tars (parts)
      return again_if_tars_gone {
        found = locate_in_tars(parts)
        if forget_old_tars(parts, parts.size - 1)
          found = locate_in_tars(parts)
        end
        found
      }
    end

    # the components of a directory path ([] for the root), or nil if the store refuses it
    def directory_parts (path)
      parts = ( path.empty? ) ? [] : Names.split_path(path)
      if parts.nil? or reserved_parts?(parts)
        return nil
      end
      return parts
    end

    # the root with its own links followed, as bytes; nil while the root is not there
    def real_root
      if @real_root.nil?
        begin
          @real_root = File.realpath(@root).b
        rescue SystemCallError
          return nil
        end
      end
      return @real_root
    end

    #
    # True if the path given by its components exists and reaches the file
    # system by exactly those names: no component is a symbolic link. Where
    # the file system ignores case, a component written in another case is
    # refused too, but only on Ruby 2.7 and later: there File.realpath gives
    # the names as they are on the disk; on 2.6 it keeps them as asked, so
    # a.txt is also found as A.TXT. The names the store keeps for itself are
    # compared without regard to case anyway (reserved?), so nothing of
    # them shows; at worst a loose a.txt is shown for a member A.TXT.
    #
    def plain? (parts)
      if @follow_links
        return ( not chain_of(parts).nil? )
      end
      root = real_root
      if root.nil?
        return false
      end
      begin
        real = File.realpath(File.join(@root, *parts)).b
      rescue SystemCallError
        return false
      end
      expected = root.chomp("/") + parts.map { |part| "/" + part.b }.join
      expected = "/" if expected.empty?
      return ( real == expected )
    end

    #
    # With follow_links: [[dev, ino], ...] of the root and of each directory on
    # the way to the path, links followed; nil if the path is not there, or
    # passes a directory twice (a link back up: a loop).
    #
    def chain_of (parts)
      chain = []
      path  = @root
      ( [nil] + parts ).each_with_index { |part, i|
        path = File.join(path, part) unless part.nil?
        begin
          stat = File.stat(path)
        rescue SystemCallError
          return nil
        end
        unless stat.directory?
          # only the last part may be a file
          return ( i == parts.size and stat.file? ) ? chain : nil
        end
        key = [stat.dev, stat.ino]
        if chain.include?(key)
          return nil
        end
        chain << key
      }
      return chain
    end

    #
    # The stat of a name in a directory of the store. A symbolic link is
    # neither a file nor a directory (lstat); with follow_links it is what it
    # leads to, unless that is a directory on the way to it (a loop): nil.
    # way is a Hash kept for one directory: the way to it is looked up once.
    #
    def child_stat (parts, name, way = {})
      path = File.join(@root, *parts, name)
      stat = TarStore.link_stat(path)
      unless @follow_links and stat and stat.symlink?
        return stat
      end
      begin
        stat = File.stat(path)
      rescue SystemCallError
        return nil
      end
      if stat.directory?
        way[:chain] = chain_of(parts) unless way.key?(:chain)
        chain = way[:chain]
        if chain.nil? or chain.include?([stat.dev, stat.ino])
          return nil
        end
      end
      return stat
    end

    # the names in a directory of the store, or nil if there is no such directory
    def list_directory (parts)
      unless plain?(parts)
        return nil
      end
      begin
        return TarStore.children_of(File.join(@root, *parts))
      rescue Errno::ENOENT, Errno::ENOTDIR
        # no loose directory: only tars
        return nil
      rescue SystemCallError => error
        # told by unlisted (list and status say it)
        place = ( parts.empty? ) ? @root : parts.join("/")
        @unlisted ||= []
        unless @unlisted.any? { |path, _why| path == place }
          @unlisted << [place, "can not be listed: #{TarStore.message_of(error)}"]
        end
        return nil
      end
    end

    #
    # The tars of one directory, as two tables:
    #
    #   { directory name => [paths of the tars with an index, D.tar.repack
    #                     first, D.tar last] }
    #   { file name => path } of the tars without an index that fits them
    #
    # An index is looked for where opening the tar looks for it
    # (Index.candidates), so the two never disagree.
    #
    def scan_tars (parts)
      numbered  = {}
      unindexed = {}
      directory = File.join(@root, *parts)
      ( list_directory(parts) || [] ).each { |name|
        stem, number = Names.parse_tar_name(name)
        next if stem.nil?
        path = File.join(directory, name)
        stat = TarStore.link_stat(path)
        next unless stat and stat.file?
        unless Index.exists_for?(path, stat, index_dir: @index_dir)
          unindexed[name.b] = path
          next
        end
        ( numbered[stem] ||= [] ) << [number, path]
      }
      table = {}
      numbered.each { |stem, list|
        table[stem] = Names.order_tars(list).map { |_, path| path }
      }
      return table, unindexed
    end

    #
    # scan_tars, remembered for a short time only, so that a tar made (or
    # given an index) a moment ago is not reported as missing for long.
    #
    def tars_in (parts)
      directory = File.join(@root, *parts)
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @mutex.synchronize {
        cached = @listings[directory]
        if cached and cached[0] > now
          return cached[1]
        end
      }
      changed = changed_at(directory)
      tables  = scan_tars(parts)
      @mutex.synchronize {
        @listings.clear if @listings.size >= LISTING_LIMIT
        @listings[directory] = [now + @listing_ttl, tables, changed, parts]
      }
      return tables
    end

    #
    # The modification time of a directory, which a new or removed tar in it
    # changes. Of the directory itself, not of a link to it: the root may be
    # given through a link, and with follow_links any directory may be one.
    # The inode of the path itself is taken too: a link replaced by the
    # directory it pointed at (mv) changes neither the time nor the directory.
    #
    def changed_at (directory)
      begin
        stat = File.stat(directory)
        link = File.lstat(directory)
      rescue SystemCallError
        return nil
      end
      return [stat.mtime.to_i, stat.mtime.nsec, stat.ino, link.ino]
    end

    #
    # After a miss: forgets the remembered tables of tars of the directories
    # whose tars could hold a directory of that many components, if such a
    # directory has changed since (a stat and an lstat each). Right after pack and
    # prune, a file is no longer loose and its tar not yet known; without
    # this it would be missing for up to listing_ttl. True if something
    # was forgotten (look again).
    #
    def forget_old_tars (parts, size)
      forgotten = false
      tar_levels(size, parts).each { |level|
        directory = File.join(@root, *parts[0, level - 1])
        changed   = changed_at(directory)
        @mutex.synchronize {
          cached = @listings[directory]
          if cached and cached[2] != changed
            @listings.delete(directory)
            forgotten = true
          end
        }
      }
      return forgotten
    end

    #
    # Runs the block, and runs it again when a tar it took from a
    # remembered listing is gone: the listings that hold that tar are read
    # afresh first. Again only while a fresh listing differs from the one
    # remembered (the tars of a directory are made into one by removing them
    # one by one, so the next look may meet the next one gone), and at most
    # RELIST_LIMIT times. A tar that stays gone is NotFound.
    #
    def again_if_tars_gone
      tries = 0
      begin
        return yield
      rescue GoneTar => error
        tries += 1
        if tries > RELIST_LIMIT or not relist(error.tar)
          raise NotFound, TarStore.message_of(error)
        end
        retry
      end
    end

    #
    # Reads afresh the remembered listings that hold a tar. True if one of
    # them changed, or none holds it any more (another thread read it
    # afresh already): look again.
    #
    def relist (tar)
      stale = @mutex.synchronize {
        @listings.select { |_, cached|
          table, unindexed = cached[1]
          unindexed.value?(tar) or table.each_value.any? { |paths| paths.include?(tar) }
        }
      }
      if stale.empty?
        return true
      end
      changed = false
      stale.each { |directory, cached|
        @mutex.synchronize { @listings.delete(directory) }
        changed = true if tars_in(cached[3]) != cached[1]
      }
      return changed
    end

    # the tars with an index of the directory given by its components
    def tars_for (parts)
      return tars_in(parts[0, parts.size - 1])[0][parts[-1].b] || []
    end

    #
    # Yields the open Archive of a tar. Open archives are remembered in
    # order of use, up to cache_size of them. The oldest is closed when
    # there are too many; if a thread is still reading from it, it is
    # closed when that thread is done. So the number of open tars is at
    # most cache_size plus the number of threads at work.
    #
    def use_archive (tar)
      archive = checkout(tar)
      begin
        return yield(archive)
      ensure
        checkin(tar, archive)
      end
    end

    def checkout (tar)
      # a tar removed and made again under the same name is opened anew (one lstat)
      stat = TarStore.link_stat(tar)
      @mutex.synchronize {
        slot = @archives.delete(tar)
        unless slot.nil?
          if stat and slot.archive.current?(stat)
            @archives[tar] = slot
            slot.users += 1
            return slot.archive
          end
          retire(slot)
        end
      }
      if stat.nil?
        raise GoneTar.new("no such tar: #{tar}", tar)
      end
      # the listing was made a moment ago: a directory on the way replaced by a link since then
      # would lead out of the store
      unless still_in_store?(tar)
        raise GoneTar.new("no such tar: #{tar}", tar)
      end
      begin
        opened = Archive.new(tar, index_dir: @index_dir, follow_links: false)
      rescue NoIndexError => error
        # the index was removed after the tars of the directory were listed
        raise GoneTar.new(TarStore.message_of(error), tar)
      rescue Errno::ENOENT
        # removed between the look and the open
        raise GoneTar.new("no such tar: #{tar}", tar)
      end
      @mutex.synchronize {
        slot = @archives.delete(tar)
        if slot.nil?
          slot = Slot.new(opened, 0)
        else
          opened.close
        end
        @archives[tar] = slot
        slot.users += 1
        while @archives.size > @cache_size
          _, oldest = @archives.shift
          retire(oldest)
        end
        return slot.archive
      }
    end

    # whether the directory of a tar is still reached by its own names, with no link on the way
    def still_in_store? (tar)
      if @follow_links
        return true
      end
      directory = File.dirname(tar)
      root      = @root.b.chomp("/")
      if directory.b == root or directory.b == @root.b
        return true
      end
      unless directory.b.start_with?(root + "/")
        return false
      end
      # the components in the encoding of the root, as the listing joined them
      below = directory.byteslice(root.size + 1, directory.bytesize).force_encoding(@root.encoding)
      return plain?(below.split("/"))
    end

    # closes an archive no longer remembered, or once its last user is done (under @mutex)
    def retire (slot)
      if slot.users == 0
        slot.archive.close
      else
        @retired[slot.archive] = slot
      end
      return nil
    end

    def checkin (tar, archive)
      @mutex.synchronize {
        slot = @archives[tar]
        if slot and slot.archive.equal?(archive)
          slot.users -= 1
          return nil
        end
        slot = @retired[archive]
        unless slot.nil?
          slot.users -= 1
          if slot.users == 0
            @retired.delete(archive)
            archive.close
          end
        end
      }
      return nil
    end

    # walks the loose tree under a directory, taking in the tars met on the way
    def collect_names (parts, prefix, found)
      directory = File.join(@root, *parts)
      lead      = directory_prefix(parts)
      return each_loose(parts) { |kind, name, _stat, stem|
        path = lead + name.b
        case kind
        when :tar
          inside = lead + stem + "/"
          if inside.start_with?(prefix) or prefix.start_with?(inside)
            members = use_archive(File.join(directory, name)) { |archive| archive.names(prefix: stem + "/") }
            members.each { |member|
              next unless visible_member?(member, parts.size)
              full = lead + member.b
              found[full] = true if full.start_with?(prefix)
            }
          end
        when :directory
          below = path + "/"
          if below.start_with?(prefix) or prefix.start_with?(below)
            collect_names(parts + [name], prefix, found)
          end
        else
          found[path] = true if path.start_with?(prefix)
        end
      }
    end

    #
    # Yields what each name in a loose directory of the store stands for, as
    # kind, name, lstat (or stat, for a link followed) and, for a tar, the
    # name of the directory it holds (bytes):
    #
    #   :tar        a tar with an index, at the level of the tars
    #   :unindexed  a tar without an index, shown as a plain file
    #   :directory  a directory
    #   :file       a file
    #
    # A tar is never reached through a link. Names the store keeps for
    # itself, and what is neither a file nor a directory, are not yielded.
    # false if there is no such loose directory.
    #
    def each_loose (parts)
      names = list_directory(parts)
      if names.nil?
        return false
      end
      directory = File.join(@root, *parts)
      level     = parts.size + 1
      unindexed = ( tar_level?(level) ) ? tars_in(parts)[1] : {}
      way       = {}
      names.each { |name|
        stem, _number = Names.parse_tar_name(name)
        if stem and tar_level?(level)
          stat = TarStore.link_stat(File.join(directory, name))
          next unless stat and stat.file?
          if unindexed.key?(name.b)
            yield :unindexed, name, stat, nil
          else
            yield :tar, name, stat, stem
          end
          next
        end
        stat = child_stat(parts, name, way)
        next if stat.nil? or reserved_at?(name, level)
        if stat.directory?
          yield :directory, name, stat, nil
        elsif stat.file?
          yield :file, name, stat, nil
        end
      }
      return true
    end

    #
    # Where each and each_location start, and the pattern: [the components of
    # the directory, the Glob or nil], or nil if there is nothing to give.
    # Without a directory, a pattern starts at the directories it names.
    #
    def walk_start (path, match)
      parts = directory_parts(path)
      if parts.nil?
        return nil
      end
      glob = nil
      unless match.nil?
        glob = Glob.new(match)
        if parts.empty?
          parts = glob.start.map { |part| part.b }
          if reserved_parts?(parts)
            return nil
          end
        end
        unless glob.may_hold?(parts)
          return nil
        end
      end
      return parts, glob
    end

    #
    # Yields the components of each directory under parts, parts first and
    # then depth first in name order, with the Locations of the files right
    # in it that match the pattern. Directories that can not hold a path
    # that matches are passed over.
    #
    def walk (parts, glob, &block)
      listing = merged(parts, true)
      if listing.nil?
        return nil
      end
      files = listing.files
      files = files.select { |location| glob.match?(location.name) } unless glob.nil?
      yield parts, files
      listing.dirs.each { |name|
        inner = parts + [name.b]
        walk(inner, glob, &block) if glob.nil? or glob.may_hold?(inner)
      }
      return nil
    end

    #
    # Yields [path, IO] for each Location: those in a tar by the tar and by
    # their place in it, each tar opened once; then the others by path.
    #
    def read_in_order (locations)
      sorted = locations.sort_by { |location|
        ( location.source == :tar ) ? [0, location.path.b, location.offset] : [1, location.name.b]
      }
      sorted.chunk_while { |one, other|
        one.source == :tar and other.source == :tar and one.path == other.path
      }.each { |group|
        tar = nil
        if group[0].source == :tar
          begin
            tar = self.open_file(group[0])
          rescue NotFound
            # made again since it was listed: each file is looked for anew
            tar = nil
          end
        end
        begin
          group.each { |location|
            if tar
              yield location.name, EntryIO.new(tar, location.offset, location.size)
            else
              read_anew(location) { |io| yield location.name, io }
            end
          }
        ensure
          tar.close if tar
        end
      }
      return nil
    end

    #
    # Yields the IO of one Location: the very file that was listed, or, if
    # it is gone (a loose file moved into a tar, a tar made again), what is
    # at its path now. Nothing is yielded if the path is gone.
    #
    def read_anew (location)
      io = nil
      begin
        io = ( location.source == :file ) ? self.open_file(location) : nil
      rescue NotFound
        io = nil
      end
      begin
        io ||= self.open(location.name)
      rescue NotFound
        return nil
      end
      begin
        yield io
      ensure
        io.close
      end
      return nil
    end

    # "a/b/" for the components a and b; "" for none
    def directory_prefix (parts)
      if parts.empty?
        return "".b
      end
      return parts.map { |part| part.b }.join("/") + "/"
    end

  end

end
