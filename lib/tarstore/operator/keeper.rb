module TarStore

  #
  # What seal, prune, repack and unpack (of a store) share: the directories
  # at the depth of a store, and the removal of loose files that a tar holds.
  #
  # A loose file is removed only when the tars were read through and
  # found right, and the file has the size and the sha256 of the member
  # a reader would get in its place. Everything else is kept.
  #
  class Keeper

    #
    # A directory at the tar level and the tars made of it.
    #
    #   path      : how it is called in reports: its path in the store, or
    #               the path of the directory given
    #   name      : the name of the directory, which starts every member name
    #   directory : the loose directory, or nil if only tars are left
    #   tars      : [number, path] of its tars in the order they are looked
    #               up: D.tar.repack if repack left one, then D.tar
    #               (number -1)
    #   parts     : the components of its path in the store (nil outside a store)
    #   unseen    : [path, message] of names of its tars that could not be
    #               looked at (Names.tars_in); nil or empty when there are none
    #
    TarDirectory = Struct.new(:path, :name, :directory, :tars, :parts, :unseen) do

      # why the tars of the directory are not known, or nil
      def unseen_problem
        if unseen.nil? or unseen.empty?
          return nil
        end
        path, message = unseen[0]
        return "can not look at #{path}: #{message}"
      end

      def sealed?
        return tars.any? { |number, _| number == -1 }
      end

      def base_tar
        found = tars.find { |number, _| number == -1 }
        return ( found.nil? ) ? nil : found[1]
      end

      def tar_paths
        return tars.map { |_, path| path }
      end

    end

    #
    # What prune did to one directory.
    #
    #   path    : the directory (as given, or its path in the store)
    #   action  : :prune, :skip (nothing loose is left) or :fail (the
    #             directory could not be pruned, or some files could not
    #             be removed: kept with CAN_NOT_REMOVE)
    #   detail  : what was done, or why not
    #   removed : the number of loose files removed (or that would be)
    #   bytes   : their total size
    #   kept    : [path, why] of what was left
    #
    Pruned = Struct.new(:path, :action, :detail, :removed, :bytes, :kept)

    # how the reason of a file that the system did not let prune remove starts
    CAN_NOT_REMOVE = "can not be removed"

    #
    #   index_dir : where indexes go when they can not be beside the tar
    #   dry_run   : only tell what would be done; nothing is written
    #   log       : an IO that gets one line for each file removed or kept
    #               (seal, prune), each tar removed (repack), each file
    #               written (unpack); nil for none
    #
    def initialize (index_dir: nil, dry_run: false, log: nil)
      @index_dir = index_dir
      @dry_run   = dry_run
      @log       = log
      @root      = nil
      @config    = nil
      @depth     = nil
      @store_index_dir = nil
      # { path => [state with the change time, number of names] } of each loose file as it was read
      @read_states = {}
    end

    #
    # Directories given, or a whole store, not both: as TarStore.prune and
    # TarStore.repack take them. A subclass gives on_directories(directories) and
    # on_store(root, depth:).
    #
    def run (directories, store: nil, depth: nil)
      if store.nil?
        if directories.empty?
          raise ArgumentError, "no directory given"
        end
        unless depth.nil?
          raise ArgumentError, "depth goes with a store"
        end
        return on_directories(directories)
      end
      unless directories.empty?
        raise ArgumentError, "give directories or a store, not both"
      end
      return on_store(store, depth: depth)
    end

    # what run does with the directories given (Pruner and Repacker give it)
    def on_directories (directories)
      raise NotImplementedError, "#{self.class} does not take directories"
    end

    # what run does with a whole store (Pruner, Repacker and StoreUnpacker give it)
    def on_store (root, depth: nil)
      raise NotImplementedError, "#{self.class} does not take a store"
    end

    private

    # under the lock of the store above the path (if there is one); a dry run takes none
    def with_lock_above (path)
      if @dry_run
        return yield
      end
      return TarStore.with_store_lock_above(path) { yield }
    end

    # takes the root of a store and its settings; a depth given here must agree with tarstore.yml (Config#depth_given)
    def use_store (root, depth)
      @root = TarStore.full_path(root)
      TarStore.check_directory(@root, root)
      @config = Config.load(@root)
      @depth  = @config.depth_given(depth)
      # a directory of indexes the store does not take is a wrong use: said before anything is done
      @store_index_dir = @config.index_dir_given(@index_dir)
      if writes_indexes?
        @config.check_for_writing
        @store_index_dir.claim(write: ( not @dry_run )) if @store_index_dir.respond_to?(:claim)
      end
      return true
    end

    # whether the command writes or removes indexes (unpack does not)
    def writes_indexes?
      return true
    end

    def log (text)
      @log.puts(text) unless @log.nil?
      return nil
    end

    # one seal or prune at a time on a store; a dry run takes no lock, as it writes nothing
    def with_store_lock
      if @dry_run
        return yield
      end
      return TarStore.with_directory_lock(@root, TarStore.store_busy(@root)) {
        yield
      }
    end

    def list_names (directory)
      begin
        return TarStore.children_of(directory).sort_by { |name| name.b }
      rescue SystemCallError
        return []
      end
    end

    #
    # Every directory at the depth of the store, loose or packed, in byte
    # order of the paths. The directories on the way that can not be
    # listed are kept in @unlisted ([path, why]): failed_listings makes
    # them failures of the run.
    #
    def tar_directories
      found     = []
      @unlisted = []
      Names.each_tar_directory(@root, @depth, unlisted: @unlisted) { |parts, tars, directory, unseen|
        found << TarDirectory.new(parts.join("/"), parts[-1], directory, tars, parts, unseen)
      }
      return found
    end

    # the events of the directories tar_directories could not list, made by the block from path and why
    def failed_listings
      return ( @unlisted || [] ).map { |path, why| yield(path, why) }
    end

    def new_tar_directory (parts)
      return TarDirectory.new(parts.join("/"), parts[-1], nil, [], parts, [])
    end

    #
    # The TarDirectory of a directory anywhere on the disk, with the tars that
    # stand beside it. No store, no settings: only the rule that the tar
    # of D is D.tar beside D.
    #
    def tar_directory_at (directory)
      path = TarStore.full_path(directory)
      # pruned already (its emptied directory was removed, as by a run that was stopped
      # right after): nothing loose is left, and its tar is still there
      if TarStore.link_stat(path).nil? and ( tar = TarStore.link_stat(path + ".tar") ) and tar.file?
        name   = TarStore.name_text(File.basename(path))
        parent = File.dirname(path)
        tar_directory = TarDirectory.new(path, name, nil, [], nil, [])
        tars = Names.tars_in(parent, list_names(parent), name: name) { |_, found, error|
          tar_directory.unseen << [found, TarStore.message_of(error)]
        }
        tar_directory.tars = tars[name.b] || []
        return tar_directory
      end
      stat = TarStore.check_directory(path, directory, follow_links: false)
      unless stat.directory?
        raise Error, "not a directory: #{directory}"
      end
      name   = TarStore.name_text(File.basename(path))
      parent = File.dirname(path)
      tar_directory = TarDirectory.new(path, name, path, [], nil, [])
      tars = Names.tars_in(parent, list_names(parent), name: name) { |_, tar, error|
        tar_directory.unseen << [tar, TarStore.message_of(error)]
      }
      tar_directory.tars = tars[name.b] || []
      check_tar_level(path)
      Config.index_dir_for(path, @index_dir)
      return tar_directory
    end

    # whether the tars of a directory are still the ones it was listed with (names and files)
    def tars_unchanged? (tar_directory)
      paths = tar_directory.tar_paths
      if paths.empty?
        return true
      end
      parent = File.dirname(paths.first)
      now    = Names.tars_in(parent, list_names(parent), name: tar_directory.name)[tar_directory.name.b] || []
      return now.map { |_, path| path } == paths
    end

    # the directory of indexes for a tar: the one of its store, if it names one (use_store has read it)
    def index_dir_of (tar)
      return ( @config.nil? ) ? Config.index_dir_for(tar, @index_dir) : @store_index_dir
    end

    # whether the tar is a file with an index that fits it (as the store would read it)
    def index_fits? (tar)
      stat = TarStore.link_stat(tar)
      return ( stat and stat.file? and Index.exists_for?(tar, stat, index_dir: index_dir_of(tar)) )
    end

    # why one of the tars has no index that fits it (the first such), or nil
    def no_index_problem (tars)
      missing = ( block_given? ) ? tars.find { |tar| not yield(tar) } : tars.find { |tar| not index_fits?(tar) }
      return ( missing.nil? ) ? nil : Index.no_index_text(missing, index_dir: index_dir_of(missing))
    end

    #
    # A directory inside a store must be one at the depth of that store.
    # Pruned at another level, its files would still be in a tar, but in
    # one the store does not look into.
    #
    # With in_store, the directory must be in a store whose depth is set.
    # Returns [root, depth, level] of the store, or nil.
    #
    def check_tar_level (path, in_store: false)
      store = Config.store_above(path)
      if store.nil?
        if in_store
          raise Error, "not in a store (no tarstore.yml above it): #{path}"
        end
        return nil
      end
      root, depth, level = store
      if depth.nil? and in_store
        # a wrong use, as a store with no depth is for the other commands
        raise ArgumentError, "the store #{root} has no depth: write it in #{Config::FILE_NAME}"
      end
      unless depth.nil? or depth == level
        raise Error, "#{path} is at level #{level} of the store #{root}, " +
                             "whose directories become tars at level #{depth}"
      end
      return [root, depth, level]
    end

    #
    # What is in the loose directory of a TarDirectory, listed as pack lists it
    # (LooseTree): [the regular files as LooseTree::Item, [path, why] of what pack
    # leaves out (it stays loose), [path, lstat] of the directories, the
    # loose directory itself first].
    #
    def list_loose (tar_directory)
      if tar_directory.directory.nil?
        return [], [], []
      end
      depth, level = place_of(tar_directory)
      begin
        tree = LooseTree.new(tar_directory.directory, depth, level)
      rescue Errno::ENOENT, Errno::ENOTDIR
        # removed meanwhile: nothing loose is left
        return [], [], []
      end
      return tree.files, tree.left.map { |left| [left.path, why_left(left)] },
             tree.dirs.map { |dir| [dir.path, dir.stat] }
    end

    # why something stays loose, as prune reports it
    def why_left (left)
      if left.error.nil?
        return left.why
      end
      return "#{left.why}: #{TarStore.message_of(left.error)}"
    end

    #
    # [depth, level] of the loose directory of a TarDirectory in its store, for
    # telling which tar files in it are plain files (Names.reserved_at?).
    # The depth is the one written in tarstore.yml, whether the store was
    # given or found above a directory given by itself (check_tar_level has made
    # sure that directory is at the depth): pack, unpack and prune learn it
    # only from there, and all of them must agree. A depth given only on
    # the command line does not count. No depth, no plain tar files.
    #
    def place_of (tar_directory)
      unless tar_directory.parts.nil?
        return [@config.depth, tar_directory.parts.size]
      end
      return Config.place_in_store(tar_directory.directory)
    end

    # the sha256 of a loose file; nil if it is not the file that was listed, or can not be read
    def digest_of_loose (loose)
      begin
        # the change time is left out here: removing another name of the
        # same file (a hard link) sets it. The content is what counts, and
        # it is read now and compared with the tar.
        return TarStore.open_listed(loose.path, loose.stat, ctime: false,
                                    changed: Error.new("changed")) { |file|
          before = file.stat
          digest = TarStore.sha256_of(file, 0, before.size)
          after  = file.stat
          if TarStore.state_of(after) == TarStore.state_of(before)
            # what remove_loose checks the file against: a rewrite in place sets the change time
            @read_states[loose.path] = [TarStore.state_of(after), after.nlink, digest]
            digest
          else
            nil
          end
        }
      rescue Error, SystemCallError
        return nil
      end
    end

    #
    # Reads every tar through (with only_fitting, only those with an index
    # that fits) and compares it with its index: [{ path => Verifier::Result },
    # nil], or [nil, why] at the first tar that does not verify.
    #
    # known, if given, keeps the results between calls ({ path => [state,
    # result] }): a tar that is still the same file (device, inode, size and
    # time) is not read again. A tar is never written after it is named,
    # only renamed (which keeps all four) or removed.
    #
    def verify_tars (tar_directory, only_fitting: false, known: nil)
      verified = {}
      tar_directory.tar_paths.each { |tar|
        next if only_fitting and not index_fits?(tar)
        stat   = ( known.nil? ) ? nil : TarStore.link_stat(tar)
        state  = ( stat.nil? ) ? nil : TarStore.state_of(stat, ctime: false)
        cached = ( state.nil? ) ? nil : known.values.find { |was, _| was == state }
        if cached
          result = cached[1]
        else
          result = TarStore.verify(tar, index_dir: index_dir_of(tar))
          if state and result.ok? and [result.device, result.inode] == state[0, 2]
            known[tar] = [state, result]
          end
        end
        unless result.ok?
          return nil, "#{tar} does not verify: #{result.problems.first}"
        end
        verified[tar] = result
      }
      return verified, nil
    end

    # yields the open archives of the tars (open_archives), and closes them; what the block gives
    def with_archives (tar_directory, verified = {})
      archives = open_archives(tar_directory, verified)
      begin
        return yield(archives)
      ensure
        archives.each { |archive, _result| archive.close }
      end
    end

    #
    # [[Archive, the Verifier result of that tar or nil], ...] in the order
    # of lookup. Without results, difference
    # takes the sha256 of the index.
    #
    def open_archives (tar_directory, verified = {})
      opened = []
      begin
        tar_directory.tar_paths.each { |path|
          opened << [Archive.new(path, index_dir: index_dir_of(path), follow_links: false), verified[path]]
        }
      rescue StandardError
        opened.each { |archive, _result| archive.close }
        raise
      end
      return opened
    end

    #
    # Why a loose file is not a copy of what the tars give under its
    # name, or nil if it is one. The member that counts is the one a
    # reader would get: the first found in the order of lookup. Its
    # sha256 is the one verify computed from the bytes of the tar, not
    # what an index says: the index opened here could be another one
    # than verify checked (beside the tar and in the index directory), or
    # could have been replaced since.
    #
    def difference (loose, archives)
      entry    = nil
      archive  = nil
      verified = nil
      # a file of some tar under the name makes it a directory to a reader,
      # who then does not get this file in its place
      prefix = loose.name.b + "/"
      if archives.any? { |candidate, _result| candidate.directory?(prefix) }
        return "a directory in the tars"
      end
      # in a store without a depth, a reader looks into the tar of a deeper directory first
      deeper = deeper_tar_of(loose)
      unless deeper.nil?
        return "a reader may get it from #{TarStore.name_text(File.basename(deeper))}"
      end
      archives.each { |candidate, result|
        # a verified tar had every header read: what the entry gives is compared with that below
        entry = candidate.stat(loose.name, check: result.nil?)
        unless entry.nil?
          archive  = candidate
          verified = result
          break
        end
      }
      if entry.nil?
        return "not in the tar"
      end
      if verified.nil?
        packed = nil
      else
        checked = verified.checked[loose.name.b]
        unless checked and archive.device == verified.device and archive.inode == verified.inode and
               checked.offset == entry.offset and checked.size == entry.size
          return "the tar or its index changed since it was verified"
        end
        packed = checked.sha256
      end
      unless entry.size == loose.stat.size
        return "size differs from the tar"
      end
      packed ||= entry.sha256 || TarStore.sha256_of(archive, entry.offset, entry.size)
      mine   = digest_of_loose(loose)
      if mine.nil?
        return "changed while it was being read"
      end
      unless mine == packed
        return "content differs from the tar"
      end
      return nil
    end

    #
    # Removes the loose files of a tar-level directory that its tars hold. The
    # base tar is locked meanwhile, so that two runs do not work on the
    # same directory. The tars are verified first, contents included; if one of
    # them fails, nothing is removed. Directories left empty are removed too.
    #
    def prune_tar_directory (tar_directory)
      outcome = Pruned.new(tar_directory.path, :prune, nil, 0, 0, [])
      if tar_directory.directory.nil?
        outcome.action = :skip
        outcome.detail = "nothing loose is left"
        return outcome
      end
      problem = prune_problem(tar_directory)
      if problem.nil?
        begin
          File.open(tar_directory.base_tar, File::RDONLY | File::NOFOLLOW) { |lock|
            if not @dry_run and not TarStore.lock_exclusive(lock)
              problem = "another prune is working on it"
            else
              problem = remove_packed(tar_directory, outcome)
            end
          }
        rescue StandardError => error
          problem = TarStore.reason_of(error)
        end
      end
      if problem.nil?
        verb = ( @dry_run ) ? "would remove" : "removed"
        outcome.detail = "#{verb} #{TarStore.count_of(outcome.removed, "file")} (#{TarStore.count_of(outcome.bytes, "byte")}), kept #{outcome.kept.size}"
        # a file the system would not let go is a failure, not a file kept on purpose
        unremoved = outcome.kept.count { |_, why| why.start_with?(CAN_NOT_REMOVE) }
        if unremoved > 0
          outcome.action  = :fail
          outcome.detail += "; #{unremoved} could not be removed"
        end
      else
        outcome.action = :fail
        verb = ( outcome.removed == 0 ) ? "nothing removed" : "stopped after removing #{TarStore.count_of(outcome.removed, "file")}"
        outcome.detail = "#{verb}: #{problem}"
      end
      return outcome
    end

    # why the loose files of a TarDirectory can not be pruned at all, or nil
    def prune_problem (tar_directory)
      unless tar_directory.unseen_problem.nil?
        return tar_directory.unseen_problem
      end
      unless tar_directory.sealed?
        unless tar_directory.tars.empty?
          return "there is no #{tar_directory.name}.tar beside it, only #{File.basename(tar_directory.tars[0][1])}: " +
                 "a run of tarstore repack stopped; run tarstore repack"
        end
        return "there is no #{tar_directory.name}.tar beside it"
      end
      # an index is made by tarstore index, not here
      return no_index_problem(tar_directory.tar_paths)
    end

    #
    # Removes what it can, counted in outcome; nil, or why nothing was removed.
    #
    # The tars are verified without fill: what a tar holds now is not taken
    # as right by itself (only index --fill-hash, run by a person, does that).
    # But a member whose loose file is found the same, just before it is
    # removed, was compared with the file it was made of: its sha256 goes
    # into the index, before any file is removed, if the index had none.
    #
    def remove_packed (tar_directory, outcome)
      verified, problem = verify_tars(tar_directory)
      unless problem.nil?
        return problem
      end
      files, others, dirs = list_loose(tar_directory)
      with_archives(tar_directory, verified) { |archives|
        compared = files.map { |loose| [loose, difference(loose, archives)] }
        # a tar copied in meanwhile (the lock does not stop a copy) would hide what was compared
        unless tars_unchanged?(tar_directory)
          return "its tars changed while it was being pruned: run it again"
        end
        record_compared(compared, archives) unless @dry_run
        compared.each { |loose, reason|
          if reason.nil? and not @dry_run
            reason = remove_loose(loose)
          end
          if reason.nil?
            outcome.removed += 1
            outcome.bytes   += loose.stat.size
            log(( @dry_run ) ? "would remove #{loose.path}" : "removed #{loose.path}")
          else
            outcome.kept << [loose.path, reason]
            log("kept #{loose.path}: #{reason}")
          end
        }
      }
      others.each { |path, reason|
        outcome.kept << [path, reason]
        log("kept #{path}: #{reason}")
      }
      unless @dry_run
        # the deepest first; a directory that still holds something stays
        dirs.reverse_each { |path, _|
          begin
            Dir.rmdir(path)
            TarStore.reached("directory removed", path)
          rescue SystemCallError
            # not empty
          end
        }
      end
      return nil
    end

    #
    # Writes into the index of each tar the sha256 of its members that
    # were found the same as their loose files (difference), where the
    # index has none. The index is the one that fits the tar verified;
    # if the tar or its index can not be found as verified, nothing is
    # written (the members stay without sha256).
    #
    def record_compared (compared, archives)
      same = compared.select { |_loose, reason| reason.nil? }.map { |loose, _reason| loose.name.b }
      if same.empty?
        return nil
      end
      taken = {}
      archives.each { |archive, verified|
        next if verified.nil?
        names = same.select { |name| not taken[name] and archive.include?(name) }
        names.each { |name| taken[name] = true }
        record_in_index(archive.path, verified, names) unless names.empty?
      }
      return nil
    end

    def record_in_index (tar, verified, names)
      stat = TarStore.link_stat(tar)
      unless stat and stat.file? and stat.dev == verified.device and stat.ino == verified.inode
        return false
      end
      index = Index.open_for(tar, stat, index_dir: index_dir_of(tar))
      if index.nil?
        return false
      end
      begin
        path    = index.path
        entries = index.each.to_a
      ensure
        index.close
      end
      wanted  = names.map { |name| [name, true] }.to_h
      changed = 0
      entries.each { |entry|
        checked = verified.checked[entry.name.b]
        next unless entry.sha256.nil? and wanted[entry.name.b] and checked and
                    checked.offset == entry.offset and checked.size == entry.size
        entry.sha256 = checked.sha256
        changed += 1
      }
      if changed > 0
        Index.write(path, entries, stat.size, stat.mtime.to_i, owner_from: tar)
        log("hash of #{TarStore.count_of(changed, "member")}, found the same as their files, recorded in #{path}")
      end
      return true
    end

    #
    # nil if the file was removed, or why it was not.
    #
    # The file is first moved to a name of its own, and looked at there:
    # between a last look and an unlink by its real name, a writer could
    # put a new file under that name (rsync does, by rename), and the new
    # file would be the one removed. If what was moved is not the file
    # that was compared, it is given its name back.
    #
    #
    # A tar beside a directory between the tar directory and the file
    # (D/sub.tar for D/sub/x), or nil. In a store without a depth, a reader
    # looks there before D.tar; in one with a depth, such a name is kept
    # for the store and the file stays, as it is not what is compared.
    #
    def deeper_tar_of (loose)
      unless loose.path.b.end_with?("/" + loose.name.b)
        return nil
      end
      parts = loose.name.b.split("/")
      base  = loose.path.b[0, loose.path.b.bytesize - loose.name.b.bytesize]
      @deeper_tars ||= {}
      ( 2..( parts.size - 1 ) ).each { |count|
        directory = base + parts[0, count].join("/")
        tar = directory + ".tar"
        unless @deeper_tars.key?(tar)
          stat = TarStore.link_stat(tar)
          @deeper_tars[tar] = ( stat and stat.file? )
        end
        return tar if @deeper_tars[tar]
      }
      return nil
    end

    # the sha256 of the file at path, if it is still the file of that lstat; else nil
    def digest_now (path, stat)
      begin
        return TarStore.open_listed(path, stat, changed: Error.new("changed")) { |file|
          TarStore.sha256_of(file, 0, stat.size)
        }
      rescue Error, SystemCallError
        return nil
      end
    end

    def remove_loose (loose)
      # rewritten in place since it was read (the modification time set back, as cp -p and
      # rsync --inplace -t do): only the change time tells. Removing another name of the
      # file (a hard link pruned before it) also sets it, and leaves fewer names: then
      # the change time tells nothing, and the content is read again.
      read, nlink, digest = @read_states.delete(loose.path)
      now = TarStore.link_stat(loose.path)
      if read.nil? or now.nil?
        return "changed while it was being checked"
      end
      unless TarStore.state_of(now) == read
        unless TarStore.state_of(now, ctime: false) == read[0, 5] and now.nlink < nlink and
               digest_now(loose.path, now) == digest
          return "changed while it was being checked"
        end
      end
      hidden = TarStore.temporary_beside(loose.path, "prune")
      begin
        File.rename(loose.path, hidden)
      rescue SystemCallError => error
        return "#{CAN_NOT_REMOVE}: #{TarStore.message_of(error)}"
      end
      TarStore.reached("file moved aside", hidden)
      now = TarStore.link_stat(hidden)
      # the change time is left out: the rename itself may have set it
      if now and now.file? and
         TarStore.state_of(now, ctime: false) == TarStore.state_of(loose.stat, ctime: false)
        begin
          File.unlink(hidden)
        rescue SystemCallError => error
          return "#{CAN_NOT_REMOVE}: #{TarStore.message_of(error)}"
        end
        TarStore.reached("file removed", hidden)
        return nil
      end
      begin
        File.link(hidden, loose.path)
        TarStore.reached("file put back", loose.path)
        File.unlink(hidden)
        TarStore.reached("working name removed", hidden)
      rescue SystemCallError
        return "changed while it was being checked; it is now #{hidden}"
      end
      return "changed while it was being checked"
    end

  end

end
