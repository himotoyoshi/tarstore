module TarStore

  #
  # Removes loose files that a tar holds (see Keeper for what is removed
  # and what is kept).
  #
  # It works on directories, by the one rule that the tar of a directory D is
  # D.tar beside it. No store and no tarstore.yml are needed, so a tree
  # whose directories were packed one at a time can be pruned the same way:
  #
  #   TarStore.prune("/data/cam/2020", "/data/cam/2021")
  #
  # With store, every packed directory of a store is taken instead:
  #
  #   TarStore.prune(store: "/data/images")
  #
  class Pruner < Keeper

    # events are Keeper::Pruned
    Result = Report::PruningResult

    # the directories given, each with its tar beside it
    # (Keeper#run has said it if there is none)
    def on_directories (directories)
      # every directory is checked before any is pruned
      chosen = directories.map { |directory| tar_directory_at(directory) }
      pruned = chosen.map { |tar_directory|
        if @dry_run
          prune_tar_directory(tar_directory)
        else
          # under the lock of its store, as prune --store; its tars listed again under it
          # (path, not directory: a directory already gone has none)
          with_lock_above(tar_directory.base_tar || tar_directory.path) {
            prune_tar_directory(tar_directory_at(tar_directory.path))
          }
        end
      }
      return Result.new(pruned, @dry_run)
    end

    # every directory of a store that has both a tar and loose files left
    def on_store (root, depth: nil)
      use_store(root, depth)
      pruned = []
      with_store_lock {
        tar_directories.each { |tar_directory|
          next if tar_directory.directory.nil? or not tar_directory.sealed?
          pruned << prune_tar_directory(tar_directory)
        }
        pruned.concat(failed_listings { |path, why| Pruned.new(path, :fail, why, 0, 0, []) })
      }
      return Result.new(pruned, @dry_run)
    end

  end

  def self.prune (*directories, store: nil, depth: nil, **options)
    return Pruner.new(**options).run(directories, store: store, depth: depth)
  end

end
