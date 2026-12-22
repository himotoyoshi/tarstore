require "fileutils"

module TarStore

  #
  # Makes a copy of a store, or of a tree of loose files, in the shape of
  # a store, in another place. The source is only read.
  #
  #   - each directory at the depth becomes one D.tar, with its index beside
  #     it: its loose files and its tars merged as a reader of
  #     the source sees them (DirectoryView)
  #   - the files above the depth (not in any tar-level directory) are copied loose
  #   - the root of the copy gets tarstore.yml with the depth
  #
  # The destination must be new or empty. While the copy is being made,
  # it holds a mark (.tarstore.snapshot) with the real path of the source;
  # a run on a destination that has the mark of the same source goes on
  # where the last one stopped. The mark is removed once every tar-level
  # directory is done. Any other destination that is not empty is refused.
  #
  # Inside the destination no symbolic link is followed: every directory is
  # looked at with lstat before anything in it is looked at or written,
  # and new files are made anew.
  #
  class Snapshotter

    MARK_NAME    = ".tarstore.snapshot"
    MARK_VERSION = 2

    # an error of the block given to run, carried past the rescue of each item
    class ListenerError < StandardError
    end
    private_constant :ListenerError

    #
    #   path   : the path in the source, relative to its root
    #   action : :tar (made), :index (made for a tar left by the last run),
    #            :copy (a loose file), :same (a loose file already there),
    #            :skip, :leave (left out: not copied), :fail, :unread (could
    #            not be read, with skip_unreadable: not copied)
    #   detail : what was done, or why not
    #
    Event = Report::Event

    Result = Struct.new(:events, :dry_run, :finished) do
      include Report

      # what could not be read and was left out (skip_unreadable)
      def unread
        return count(:unread)
      end

    end

    #
    #   depth   : the level of the directories that become tars (default: from
    #             tarstore.yml of the source)
    #   order   : the order of the files in the tars (see Packer)
    #   dry_run : only tell what would be done; nothing is written
    #   index_dir : where else the indexes of the source are (the copy has
    #               its indexes beside its tars)
    #   skip_unreadable : files (and directories) of the source that can not be
    #               read for a lost sector or corrupt data (TarStore.unreadable?)
    #               are left out, each one an :unread Event, instead of
    #               making their directory fail
    #   unreadable_log : a file, outside the destination, that gets a line
    #               for each of them: path, tab, file or directory, tab, errno
    #
    # run yields each Event as it happens, if a block is given.
    #
    def initialize (source, dest, depth: nil, order: :inode, dry_run: false, index_dir: nil,
                    skip_unreadable: false, unreadable_log: nil)
      Packer.check_order(order)
      if unreadable_log and not skip_unreadable
        raise ArgumentError, "a log of what could not be read goes with skip_unreadable"
      end
      @skip_unreadable = skip_unreadable
      @unreadable_log = ( unreadable_log.nil? ) ? nil : TarStore.full_path(unreadable_log)
      @lost     = {}
      @source  = TarStore.full_path(source)
      @dest    = TarStore.full_path(dest)
      @order   = order
      @dry_run = dry_run
      @listener = nil
      @events   = []
      @dest_listings = {}   # names in the directories of the destination, for the case check
      @created  = false
      TarStore.check_directory(@source, source)
      config = Config.load(@source)
      @depth = config.depth_given(depth, "the source")
      @index_dir = config.index_dir_given(index_dir)
      @source_config = ( config.path.nil? ) ? nil : File.binread(config.path)
      @real_source   = TarStore.name_text(File.realpath(@source))
    end

    #
    # An error raised by the block stops the run and comes out of it as it
    # was (the copy stays unfinished, its mark kept).
    #
    def run (&block)
      @listener = block
      begin
        return make_copy
      rescue ListenerError => error
        raise error.cause
      end
    end

    private

    def make_copy
      check_places
      state = state_of_dest
      if @dry_run
        visit([])
        return Result.new(@events, true, false)
      end
      finished = false
      with_dest_lock(state) {
        # looked at again under the lock: another run may have started, or finished, meanwhile
        if state_of_dest == :new
          start_dest
        else
          resume_dest
        end
        visit([])
        if Result.new(@events).ok?
          # what was written, by this run or one before it, must last before the mark goes
          sync_tree(@dest, 1)
          TarStore.sync_directory(File.dirname(@dest)) if @created
          File.unlink(File.join(@dest, MARK_NAME))
          TarStore.reached("mark removed", File.join(@dest, MARK_NAME))
          TarStore.sync_directory(@dest)
          finished = true
        end
      }
      return Result.new(@events, false, finished)
    end

    def note (path, action, detail)
      event = Event.new(path, action, detail)
      @events << event
      unless @listener.nil?
        begin
          @listener.call(event)
        rescue StandardError
          # not a failure of the item: the run stops here
          raise ListenerError, "the block given to run failed"
        end
      end
      return event
    end

    # ----- the destination --------------------------------------------------

    # neither may be inside the other, by whatever links their paths go
    def check_places
      dest = real_path_of(@dest)
      if dest == @real_source.b or dest.start_with?(@real_source.b + "/") or
         @real_source.b.start_with?(dest + "/")
        raise RefusedError, "the source and the destination can not be inside each other"
      end
      # in the destination, it would be shown as a file of the store, or removed as work left behind
      unless @unreadable_log.nil?
        log = real_path_of(@unreadable_log)
        if log == dest or log.start_with?(dest + "/")
          raise RefusedError, "the log of what could not be read can not be inside the destination"
        end
        # snapshot only reads the source
        if log == @real_source.b or log.start_with?(@real_source.b + "/")
          raise RefusedError, "the log of what could not be read can not be inside the source"
        end
      end
      return true
    end

    #
    # Something of the source that could not be read, left out: said as it
    # happens, and written to the log. kind is "file" or "directory".
    #
    def unread (path, kind, error)
      note(path, :unread, "#{TarStore.errno_name(error)}: #{TarStore.message_of(error)}")
      unless @unreadable_log.nil? or @dry_run
        line = [Index.escape(path.b), kind, TarStore.errno_name(error)].join("\t") + "\n"
        File.open(@unreadable_log, File::WRONLY | File::APPEND | File::CREAT, 0644) { |file| file.write(line) }
      end
      return nil
    end

    # whether an error of reading the source is one to skip
    def skip? (error)
      return ( @skip_unreadable and TarStore.unreadable?(error) )
    end

    def join_label (prefix, name)
      return ( prefix.empty? ) ? name : prefix + "/" + name
    end

    # the real path of a path that may not be there yet (as bytes)
    def real_path_of (path)
      return ( TarStore.real_path_of(path) || TarStore.full_path(path) ).b
    end

    #
    # :new for a destination that is not there or empty, :resume for one
    # that holds the mark of this very source. Anything else is refused.
    #
    def state_of_dest
      begin
        stat = File.stat(@dest)
      rescue Errno::ENOENT
        if File.symlink?(@dest)
          raise RefusedError, "the destination is a symbolic link to nothing: #{@dest}"
        end
        return :new
      end
      unless stat.directory?
        raise RefusedError, "the destination is not a directory: #{@dest}"
      end
      if empty_dest?
        return :new
      end
      depth, source = read_mark
      if depth == :old
        raise RefusedError, "the destination is a snapshot begun by an older version of tarstore, " +
                            "which left the tars of the source out: make it again in an empty directory: #{@dest}"
      end
      if source.nil?
        raise RefusedError, "the destination is not empty, and is not a snapshot being made " +
                             "(a finished snapshot is not made again: give a new or empty destination): #{@dest}"
      end
      unless source == @real_source.b
        raise RefusedError, "the destination is a snapshot being made of another directory: " +
                            TarStore.name_text(source)
      end
      unless depth == @depth
        raise RefusedError, "the snapshot being made in #{@dest} has depth #{depth.inspect}, not #{@depth}"
      end
      config_path = File.join(@dest, Config::FILE_NAME)
      config_stat = TarStore.link_stat(config_path)
      if config_stat and not config_stat.file?
        raise RefusedError, "#{config_path} is not a file (a symbolic link?)"
      end
      if config_stat
        begin
          depth = Config.load(@dest).depth
        rescue ConfigError => error
          raise RefusedError, TarStore.message_of(error)
        end
        unless depth == @depth
          raise RefusedError, "the snapshot being made in #{@dest} has depth #{depth.inspect}, not #{@depth}"
        end
      end
      return :resume
    end

    #
    # Nothing in it but what a run that stopped before writing the mark
    # may have left: the lock file and temporary files (files, not directories).
    #
    def empty_dest?
      return TarStore.children_of(@dest).all? { |name|
        stat = TarStore.link_stat(File.join(@dest, name))
        ( name.b == TarStore::LOCK_NAME.b or name.b.start_with?(Names::RESERVED_START.b) ) and
          stat and stat.file?
      }
    end

    #
    # The mark: "version 2", "depth N", each on a line, and the real path
    # of the source (which may itself hold line breaks), a line break. The
    # version comes first: the path may hold anything, and a version
    # before it is what an older tarstore reads as another directory's mark.
    #
    def mark_text
      return "version #{MARK_VERSION}\ndepth #{@depth}\n".b + @real_source.b + "\n"
    end

    #
    # [depth, source] of the mark, the source as bytes; [nil, nil] if there
    # is no mark; [:old, source] for the mark of a version before 2 (it made
    # tars of the loose files only: going on would take its D.tar as done).
    #
    def read_mark
      path = File.join(@dest, MARK_NAME)
      stat = TarStore.link_stat(path)
      unless stat and stat.file?
        return nil, nil
      end
      begin
        text = File.open(path, File::RDONLY | File::NOFOLLOW) { |file| file.binmode.read }
      rescue SystemCallError
        return nil, nil
      end
      version, head, source = text.delete_suffix("\n").split("\n", 3)
      if version.to_s.match?(/\Adepth \d+\z/n)
        return :old, text
      end
      match = /\Adepth (\d+)\z/n.match(head.to_s)
      if version != "version #{MARK_VERSION}" or match.nil? or source.nil?
        # not one this version wrote: taken as the mark of another directory
        return nil, text
      end
      return match[1].to_i, source
    end

    # one snapshot at a time on a destination
    def with_dest_lock (state)
      if state == :new and TarStore.link_stat(@dest).nil?
        FileUtils.mkdir_p(@dest)
        # no more open than the source it is a copy of
        File.chmod(directory_mode(@source), @dest)
        @created = true
      end
      return TarStore.with_directory_lock(@dest, "another snapshot is running on #{@dest}") {
        yield
      }
    end

    #
    # The mark first, written whole under a name of its own and then
    # renamed: a run stopped while writing it leaves no mark at all, not
    # an empty one. The lock is held, and the destination was found empty
    # under it.
    #
    def start_dest
      sweep_leftovers(@dest, 1)
      write_new_file(File.join(@dest, MARK_NAME), mark_text)
      write_config
      return true
    end

    # a run stopped before writing tarstore.yml gets it now; what it left half made goes
    def resume_dest
      unless TarStore.link_stat(File.join(@dest, Config::FILE_NAME))
        write_config
      end
      sweep_leftovers(@dest, 1)
      return true
    end

    #
    # Removes the working files a run that stopped left behind: parts,
    # temporary names of copies and indexes. They are hidden from readers,
    # but take space. Only the levels a snapshot writes are looked at; a
    # link is removed, never followed.
    #
    def sweep_leftovers (directory, level)
      TarStore.children_of(directory).each { |name|
        path = File.join(directory, name)
        stat = TarStore.link_stat(path)
        next if stat.nil?
        if stat.directory?
          # a directory of a working name is not one snapshot made
          if level < @depth and not Names.working_name?(name)
            sweep_leftovers(path, level + 1)
          end
        elsif Names.working_name?(name) and not Names::RESERVED_NAMES.include?(name.b)
          File.unlink(path)
          TarStore.reached("removed", path)
        end
      }
      return true
    end

    #
    # tarstore.yml of the copy: the depth, and the other settings of the
    # source as they were written there (comments too).
    #
    def write_config
      text = "depth: #{@depth}\n".b
      unless @source_config.nil?
        @source_config.b.each_line { |line|
          # the copy has its own depth, and its indexes beside its tars
          next if line.match?(/\A\s*(depth|index_dir)\s*:/n)
          text << line
        }
        text << "\n" unless text.end_with?("\n")
      end
      Config.new(Config.parse(text), nil)
      write_new_file(File.join(@dest, Config::FILE_NAME), text)
      return true
    end

    # a file written under a name of its own, then given its name (its directory is synced by sync_tree)
    def write_new_file (path, data)
      return TarStore.write_by_rename(path, "snapshot", sync: false) { |file| file.write(data) }
    end

    #
    # The directory of a path inside the destination, looked at one level at
    # a time without following a link: a symbolic link left there would
    # take what is looked at, removed or written out of the destination.
    # With create, the missing levels are made, with the mode of the
    # directory of the source; without, nil is returned if a level is missing
    # (nothing can be there yet). A level found under another name is
    # refused (see named_exactly?).
    #
    def directory_in_dest (parts, create)
      path = @dest
      parts.each_with_index { |part, at|
        path = File.join(path, part)
        stat = TarStore.link_stat(path)
        if stat.nil?
          unless create
            return nil
          end
          begin
            Dir.mkdir(path, 0700)
            TarStore.reached("directory made", path)
          rescue Errno::EEXIST
            # made meanwhile; looked at below
          end
          stat = TarStore.link_stat(path)
          if stat and stat.directory?
            File.chmod(directory_mode(File.join(@source, *parts[0..at])), path)
            note_listed(File.dirname(path), part)
          end
        elsif not named_exactly?(File.dirname(path), part)
          raise Error, "another directory of the source went to the same directory in the destination " +
                       "(it does not tell the case of letters apart?): #{path}"
        end
        unless stat and stat.directory?
          raise Error, "not a directory in the destination (a symbolic link?): #{path}"
        end
      }
      return path
    end

    #
    # Whether a directory of the destination holds an entry of exactly this
    # name. On a file system that does not tell "A" from "a" (or two
    # spellings of one accent), lstat finds "README" for "readme": what is
    # found there is then another name's, made by this run or by one
    # before it, and must be neither skipped as "already there" nor
    # written over.
    #
    def named_exactly? (directory, name)
      listing = ( @dest_listings[directory] ||= TarStore.children_of(directory).map { |child| [child.b, true] }.to_h )
      return listing.key?(name.b)
    end

    def note_listed (directory, name)
      @dest_listings[directory][name.b] = true if @dest_listings.key?(directory)
      return nil
    end

    # the mode of a directory made in the destination: that of its source, always open to its owner
    def directory_mode (source)
      return ( File.lstat(source).mode & 07777 ) | 0700
    end

    # every directory of the destination down to the depth, the deepest first
    def sync_tree (directory, level)
      if level < @depth
        TarStore.children_of(directory).each { |name|
          path = File.join(directory, name)
          stat = TarStore.link_stat(path)
          if stat and stat.directory? and not Names.working_name?(name)
            sync_tree(path, level + 1)
          end
        }
      end
      TarStore.sync_directory(directory)
      return nil
    end

    # ----- the source -------------------------------------------------------

    def visit (parts)
      directory = File.join(@source, *parts)
      begin
        names = TarStore.children_of(directory).sort_by { |name| name.b }
      rescue SystemCallError => error
        if skip?(error)
          unread(parts.join("/"), "directory", error)
        else
          note(parts.join("/"), :fail, "can not list the directory: #{TarStore.message_of(error)}")
        end
        return false
      end
      level = parts.size + 1
      unseen = []
      tars   = ( level == @depth ) ? tars_in(directory, names, parts.join("/"), unseen) : {}
      names.each { |name|
        inner = parts + [name]
        label = inner.join("/")
        # a tar name that could not be looked at has been told already
        next if unseen.include?(name.b)
        if Names.reserved_at?(name, level, @depth)
          stem, _number = ( level == @depth ) ? Names.parse_tar_name(name) : nil
          # the settings of the source are written anew, not copied
          if level == 1 and Names::RESERVED_NAMES.include?(name.b)
            # nothing to say
          elsif stem and tars.key?(stem) and tars[stem].any? { |_, path| path == File.join(directory, name) }
            # a tar of the source: copied with its directory; with no directory, once, at its first tar
            directory_there = names.any? { |other| other.b == stem and source_directory?(directory, other) }
            if not directory_there and first_tar_name?(tars[stem], name)
              where = parts + [TarStore.name_text(stem)]
              guard(where.join("/")) { make_tar(where, tars[stem]) }
            end
          elsif stem and source_link?(directory, name)
            # never read by the store
            note(label, :leave, LooseTree::LINK)
          elsif level == @depth and name.b.end_with?(Index::SUFFIX.b) and
                tars.values.flatten(1).any? { |_, path| ( path + Index::SUFFIX ).b == File.join(directory, name).b }
            # the index of a tar of the source: a new one is made beside the copy
          else
            note(label, :leave, LooseTree::RESERVED)
          end
          next
        end
        begin
          stat = File.lstat(File.join(directory, name))
        rescue Errno::ENOENT
          if level == @depth and not tars.key?(name.b)
            # a directory at the depth that went: packed and pruned meanwhile, its tar not listed here
            # (with tars listed, it is made from them, at its first tar, as a directory pruned)
            note(label, :fail, "gone while the source was being copied (packed and pruned meanwhile?): " +
                               "run it again")
          end
          next
        rescue SystemCallError => error
          if skip?(error)
            unread(label, "file", error)
          else
            # a directory that can be listed but not entered: nothing in it would be copied
            note(label, :fail, "can not be looked at: #{TarStore.message_of(error)}")
          end
          next
        end
        guard(label) {
          if stat.symlink?
            note(label, :leave, LooseTree::LINK)
          elsif stat.directory?
            if level == @depth
              make_tar(inner, tars[name.b] || [])
            else
              visit(inner)
            end
          elsif stat.file?
            copy_loose(inner, stat)
          else
            note(label, :leave, LooseTree::NOT_A_FILE)
          end
        }
      }
      return true
    end

    def source_directory? (directory, name)
      stat = TarStore.link_stat(File.join(directory, name))
      return ( stat and stat.directory? )
    end

    def source_link? (directory, name)
      stat = TarStore.link_stat(File.join(directory, name))
      return ( stat and stat.symlink? )
    end

    #
    # { directory name (bytes) => [[number, path], ...] } of the tars in a
    # directory at the depth of the source, in the order the store looks
    # them up. A tar is a file; a link named like one is not a tar (it is
    # left out, as the store never reads it). A tar name that can not be
    # looked at (lstat fails, not for being gone) is no tar here, as the
    # store would not read it either; its name goes into unseen, and with a
    # label it is told (unread, or NG) instead of being taken as missing.
    #
    def tars_in (directory, names, label = nil, unseen = [])
      return Names.tars_in(directory, names) { |_, path, error|
        unseen << File.basename(path).b
        unless label.nil?
          where = join_label(label, File.basename(path))
          if skip?(error)
            unread(where, "file", error)
          else
            note(where, :fail, "can not be looked at: #{TarStore.message_of(error)}")
          end
        end
      }
    end

    # the first of the tars of a directory in the order of names, where the directory is made from its tars
    def first_tar_name? (list, name)
      first = list.map { |_, path| File.basename(path).b }.min
      return first == name.b
    end

    # no tar is made when none of the files could be read: what was left and not read is told
    def nothing_read (label, into, prefix, left, skipped)
      remove_leftover(TarWriter.part_of(into))
      note_left(prefix, left)
      note_unread(prefix, skipped)
      note(label, :skip, "none of its files could be read")
      return false
    end

    # whatever goes wrong with one tar-level directory or file, the others still get their turn
    def guard (label)
      begin
        return yield
      rescue ListenerError
        raise
      rescue StandardError => error
        note(label, :fail, TarStore.reason_of(error))
        return false
      end
    end

    # ----- the directories at the tar level -------------------------------------

    #
    # One directory at the depth: its loose directory (if there is one) and its
    # tars in the source (if there are any), [number, path] in the order
    # of lookup.
    #
    def make_tar (parts, tars)
      label = parts.join("/")
      name  = parts[-1]
      problem = Names.tar_name_problem(name)
      unless problem.nil?
        note(label, :fail, problem)
        return false
      end
      loose  = File.join(@source, *parts)
      found  = TarStore.link_stat(loose)
      loose  = nil unless found and found.directory?
      into   = File.join(@dest, *parts[0..-2], name + ".tar")
      parent = directory_in_dest(parts[0..-2], false)
      there  = ( parent.nil? ) ? nil : TarStore.link_stat(into)
      unless there.nil?
        unless named_exactly?(parent, name + ".tar")
          note(label, :fail, "another directory of the source has the same tar in the destination " +
                             "(it does not tell the case of letters apart?)")
          return false
        end
        return resume_tar(label, into, there, mode_source(loose, tars), tars)
      end
      # DirectoryView looks at the tars again as it is made, as for repack
      unless tars.empty?
        return merge_tars(label, parts, tars, into, loose)
      end
      # no tar when the parent was listed: one made since is not missed
      directory = File.join(@source, *parts[0..-2])
      now = tars_in(directory, TarStore.children_of(directory))[name.b] || []
      unless now.empty?
        note(label, :fail, "its tars changed while the source was being copied (sealed or packed " +
                           "meanwhile?): run it again")
        return false
      end
      prefix = parts[0..-2].join("/")
      tree   = LooseTree.new(loose, @depth, @depth)
      if tree.files.empty?
        # pack would have said what it left out; with no tar, it is said here
        note_left(prefix, tree.left)
        note(label, :skip, "no files")
        return false
      end
      if @dry_run
        note_left(prefix, tree.left)
        note(label, :tar, "would pack #{TarStore.count_of(tree.files.size, "file")}, #{TarStore.count_of(tree.files.map { |file| file.stat.size }.sum, "byte")}")
        return true
      end
      directory_in_dest(parts[0..-2], true)
      # a part left by a run that stopped is made again
      remove_leftover(TarWriter.part_of(into))
      modes  = TarWriter.modes_like(loose)
      packer = Packer.new(loose, into: into, order: @order, place: [@depth, @depth],
                          index_beside: true, new_part: true, tar_mode: modes[0],
                          index_mode: modes[1], skip_unreadable: @skip_unreadable, lost: @lost)
      begin
        result = packer.pack
      rescue NothingReadError
        return nothing_read(label, into, prefix, tree.left, packer.writer.skipped)
      end
      note_listed(File.dirname(into), name + ".tar")
      note_left(prefix, result.left)
      note_unread(prefix, result.unread)
      note(label, :tar, "#{TarStore.count_of(result.files, "file")}, #{TarStore.count_of(result.bytes, "byte")}")
      return true
    end

    # the members a TarWriter left out because they could not be read
    def note_unread (prefix, skipped)
      skipped.each { |member, error| unread(join_label(prefix, member.name), "file", error) }
      return nil
    end

    #
    # A directory of the source with tars: one tar of what a reader of the
    # source sees in it (DirectoryView), written by TarWriter. Before it gets
    # its name, the tar is read again and compared with the view, and the
    # sources must be as they were.
    #
    def merge_tars (label, parts, tars, into, directory)
      tar_directory = Keeper::TarDirectory.new(label, parts[-1], directory, tars, parts)
      view = DirectoryView.new(tar_directory, depth: @depth, level: @depth, index_dir: @index_dir,
                            skip_unreadable: @skip_unreadable)
      unless view.ok?
        note(label, :fail, view.problem)
        return false
      end
      prefix = parts[0..-2].join("/")
      shown  = view.shown.values
      if shown.empty?
        note_left(prefix, view.left)
        note(label, :skip, "no files")
        return false
      end
      if @dry_run
        note_left(prefix, view.left)
        note(label, :tar, "would write #{merged_text(shown, view)}")
        return true
      end
      directory_in_dest(parts[0..-2], true)
      # a part left by a run that stopped is made again
      remove_leftover(TarWriter.part_of(into))
      source = mode_source(directory, tars)
      modes  = TarWriter.modes_like(source)
      writer = TarWriter.new(into, owner_from: source, index_beside: true, new_part: true,
                             tar_mode: modes[0], index_mode: modes[1],
                             skip_unreadable: @skip_unreadable, lost: @lost)
      begin
        written = writer.write(view.members, before_naming: proc {
          if writer.skipped.size > 0 and writer.skipped.size == shown.size
            raise NothingReadError, "none of its files could be read"
          end
          view.check_tar(writer.part, skipped: writer.skipped.map { |member, _| member }, scan: writer.part_scan)
          unless view.unchanged?
            raise PackError, "the source changed while it was being copied"
          end
        })
      rescue NothingReadError
        return nothing_read(label, into, prefix, view.left, writer.skipped)
      end
      note_listed(File.dirname(into), parts[-1] + ".tar")
      note_left(prefix, view.left)
      note_unread(prefix, writer.skipped)
      gone   = writer.skipped.map { |member, _| member.name.b }
      detail = merged_text(shown.reject { |file| gone.include?(file.name.b) }, view)
      detail += "; unread: #{gone.size}" unless gone.empty?
      if view.counts.long_owners > 0
        detail += ", #{view.counts.long_owners} owner names too long for a header written empty"
      end
      if view.counts.globals > 0
        detail += ", #{view.counts.globals} pax global headers not used"
      end
      note(label, :tar, detail)
      return true
    end

    # what merge_tars wrote (or would write): the files, those from tars, the bytes
    def merged_text (files, view)
      return "#{TarStore.count_of(files.size, "file")} (#{files.count { |file| file.source != :loose }} from tars), " +
             "#{TarStore.count_of(files.map { |file| file.size }.sum, "byte")}; " +
             "hidden members left out: #{view.dropped}"
    end

    # where the tar of a directory takes its mode and its owner from: the directory, else its base tar
    def mode_source (directory, tars)
      unless directory.nil?
        return directory
      end
      base = tars.find { |number, _| number == -1 } || tars.last
      return base[1]
    end

    #
    # D.tar is there already: made by the run that stopped. It counts as
    # done with an index beside it that fits it by size and time. Without
    # one (the run stopped between naming the tar and writing its index),
    # the index is made from the tar; the tar was checked before it got
    # its name, and is not made again.
    #
    def resume_tar (label, into, stat, mode_source, tars)
      unless stat.file?
        note(label, :fail, "something that is not a file has the name of the tar: #{into}")
        return false
      end
      if index_fits_beside?(into, stat)
        unless @dry_run
          remove_leftover(TarWriter.part_of(into))
        end
        note(label, :skip, "already there")
        return true
      end
      if @dry_run
        note(label, :index, "would make the index of the tar left by the last run")
        return true
      end
      remove_leftover(TarWriter.part_of(into))
      make_index(label, into, TarWriter.modes_like(mode_source)[1], tars)
      return true
    end

    def index_fits_beside? (into, stat)
      path  = into + Index::SUFFIX
      found = TarStore.link_stat(path)
      return ( found and found.file? and Index.records?(path, stat) )
    end

    #
    # The names that a source tar of the directory has no sha256 for: they
    # were never checked, and the index made here does not say they were
    # (as TarWriter writes it, Member#unchecked). :all when the index of a
    # source tar can not be read: then nothing is said to be checked.
    #
    def unchecked_in (tars)
      names = {}
      tars.each { |_, path|
        stat  = TarStore.link_stat(path)
        index = ( stat and stat.file? ) ? Index.open_for(path, stat, index_dir: @index_dir) : nil
        if index.nil?
          return :all
        end
        begin
          index.each { |entry| names[entry.name.b] = true if entry.sha256.nil? }
        rescue FormatError
          return :all
        ensure
          index.close
        end
      }
      return names
    end

    def make_index (label, into, mode, tars)
      File.open(into, File::RDONLY | File::NOFOLLOW) { |file|
        file.binmode
        stat = file.stat
        scan = Scanner.scan(file)
        unless scan.warnings.empty?
          note(label, :fail, "the tar left by the last run can not be read through: #{scan.warnings.first}")
          return false
        end
        Index.fill_digests(file, scan.entries)
        # what the tar holds now is not taken as right by itself: it must be what a reader of the source gets
        problem = differs_from_source(label, scan.entries)
        unless problem.nil?
          note(label, :fail, "the tar left by the last run #{problem}: remove it, and run it again")
          return false
        end
        unchecked = unchecked_in(tars)
        scan.entries.each { |entry|
          entry.sha256 = nil if unchecked == :all or unchecked[entry.name.b]
        }
        begin
          Index.write(into + Index::SUFFIX, scan.entries, stat.size, stat.mtime.to_i, owner_from: into, mode: mode)
        rescue SystemCallError => error
          note(label, :fail, "the index of the tar can not be written beside it: #{TarStore.message_of(error)}")
          return false
        end
      }
      note(label, :index, "made the index of the tar left by the last run")
      return true
    end

    #
    # Compares the members of a tar left by the last run (their sha256
    # filled) with what a reader of the source gets under their names now:
    # nil if every one is the same, else what differs. A member the source
    # can not give for a read error is left without its sha256 (unchecked),
    # as one left out for it would be.
    #
    def differs_from_source (label, entries)
      parent = label.b.split("/")[0..-2]
      store  = Store.new(@source, depth: @depth, index_dir: @index_dir, listing_ttl: 0)
      begin
        entries.each { |entry|
          path = ( parent + [entry.name.b] ).join("/")
          begin
            digest = store.open(path) { |io| digest_of_stream(io) }
          rescue NotFound
            return "holds #{TarStore.name_text(entry.name)}, which the source does not hold now"
          rescue SystemCallError
            entry.sha256 = nil
            next
          end
          unless digest == entry.sha256
            return "does not hold what the source holds now in #{TarStore.name_text(entry.name)}"
          end
        }
      ensure
        store.close
      end
      return nil
    end

    # the sha256 (hex) of what an IO gives to its end
    def digest_of_stream (io)
      digest = Digest::SHA256.new
      while ( chunk = io.read(TarStore::COPY_CHUNK) )
        digest.update(chunk)
      end
      return digest.hexdigest
    end

    # a name left behind; a link there is removed, never followed
    def remove_leftover (path)
      stat = TarStore.link_stat(path)
      if stat.nil?
        return false
      end
      if stat.directory?
        raise Error, "a directory has the name of a working file: #{path}"
      end
      File.unlink(path)
      TarStore.reached("removed", path)
      return true
    end

    # what pack left out of a tar (LooseTree::Left), with the names seen from the root of the source
    def note_left (prefix, left)
      left.each { |item|
        label = join_label(prefix, item.name)
        if ( item.why == LooseTree::UNREADABLE or item.why == LooseTree::LOST ) and skip?(item.error)
          unread(label, ( item.why == LooseTree::UNREADABLE ) ? "directory" : "file", item.error)
        else
          note(label, :leave, item.why)
        end
      }
      return nil
    end

    # ----- the loose files --------------------------------------------------

    def copy_loose (parts, stat)
      label  = parts.join("/")
      target = File.join(@dest, *parts)
      parent = directory_in_dest(parts[0..-2], false)
      there  = ( parent.nil? ) ? nil : TarStore.link_stat(target)
      if there and not named_exactly?(parent, parts[-1])
        note(label, :fail, "another file of the source has the same name in the destination " +
                           "(it does not tell the case of letters apart?)")
        return false
      end
      if there and there.file? and there.size == stat.size and there.mtime.to_i == stat.mtime.to_i
        note(label, :same, "already there")
        return true
      end
      if there and not ( there.file? or there.symlink? )
        note(label, :fail, "something that is not a file has its name in the destination")
        return false
      end
      if @dry_run
        note(label, :copy, "would copy #{TarStore.count_of(stat.size, "byte")}")
        return true
      end
      directory_in_dest(parts[0..-2], true)
      begin
        copy_file(File.join(@source, *parts), target, stat)
      rescue TarWriter::ReadError => error
        raise unless skip?(error.error)
        unread(label, "file", error.error)
        return false
      end
      note_listed(File.dirname(target), parts[-1])
      note(label, :copy, "#{TarStore.count_of(stat.size, "byte")}")
      return true
    end

    #
    # Copies a file under a name of its own, reads the copy back and
    # compares its sha256 with what was read, gives it the mode and the
    # time of the source, and then its name. A link under the name is
    # replaced, not followed.
    #
    def copy_file (source, target, stat)
      reading = proc { |&step|
        begin
          step.call
        rescue SystemCallError => error
          # an error of the source, told apart from one of writing the copy
          raise TarWriter::ReadError.new(source, error)
        end
      }
      input = reading.call { File.open(source, File::RDONLY | File::NONBLOCK | File::NOFOLLOW) }
      begin
        copy_from(input, source, target, stat, reading)
      ensure
        input.close
      end
      return target
    end

    def copy_from (input, source, target, stat, reading)
      input.binmode
      before = input.stat
      unless before.file? and TarStore.state_of(before) == TarStore.state_of(stat)
        raise Error, "changed while it was being copied"
      end
      temporary = TarStore.make_temporary(target, "snapshot", mode: 0600, read: true) { |out|
        digest = Digest::SHA256.new
        total  = 0
        while data = reading.call { input.read(TarStore::COPY_CHUNK) }
          out.write(data)
          digest.update(data)
          total += data.bytesize
        end
        unless total == stat.size and TarStore.state_of(input.stat) == TarStore.state_of(before)
          raise Error, "changed while it was being copied"
        end
        # synced once, below, after the time is set: fsync takes the content and the time together
        out.flush
        unless TarStore.sha256_of(out, 0, total) == digest.hexdigest
          raise Error, "the copy differs from what was read"
        end
        TarStore.adopt_owner(out, source)
        out.chmod(stat.mode & 07777)
      }
      begin
        File.utime(stat.atime, stat.mtime, temporary)
        # the time is set by path, after the content was synced: synced again
        File.open(temporary, File::RDONLY | File::NOFOLLOW) { |copy| copy.fsync }
      rescue Exception
        TarStore.remove_quietly(temporary)
        raise
      end
      TarStore.rename_temporary(temporary, target, sync: false)
      return target
    end

  end

  def self.snapshot (source, dest, **options, &block)
    return Snapshotter.new(source, dest, **options).run(&block)
  end

end
