
module TarStore

  #
  # One directory at the level of the tars, as a reader of the store sees
  # it: its loose files and its tars merged, the loose file first, then
  # D.tar.repack (if a repack that stopped left one), D.tar
  # last. The result is a list of TarWriter::Member, ready to be written
  # as one tar that holds what a reader sees, and nothing else.
  #
  # What a member carries:
  #
  #   content       : the tar's content at the place of its index, or the
  #                   loose file (as pack reads it)
  #   time          : that of the index (seconds), or the mtime of the file
  #   mode, owner   : those of the member's header (pax numbers and names
  #                   win), or of the file (as pack takes them)
  #   directory entry  : that of the base tar, else that of the loose directory,
  #                   else one made: 0755, the owner of D, the newest time
  #                   of the files under it
  #
  # A directory that can not be shown as one tar is not made: problem says
  # why (a tar without an index that fits it, a
  # name that is a file and also a directory of another file, ...).
  #
  class DirectoryView

    #
    #   shadowed         : members hidden by a loose file or a tar that wins
    #                      (dropped tells how many of them have another content)
    #   invisible        : tar members the store never shows (names it keeps
    #                      for itself, names that can not be reached, names
    #                      outside the directory)
    #   directories_left : directory entries that would hold the name of a file
    #   long_owners      : owner names longer than a header holds, written empty
    #   globals          : pax global headers met (their keys are not used)
    #
    Counts = Struct.new(:shadowed, :invisible, :directories_left, :long_owners, :globals)

    # a visible file: where it comes from (:loose, or the path of its tar), size, mtime, sha256
    Shown = Struct.new(:name, :source, :size, :mtime, :sha256)

    attr_reader :problem, :members, :shown, :counts, :left

    #
    #   tar_directory : Keeper::TarDirectory (its tars in the order of lookup)
    #   depth         : the depth of the store (nil for none)
    #   level         : the level of the directory in the store
    #   index_dir     : where else indexes are
    #   skip_unreadable : a loose directory or entry that can not be read for a
    #                lost sector or corrupt data is left (in left) instead of
    #                refused; what the tars have under its name is left out
    #                too, as the store would not show it either way
    #   verified      : { path => Verifier::Result } of tars just verified:
    #                the walk of verify is taken for a tar that is still the
    #                file verify read, instead of walking it again
    #
    def initialize (tar_directory, depth:, level:, index_dir: nil, skip_unreadable: false, verified: {})
      @tar_directory = tar_directory
      @name          = tar_directory.name.b
      @depth         = depth
      @level         = level
      @index_dir     = index_dir
      @verified      = verified
      @skip_unreadable = skip_unreadable
      @counts        = Counts.new(0, 0, 0, 0, 0)
      @members       = []
      @shown         = {}
      @left          = []
      @hidden        = []
      @winners       = {}
      @owners        = TarWriter::OwnerNames.new
      @problem       = catch(:refused) {
        build
        nil
      }
      @counts.long_owners = @owners.too_long
    end

    def ok?
      return @problem.nil?
    end

    #
    # Whether a store shows a member of a tar of the directory named directory
    # (bytes), at level of a store of that depth: under "directory/", and
    # visible as the store lists it (Names.visible_member?).
    #
    def self.visible? (name, directory, depth, level)
      parts = name.b.split("/", -1)
      unless parts.size >= 2 and parts[0] == directory.b
        return false
      end
      return Names.visible_member?(name, depth, level - 1)
    end

    #
    # Reads a tar written from the members (a part not yet named) and
    # compares it with them: every member and every directory entry, with the
    # size, the time, the mode and the owner it was meant to have (the
    # contents are checked by TarWriter). PackError if one differs.
    #
    # skipped: the members TarWriter left out, as they could not be read
    # scan: the walk TarWriter made of it (TarWriter#part_scan); else it is walked here
    def check_tar (path, skipped: [], scan: nil)
      if scan.nil?
        scan = File.open(path, File::RDONLY | File::NOFOLLOW) { |file| Scanner.scan(file.binmode) }
      end
      entries = {}
      scan.entries.each { |entry| entries[entry.name.b] = entry }
      gone = {}
      skipped.each { |member| gone[member.name.b] = true }
      files, directories = @members.reject { |member| gone[member.name.b] }.partition { |member| member.kind == :file }
      unless entries.size == files.size and scan.dirs.size == directories.size
        raise PackError, "the tar written does not hold what was meant"
      end
      ( files + directories ).each { |member|
        name = member.name.b
        info = ( member.kind == :file ) ? scan.infos[name] : scan.dirs[name]
        if member.kind == :file
          entry = entries[name]
          unless entry and entry.size == member.size and entry.mtime == member.mtime
            raise PackError, "the tar written does not hold what was meant: #{member.name}"
          end
        end
        unless info and info.mtime == member.mtime and
               [info.mode, info.uid, info.gid, info.uname, info.gname] ==
               [member.mode & 07777, member.uid, member.gid, member.uname.to_s.b, member.gname.to_s.b]
          raise PackError, "the tar written does not give #{member.name} the mode or the owner it should have"
        end
      }
      return true
    end

    #
    # True if every source is as it was when the view was made: the tars
    # (number, path, device, inode, size, time) and the loose directory (as
    # pack compares it).
    #
    def unchanged?
      return ( tar_states == @tar_states and loose_signature(list_loose) == @loose_signature )
    end

    #
    # The number of tar members whose content is not in the tar made of
    # this view: the members the store never shows (invisible), and the
    # hidden members whose content differs from the file that hides them
    # (an older version, or one under a name that can not be read). A
    # member hidden by a file of the same content is not counted: its
    # content is still there. Sizes are compared first; for the same size,
    # the sha256 of both. known, if given, is called with the path of a tar
    # and the name of a member, and gives its sha256 if it is already known
    # (nil if not); the others are read here.
    #
    def dropped (&known)
      return @dropped unless @dropped.nil?
      count  = @counts.invisible
      hashes = {}
      @hidden.each { |name, tar, found|
        entry  = found[0]
        winner = @winners[name]
        if winner.nil? or winner.size != entry.size
          count += 1
          next
        end
        begin
          theirs = ( hashes[name] ||= winner_sha256(name, winner, known) )
          mine   = entry.sha256 || ( known and known.call(tar[:path], name) ) ||
                   sha256_from(tar_opener(tar, entry))
        rescue Error, SystemCallError
          count += 1
          next
        end
        count += 1 unless mine == theirs
      }
      @dropped = count
      return count
    end

    private

    def refuse (why)
      throw :refused, why
    end

    def build
      @tar_states = tar_states
      # the tars given must be the ones there are: one made since they were listed would be left out
      there = @tar_states.map { |state| [state[0], state[1].b] }.sort
      given = @tar_directory.tars.map { |number, path| [number, path.b] }.sort
      unless there == given
        refuse "its tars changed since the directory was listed (sealed or packed meanwhile?): run it again"
      end
      tars        = @tar_directory.tars.map { |number, path| read_tar(number, path) }
      tree        = list_loose
      @loose_signature = loose_signature(tree)
      @left = ( tree.nil? ) ? [] : tree.left

      # the winner of each name: the loose file, then the tars in the order of lookup
      chosen = {}
      ( ( tree.nil? ) ? [] : tree.files ).each { |item| chosen[item.name.b] = [:loose, item] }
      # what can not be read loose may hide what the tars have there: none of it is taken
      lost = @left.select { |left| left.why == LooseTree::UNREADABLE or left.why == LooseTree::LOST }
                  .map { |left| left.name.b }
      tars.each { |tar|
        tar[:entries].each { |name, entry|
          if chosen.key?(name) or lost.any? { |place| name == place or name.start_with?(place + "/") }
            @counts.shadowed += 1
            @hidden << [name, tar, entry]
          else
            chosen[name] = [:tar, tar, entry]
          end
        }
      }
      check_files_and_directories(chosen)

      base        = tars.find { |tar| tar[:number] == -1 }
      directories = directory_infos(chosen, base, tree)
      files       = {}
      chosen.each { |name, found|
        files[name] = ( found[0] == :loose ) ? loose_member(found[1]) : tar_member(found[1], found[2])
        @shown[name] = Shown.new(TarStore.name_text(name), ( found[0] == :loose ) ? :loose : found[1][:path],
                                 files[name].size, files[name].mtime, files[name].sha256)
      }
      @winners = files
      order(directories, files)
    end

    # the sha256 of the file that a reader gets under name
    def winner_sha256 (name, winner, known)
      member = winner.member
      return member.sha256 unless member.sha256.nil?
      shown = @shown[name]
      if known and shown and shown.source != :loose
        sha256 = known.call(shown.source, name)
        return sha256 unless sha256.nil?
      end
      return sha256_from(member.opener)
    end

    def sha256_from (opener)
      digest = Digest::SHA256.new
      opener.call { |input|
        while ( chunk = input.read(TarStore::COPY_CHUNK) ) and not chunk.empty?
          digest.update(chunk)
        end
      }
      return digest.hexdigest
    end

    # ----- the tars -------------------------------------------------------

    # the tars of the directory there are now (one made meanwhile counts too), with what tells them apart
    def tar_states
      places = @tar_directory.tars.map { |_, path| File.dirname(path) }
      places << File.dirname(@tar_directory.directory) unless @tar_directory.directory.nil?
      states = []
      places.uniq.each { |directory|
        begin
          names = TarStore.children_of(directory)
        rescue SystemCallError
          next
        end
        names.sort_by { |name| name.b }.each { |name|
          stem, number = Names.parse_tar_name(name)
          next unless stem == @name
          path = File.join(directory, name)
          stat = TarStore.link_stat(path)
          next unless stat and stat.file?
          states << [number, path, stat.dev, stat.ino, stat.size, stat.mtime.to_i, stat.mtime.nsec]
        }
      }
      return states
    end

    #
    # A tar with an index that fits it, walked by its headers: the walk
    # must find what the index says (name, place, size), and gives the
    # modes, the owners and the directory entries. The visible members only.
    #
    def read_tar (number, path)
      begin
        archive = Archive.new(path, index_dir: @index_dir, follow_links: false)
      rescue NoIndexError
        refuse Index.no_index_text(path, index_dir: @index_dir)
      rescue Error, SystemCallError => error
        refuse "can not read #{path}: #{TarStore.message_of(error).delete_prefix("#{path}: ")}"
      end
      begin
        indexed  = archive.entries
        verified = @verified[path]
        if verified and verified.device == archive.device and verified.inode == archive.inode
          scan = verified.scan
        else
          scan = File.open(path, File::RDONLY | File::NOFOLLOW) { |file|
            stat = file.stat
            unless stat.dev == archive.device and stat.ino == archive.inode
              refuse "#{path} changed while it was read"
            end
            file.binmode
            Scanner.scan(file)
          }
        end
        device = archive.device
        inode  = archive.inode
        stat   = File.lstat(path)
      rescue Error, SystemCallError => error
        # a tar that can not be walked names itself in the error (Scanner.scan): said once
        refuse "can not read #{path}: #{TarStore.message_of(error).delete_prefix("#{path}: ")}"
      ensure
        archive.close
      end
      unless scan.end_problem.nil?
        refuse "#{path}: #{scan.end_problem}"
      end
      walked = {}
      scan.entries.each { |entry| walked[entry.name.b] = [entry.offset, entry.size] }
      listed = {}
      indexed.each { |entry| listed[entry.name.b] = [entry.offset, entry.size] }
      unless walked == listed
        refuse "the index of #{path} does not match the tar: see tarstore verify"
      end
      @counts.globals += scan.globals
      ( scan.infos.to_a + scan.dirs.to_a ).each { |name, info|
        next unless info and info.bad and not info.bad.empty? and ( name == @name or visible?(name) )
        refuse "#{path}: the header of #{TarStore.name_text(name)} has a #{info.bad.join(", ")} " +
               "that can not be read"
      }
      entries = {}
      indexed.each { |entry|
        name = entry.name.b
        if visible?(name)
          entries[name] = [entry, scan.infos[name]]
        else
          @counts.invisible += 1
        end
      }
      dirs = {}
      scan.dirs.each { |name, info|
        dirs[name] = info if name == @name or visible?(name)
      }
      return { number: number, path: path, device: device, inode: inode,
               stat: stat, entries: entries, dirs: dirs }
    end

    # a name of a tar member that the store shows (DirectoryView.visible?, Names.visible_member?)
    def visible? (name)
      return DirectoryView.visible?(name, @name, @depth, @level)
    end

    # ----- the loose directory -----------------------------------------------

    def list_loose
      if @tar_directory.directory.nil?
        return nil
      end
      begin
        tree = LooseTree.new(@tar_directory.directory, @depth, @level)
      rescue Errno::ENOENT, Errno::ENOTDIR
        return nil
      rescue SystemCallError => error
        refuse "can not list #{@tar_directory.directory}: #{TarStore.message_of(error)}"
      end
      unreadable = tree.left.find { |left|
        ( left.why == LooseTree::UNREADABLE or left.why == LooseTree::LOST ) and
          not ( @skip_unreadable and TarStore.unreadable?(left.error) )
      }
      unless unreadable.nil?
        refuse "can not list #{unreadable.path}: #{TarStore.message_of(unreadable.error)}"
      end
      return tree
    end

    def loose_signature (tree)
      return ( tree.nil? ) ? nil : LooseTree.signature(tree)
    end

    # ----- what goes where ------------------------------------------------

    # a name that is a file and also a directory on the way to another file: one tar can not hold both
    def check_files_and_directories (chosen)
      chosen.each_key { |name|
        parts = name.split("/")
        ( 1...( parts.size - 1 ) ).each { |size|
          above = parts[0, size + 1].join("/")
          if chosen.key?(above)
            refuse "#{TarStore.name_text(above)} is a file, and a directory of " +
                   "#{TarStore.name_text(name)} too"
          end
        }
      }
      return true
    end

    #
    # { name => [mode, uid, gid, uname, gname, mtime] } of every directory to
    # write: those on the way to a file, the directory entries of the base tar
    # and the loose directories (empty ones too, as pack keeps them).
    #
    def directory_infos (chosen, base, tree)
      needed = { @name => true }
      chosen.each_key { |name|
        parts = name.split("/")
        ( 1...parts.size ).each { |size| needed[parts[0, size].join("/")] = true }
      }
      from_tar   = ( base.nil? ) ? {} : base[:dirs]
      from_loose = {}
      ( ( tree.nil? ) ? [] : tree.dirs ).each { |item| from_loose[item.name.b] = item.stat }
      ( from_tar.keys + from_loose.keys ).each { |name| needed[name] = true }

      newest = newest_times(chosen)
      directories = {}
      needed.each_key { |name|
        if chosen.key?(name)
          # an empty directory entry where a file of the same name wins
          @counts.directories_left += 1
          next
        end
        info  = from_tar[name]
        stat  = from_loose[name]
        if info
          directories[name] = [info.mode, info.uid, info.gid, info.uname, info.gname, info.mtime]
        elsif stat
          directories[name] = [stat.mode & 07777, stat.uid, stat.gid, nil, nil, stat.mtime.to_i]
        else
          directories[name] = nil
        end
      }
      # made: the owner of D, else the owner of the base tar file
      top = directories[@name]
      if top.nil?
        owner = ( base.nil? ) ? nil : base[:stat]
        top   = ( owner.nil? ) ? [0755, Process.euid, Process.egid] : [0755, owner.uid, owner.gid]
        top   = top + [nil, nil, newest[@name] || 0]
        directories[@name] = top
      end
      directories.each_key { |name|
        next unless directories[name].nil?
        directories[name] = [0755, top[1], top[2], top[3], top[4], newest[name] || top[5]]
      }
      return directories
    end

    # { directory => the newest time of the files under it }
    def newest_times (chosen)
      newest = {}
      chosen.each { |name, found|
        mtime = ( found[0] == :loose ) ? found[1].stat.mtime.to_i : found[2][0].mtime
        parts = name.split("/")
        ( 1...parts.size ).each { |size|
          above = parts[0, size].join("/")
          newest[above] = mtime if newest[above].nil? or newest[above] < mtime
        }
      }
      return newest
    end

    #
    # Directory by directory, as pack writes: the entry of a directory, then its
    # files (from the tars in the order of their
    # place in them, then the loose ones by inode), then the directories in
    # it by name.
    #
    def order (directories, files)
      inside = {}
      ( directories.keys - [@name] ).each { |name| ( inside[parent_of(name)] ||= [[], []] )[0] << name }
      files.each_key { |name| ( inside[parent_of(name)] ||= [[], []] )[1] << name }
      add_directory(@name, directories, files, inside)
      return @members
    end

    def parent_of (name)
      return name[0, name.rindex("/")]
    end

    def add_directory (name, directories, files, inside)
      mode, uid, gid, uname, gname, mtime = directories[name]
      # nil: the names of the ids (a loose directory, or one made)
      uname = ( uname.nil? ) ? @owners.of(:user, uid) : @owners.fit(uname)
      gname = ( gname.nil? ) ? @owners.of(:group, gid) : @owners.fit(gname)
      @members << TarWriter::Member.new(TarStore.name_text(name), :dir, mode, uid, gid,
                                        uname, gname, mtime, 0,
                                        nil, nil, TarStore.name_text(name), nil)
      dirs, names = inside[name] || [[], []]
      names.sort_by { |file| files[file].group_rank }.each { |file| @members << files[file].member }
      dirs.sort.each { |dir| add_directory(dir, directories, files, inside) }
      return true
    end

    # a member and where it goes in its directory
    Placed = Struct.new(:member, :group_rank) do
      def size
        return member.size
      end

      def mtime
        return member.mtime
      end

      def sha256
        return member.sha256
      end
    end

    def tar_member (tar, found)
      entry, info = found
      rank = ( tar[:number] == -1 ) ? 0 : tar[:number] + 1
      member = TarWriter::Member.new(entry.name, :file, info.mode, info.uid, info.gid,
                                     @owners.fit(info.uname), @owners.fit(info.gname), entry.mtime,
                                     entry.size, [tar[:path], entry.offset], entry.sha256,
                                     "#{tar[:path]}: #{entry.name}", tar_opener(tar, entry),
                                     entry.sha256.nil?)
      return Placed.new(member, [0, rank, info.sequence])
    end

    # the content of a member: the very tar that was read, at the place of its index
    def tar_opener (tar, entry)
      return proc { |&block|
        File.open(tar[:path], File::RDONLY | File::NOFOLLOW) { |file|
          stat = file.stat
          unless stat.dev == tar[:device] and stat.ino == tar[:inode]
            raise PackError, "the tar changed while it was being read: #{tar[:path]}"
          end
          file.binmode
          block.call(EntryIO.new(file, entry.offset, entry.size))
        }
      }
    end

    def loose_member (item)
      return Placed.new(TarWriter.loose_member(item, @owners), [1, item.stat.ino, item.name.b])
    end

  end

end
