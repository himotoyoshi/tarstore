module TarStore

  #
  # Writes the members of a tar back as loose files: the reverse of pack.
  #
  #   - a file that is already there is never written over: with the same
  #     content it is passed by, with another content it is left and
  #     reported
  #   - every file written is read back and compared with what the tar
  #     holds (and with the sha256 of the index, when it has one)
  #   - every file written is synced (fsync) before it gets its name, and
  #     the directories that got new names are synced at the end
  #   - the time and the permission bits of a file are restored; names
  #     that share one content in the tar become hard links again
  #   - when run by root, the files and the directories made get the owner of
  #     the tar. The owners written in the tar are not used, and setuid,
  #     setgid and sticky bits are dropped: what a tar says about them is
  #     not to be trusted with the powers of root
  #   - names that the store keeps for itself (NAME.tar, tarstore.yml, ...)
  #     are not written; back in its own place, a tar writes only into the
  #     directory it was made of
  #   - the index is checked against the headers of the tar first, so that
  #     a wrong index can not put wrong bytes under a name, nor leave a
  #     member out without a word (a member the index lacks is reported)
  #   - the tar is left as it is
  #   - back in its own place, a D.tar.repack beside D.tar (left by a
  #     repack that stopped) that holds a name with another content wins,
  #     as it does in the store: the older content is not written. If the
  #     loose file already holds the newer content, that counts as done;
  #     otherwise the member is reported (unpack D.tar.repack first)
  #
  # Only what the index knows is restored: the files. Empty directories, and
  # the times and modes of directories, are not (tar xf restores those).
  #
  class Unpacker

    #
    #   path      : the tar
    #   into      : the directory the files went to
    #   written   : the number of files written (hard links included)
    #   links     : how many of them were made as hard links
    #   bytes     : the total size of the contents written
    #   same      : the number of files that were already there, the same
    #   newer     : the number of files already there with the newer content
    #               of D.tar.repack, which wins over this one
    #   differing : names of files already there with another content, left as they were
    #   problems  : [name, why] of members that could not be restored
    #               (also those the store does not read: sparse files, names
    #               with a NUL byte, hard links whose target is not there)
    #   notes     : what was passed over that is not a file (symbolic links,
    #               devices, fifos), and names changed (a leading / removed)
    #
    Result = Struct.new(:path, :into, :written, :links, :bytes, :same, :newer, :differing, :problems,
                        :notes) do

      # true when every member is now a loose file with the content the tar holds
      def ok?
        return ( differing.empty? and problems.empty? )
      end

    end

    #
    #   prefix    : only the members whose names start with it
    #   into      : where to write (default: the directory the tar is in, which
    #               puts the files back where they were packed from)
    #   dry_run   : only tell what would be done; nothing is written
    #   log       : an IO that gets one line for each file
    #   own_place : into stands for the directory the tar is in (unpack
    #               --store -C, which keeps the shape of the store): the
    #               rules of going back to its own place apply there. A
    #               missing into is fine in a dry run
    #   later_done: the D.tar.repack of this tar went just before, in
    #               the same run (unpack --store): in a dry run, a file it
    #               would have written counts as there with its content
    #
    def initialize (path, prefix: nil, into: nil, dry_run: false, index_dir: nil, scan: false,
                    log: nil, own_place: false, later_done: false)
      @path      = TarStore.full_path(path)
      @prefix    = prefix
      @own_place = ( into.nil? or own_place )
      @into      = TarStore.full_path(into || File.dirname(@path))
      @dry_run   = dry_run
      @index_dir = Config.index_dir_for(@path, index_dir)
      @scan      = scan
      @depth, @parent_level = place_of_tar   # level of the directory the tar is in
      @log       = log
      @later_done  = later_done
      # the real path of into, for still_inside?; the sha256 of each file written or found the same
      @real_into   = nil
      @digests     = {}
      # directories that got a new name in them: synced at the end
      @changed     = {}
      @result    = Result.new(@path, @into, 0, 0, 0, 0, 0, [], [], [])
    end

    def unpack
      unless File.directory?(@into) or ( @dry_run and @own_place and TarStore.link_stat(@into).nil? )
        raise Error, "not a directory: #{@into}"
      end
      # without scan, the walk comes first: a tar cut short says so, not that it has no index
      # { name => [offset, size, mtime] } read from the headers of the tar
      in_headers = ( @scan ) ? nil : scan_tar
      directory = directory_of_tar
      later     = later_tars
      archive   = Archive.new(@path, index_dir: @index_dir, scan: @scan)
      begin
        # a tar with no index was walked to open it: the walk is not compared with itself
        if in_headers.nil? and archive.scanned?
          in_headers = table_of(archive.entries)
          @scan_warnings = archive.warnings
        end
        in_headers ||= scan_tar
        tell_passed_over
        # { [offset, size] => the path first written with that content }: later names link to it
        written_at = {}
        # { name => true } of the names in the index
        in_index   = {}
        archive.entries(prefix: @prefix).sort_by { |entry| [entry.offset, entry.name.b] }.each { |entry|
          place  = [entry.offset, entry.size]
          target = written_at[place]
          in_index[entry.name.b] = true
          unless in_headers[entry.name.b] == [entry.offset, entry.size, entry.mtime]
            problem(entry, "the index does not agree with the tar (see tarstore verify)")
            next
          end
          if directory and not entry.name.b.start_with?(directory)
            problem(entry, "not under #{TarStore.name_text(directory)}, the directory this tar stands for")
            next
          end
          begin
            newer = newer_content(later, archive, entry)
            if newer.nil?
              restored = restore(archive, entry, target)
            else
              # the file holds the content of a later tar, not this one: no link to it
              restored = nil
              take_newer(entry, *newer)
            end
          rescue SystemCallError, Error => error
            problem(entry, TarStore.message_of(error))
            restored = nil
          end
          written_at[place] ||= restored
        }
        # what the tar holds and the index does not list would be left out without a word
        prefix = ( @prefix.nil? ) ? "".b : @prefix.b
        in_headers.keys.sort.each { |name|
          next if in_index[name] or not name.start_with?(prefix)
          problem_named(TarStore.name_text(name), "in the tar but not in the index (run: tarstore index)")
        }
      ensure
        archive.close
        later.each { |_name, other| other.close }
        sync_changed
      end
      return @result
    end

    private

    #
    # { name => [offset, size, mtime] } read from the headers of the tar itself.
    # A tar that does not end as a tar should is not unpacked at all.
    #
    def scan_tar
      scan = File.open(@path, "rb") { |file| Scanner.scan(file) }
      unless scan.end_problem.nil?
        raise FormatError, "#{@path}: #{scan.end_problem}"
      end
      @scan_warnings = scan.warnings
      return table_of(scan.entries)
    end

    # what the walk left out that holds a file: not restored, so the unpack is not ok
    NOT_RESTORED = ["sparse file is not supported", "member name with a NUL byte is left out",
                    "hard link target is not in the archive",
                    "GNU incremental or multi-volume member is not supported", "unknown member type"].freeze

    #
    # The members the walk of the tar passed over: those that hold a file
    # (a sparse file, ...) are problems, the others (symbolic links,
    # devices, fifos) notes. With a prefix, only those under it.
    #
    def tell_passed_over
      prefix = ( @prefix.nil? ) ? nil : @prefix.b
      ( @scan_warnings || [] ).each { |warning|
        kind = NOT_RESTORED.find { |start| warning.start_with?(start) }
        if kind.nil?
          @result.notes << warning unless Scanner::END_PROBLEMS.include?(warning)
          next
        end
        name = warning[( kind.end_with?("type") ? warning.index(": ") + 2 : kind.size + 2 )..-1].to_s
        next if prefix and not name.delete_prefix("\"").b.start_with?(prefix)
        problem_named(name, "not restored: #{kind}")
      }
      return true
    end

    # { name => [offset, size, mtime] } of entries
    def table_of (entries)
      table = {}
      entries.each { |entry| table[entry.name.b] = [entry.offset, entry.size, entry.mtime] }
      return table
    end

    #
    # [depth, level of the directory the tar is in] in the store above it.
    # Only back in its own place do the names fall where the store sees
    # them; elsewhere, and without a store, no depth: no tar file name is
    # written.
    #
    def place_of_tar
      unless @own_place
        return [nil, 0]
      end
      depth, level = Config.place_in_store(@path)
      return [depth, level - 1]
    end

    #
    # "2025/" for 2025.tar and 2025.tar.repack, when the files go back beside
    # the tar: only names under that directory are written there. nil when
    # another place was given, or the file is not named like a tar.
    #
    def directory_of_tar
      unless @own_place
        return nil
      end
      directory, _number = Names.parse_tar_name(File.basename(@path))
      return ( directory.nil? ) ? nil : directory + "/"
    end

    #
    # [[file name, Archive], ...] of the tars of the same directory that are
    # looked up before this tar (D.tar.repack, for D.tar); empty when the
    # files do not go back to their own place. One that can not be
    # read stops the unpack: what it holds is not known.
    #
    def later_tars
      stem, number = ( @own_place ) ? Names.parse_tar_name(File.basename(@path)) : nil
      if stem.nil?
        return []
      end
      directory = File.dirname(@path)
      tars = Names.tars_in(directory, TarStore.children_of(directory), name: stem) { |_, path, error|
        raise Error, "a later tar can not be looked at, so what it holds is not known: " +
                     "#{path}: #{TarStore.message_of(error)}"
      }
      found  = ( tars[stem] || [] ).select { |later, _| later > number }
      opened = []
      begin
        found.each { |_number, path|
          opened << [File.basename(path), Archive.new(path, index_dir: @index_dir, scan: @scan, follow_links: false)]
        }
      rescue SystemCallError, Error => error
        opened.each { |_name, other| other.close }
        raise Error, "a later tar can not be read, so what it holds is not known: #{TarStore.message_of(error)}"
      end
      return opened
    end

    #
    # [name of the later tar, its sha256, its size] if a later tar holds the member's
    # name with another content; nil if none does, or with the same content.
    #
    def newer_content (later, archive, entry)
      later.each { |name, other|
        found = other.stat(entry.name)
        next if found.nil?
        mine   = entry.sha256 || TarStore.sha256_of(archive, entry.offset, entry.size)
        theirs = found.sha256 || TarStore.sha256_of(other, found.offset, found.size)
        return ( mine == theirs ) ? nil : [name, theirs, found.size]
      }
      return nil
    end

    # a member whose newer content is in a later tar: done if the loose file holds that
    def take_newer (entry, tar, sha256, size)
      parts = Names.split_path(entry.name)
      path  = ( parts.nil? ) ? nil : File.join(@into, *parts)
      stat  = ( path.nil? ) ? nil : TarStore.link_stat(path)
      if @dry_run and @later_done and not path.nil? and stat.nil?
        @result.newer += 1
        log("newer in #{TarStore.name_text(tar.b)}, which would write it: #{entry.name}")
        return nil
      end
      if stat and stat.file? and stat.size == size and
         File.open(path, "rb") { |file| TarStore.sha256_of(file, 0, size) } == sha256
        @result.newer += 1
        log("newer in #{TarStore.name_text(tar.b)}, there already: #{entry.name}")
        return nil
      end
      problem(entry, "#{TarStore.name_text(tar.b)} holds a newer content: unpack it first")
      return nil
    end

    def log (text)
      @log.puts(text) unless @log.nil?
      return nil
    end

    #
    # Syncs the directories that got new names (files, links, directories),
    # so that after a power failure what was told as written is there. The
    # contents were synced as each file was written.
    #
    def sync_changed
      @changed.keys.each { |directory| TarStore.sync_directory(directory) }
      @changed.clear
      return nil
    end

    def problem (entry, why)
      return problem_named(entry.name, why)
    end

    def problem_named (name, why)
      @result.problems << [name, why]
      log("NG   #{name}: #{why}")
      return nil
    end

    #
    # Restores one member. target is the path of a file written before
    # that has the same content in the tar (a hard link), or nil.
    # Returns the path of the file if it now holds the content, else nil.
    #
    def restore (archive, entry, target)
      parts = Names.split_path(entry.name)
      if parts.nil?
        problem(entry, "the name can not be a path under the directory")
        return nil
      end
      if Names.reserved_parts?(parts, @depth, @parent_level)
        problem(entry, "a name the store keeps for itself is not written (tar xf writes it)")
        return nil
      end
      path = File.join(@into, *parts)
      unless prepare_directory(parts[0, parts.size - 1])
        problem(entry, "a directory on its way is a symbolic link, or not a directory")
        return nil
      end
      stat = TarStore.link_stat(path)
      unless stat.nil?
        return compare_existing(archive, entry, path, stat)
      end
      if @dry_run
        @result.written += 1
        @result.bytes   += entry.size
        log("would write #{entry.name}")
        return path
      end
      unless still_inside?(path, parts)
        problem(entry, "a directory on its way was replaced meanwhile: nothing written there")
        return nil
      end
      # a hard link gives the content of the file it links to: it must be what the index says
      if target and not ( entry.sha256.nil? or @digests[target].nil? or @digests[target] == entry.sha256 )
        raise Error, "the tar does not hold what its index says (hash differs)"
      end
      if target and make_link(target, path)
        @result.written += 1
        @result.links   += 1
        log("link  #{entry.name}")
        return path
      end
      write_file(archive, entry, path, parts)
      @result.written += 1
      @result.bytes   += entry.size
      log("write #{entry.name}")
      return path
    end

    #
    # Makes the directories of a file, one level at a time, and never walks
    # through a symbolic link: the files stay under the directory given.
    # In a dry run nothing is made; a directory that is missing is fine.
    #
    def prepare_directory (parts)
      path = @into
      parts.each_with_index { |part, i|
        path = File.join(path, part)
        stat = TarStore.link_stat(path)
        if stat.nil?
          if @dry_run
            return true
          end
          begin
            Dir.mkdir(path)
            TarStore.reached("directory made", path)
            TarStore.adopt_owner(path, @path)
            @changed[File.dirname(path)] = true
          rescue Errno::EEXIST
            # made meanwhile; looked at below
          end
          stat = TarStore.link_stat(path)
        end
        unless stat and stat.directory?
          return false
        end
      }
      return true
    end

    #
    # Whether the directory of a file to be named is still the one under
    # the directory given that prepare_directory looked at: a directory
    # on the way replaced by a symbolic link meanwhile is not followed.
    # Looked at again right before each name is given (every file goes by
    # path, so a check made once for the run would not hold).
    #
    def still_inside? (path, parts)
      if @real_into.nil?
        @real_into = File.realpath(@into)
      end
      begin
        real = File.realpath(File.dirname(path))
      rescue SystemCallError
        return false
      end
      return real.b == File.join(@real_into, *parts[0, parts.size - 1]).b
    end

    # a file that is already there is compared, never replaced
    def compare_existing (archive, entry, path, stat)
      same = false
      if stat.file? and stat.size == entry.size
        packed = entry.sha256 || TarStore.sha256_of(archive, entry.offset, entry.size)
        same   = ( File.open(path, "rb") { |file| TarStore.sha256_of(file, 0, entry.size) } == packed )
      end
      if same
        @digests[path] = packed
        @result.same += 1
        log("same  #{entry.name}")
        return path
      end
      @result.differing << entry.name
      log("differs, left as it is: #{entry.name}")
      return nil
    end

    def make_link (target, path)
      begin
        File.link(target, path)
      rescue SystemCallError, NotImplementedError
        return false
      end
      TarStore.reached("linked", path)
      @changed[File.dirname(path)] = true
      return true
    end

    #
    # Writes the content under a temporary name, reads it back, and only
    # then gives it its name, by a hard link, which never replaces a file.
    #
    def write_file (archive, entry, path, parts)
      packed    = nil
      temporary = TarStore.make_temporary(path, "unpack", mode: 0600) { |out|
        packed = copy_content(archive, entry, out)
        out.flush
        TarStore.adopt_owner(out, @path)
        out.chmod(mode_of(archive, entry))
      }
      begin
        unless entry.sha256.nil? or entry.sha256 == packed
          raise Error, "the tar does not hold what its index says (hash differs)"
        end
        written = File.open(temporary, "rb") { |file| TarStore.sha256_of(file, 0, entry.size) }
        unless written == packed and File.size(temporary) == entry.size
          raise Error, "the file written does not read back as it was written"
        end
        time = Time.at(entry.mtime)
        File.utime(time, time, temporary)
        # the content, and the time set by path
        File.open(temporary, File::RDONLY | File::NOFOLLOW) { |file| file.fsync }
        unless still_inside?(path, parts)
          raise Error, "a directory on its way was replaced meanwhile: nothing written there"
        end
        unless TarStore.name_without_replacing(temporary, path)
          raise Error, "a file of that name appeared meanwhile"
        end
        @changed[File.dirname(path)] = true
        @digests[path] = packed
      ensure
        TarStore.remove_quietly(temporary)
      end
      return true
    end

    # copies the content of a member and returns its sha256
    def copy_content (archive, entry, out)
      digest   = Digest::SHA256.new
      position = entry.offset
      left     = entry.size
      while left > 0
        data = archive.pread([left, TarStore::COPY_CHUNK].min, position)
        out.write(data)
        digest.update(data)
        position += data.bytesize
        left     -= data.bytesize
      end
      return digest.hexdigest
    end

    #
    # The permission bits of a member, from the header block that lies
    # right before its content (the index does not keep them). 0644 if
    # that block is not a header.
    #
    def mode_of (archive, entry)
      if entry.offset < Header::BLOCK_SIZE
        return 0644
      end
      begin
        position = entry.offset - Header::BLOCK_SIZE
        header   = Header.parse(archive.pread(Header::BLOCK_SIZE, position), position)
        return ( header.bad_fields.include?(:mode) ) ? 0644 : header.mode & 0777
      rescue Error
        return 0644
      end
    end

  end

  #
  # Unpacks every tar of a store, directory by directory: D.tar.repack
  # (if a repack that stopped left one) first, then D.tar, as the store reads them.
  # Each tar is unpacked by Unpacker, with all its rules; a tar that fails
  # does not stop the others.
  #
  #   TarStore.unpack(store: "/data/images")
  #   TarStore.unpack(store: "/data/images", into: "/restore/images")
  #
  # Without into, the files go back beside their tars. With into, the tars
  # are unpacked under it in the shape of the store (cam/2021.tar of the
  # store into cam/ under it), and D.tar.repack still wins over
  # D.tar, as in the store. The loose files of the store are not
  # copied there.
  #
  # Like unpack, it writes no tar and no index, and takes no lock.
  #
  class StoreUnpacker < Keeper

    def writes_indexes?
      return false
    end

    #
    # What was done with one tar.
    #
    #   path   : the tar, by its path in the store
    #   action : :ok (every member is now a file with its content), :fail
    #   detail : what was done, or why not
    #   result : the Unpacker::Result, or nil if the tar was not unpacked
    #
    Event = Struct.new(:path, :action, :detail, :result)

    Result = Report::Result

    def initialize (into: nil, **options)
      super(**options)
      @into = ( into.nil? ) ? nil : TarStore.full_path(into)
    end

    def on_store (root, depth: nil)
      use_store(root, depth)
      unless @into.nil? or File.directory?(@into)
        raise Error, "not a directory: #{@into}"
      end
      events = []
      tar_directories.each { |tar_directory|
        unpack_tar_directory(tar_directory, events)
      }
      events.concat(failed_listings { |path, why| Event.new(path, :fail, why, nil) })
      return Result.new(events, @dry_run)
    end

    private

    def unpack_tar_directory (tar_directory, events)
      problem   = tar_directory.unseen_problem
      unless problem.nil?
        events << Event.new(tar_directory.path + ".tar", :fail, problem, nil)
        return nil
      end
      tar_directory.tars.each { |_number, tar|
        events << unpack_tar(tar_directory, tar)
      }
      return nil
    end

    def unpack_tar (tar_directory, tar)
      path  = ( tar_directory.parts[0..-2] + [File.basename(tar)] ).join("/")
      event = Event.new(path, :fail, nil, nil)
      begin
        # the store does not read a tar without an index; reading it whole here would be slow
        unless index_fits?(tar)
          event.detail = "not unpacked: " + Index.no_index_text(tar, index_dir: index_dir_of(tar))
          return event
        end
        into   = place_for(tar_directory)
        result = Unpacker.new(tar, into: into, own_place: true, later_done: true, dry_run: @dry_run,
                              index_dir: @index_dir, log: @log).unpack
      rescue StandardError => error
        event.detail = TarStore.reason_of(error)
        return event
      end
      event.result = result
      event.action = ( result.ok? ) ? :ok : :fail
      return event
    end

    #
    # The directory the files of the tars of a TarDirectory go to: the one
    # they are in, or its place under into, made one level at a time (not
    # in a dry run), never through a symbolic link.
    #
    def place_for (tar_directory)
      parents = tar_directory.parts[0..-2]
      if @into.nil?
        return File.join(@root, *parents)
      end
      path = @into
      parents.each_with_index { |part, i|
        path = File.join(path, part)
        stat = TarStore.link_stat(path)
        if stat.nil?
          if @dry_run
            next
          end
          begin
            Dir.mkdir(path)
            TarStore.reached("directory made", path)
            TarStore.adopt_owner(path, File.join(@root, *parents[0, i + 1]))
          rescue Errno::EEXIST
            # made meanwhile; looked at below
          end
          stat = TarStore.link_stat(path)
        end
        unless stat and stat.directory?
          raise Error, "#{path} is a symbolic link, or not a directory"
        end
      }
      return path
    end

  end

  #
  # Unpacks a tar (Unpacker), or with store: every tar of a store
  # (StoreUnpacker), not both.
  #
  def self.unpack (path = nil, store: nil, depth: nil, **options)
    if store.nil?
      if path.nil?
        raise ArgumentError, "no tar given"
      end
      unless depth.nil?
        raise ArgumentError, "depth goes with a store"
      end
      return Unpacker.new(path, **options).unpack
    end
    unless path.nil?
      raise ArgumentError, "give a tar or a store, not both"
    end
    return StoreUnpacker.new(**options).on_store(store, depth: depth)
  end

end
