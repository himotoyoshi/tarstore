module TarStore

  #
  # Merges what a directory of a store holds, its tar D.tar and the files
  # that came late, into one new D.tar, in place,
  # safely: what a reader sees does not change at any moment, and a run
  # that stops anywhere is gone on with by the next one.
  #
  #   TarStore.repack(store: "/data/images")
  #   TarStore.repack("/data/images/cam/2025")
  #
  # The steps, by the names used below:
  #
  #   write   a tar D.tar.repack of what a reader sees is written, with its
  #           index (it is looked up first, and changes nothing a reader sees)
  #   check   every name of D.tar that a reader sees is in it
  #   remove  D.tar is removed (the tar before its index)
  #   name    the copy of the index of the new tar, written out beforehand
  #           under a name of its own, gets the name of the index of D.tar,
  #           and right after it the new tar gets the name D.tar as a
  #           second name (as pack names an index and its tar); then the
  #           name D.tar.repack and its index go
  #
  # The values given to reached (:made, :checked, ...) mark these steps
  # for the tests, which stop a run there.
  #
  # Loose files are not removed: prune does that afterwards. Nothing is
  # done by itself: a directory is repacked when repack is run on it.
  #
  class Repacker < Keeper

    #
    # What was done to one directory.
    #
    #   path   : the directory (as given, or its path in the store)
    #   action : :repack (merged into a new D.tar), :skip, :fail
    #   detail : what, or why
    #
    Event  = Report::Event
    Result = Report::Result

    # how many times a directory is looked at again after going on where a run stopped
    ROUNDS = 3

    # the directories given, each in the store above it
    # (Keeper#run has said it if there is none)
    def on_directories (directories)
      paths = directories.map { |directory| TarStore.full_path(directory).sub(/\/+\z/, "") }
      # every directory is checked before any is repacked, as prune does
      paths.each { |path| tar_directory_named(path) }
      repacked = paths.map { |path|
        with_lock_above(path) { repack_tar_directory(tar_directory_named(path)) }
      }
      return Result.new(repacked, @dry_run)
    end

    # every directory of a store that has tars
    def on_store (root, depth: nil)
      use_store(root, depth)
      repacked = []
      with_store_lock {
        tar_directories.each { |tar_directory|
          repacked << repack_tar_directory(tar_directory)
        }
        repacked.concat(failed_listings { |path, why| Event.new(path, :fail, why) })
      }
      return Result.new(repacked, @dry_run)
    end

    private

    #
    # The TarDirectory of D, given by the path of D (its loose directory need not
    # be there). It must be at the depth of a store.
    #
    def tar_directory_named (path)
      root, = check_tar_level(path, in_store: true)
      use_store(root, nil)
      parts = path.b[( root.b.size + 1 )..-1].split("/").map { |part| TarStore.name_text(part) }
      tar_directory = new_tar_directory(parts)
      tar_directory.path = path
      # its tars are listed by repack_tar_directory, where a failure is told for this directory alone
      return tar_directory
    end

    # the tars and the loose directory of a TarDirectory, as they are now
    def relist (tar_directory)
      directory = File.join(@root, *tar_directory.parts[0..-2])
      # a tar of the directory taken as missing would be left out of the merge, or shadow it
      tars = Names.tars_in(directory, list_names(directory), name: tar_directory.name) { |_, path, error|
        raise Error, "can not look at #{path}: #{TarStore.message_of(error)}"
      }
      tar_directory.tars   = tars[tar_directory.name.b] || []
      tar_directory.directory = nil
      path = File.join(directory, tar_directory.name)
      begin
        tar_directory.directory = path if File.lstat(path).directory?
      rescue Errno::ENOENT, Errno::ENOTDIR
      rescue SystemCallError => error
        raise Error, "can not look at #{path}: #{TarStore.message_of(error)}"
      end
      return tar_directory
    end

    def repack_tar_directory (tar_directory)
      outcome = Event.new(tar_directory.path, :skip, nil)
      went_on = false
      known   = {}
      begin
        ROUNDS.times {
          relist(tar_directory)
          if tar_directory.tars.empty?
            outcome.detail = "no tar: seal or pack makes one"
            break
          end
          # a round after going on reads again only the tars it has not read (a rename keeps the file)
          verified, problem = verify_tars(tar_directory, only_fitting: true, known: known)
          unless problem.nil?
            raise Error, problem
          end
          clean_up(tar_directory) unless @dry_run
          relist(tar_directory)
          step = stopped_at(tar_directory, verified)
          unless step.nil?
            if @dry_run
              outcome.action = :repack
              outcome.detail = "would go on where a run stopped"
              return outcome
            end
            go_on(tar_directory, *step)
            went_on = true
            next
          end
          decide(tar_directory, verified, outcome)
          break
        }
      rescue StandardError => error
        return failed(outcome, TarStore.reason_of(error))
      end
      if went_on and outcome.action == :skip
        outcome.action = :repack
        outcome.detail = "went on where a run stopped"
      elsif went_on
        outcome.detail += " (after going on where a run stopped)"
      end
      return outcome
    end

    def failed (outcome, why)
      outcome.action = :fail
      outcome.detail = why
      return outcome
    end

    # a step of the work is done (the class comment): nothing happens here; tests replace it to stop there
    def reached (stage)
      return stage
    end

    # ----- the tars ----------------------------------------------------------

    #
    # Every directory of indexes an index of the store may be in: the one of
    # tarstore.yml (or --index-dir), and, for a store without one, also
    # TARSTORE_INDEX_DIR if it names another. A run that used the other
    # may have left an index there, which must go with its tar.
    #
    def index_dirs
      return [@store_index_dir, @index_dir, ENV["TARSTORE_INDEX_DIR"]]
               .compact.reject { |dir| dir.empty? }
               .map { |dir| ( dir.respond_to?(:root) ) ? dir : TarStore.full_path(dir) }.uniq
    end

    # every place an index of the tar may be (beside it, then in each directory of indexes)
    def index_places (tar)
      return Index.places(tar, index_dirs)
    end

    # the names of the files of a tar: from its index, else read from the tar
    def names_in (tar)
      stat  = TarStore.link_stat(tar)
      index = ( stat.nil? ) ? nil : Index.open_for(tar, stat, index_dir: @store_index_dir)
      if index.nil?
        scan = File.open(tar, File::RDONLY | File::NOFOLLOW) { |file| Scanner.scan(file.binmode) }
        return scan.entries.map { |entry| entry.name.b }
      end
      begin
        names = []
        index.each { |entry| names << entry.name.b }
        return names
      ensure
        index.close
      end
    end

    # a tar made by repack has the directory entry D/, as verify read it
    def repack_tar? (result, name)
      return ( not result.nil? and result.scan.dirs.key?(name.b) )
    end

    # every name of the old tars that a reader sees is in the new one
    def covers? (tar_directory, new_tar, old_tars)
      level = tar_directory.parts.size
      have  = {}
      names_in(new_tar).each { |name| have[name] = true }
      old_tars.each { |old|
        names_in(old).each { |name|
          next unless DirectoryView.visible?(name, tar_directory.name, @depth, level)
          return false unless have[name]
        }
      }
      return true
    end

    #
    # Removes a tar, then its indexes, each removal synced before the
    # next: a power failure leaves no tar without its index.
    #
    def remove_tar (tar)
      File.unlink(tar)
      TarStore.reached("tar removed", tar)
      TarStore.sync_directory(File.dirname(tar))
      remove_indexes_of(tar)
      return true
    end

    def remove_indexes_of (tar)
      Index.remove_at(index_places(tar))
      return true
    end

    # ----- going on where a run stopped ----------------------------------------

    #
    # Parts left by a run that stopped, and indexes whose tar name holds
    # nothing at all (a link or anything else there keeps its index).
    #
    def clean_up (tar_directory)
      directory = File.join(@root, *tar_directory.parts[0..-2])
      name      = tar_directory.name.b
      list_names(directory).each { |entry|
        next unless entry.b.start_with?(TarWriter::PART_PREFIX.b)
        stem, = Names.parse_tar_name(entry.b.delete_prefix(TarWriter::PART_PREFIX.b))
        next unless stem == name
        drop_part(File.join(directory, entry))
      }
      places = index_places(File.join(directory, name + ".tar")).map { |place| File.dirname(place) }.uniq
      places.each { |place|
        list_names(place).each { |entry|
          next unless entry.b.end_with?(Index::SUFFIX)
          tar_name = entry.b.chomp(Index::SUFFIX)
          stem,  = Names.parse_tar_name(tar_name)
          next unless stem == name
          next unless TarStore.link_stat(File.join(directory, tar_name)).nil?
          index = File.join(place, entry)
          next unless File.file?(index)
          File.unlink(index)
          TarStore.reached("index removed", index)
          TarStore.sync_directory(place)
        }
      }
      return true
    end

    # a part no one is writing (its lock can be taken) is removed
    def drop_part (part)
      begin
        File.open(part, File::RDONLY | File::NOFOLLOW) { |file|
          if TarStore.lock_exclusive(file) and file.stat.file? and TarStore.same_file?(part, file.stat)
            File.unlink(part)
            TarStore.reached("part removed", part)
            TarStore.sync_directory(File.dirname(part))
          end
        }
      rescue SystemCallError
        return false
      end
      return true
    end

    #
    # Where a run stopped, from the tars alone, or nil if the directory is
    # not one left by a run that stopped:
    #
    #   [:rename_done, new]    D.tar and the new tar are one file: name had
    #                          given the second name, its end is left to do
    #   [:rename, new]         no D.tar, only the new tar: remove was done,
    #                          name was not
    #   [:remove, new, olds]   the new tar holds every name of the old ones:
    #                          remove was started or not, olds are left
    #
    def stopped_at (tar_directory, verified)
      base  = tar_directory.base_tar
      lates = tar_directory.tars.reject { |number, _| number == -1 }
      if lates.empty?
        return nil
      end
      highest = lates.first[1]
      # verified holds the tars with an index that fits
      unless repack_tar?(verified[highest], tar_directory.name)
        return nil
      end
      unless base.nil?
        base_stat = File.lstat(base)
        high_stat = File.lstat(highest)
        if base_stat.dev == high_stat.dev and base_stat.ino == high_stat.ino
          return [:rename_done, highest]
        end
      end
      if base.nil?
        return [:rename, highest]
      end
      olds = tar_directory.tar_paths - [highest]
      # a tar that was not read through (no index that fits) is never removed: it may hold what
      # nothing else does, and is not shown as a tar (decide says so)
      unless olds.all? { |old| verified.key?(old) }
        return nil
      end
      if covers?(tar_directory, highest, olds)
        return [:remove, highest, olds]
      end
      return nil
    end

    def go_on (tar_directory, step, new_tar, olds = [])
      base = base_name(tar_directory)
      case step
      when :rename_done
        unless index_fits?(base)
          copy_index(new_tar, base)
        end
        forget_new_name(new_tar)
      when :rename
        rename(new_tar, base)
      when :remove
        remove_old(olds, "merged into #{File.basename(new_tar)}")
        rename(new_tar, base)
      end
      return true
    end

    # ----- what to do ------------------------------------------------------------

    def decide (tar_directory, verified, outcome)
      base = tar_directory.base_tar
      problem = no_index_problem(tar_directory.tar_paths) { |tar| verified.key?(tar) }
      unless problem.nil?
        return failed(outcome, problem)
      end
      lates = tar_directory.tar_paths - [base]
      unless lates.empty?
        # stopped_at did not take it for the tar of a run that stopped
        return failed(outcome, "#{File.basename(lates[0])} is there, but it is not a tar that repack left " +
                             "(it does not hold every file of #{tar_directory.name}.tar, or there is no " +
                             "#{tar_directory.name}.tar): it is not touched")
      end
      late_files = late_loose(tar_directory, verified)
      if late_files == 0
        outcome.detail = "nothing to merge"
        return outcome
      end
      return merge(tar_directory, late_files, outcome, verified)
    end

    # the number of loose files that are not what the tars give under their names
    def late_loose (tar_directory, verified)
      files, = list_loose(tar_directory)
      if files.empty?
        return 0
      end
      return with_archives(tar_directory, verified) { |archives|
        files.count { |loose| not difference(loose, archives).nil? }
      }
    end

    # ----- the work --------------------------------------------------------------

    def merge (tar_directory, late_files, outcome, verified)
      view = DirectoryView.new(tar_directory, depth: @depth, level: tar_directory.parts.size,
                            index_dir: @store_index_dir, verified: verified)
      unless view.ok?
        return failed(outcome, view.problem)
      end
      # what comes from a tar must read as verify found it, not only as its index says
      view.members.each { |member|
        next unless member.kind == :file
        shown  = view.shown[member.name.b]
        result = ( shown.nil? or shown.source == :loose ) ? nil : verified[shown.source]
        next if result.nil?
        checked = result.checked[member.name.b]
        if checked.nil?
          return failed(outcome, "#{member.name} is not what verify read in #{shown.source}")
        end
        member.sha256 = checked.sha256
      }
      shown   = view.shown.values
      # the sha256 that verify read in each old tar, so that they are not read again
      dropped = view.dropped { |path, name|
        result  = verified[path]
        checked = ( result.nil? ) ? nil : result.checked[name]
        ( checked.nil? ) ? nil : checked.sha256
      }
      detail = "#{TarStore.count_of(shown.size, "file")}, #{late_files} of them late; " +
               "hidden members left out: #{dropped}"
      outcome.action = :repack
      if @dry_run
        outcome.detail = "would write #{detail}"
        return outcome
      end
      base    = tar_directory.base_tar
      new_tar = next_tar(tar_directory)
      modes   = TarWriter.modes_like(base)
      writer  = TarWriter.new(new_tar, owner_from: tar_directory.directory || base, index_dir: @store_index_dir,
                              new_part: true, tar_mode: modes[0], index_mode: modes[1])
      writer.write(view.members, before_naming: proc {
        view.check_tar(writer.part, scan: writer.part_scan)
        unless view.unchanged?
          raise PackError, "the directory changed while it was being merged"
        end
      })
      unless index_fits?(new_tar)
        remove_tar(new_tar)
        return failed(outcome, "the merged tar got no index; nothing was changed")
      end
      log("wrote #{new_tar}")
      reached(:made)
      # check: done before the name was given, by check_tar (every member of the view is in the
      # new tar) and unchanged? (the old tars are the ones the view was made of)
      reached(:checked)
      olds = tar_directory.tar_paths
      remove_old(olds, "merged into #{File.basename(new_tar)}")
      rename(new_tar, base_name(tar_directory))
      outcome.detail = detail
      return outcome
    end

    # D.tar.repack; a name that is taken (a link, a directory) stops the run
    def next_tar (tar_directory)
      path = File.join(@root, *tar_directory.parts[0..-2], Names.repack_name(tar_directory.name))
      unless TarStore.link_stat(path).nil?
        raise Error, "#{path} is there, and is not a tar that repack left: it is not touched"
      end
      return path
    end

    def base_name (tar_directory)
      return File.join(@root, *tar_directory.parts[0..-2], tar_directory.name + ".tar")
    end

    # D.tar (what is not D.tar goes first); why is said with each
    def remove_old (olds, why)
      ordered = olds.reject { |tar| Names.parse_tar_name(File.basename(tar))[1] == -1 } +
                olds.select { |tar| Names.parse_tar_name(File.basename(tar))[1] == -1 }
      ordered.each_with_index { |tar, i|
        remove_tar(tar)
        log("removed #{tar} (#{why})")
        reached([:removed, i + 1])
      }
      return true
    end

    #
    # Step 4: the name D.tar, which has neither a tar nor an index now:
    # the index of the new tar gets its copy D.tar.idx first, then the new
    # tar the name D.tar, so that D.tar is never there without its index.
    # An index with no tar of its name is not read; a run that stops right
    # there removes it, and names the tar again (stopped_at gives
    # :rename). The part of D.tar is held locked meanwhile, so that a pack
    # that does not take the lock of the store waits. With a hard link the
    # new tar keeps its own name and index until then, so readers see the
    # same throughout; where hard links can not be made, it loses its own
    # name when it gets D.tar.
    #
    def rename (new_tar, base)
      with_part_lock(base) {
        # a pack that does not take the lock of the store may have made D.tar meanwhile:
        # its index is not touched, nor its name
        unless TarStore.link_stat(base).nil?
          raise Error, "#{base} was made by someone else meanwhile; #{new_tar} is left as it is"
        end
        remove_indexes_of(base)
        prepared = prepare_index_copy(new_tar, base)
        begin
          reached(:index_written)
          # the index first: D.tar is never seen without it (an index without its tar is read by no one)
          index = prepared.commit(sync: true)
          if index.nil?
            raise Error, "the index of #{base} could not be given its name: #{Index.no_place_text}; " +
                         "#{new_tar} is left as it is"
          end
          indexed = TarStore.link_stat(index)
          reached(:index_named_first)
          named = TarStore.name_without_replacing(new_tar, base)
          unless named
            # the index named for it goes, unless someone else's took its place
            now = TarStore.link_stat(index)
            if now and indexed and [now.dev, now.ino] == [indexed.dev, indexed.ino]
              TarStore.remove_quietly(index)
            end
            raise Error, "#{base} was made by someone else meanwhile; #{new_tar} is left as it is"
          end
          reached(:named)
        ensure
          prepared.discard
        end
        TarStore.sync_directory(File.dirname(base))
        TarStore.sync_directory(File.dirname(prepared.path))
        reached(:index_named)
        forget_new_name(new_tar)
        log("named #{new_tar} as #{File.basename(base)}")
      }
      reached(:done)
      return true
    end

    # the name D.tar.repack of the new tar goes (D.tar is its other name), with its indexes
    def forget_new_name (new_tar)
      if TarStore.link_stat(new_tar).nil?
        remove_indexes_of(new_tar)
      else
        remove_tar(new_tar)
      end
      return true
    end

    #
    # The index of the new tar, copied as the index of D.tar into the same
    # place (beside it, or in the directory of indexes): an index holds no
    # name of its tar, so it fits D.tar as it is. Written out under a name
    # of its own; an Index::Prepared, given its name by commit.
    #
    def prepare_index_copy (new_tar, base)
      stat  = File.lstat(new_tar)
      index = Index.open_for(new_tar, stat, index_dir: @store_index_dir)
      if index.nil?
        raise Error, "#{new_tar} has no index to copy"
      end
      index.close
      from  = index.path
      place = Index.candidates(new_tar, index_dir: @store_index_dir).index(from)
      to    = Index.candidates(base, index_dir: @store_index_dir)[place]
      data  = File.binread(from)
      mode  = File.lstat(from).mode & 07777
      temporary = TarStore.make_temporary(to, "idx") { |file|
        file.write(data)
        TarStore.adopt_owner(file, from)
        file.chmod(mode)
        file.fsync
      }
      return Index::Prepared.new(temporary, to)
    end

    # the index of the new tar copied as that of D.tar, at once; its path
    def copy_index (new_tar, base)
      prepared = prepare_index_copy(new_tar, base)
      begin
        path = prepared.commit
      ensure
        prepared.discard
      end
      if path.nil?
        raise Error, "the index of #{base} could not be given its name"
      end
      return path
    end

    def with_part_lock (base)
      part = TarWriter.part_of(base)
      begin
        file = File.open(part, File::RDWR | File::CREAT | File::EXCL | File::NOFOLLOW, 0600)
      rescue Errno::EEXIST
        raise Error, "a part of #{base} is there: another pack may be writing it"
      end
      begin
        unless TarStore.lock_exclusive(file)
          raise Error, "another pack is writing #{part}"
        end
        return yield
      ensure
        if TarStore.same_file?(part, file.stat)
          TarStore.remove_quietly(part)
        end
        file.close
      end
    end

  end

  def self.repack (*directories, store: nil, depth: nil, **options)
    return Repacker.new(**options).run(directories, store: store, depth: depth)
  end

end
