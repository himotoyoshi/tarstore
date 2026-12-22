module TarStore

  #
  # The names a store gives a meaning to, and how a path is split. Every
  # part of tarstore asks here, so that all of them take the same file
  # for a tar, a working file or a plain file:
  #
  #   D.tar                   the tar of the directory D (and .tar.idx, .tar.list, .tar.par2)
  #   D.tar.repack            the new tar of D that repack is putting in the place of D.tar
  #   tarstore.yml, ...       the settings and working files, at every level
  #
  module Names

    RESERVED_NAMES   = ["tarstore.yml", TarStore::LOCK_NAME, ".tarstore.snapshot"].freeze
    RESERVED_START   = ".tarstore-"
    # parts of a member name that no path can reach
    UNREACHABLE      = ["", ".", ".."].map { |name| name.b }.freeze
    # with the recovery files that par2 makes for a tar (D.tar.par2, D.tar.vol00+01.par2)
    TAR_FILE_PATTERN = /\.tar(?:\.repack)?(?:\.idx|\.list|(?:\.vol\d+\+\d+)?\.par2)?\z/i
    # what repack adds to the name D.tar for the new tar it is putting in its place
    REPACK_SUFFIX    = ".repack"
    TAR_PATTERN      = /\A(.+?)\.tar(\.repack)?\z/
    # the numbers of the tars of a directory: D.tar, and D.tar.repack, which is looked up first
    BASE             = -1
    REPACK           = 1

    #
    # Splits a store path into its components. Returns nil for a path
    # that must not reach the file system: empty, absolute, or with an
    # empty, "." or ".." component.
    #
    def self.split_path (path)
      bytes = path.b
      if bytes.empty? or bytes.include?("\0")
        return nil
      end
      parts = bytes.split("/", -1)
      if parts.empty? or parts.any? { |part| part.empty? or part == "." or part == ".." }
        return nil
      end
      return parts.map { |part| TarStore.name_text(part) }
    end

    #
    # Every directory above the given names ("a/b/c" gives "a/b" and "a"),
    # as { bytes => true }. A name that is in it is a directory too, and the
    # rule of the store is that it is the directory.
    #
    def self.directories_above (names)
      above = {}
      names.each { |name|
        name  = name.b
        slash = name.rindex("/")
        until slash.nil?
          name = name[0, slash]
          break if above.key?(name)
          above[name] = true
          slash = name.rindex("/")
        end
      }
      return above
    end

    # the path of a name in a directory of the store ("" is the root), as bytes
    def self.join_path (directory, name)
      return ( directory.empty? ) ? name.b : directory.b + "/" + name.b
    end

    # [the directory ("" for the root), the name] of a path that is not the root, as bytes
    def self.split_last (path)
      bytes = path.b
      slash = bytes.rindex("/")
      if slash.nil?
        return "".b, bytes
      end
      return bytes[0, slash], bytes[( slash + 1 )..-1]
    end

    #
    # [directory name (bytes), number] of a tar file name, or nil if the name
    # is not that of a tar: 2025.tar gives ["2025", -1] (the tar of 2025),
    # 2025.tar.repack gives ["2025", 1] (the new tar that repack is putting
    # in its place). A name like 2025.1.tar is the tar of a directory 2025.1.
    # Every part of tarstore reads the number here, so that all of them put
    # the tars of a directory in the same order.
    #
    def self.parse_tar_name (name)
      # a tar being written (.tarstore-part-D.tar) is not a tar of the store yet
      if name.b.downcase.start_with?(RESERVED_START)
        return nil
      end
      match = TAR_PATTERN.match(name.b)
      if match.nil?
        return nil
      end
      return [match[1], ( match[2].nil? ) ? BASE : REPACK]
    end

    #
    # Why a directory of that name can not have a tar of the store, or nil:
    # its D.tar must read back as the tar of D.
    #
    def self.tar_name_problem (directory_name)
      directory, number = parse_tar_name(directory_name.b + ".tar")
      if directory.nil? or number != BASE
        return "no tar of the store can have its name"
      end
      # the working name of the tar repack writes (.tarstore-part-D.tar.repack) must fit in a name too
      if directory_name.b.bytesize > TAR_NAME_LIMIT
        return "its name is longer than #{TAR_NAME_LIMIT} bytes: the working names of its tars would not fit"
      end
      return nil
    end

    # the longest name of a directory that gets a tar: .tarstore-part-D.tar.repack fits in 255 bytes
    TAR_NAME_LIMIT = 229

    #
    # [number, path] of the tars of one directory in the order they are
    # looked up: D.tar.repack first, D.tar last.
    #
    def self.order_tars (list)
      return list.sort_by { |number, path| [-number, path.b] }
    end

    #
    # The tars among the names of a directory: { directory name (bytes) =>
    # [number, path] in the order of order_tars }. A tar is a file; a link
    # or a directory named like one is no tar (the store never reads it).
    # Every part of tarstore lists the tars of a directory here.
    #
    # A name that can not be looked at (lstat fails, other than for being
    # gone) is yielded with its error, for the caller to tell or to stop
    # on: taken as missing, it would let an older tar show through, or a
    # loose file be removed for a content no reader gets. Without a block
    # the error is raised. With name, only the tars of the directory of
    # that name are looked for.
    #
    def self.tars_in (directory, names, name: nil)
      tars = {}
      names.each { |entry|
        found, number = parse_tar_name(entry)
        next if found.nil?
        next unless name.nil? or found == name.b
        path = File.join(directory, entry)
        begin
          stat = File.lstat(path)
        rescue Errno::ENOENT, Errno::ENOTDIR
          next
        rescue SystemCallError => error
          raise unless block_given?
          yield(found, path, error)
          next
        end
        next unless stat.file?
        ( tars[found] ||= [] ) << [number, path]
      }
      tars.each_key { |key| tars[key] = order_tars(tars[key]) }
      return tars
    end

    #
    # Walks a store down to the level of its tars and yields each directory
    # there that is a directory on disk or has tars, in byte order of the
    # paths: its components, its tars ([number, path] in the order of
    # lookup, as tars_in gives them), the directory on disk (nil if only
    # tars are left), and [path, message] of names of its tars that could
    # not be looked at. Links are not followed. A directory that can not be
    # listed is added to unlisted ([path in the store, why]), so that the
    # run is not taken as complete. So is a directory with a tarstore.yml
    # of its own: a store inside the store, with its own lock and settings,
    # is not walked into (run the command on it). seal, prune, repack,
    # unpack and status all find the directories of a store here.
    # Given orphans, the indexes beside the tars whose tar is not there
    # are added to it (paths in the store): their files are read by no one.
    #
    def self.each_tar_directory (root, depth, parts = [], unlisted: [], orphans: nil, &block)
      directory = File.join(root, *parts)
      begin
        names = TarStore.children_of(directory).sort_by { |name| name.b }
      rescue SystemCallError => error
        unlisted << [( parts.empty? ) ? root : parts.join("/"), "can not be listed: #{TarStore.message_of(error)}"]
        return nil
      end
      level = parts.size + 1
      if level < depth
        names.each { |name|
          stat = TarStore.link_stat(File.join(directory, name))
          if stat and stat.directory? and not reserved_at?(name, level, depth)
            next if store_of_its_own?(root, parts + [name], unlisted)
            each_tar_directory(root, depth, parts + [name], unlisted: unlisted, orphans: orphans, &block)
          end
        }
        return nil
      end
      add_orphans(parts, names, orphans) unless orphans.nil?
      unseen = {}
      tars   = tars_in(directory, names) { |stem, path, error| ( unseen[stem] ||= [] ) << [path, TarStore.message_of(error)] }
      found  = {}
      ( tars.keys + unseen.keys ).each { |stem| found[stem] = nil }
      names.each { |name|
        next unless parse_tar_name(name).nil?
        path = File.join(directory, name)
        stat = TarStore.link_stat(path)
        if stat and stat.directory? and not reserved_at?(name, level, depth)
          next if store_of_its_own?(root, parts + [name], unlisted)
          found[name.b] = path
        end
      }
      found.keys.sort.each { |key|
        yield parts + [TarStore.name_text(key)], tars[key] || [], found[key], unseen[key] || []
      }
      return nil
    end

    # the indexes (D.tar.idx, D.tar.repack.idx) among names whose tar is not among them
    def self.add_orphans (parts, names, orphans)
      present = names.to_h { |name| [name.b, true] }
      suffix  = Index::SUFFIX.b
      names.each { |name|
        bytes = name.b
        next unless bytes.end_with?(suffix)
        tar = bytes.delete_suffix(suffix)
        next if parse_tar_name(tar).nil? or present.key?(tar)
        # the index of D.tar named just before the tar by a repack that stopped: repack goes on from it
        next if present.key?(tar + REPACK_SUFFIX.b)
        orphans << ( parts + [name] ).join("/")
      }
      return nil
    end

    # a directory with a tarstore.yml: added to unlisted, as it is not walked into
    def self.store_of_its_own? (root, parts, unlisted)
      begin
        if TarStore.link_stat(File.join(root, *parts, Config::FILE_NAME)).nil?
          return false
        end
      rescue SystemCallError
        # a directory that can not be entered: the walk into it says so
        return false
      end
      unlisted << [parts.join("/"), "a store of its own (it has #{Config::FILE_NAME}): " +
                                    "not looked into; run the command on it"]
      return true
    end

    #
    # The last directory of each series: { its components (bytes) => true }.
    # The first series_depth components of a path name its series; the
    # rest are compared component by component, in byte order ("2025"
    # comes before "2025-old", whatever follows them). seal leaves the
    # last one, as it is taken to be still written, and status does not
    # advise seal for it.
    #
    def self.last_of_each_series (all_parts, series_depth)
      last = {}
      all_parts.each { |parts|
        parts = parts.map { |part| part.b }
        key   = parts[0, series_depth]
        place = parts[series_depth..-1]
        last[key] = place if last[key].nil? or ( last[key] <=> place ) < 0
      }
      return last.map { |key, place| [key + place, true] }.to_h
    end

    #
    # The name of the new tar that repack writes for a directory, before
    # it gets the name D.tar: D.tar.repack. Readers look in it first.
    #
    def self.repack_name (directory)
      return directory + ".tar" + REPACK_SUFFIX
    end

    #
    # The names the store keeps for itself: the tar files (NAME.tar and
    # its .tar.idx, .tar.list and .tar.par2 files) and the working files and settings.
    # Letter case is ignored: on a file system that ignores it, 2025.TAR
    # would open 2025.tar.
    #
    def self.reserved? (name)
      return ( working_name?(name) or tar_file_name?(name) )
    end

    # the working files of tarstore (all named .tarstore-*) and its settings
    def self.working_name? (name)
      bytes = name.b.downcase
      return ( RESERVED_NAMES.include?(bytes) or bytes.start_with?(RESERVED_START) )
    end

    #
    # A working file of tarstore under a name of its own (.tarstore-prune.*,
    # .tarstore-unpack.*, ...): one that is still there after the run was
    # stopped, unless that run is still going.
    #
    def self.left_over? (name)
      return name.b.downcase.start_with?(RESERVED_START)
    end

    # NAME.tar, NAME.tar.idx, NAME.tar.list, NAME.tar.par2, NAME.tar.volN+N.par2
    def self.tar_file_name? (name)
      return name.b.match?(TAR_FILE_PATTERN)
    end

    #
    # Whether a name at a level of a store (1 is right under the root) is
    # one the store keeps for itself. The working files and settings are,
    # at every level. The tar files are only at the level of the tars,
    # depth; at other levels they are plain files that have nothing to do
    # with the store. Without a depth every level is that of the tars.
    #
    def self.reserved_at? (name, level, depth)
      if working_name?(name)
        return true
      end
      return ( tar_file_name?(name) and ( depth.nil? or level == depth ) )
    end

    #
    # True if any component is reserved at its level; the first component
    # is at level offset + 1. Such a path is not part of the store: pack
    # leaves it out, and it is not listed or read here, even from a tar
    # made before pack left such names out.
    #
    def self.reserved_parts? (parts, depth, offset = 0)
      parts.each_with_index { |part, index|
        if reserved_at?(part, offset + index + 1, depth)
          return true
        end
      }
      return false
    end

    #
    # Whether the store shows a member name of a tar whose members start
    # at level offset + 1: no part that no path can reach (split_path
    # refuses "", "." and ".."), and none the store keeps for itself.
    # Every part of tarstore that lists, counts or copies members asks
    # here, so that what is listed is what can be read.
    #
    def self.visible_member? (name, depth, offset = 0)
      parts = name.b.split("/", -1)
      if parts.any? { |part| UNREACHABLE.include?(part) }
        return false
      end
      return ( not reserved_parts?(parts, depth, offset) )
    end

  end

end
