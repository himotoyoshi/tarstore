module TarStore

  #
  # Packs the directories of a store that are no longer written to.
  #
  # For each directory D at the depth of the store, in this order:
  #
  #   1. D.tar is there: nothing to pack. (With remove_sealed, the loose
  #      files that the tars hold are removed once the newest tar is
  #      remove_after seconds old. Loose files that the tars do not hold
  #      are left as they are: repack merges them into D.tar.)
  #   2. D is the last directory of its series in byte order: it is taken
  #      as still being written, and left alone.
  #   3. something in D was written less than seal_after seconds ago:
  #      left alone for now.
  #   4. otherwise D is packed into D.tar (see Packer).
  #
  # A directory that fails does not stop the others. Running it again goes
  # on where it stopped.
  #
  class Sealer < Keeper

    #
    #   path   : the path of the directory in the store
    #   action : :seal, :prune, :skip or :fail
    #   detail : what was done, or why not
    #
    # (a :prune event is a Keeper::Pruned, with removed, bytes and kept)
    Event = Report::Event

    # with removed and kept, as the result of prune
    Result = Report::PruningResult

    #
    #   depth         : as in tarstore.yml; given here it must agree with the file
    #   series_depth, seal_after, remove_sealed, remove_after :
    #                   as in tarstore.yml; given here they win over the file
    #   include_last  : also pack the last directory of each series
    #   order         : the order of the files in the tars (see Packer)
    #   now           : the time to measure ages from (default: the present)
    #
    # The other options are those of Keeper.
    #
    def initialize (root, depth: nil, series_depth: nil, seal_after: nil, remove_sealed: nil,
                    remove_after: nil, include_last: false, order: :inode,
                    now: nil, **options)
      super(**options)
      use_store(root, depth)
      @include_last  = include_last
      @series_depth  = series_depth || @config.series_depth
      @seal_after    = seal_after || @config.seal_after
      @remove_sealed = ( remove_sealed.nil? ) ? @config.remove_sealed : remove_sealed
      @remove_after  = remove_after || @config.remove_after
      @order         = Packer.check_order(order)
      @now           = now
      @events        = []
      unless @series_depth.is_a?(Integer) and @series_depth >= 0 and @series_depth < @depth
        # said as Config says it when the mistake is in the file
        if series_depth.nil?
          raise ConfigError, "#{@config.path}: series_depth should be less than depth (#{@depth})"
        end
        raise ArgumentError, "series_depth should be 0 or more, and less than depth (#{@depth})"
      end
      unless @seal_after.is_a?(Integer) and @seal_after >= 0
        raise ArgumentError, "the store has no seal_after: give it or write it in #{Config::FILE_NAME}"
      end
      if @remove_sealed and not ( @remove_after.is_a?(Integer) and @remove_after >= 0 )
        raise ArgumentError, "remove_sealed needs remove_after"
      end
    end

    def seal
      with_store_lock {
        @now ||= Time.now
        found  = tar_directories
        last   = Names.last_of_each_series(found.map { |tar_directory| tar_directory.parts }, @series_depth)
        found.each { |tar_directory|
          next if tar_directory.directory.nil?
          begin
            unless tar_directory.unseen_problem.nil?
              # a tar not seen could be taken for one not there: a new tar could shadow it, or take its name
              note(tar_directory, :fail, tar_directory.unseen_problem)
              next
            end
            if tar_directory.sealed?
              keep_sealed(tar_directory)
            else
              seal_tar_directory(tar_directory, last)
            end
          rescue StandardError => error
            # whatever goes wrong with one directory, the others still get their turn
            note(tar_directory, :fail, TarStore.reason_of(error))
          end
        }
        @events.concat(failed_listings { |path, why| Event.new(path, :fail, why) })
      }
      return Result.new(@events, @dry_run)
    end

    private

    def note (tar_directory, action, detail)
      @events << Event.new(tar_directory.path, action, detail)
      return nil
    end

    def seal_tar_directory (tar_directory, last)
      unless tar_directory.tars.empty?
        # D.tar.repack without D.tar: a new D.tar would be hidden by it
        first = File.basename(tar_directory.tars[0][1])
        note(tar_directory, :fail, "has #{first} but no #{tar_directory.name}.tar: " +
                                  "a run of tarstore repack stopped; run tarstore repack")
        return false
      end
      problem = Names.tar_name_problem(tar_directory.name)
      unless problem.nil?
        note(tar_directory, :skip, problem)
        return false
      end
      if not @include_last and last.key?(tar_directory.parts.map { |part| part.b })
        note(tar_directory, :skip, "the last of its series, taken as still being written")
        return false
      end
      files, _, dirs = list_loose(tar_directory)
      if files.empty?
        note(tar_directory, :skip, "no files")
        return false
      end
      # the change time counts too: a file rewritten with its time put back still shows it
      newest = ( files.map { |loose| [loose.stat.mtime, loose.stat.ctime].max } +
                 dirs.map { |_, stat| stat.mtime } ).max
      quiet  = ( @now - newest ).floor
      if quiet < @seal_after
        modified = ( files.map { |loose| loose.stat.mtime } + dirs.map { |_, stat| stat.mtime } ).max
        if @now - modified >= @seal_after
          # the times of the files are old, but they were copied or changed lately (cp -p, rsync)
          note(tar_directory, :skip, "changed #{quiet} seconds ago, though the times of its files " +
                                     "are older (copied in, or rewritten with the time put back), " +
                                     "sealed after #{@seal_after}; if it was copied in and is " +
                                     "complete, tarstore pack takes it now")
        else
          note(tar_directory, :skip, "written #{quiet} seconds ago, sealed after #{@seal_after}")
        end
        return false
      end
      if @dry_run
        note(tar_directory, :seal, "would pack #{TarStore.count_of(files.size, "file")}")
        return true
      end
      result = Packer.pack(tar_directory.directory, order: @order, index_dir: @index_dir,
                           place: place_of(tar_directory))
      tar_directory.tars << [-1, result.path]
      note(tar_directory, :seal, "#{TarStore.count_of(result.files, "file")}, #{TarStore.count_of(result.bytes, "byte")}" + left_out(result))
      remove_originals(tar_directory) if @remove_sealed
      return true
    end

    #
    # What pack left out of the tar (symbolic links, special files, names
    # the store keeps for itself), each with why, as pack itself reports
    # it: they stay loose and are not in the tar.
    #
    def left_out (result)
      if result.left.empty?
        return ""
      end
      shown = result.left.first(3).map { |left| "#{TarStore.name_text(left.name)} (#{left.why})" }.join(", ")
      more  = ( result.left.size > 3 ) ? " and #{result.left.size - 3} more" : ""
      return "; #{result.left.size} left out: " + shown + more
    end

    def keep_sealed (tar_directory)
      # a tar the store does not read is said even when nothing else is done with it
      unless @remove_sealed
        problem = no_index_problem(tar_directory.tar_paths)
        unless problem.nil?
          note(tar_directory, :fail, problem)
          return false
        end
      end
      remove_originals(tar_directory) if @remove_sealed
      return true
    end

    # once the newest tar is old enough to have been backed up
    def remove_originals (tar_directory)
      made = tar_directory.tar_paths.map { |path| File.mtime(path) }.max
      # a tar made in this very run is newer than the time the run started at
      if [@now - made, 0].max < @remove_after
        return false
      end
      outcome = prune_tar_directory(tar_directory)
      if outcome.action == :fail or
         ( outcome.action == :prune and ( outcome.removed > 0 or not outcome.kept.empty? ) )
        @events << outcome
      end
      return true
    end

  end

  def self.seal (root, **options)
    return Sealer.new(root, **options).seal
  end

end
