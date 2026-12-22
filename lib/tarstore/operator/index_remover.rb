module TarStore

  #
  # Removes every index of a store, for one who stops using tarstore
  # there: TarStore.remove_all_indexes. The tars stay as they are, and so
  # do the files and the settings (tarstore.yml is written by the user,
  # who removes it).
  #
  # What is removed is only what tarstore made: the index of each tar at
  # the level of the tars (beside it, and in the directory of indexes),
  # the indexes whose tar is gone, the working files of indexes
  # (.tarstore-idx.*), and in the index_dir of the store also its
  # .tarstore-store and the directories in it left empty. The whole
  # index_dir is taken as the store's only when its .tarstore-store
  # names this store; otherwise only the places of its tars are used. The index_dir
  # itself stays: tarstore.yml names it.
  #
  # The hashes recorded in the indexes are lost. tarstore index makes the
  # indexes again, and index --fill-hash the hashes, but from the tars as
  # they are then: damage that happened before is no longer found.
  #
  class IndexRemover

    #
    # What was removed, or would be:
    #
    #   root        : the root of the store
    #   indexes     : the index files, those whose tar is gone too
    #   orphans     : those of them whose tar is gone
    #   work_files  : working files of indexes left by a run that stopped
    #   owner_file  : the .tarstore-store of the index_dir of the store, or nil
    #   directories : directories in the index_dir of the store left empty
    #                 (only when removed: a dry run can not know them)
    #   hashes      : the number of members with a hash in those indexes
    #   uncounted   : the indexes that could not be read for it
    #   repacking   : the number of directories with a D.tar.repack (a run of repack stopped)
    #   unlisted    : [path, why] of what could not be looked at: the
    #                 indexes there were not found
    #   problems    : [path, why] of the files that could not be removed
    #   dry_run     : true if nothing was removed
    #
    Result = Struct.new(:root, :indexes, :orphans, :work_files, :owner_file, :directories, :hashes,
                        :uncounted, :repacking, :unlisted, :problems, :dry_run) do

      # every file to remove, in the order of removal (the owner file last)
      def files
        return indexes + work_files + [owner_file].compact
      end

      # nothing was left out, and nothing failed
      def ok?
        return ( unlisted.empty? and problems.empty? )
      end
    end

    def initialize (root, depth: nil, index_dir: nil)
      @given = root
      @root  = TarStore.full_path(root)
      TarStore.check_directory(@root, root)
      @config = Config.load(@root)
      unless @config.path
        # a directory inside a store: its levels are not those of the store
        found = Config.store_above(@root)
        unless found.nil?
          raise ArgumentError, "#{root} is inside the store #{found[0]}: give the root of the store"
        end
      end
      @depth = @config.depth_given(depth)
      @config.check_for_writing
      @store_index_dir = @config.index_dir_given(index_dir)
      @store_index_dir.claim(write: false) if @store_index_dir.respond_to?(:claim)
      @index_dirs = [@store_index_dir, index_dir, ENV["TARSTORE_INDEX_DIR"]]
                      .compact.reject { |dir| dir.empty? }
                      .map { |dir| ( dir.respond_to?(:root) ) ? dir : TarStore.full_path(dir) }.uniq
    end

    # what would be removed; nothing is written, and no lock is taken
    def plan
      return find(true)
    end

    #
    # Removes them, under the lock of the store. With expect (the files of
    # a plan), the files are found again under the lock, and if they are
    # not the same, nothing is removed (Error): the store changed after
    # the plan was shown.
    #
    def run (expect: nil)
      return with_lock {
        result = find(false)
        unless expect.nil? or expect.sort == result.files.sort
          raise Error, "#{@given}: the indexes changed after they were listed " +
                       "(another tarstore command ran?): nothing was removed; run it again"
        end
        remove(result)
        result
      }
    end

    private

    def with_lock
      if @config.path
        return TarStore.with_directory_lock(@root, TarStore.store_busy(@root)) { yield }
      end
      # no store: no lock file is made where the indexes are removed
      return yield
    end

    def find (dry_run)
      result = Result.new(@root, [], [], [], nil, [], 0, [], 0, [], [], dry_run)
      seen   = {}
      orphans = []
      Names.each_tar_directory(@root, @depth, unlisted: result.unlisted, orphans: orphans) { |parts, tars, _, unseen|
        unseen.each { |path, why| result.unlisted << [path, "can not be looked at: #{why}"] }
        result.repacking += 1 if tars.any? { |number, _| number == Names::REPACK }
        tars.each { |_, tar|
          Index.places(tar, @index_dirs).each { |place| add_file(result.indexes, seen, place) }
          ( @index_dirs.empty? ? [nil] : @index_dirs ).each { |index_dir|
            Index.left_over_indexes(tar, index_dir).each { |path| add_file(result.work_files, seen, path) }
          }
        }
      }
      orphans.each { |path|
        full = File.join(@root, path)
        result.orphans << full if add_file(result.indexes, seen, full)
      }
      find_in_store_index_dir(result, seen) if claimed_index_dir?
      result.indexes.each { |index| count_hashes(result, index) }
      return result
    end

    # adds a path that is a file (not a link) once; true if it was added
    def add_file (list, seen, path)
      key = path.b
      if seen.key?(key)
        return false
      end
      stat = TarStore.link_stat(path)
      unless stat and stat.file?
        return false
      end
      seen[key] = true
      list << path
      return true
    end

    #
    # Whether the index_dir of tarstore.yml is marked as the one of this
    # store: its .tarstore-store is there (and names this store, as claim
    # checked in initialize). Only then is the whole of it taken as the
    # store's. Without the mark it may be a wrong path, or a directory
    # shared with others: only the places of the store's own tars are
    # looked at, as for any other directory of indexes.
    #
    def claimed_index_dir?
      unless @store_index_dir.respond_to?(:claim)
        return false
      end
      stat = TarStore.link_stat(File.join(@store_index_dir.to_s, Config::StoreIndexDir::OWNER_FILE))
      return ( stat and stat.file? and File.directory?(@store_index_dir.to_s) ) ? true : false
    end

    #
    # The index_dir of a store holds nothing but the indexes of that store
    # (claim): every index in it is removed, also one whose tar is gone or
    # is not at the level of the tars, with the working files and the
    # owner file. Other files are left.
    #
    def find_in_store_index_dir (result, seen)
      top = @store_index_dir.to_s
      unless File.directory?(top)
        return nil
      end
      walk(top, result) { |path, name|
        bytes = name.b
        if bytes.end_with?(Index::SUFFIX.b) and Names.parse_tar_name(bytes.delete_suffix(Index::SUFFIX.b))
          result.orphans << path if add_file(result.indexes, seen, path) and orphan_in_index_dir?(path)
        elsif bytes.start_with?(Names::RESERVED_START.b + "idx.")
          add_file(result.work_files, seen, path)
        end
      }
      owner = File.join(top, Config::StoreIndexDir::OWNER_FILE)
      stat  = TarStore.link_stat(owner)
      result.owner_file = owner if stat and stat.file?
      return nil
    end

    # every name under a directory, links not followed; what can not be listed goes to unlisted
    def walk (directory, result, &block)
      begin
        names = TarStore.children_of(directory).sort_by { |name| name.b }
      rescue SystemCallError => error
        result.unlisted << [directory, "can not be listed: #{TarStore.message_of(error)}"]
        return nil
      end
      names.each { |name|
        path = File.join(directory, name)
        stat = TarStore.link_stat(path)
        if stat and stat.directory?
          walk(path, result, &block)
        else
          yield path, name
        end
      }
      return nil
    end

    # an index in the index_dir of the store whose tar is not in the store
    def orphan_in_index_dir? (path)
      under = path.b.delete_prefix(@store_index_dir.to_s.b).delete_suffix(Index::SUFFIX.b)
      tar   = File.join(@store_index_dir.real_root, TarStore.name_text(under))
      return TarStore.link_stat(tar).nil?
    end

    def count_hashes (result, index)
      begin
        Index.open(index) { |opened|
          opened.each(bad: proc { }) { |entry| result.hashes += 1 unless entry.sha256.nil? }
        }
      rescue Error, SystemCallError, EncodingError
        result.uncounted << index
      end
      return nil
    end

    def remove (result)
      ( result.indexes + result.work_files ).each { |path| remove_file(result, path) }
      # the owner file goes only when no index is left there: the claim of the store stays with them
      if result.owner_file and result.problems.empty?
        remove_file(result, result.owner_file)
      end
      # found as the store's when listed (its .tarstore-store, just removed, said so)
      unless result.owner_file.nil?
        remove_empty_directories(@store_index_dir.to_s, result, true)
      end
      return nil
    end

    def remove_file (result, path)
      begin
        File.unlink(path)
        TarStore.reached("index removed", path)
        TarStore.sync_directory(File.dirname(path))
      rescue Errno::ENOENT
        # gone already
      rescue SystemCallError => error
        result.problems << [path, TarStore.message_of(error)]
      end
      return nil
    end

    # the directories under directory that are left empty, the deepest first; top stays
    def remove_empty_directories (directory, result, top = false)
      begin
        names = TarStore.children_of(directory)
      rescue SystemCallError
        return nil
      end
      names.each { |name|
        path = File.join(directory, name)
        stat = TarStore.link_stat(path)
        remove_empty_directories(path, result) if stat and stat.directory?
      }
      unless top
        begin
          Dir.rmdir(directory)
          TarStore.reached("directory removed", directory)
          result.directories << directory
        rescue SystemCallError
          # not empty, or not ours to remove: left
        end
      end
      return nil
    end

  end

  #
  # Removes every index of the store at root, for one who stops using
  # tarstore there (see IndexRemover). With dry_run, only says what would
  # be removed. With expect (the files of a dry run), nothing is removed
  # if the files found under the lock are not the same.
  #
  def self.remove_all_indexes (root, depth: nil, index_dir: nil, dry_run: false, expect: nil)
    remover = IndexRemover.new(root, depth: depth, index_dir: index_dir)
    return ( dry_run ) ? remover.plan : remover.run(expect: expect)
  end

end
