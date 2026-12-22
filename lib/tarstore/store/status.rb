module TarStore

  class Store

    #
    # The state of one directory at the depth of the store.
    #
    #   path      : its path in the store
    #   loose     : the number of loose files in it
    #   packed    : the number of members in its tars
    #   both      : loose files that are also in a tar, with the same size
    #               and modification time (to the second)
    #   late      : loose files that are not in a tar, or differ in size
    #               or time from the member (0 while the directory has no tar)
    #   tars      : the number of tar files with an index (D.tar, and
    #               D.tar.repack if repack left one); only these are read
    #   tar_bytes : their total size
    #   unindexed : the number of its tars that have no index that fits
    #               them (tarstore index makes one)
    #   retimed   : the number of its tars whose index records another
    #               time for them (copied without their time); they are
    #               read, and tarstore index gives the index their time
    #   hidden    : bytes that no reader gets: members hidden by a member of
    #               the same name in D.tar.repack (what repack
    #               would free), and files, in a tar or not, under a name
    #               that is a directory too (Store#locate)
    #   repacking : whether D.tar.repack is among its tars (a run of repack stopped)
    #   based     : whether D.tar is among its tars
    #   newest    : the latest time a loose file or directory of it was
    #               written (mtime or ctime), or nil
    #   next      : the commands advised for it, the one to run first first
    #               ("index", "seal", "repack",
    #               "prune"); empty if it needs nothing
    #   unreadable: [index path, why] of its tars without an index that fits
    #               whose index file is there but can not be read (counted in
    #               unindexed); tarstore index does not write over them
    #   left_over : paths in the store of the working files of tarstore
    #               (.tarstore-prune.*, .tarstore-unpack.*) found in its
    #               loose directory: left by a run that stopped, or in use
    #               by one running now
    #   name_problem: why the directory can not get a tar of the store,
    #               when it has files and no tar (a name that is too
    #               long), or nil;
    #               seal skips it, and it is not advised
    #
    # Contents are not read: "both" compares names, sizes and times only. Whether
    # a loose file may be removed is decided by comparing sha256, not here;
    # the advice is only advice, and each command decides for itself.
    #
    DirectoryStatus = Struct.new(:path, :loose, :packed, :both, :late, :tars, :tar_bytes, :unindexed,
                                 :retimed, :hidden, :repacking, :based, :newest, :next, :left_over,
                                 :unreadable, :name_problem)

    #
    # The working files of tarstore beside the tars of a directory D, left
    # by a run that stopped (or in use by one running now): the part of a
    # tar (.tarstore-part-D.tar) and the files under a working name that
    # ends with the name they are for (.tarstore-idx.PID.RANDOM.D.tar.idx).
    #
    def left_beside_tars (parts)
      parent = parts[0, parts.size - 1]
      found  = []
      parent_of(parts)[:names].each { |name|
        bytes = name.b
        next unless Names.left_over?(bytes)
        target = if bytes.start_with?(TarWriter::PART_PREFIX.b)
                   bytes.delete_prefix(TarWriter::PART_PREFIX.b)
                 elsif ( match = /\A\.tarstore-[a-z]+\.\d+\.[0-9a-f]+\.(.+)\z/n.match(bytes) )
                   match[1].delete_suffix(Index::SUFFIX.b)
                 end
        next if target.nil?
        stem, = Names.parse_tar_name(target)
        found << ( parent + [name] ).join("/") if stem == parts[-1].b
      }
      return found
    end
    private :left_beside_tars

    # [[path in the store, why], ...] of the directories the last status could not list
    def unlisted
      return @unlisted || []
    end

    # paths in the store of the indexes beside the tars whose tar is not there (the last status)
    def orphan_indexes
      return @orphan_indexes || []
    end

    #
    # The state of every directory at the depth of the store, in byte order
    # of their paths. The directories are listed afresh, not from the cache.
    # Those on the way that can not be listed are then in unlisted.
    #
    def status (now: Time.now)
      # a mistyped root is said as such, not as a store without depth
      TarStore.check_directory(@root)
      # it advises the commands that write: a setting they would stop on is said first
      @config.check_for_writing
      @config.depth_given(@depth)
      tar_directories = []
      @unlisted       = []
      @orphan_indexes = []
      @parent_seen    = nil
      Names.each_tar_directory(@root, @depth, unlisted: @unlisted, orphans: @orphan_indexes) { |parts, _tars, _directory, _unseen|
        tar_directories << status_of(parts)
      }
      advise(tar_directories, now)
      return tar_directories
    ensure
      @parent_seen = nil
    end

    private

    #
    # The parent of a directory, listed and its tars scanned once for all
    # the directories in it (they come one parent after another), not once
    # for each: else status would take a time that grows as the square of
    # the number of directories in one parent.
    #
    def parent_of (parts)
      parent = parts[0, parts.size - 1]
      if @parent_seen.nil? or @parent_seen[:parts] != parent
        table, unindexed = scan_tars(parent)
        @parent_seen = { :parts => parent, :table => table, :unindexed => unindexed,
                         :names => list_directory(parent) || [] }
      end
      return @parent_seen
    end

    #
    # The next steps of each directory. seal takes a directory with loose files
    # only, unless it is the last of its series (still being written) or
    # was written less than seal_after seconds ago, as seal itself decides.
    # A store without seal_after can not be sealed: seal is not advised, and
    # late files are left to repack.
    #
    def advise (tar_directories, now)
      last = Names.last_of_each_series(tar_directories.map { |status| status.path.b.split("/") },
                                        @config.series_depth.to_i)
      sealable     = ( not @config.seal_after.nil? )
      quiet_enough = proc { |status|
        status.newest.nil? or now - status.newest >= @config.seal_after
      }
      tar_directories.each { |status|
        parts  = status.path.b.split("/")
        advice = []
        # an index that can not be read is not made again by tarstore index
        advice << "index" if status.unindexed > status.unreadable.size
        if status.tars == 0
          # a name that is too long for the working names of its tars: seal skips it
          if status.loose > 0 and status.unindexed == 0
            status.name_problem = Names.tar_name_problem(parts[-1])
          end
          if sealable and status.unindexed == 0 and status.loose > 0 and
             not last.key?(parts) and quiet_enough.call(status) and
             status.name_problem.nil?
            advice << "seal"
          end
        elsif status.based
          advice << "repack" if status.repacking or status.late > 0
          advice << "prune" if status.both > 0
        elsif status.repacking
          # only D.tar.repack: a repack stopped after it removed D.tar, and goes on when it is run again
          advice << "repack"
        end
        status.next = advice
      }
      return tar_directories
    end

    def status_of (parts)
      seen      = parent_of(parts)
      tars      = seen[:table][parts[-1].b] || []
      mine      = seen[:unindexed].select { |name, _| Names.parse_tar_name(name)[0] == parts[-1].b }
      plain     = mine.size
      unreadable = mine.values.map { |path| Index.unreadable_for(path, index_dir: @index_dir) }.compact
      packed    = {}
      retimed   = 0
      hidden    = 0
      packed_times = {}
      loose_times  = {}
      # from D.tar up: a member of D.tar.repack hides one of the same name
      tars.reverse_each { |tar|
        entries = use_archive(tar) { |archive|
          retimed += 1 if archive.retimed?
          archive.entries
        }
        entries.each { |entry|
          next unless visible_member?(entry.name, parts.size - 1)
          hidden += packed[entry.name.b] unless packed[entry.name.b].nil?
          packed[entry.name.b] = entry.size
          packed_times[entry.name.b] = entry.mtime
        }
      }
      numbers = tars.map { |tar| Names.parse_tar_name(File.basename(tar))[1] }
      # the loose files as pack would take them
      loose  = {}
      newest = nil
      left_over = []
      begin
        tree = LooseTree.new(File.join(@root, *parts), @depth, parts.size)
        tree.files.each { |file|
          loose[file.name.b] = file.stat.size
          loose_times[file.name.b] = file.stat.mtime.to_i
        }
        times  = tree.files.map { |file| [file.stat.mtime, file.stat.ctime].max } +
                 tree.dirs.map { |dir| dir.stat.mtime }
        newest = times.max
        parent = parts[0, parts.size - 1]
        left_over = tree.left.select { |left| left.why == LooseTree::LEFT_OVER }
                             .map { |left| ( parent + [left.name] ).join("/") }
        # a directory that can not be listed: its files are not counted, and that is said
        tree.left.each { |left|
          next unless left.why == LooseTree::UNREADABLE
          ( @unlisted ||= [] ) << [( parent + [left.name] ).join("/"),
                                   "can not be listed: #{TarStore.message_of(left.error)}"]
        }
      rescue Errno::ENOENT, Errno::ENOTDIR
        # no loose directory: only its tars are left
      end
      left_over += left_beside_tars(parts)
      hidden += hidden_by_directories(packed, loose, tree)
      # the time too: a file rewritten with the same size (prune keeps it) is late, not one to prune
      both = loose.count { |name, size| packed[name] == size and packed_times[name] == loose_times[name] }
      late = ( tars.empty? ) ? 0 : loose.size - both
      return DirectoryStatus.new(parts.join("/"), loose.size, packed.size, both, late, tars.size,
                                 tars.map { |tar| File.size(tar) }.sum, plain, retimed, hidden,
                                 numbers.include?(Names::REPACK), numbers.include?(Names::BASE), newest, [],
                                 left_over, unreadable)
    end

    # the bytes of the files (in a tar or not) whose names are directories too
    def hidden_by_directories (packed, loose, tree)
      directories = Names.directories_above(packed.keys + loose.keys)
      tree.dirs.each { |dir| directories[dir.name.b] = true } unless tree.nil?
      # a loose file wins over the member of its name: the member is not counted twice
      bytes = loose.sum { |name, size| ( directories.key?(name) ) ? size : 0 }
      bytes += packed.sum { |name, size| ( directories.key?(name) and not loose.key?(name) ) ? size : 0 }
      return bytes
    end

  end

end
