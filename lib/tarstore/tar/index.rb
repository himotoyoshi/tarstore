require "fileutils"

module TarStore

  #
  # The index of one tar file: a text file with a table of directories,
  # then one line per member, sorted by member name.
  #
  #   #tarstore-index 2
  #   #tar-size 10240
  #   #tar-mtime 1767225600
  #   #directory-bytes 25
  #   #directories 2
  #   PARENT <tab> NAME <tab> START <tab> BYTES
  #   #entries 2
  #   NAME <tab> OFFSET <tab> SIZE <tab> MTIME <tab> SHA256-or-"-"
  #
  # SHA256 is 64 lower-case hex digits. A field added later to a directory
  # line or a member line comes after these, and a reader passes over it.
  #
  # The table has a line for every directory that holds a member, at any
  # depth, sorted by parent and then by name (raw bytes). PARENT is the
  # directory above it ("" at the top, else ending with "/"). START and
  # BYTES give the lines of the members under it, counted from the first
  # member line. directory-bytes is the size of the table lines. So one
  # level of the tree is read without going through the levels below it.
  #
  # The head is "#KEY VALUE" lines, from "#tarstore-index" (the first) to
  # "#directories" (the last), and fits in the first 4096 bytes. A reader
  # takes the keys it knows and passes over the others: a key added later
  # does not make an older tarstore refuse the index. The version changes
  # only when an older tarstore could not read the index right; an index
  # of a later version is left alone (NewerIndexError), never made again.
  #
  # The file is never loaded as a whole. Lookups bisect it with pread.
  #
  class Index

    VERSION      = 2
    # the keys of the head that must be there, before "#directories"
    HEAD_KEYS    = ["tar-size", "tar-mtime", "directory-bytes"].freeze
    # the keys of the head this version reads (their values are integers)
    KNOWN_HEAD   = ["tarstore-index", "directories", *HEAD_KEYS].freeze
    CHUNK_SIZE   = 65536
    LINE_GUESS   = 4096
    SUFFIX       = ".idx"
    SAMPLES      = 8
    PAX_BLOCKS   = 4
    FIT_MEMORY   = 4096

    # the types of member whose content an index line can point at
    CONTENT_TYPES = ["0", "\0", "7", "1"].freeze

    ESCAPE   = { "\\" => "\\\\", "\t" => "\\t", "\n" => "\\n" }.freeze
    UNESCAPE = ESCAPE.invert.freeze

    #
    # Where the index of a tar file may be: beside the tar, then under the
    # index directory. The index_dir of a store (Config::StoreIndexDir)
    # holds the path of the tar under the root of the store; another
    # directory of indexes is a mirror of the absolute path of the tar.
    #
    def self.candidates (tar_path, index_dir: nil)
      return places(tar_path, [index_dir])
    end

    # beside the tar, then under each directory of indexes given (nil and "" are none)
    def self.places (tar_path, index_dirs)
      list = [tar_path + SUFFIX]
      index_dirs.each { |index_dir|
        next if index_dir.nil? or index_dir.empty?
        list << File.join(TarStore.name_text(index_dir), place_under(index_dir, tar_path) + SUFFIX)
      }
      return list.uniq
    end

    #
    # The name of the tar in a directory of indexes: from the real path of
    # its directory, so that a tar reached through a link to a directory
    # has the same index as when it is reached by its own path.
    #
    def self.place_under (index_dir, tar_path)
      full = TarStore.real_place(tar_path)
      if index_dir.respond_to?(:root)
        root = index_dir.real_root
        if full.start_with?(root + "/")
          return full[root.size..-1]
        end
      end
      return full
    end

    #
    # Removes the index files at the places (a link or anything else there
    # is left), each directory written out after it. A file that can not be
    # removed raises, or with quiet is left. Returns the places removed.
    #
    def self.remove_at (places, quiet: false)
      removed = []
      places.each { |place|
        stat = TarStore.link_stat(place)
        next unless stat and stat.file?
        if quiet
          next unless TarStore.remove_quietly(place)
        else
          File.unlink(place)
          TarStore.reached("index removed", place)
        end
        TarStore.sync_directory(File.dirname(place))
        removed << place
      }
      return removed
    end

    def self.escape (name)
      return name.b.gsub(/[\\\t\n]/, ESCAPE)
    end

    def self.unescape (text)
      unless text.include?("\\")
        return text
      end
      return text.gsub(/\\[\\tn]/, UNESCAPE)
    end

    def self.format_line (entry)
      return "#{escape(entry.name)}\t#{entry.offset}\t#{entry.size}\t#{entry.mtime}\t#{entry.sha256 || "-"}\n"
    end

    # format_line(entry).bytesize, without making the line: an escape adds one byte
    def self.line_size (entry)
      name = entry.name.b
      return name.bytesize + name.count("\\\\\t\n") + entry.offset.to_s.bytesize + entry.size.to_s.bytesize +
             entry.mtime.to_s.bytesize + ( entry.sha256 || "-" ).bytesize + 5
    end

    # a field added later to a line comes after these: a reader passes over it
    def self.parse_line (line)
      fields = line.split("\t", -1)
      unless fields.size >= 5 and ( fields[4] == "-" or fields[4].match?(/\A\h{64}\z/) ) and
             not fields[4].match?(/[A-F]/)
        raise FormatError, "invalid index line"
      end
      begin
        return Entry.new(TarStore.name_text(unescape(fields[0])),
                         Integer(fields[1], 10), Integer(fields[2], 10), Integer(fields[3], 10),
                         ( fields[4] == "-" ) ? nil : fields[4])
      rescue ArgumentError
        raise FormatError, "invalid index line"
      end
    end

    #
    # The lines of the table of directories for entries sorted by name.
    # The member lines under a directory follow one another, because
    # every name that starts with it sorts together.
    #
    def self.directory_table (sorted)
      return directory_table_of(sorted.lazy.map { |entry| [entry.name.b, line_size(entry)] })
    end

    #
    # The same, from [name (bytes), size of its member line with the
    # newline] of each member line, in the order of the lines. Verify gives
    # the sizes of the lines as they are in the file.
    #
    def self.directory_table_of (names_and_sizes)
      ranges   = {}
      position = 0
      names_and_sizes.each { |name, length|
        slash = name.index("/")
        until slash.nil?
          directory = name[0..slash]
          range     = ranges[directory]
          if range.nil?
            ranges[directory] = [position, position + length]
          else
            range[1] = position + length
          end
          slash = name.index("/", slash + 1)
        end
        position += length
      }
      rows = ranges.map { |directory, ( start, stop )|
        parent, name = split_directory(directory)
        [parent, name, start, stop - start]
      }
      rows.sort_by! { |parent, name, _, _| [parent, name] }
      return rows.map { |parent, name, start, bytes| "#{escape(parent)}\t#{escape(name)}\t#{start}\t#{bytes}\n" }
    end

    # [the directory above, the name] of a directory given as "a/b/": ["a/", "b"]
    def self.split_directory (directory)
      body  = directory.b.chomp("/")
      slash = body.rindex("/")
      if slash.nil?
        return ["".b, body]
      end
      return [body[0..slash], body[( slash + 1 )..-1]]
    end

    #
    # Writes an index. The file appears under its final name only when it
    # is complete. With owner_from (its tar), the index gets the owner of
    # the tar when written by root. With mode, the index gets that mode
    # whatever the umask (snapshot: no more readable than the directory the
    # tar was made of).
    #
    # The temporary file is made as TarStore.make_temporary makes it.
    #
    def self.write (path, entries, tar_size, tar_mtime, owner_from: nil, mode: nil)
      temporary = prepare(path, entries, tar_size, tar_mtime, owner_from: owner_from, mode: mode)
      return TarStore.rename_temporary(temporary, path)
    end

    #
    # Writes an index under a name of its own beside path, written out
    # (fsync), without giving it its name: Prepared#commit does that, at
    # once, when the time comes (after the tar has its name). Returns the
    # temporary name.
    #
    def self.prepare (path, entries, tar_size, tar_mtime, owner_from: nil, mode: nil)
      sorted = entries.sort_by { |entry| entry.name.b }
      table  = directory_table(sorted)
      return TarStore.make_temporary(path, "idx") { |file|
        file.write("#tarstore-index #{VERSION}\n")
        file.write("#tar-size #{tar_size}\n")
        file.write("#tar-mtime #{tar_mtime}\n")
        file.write("#directory-bytes #{table.sum { |line| line.bytesize }}\n")
        file.write("#directories #{table.size}\n")
        table.each { |line| file.write(line) }
        file.write("#entries #{sorted.size}\n")
        sorted.each { |entry| file.write(format_line(entry)) }
        TarStore.adopt_owner(file, owner_from) unless owner_from.nil?
        file.chmod(mode) unless mode.nil?
        file.fsync
      }
    end

    #
    # An index written under a name of its own, waiting for its name.
    #
    #   temporary : where it is now
    #   path      : the name it gets
    #
    Prepared = Struct.new(:temporary, :path) do

      # gives the index its name (a rename); the path, or nil if the rename failed
      def commit (sync: true)
        begin
          return TarStore.rename_temporary(temporary, path, sync: sync)
        rescue SystemCallError => error
          Index.not_written_at(path, error)
          return nil
        end
      end

      # the index is not wanted after all
      def discard
        TarStore.remove_quietly(temporary)
        return nil
      end

    end

    #
    # As write_somewhere, but without giving the index its name: a
    # Prepared, or nil if no place is writable.
    #
    def self.prepare_somewhere (tar_path, entries, tar_size, tar_mtime, index_dir: nil, owner_from: tar_path,
                                mode: nil)
      return in_first_writable(tar_path, index_dir) { |candidate|
        Prepared.new(prepare(candidate, entries, tar_size, tar_mtime, owner_from: owner_from, mode: mode), candidate)
      }
    end

    #
    # Writes the index of a tar file to the first candidate place that
    # accepts it. Returns the path, or nil if no place is writable.
    #
    # owner_from is the file whose owner the index gets when run as root
    # (the tar; the part, when the index is written before the tar has its
    # name, to be named right after it); mode its mode (nil: 0644 less the umask).
    #
    def self.write_somewhere (tar_path, entries, tar_size, tar_mtime, index_dir: nil, owner_from: tar_path,
                              mode: nil)
      return in_first_writable(tar_path, index_dir) { |candidate|
        write(candidate, entries, tar_size, tar_mtime, owner_from: owner_from, mode: mode)
      }
    end

    #
    # Yields the candidate places of the index of a tar in turn, its
    # directory made, until the block writes there: what the block gave,
    # or nil if no place is writable.
    #
    def self.in_first_writable (tar_path, index_dir)
      failures = []
      Thread.current[:tarstore_index_not_written] = failures
      candidates(tar_path, index_dir: index_dir).each { |candidate|
        begin
          made   = make_directories(File.dirname(candidate))
          result = yield candidate
          # a directory made here is kept only once the directory above it is written out
          made.each { |directory| TarStore.sync_directory(File.dirname(directory)) }
          failures.clear
          return result
        rescue SystemCallError => error
          # the message names the path
          failures << TarStore.message_of(error)
          next
        end
      }
      return nil
    end

    # records why the index at path could not be written (see why_not_written)
    def self.not_written_at (path, error)
      Thread.current[:tarstore_index_not_written] = [TarStore.message_of(error)]
      return nil
    end

    #
    # Why the last index written somewhere in this thread (write_somewhere,
    # prepare_somewhere) found no place: each place tried and its error,
    # as one text; nil if it was written, or no place was tried.
    #
    def self.why_not_written
      failures = Thread.current[:tarstore_index_not_written]
      return ( failures.nil? or failures.empty? ) ? nil : failures.join("; ")
    end

    def self.forget_why_not_written
      Thread.current[:tarstore_index_not_written] = nil
      return nil
    end

    # "no place to write the index", with why_not_written
    def self.no_place_text
      why = why_not_written
      return ( why.nil? ) ? "no place to write the index" : "no place to write the index (#{why})"
    end

    # makes a directory and those above it that are missing; the ones made, the deepest first
    def self.make_directories (directory)
      missing = []
      path    = directory
      until File.directory?(path)
        missing << path
        upper = File.dirname(path)
        break if upper == path
        path = upper
      end
      FileUtils.mkdir_p(directory)
      return missing
    end

    # opens an index file; with a block, it is closed when the block returns
    def self.open (path)
      index = new(path)
      unless block_given?
        return index
      end
      begin
        return yield(index)
      ensure
        index.close
      end
    end

    #
    # Sets the sha256 of every entry from the content in the tar open as
    # file. A content that several entries point at (hard links) is read
    # once, and the contents are read in the order they lie in the tar.
    #
    def self.fill_digests (file, entries)
      digests = {}
      entries.sort_by { |entry| entry.offset }.each { |entry|
        place        = [entry.offset, entry.size]
        entry.sha256 = ( digests[place] ||= TarStore.sha256_of(file, entry.offset, entry.size) )
      }
      return entries
    end

    #
    #   path       : the tar
    #   index_path : the index written, or nil if it was not
    #   entries    : what the walk through the tar found
    #   filled     : how many of them got their sha256 from an old index
    #   warnings   : what the walk left out
    #   refused    : why no index was written for the tar, or nil
    #
    Rebuilt = Struct.new(:path, :index_path, :entries, :filled, :warnings, :refused)

    #
    # Builds the index of a tar from the tar itself, and writes it to the
    # first place that takes it (write_somewhere). The sha256 of a member
    # is kept when an old index was made for a tar of the same size and
    # has the member with the same name, place, size and time. The time
    # of the tar is not asked for: a tar copied without its time keeps its
    # sha256 values, and its index gets the time of the tar again.
    #
    # A tar that does not end as a tar should (Scanner::END_PROBLEMS) gets
    # none: the store would read it as whole, with the lost files simply
    # not there. Without an index it shows as one file, which tells.
    #
    # The directory of indexes is that of the store above the tar, if its
    # tarstore.yml names one (Config.index_dir_for), as for every other
    # entry; else index_dir.
    #
    def self.rebuild (tar_path, index_dir: nil)
      index_dir = Config.index_dir_to_write(tar_path, index_dir)
      return TarStore.with_store_lock_above(tar_path) { rebuild_unlocked(tar_path, index_dir) }
    end

    def self.rebuild_unlocked (tar_path, index_dir)
      # read before anything: an index that can not be carried over stops it
      known, names = read_old_indexes(tar_path, index_dir)
      File.open(tar_path, "rb") { |file|
        stat = file.stat
        scan = Scanner.scan(file)
        unless scan.end_problem.nil?
          return Rebuilt.new(tar_path, nil, scan.entries, 0, scan.warnings,
                             "the tar does not end as a tar should (#{scan.end_problem}): see tarstore verify")
        end
        # members the old index lists that the tar does not hold now: the tar lost them
        # (cut, or ending in zeros) or is another tar; an index made now would forget them
        found = {}
        scan.entries.each { |entry| found[entry.name.b] = true }
        lost = names.keys.reject { |name| found[name] }
        unless lost.empty?
          shown = lost.sort.first(3).map { |name| TarStore.name_text(name) }.join(", ")
          shown += ", ..." if lost.size > 3
          return Rebuilt.new(tar_path, nil, scan.entries, 0, scan.warnings,
                             "the index lists #{TarStore.count_of(lost.size, "member")} that the tar does not hold (#{shown}): " +
                             "the index is kept: #{Verifier::LOST_MEMBERS_ADVICE}")
        end
        filled = 0
        scan.entries.each { |entry|
          entry.sha256 = known[[entry.name.b, entry.offset, entry.size, entry.mtime]]
          filled += 1 unless entry.sha256.nil?
        }
        # not for another tar given the name meanwhile
        unless TarStore.same_file?(tar_path, stat, follow_links: true)
          raise Error, "another file has the name of the tar now: no index written"
        end
        written = write_somewhere(tar_path, scan.entries, stat.size, stat.mtime.to_i, index_dir: index_dir)
        return Rebuilt.new(tar_path, written, scan.entries, filled, scan.warnings, nil)
      }
    end

    #
    # What the indexes there are for a tar hold, to be carried over:
    # [{ [name, offset, size, mtime] => sha256 }, { name => true }]. The
    # size and time of the tar are not asked for: a member line keeps its
    # sha256 only where name, place, size and time all agree, which a
    # changed tar does not take from a line by chance.
    #
    # An index that is there but can not be read (its head is damaged, or
    # this user may not read it), or one of a later version, raises Error:
    # making the index again would lose the sha256 in it. A line that can
    # not be read is passed over.
    #
    def self.read_old_indexes (tar_path, index_dir)
      known = {}
      names = {}
      candidates(tar_path, index_dir: index_dir).each { |candidate|
        stat = TarStore.link_stat(candidate)
        next if stat.nil?
        # a reader follows a link there: what it leads to is not to be written over unread
        if stat.symlink?
          raise Error, "#{candidate} is a symbolic link: it is not written over; " +
                       "put a copy of the file it leads to in its place first"
        end
        next unless stat.file?
        begin
          Index.open(candidate) { |index| collect_sha256(index, known, names) }
        rescue NewerIndexError
          raise
        rescue FormatError, SystemCallError => error
          raise Error, "#{candidate} can not be read (#{TarStore.message_of(error)}): " +
                       "it is not written over, as the hashes in it would be lost; " +
                       "move it away to make the index again without them"
        end
      }
      left_over_indexes(tar_path, index_dir).each { |left|
        begin
          Index.open(left) { |index| collect_sha256(index, known, {}) }
        rescue FormatError, SystemCallError
          # a part written before a stop, or not read: nothing of it is used
        end
      }
      return known, names
    end

    # the sha256 of the lines of an index that can be read, by name, offset, size and time; and the names
    def self.collect_sha256 (index, known, names)
      index.each(bad: proc { }) { |entry|
        known[[entry.name.b, entry.offset, entry.size, entry.mtime]] ||= entry.sha256
        names[entry.name.b] = true
      }
      return nil
    end

    #
    # Indexes of the tar left under their working name
    # (.tarstore-idx.PID.RANDOM.NAME.idx) by a run that was stopped while
    # it wrote or named the index. They hold the sha256 of what was
    # read when the tar was written: rebuild takes them where name, place,
    # size and time agree, as from an old index. They are left as they are.
    #
    def self.left_over_indexes (tar_path, index_dir)
      found = []
      candidates(tar_path, index_dir: index_dir).each { |candidate|
        place  = File.dirname(candidate)
        suffix = "." + File.basename(candidate).b
        start  = Names::RESERVED_START.b + "idx."
        begin
          names = TarStore.children_of(place)
        rescue SystemCallError
          next
        end
        # exactly .tarstore-idx.PID.RANDOM.NAME: the left-over of 5.1.tar also ends with .1.tar.idx
        exact = /\A#{Regexp.escape(start)}\d+\.\h+#{Regexp.escape(suffix)}\z/n
        names.each { |name|
          next unless name.b =~ exact
          path = File.join(place, name)
          stat = TarStore.link_stat(path)
          found << path if stat and stat.file?
        }
      }
      return found
    end

    #
    # Why a tar has no index that fits it, with what to do: an index that
    # is there but can not be read is not one to make again (rebuild does
    # not write over it). With no directory of indexes given, the index
    # may be in one that was not named: a new index beside the tar would
    # then take the place of the one made when the files were packed.
    #
    def self.no_index_text (tar_path, index_dir: nil)
      unreadable = unreadable_for(tar_path, index_dir: index_dir)
      if unreadable.nil?
        text = "#{tar_path} has no index: make one with tarstore index"
        if index_dir.nil? or ( index_dir.respond_to?(:empty?) and index_dir.empty? )
          text += " (or give --index-dir, if the indexes are in an index directory)"
        end
        return text
      end
      return "the index of #{tar_path} can not be read (#{unreadable[1]}): see tarstore verify"
    end

    #
    # An index file of the tar (in the places of candidates) that is there
    # but can not be read: [its path, why], or nil. Such a tar has no index
    # that fits it, though it is not one without an index: tarstore index
    # does not write over it (rebuild).
    #
    def self.unreadable_for (tar_path, index_dir: nil)
      candidates(tar_path, index_dir: index_dir).each { |candidate|
        stat = TarStore.link_stat(candidate)
        next unless stat and stat.file?
        begin
          new(candidate).close
        rescue FormatError, SystemCallError => error
          return [candidate, TarStore.message_of(error)]
        end
      }
      return nil
    end

    #
    # The index of a tar that fits it (see fits?), opened; nil if there is
    # none. The places are tried in the order of candidates: beside the
    # tar, then the index directory. The tar is read only when an index
    # records another time for it; give it open as file if it is at hand.
    #
    def self.open_for (tar_path, stat, index_dir: nil, file: nil)
      candidates(tar_path, index_dir: index_dir).each { |candidate|
        next unless File.file?(candidate)
        begin
          index = new(candidate)
        rescue FormatError, SystemCallError
          next
        end
        if index.fits_tar_at?(tar_path, stat, file)
          return index
        end
        index.close
      }
      return nil
    end

    #
    # true if the index at path can be read and records the size of the
    # tar of that lstat (and, with time, its time). Only the head of the
    # index is compared; exists_for? also looks into the tar.
    #
    def self.records? (path, stat, time: true)
      begin
        return Index.open(path) { |index|
          index.tar_size == stat.size and ( not time or index.tar_mtime == stat.mtime.to_i )
        }
      rescue FormatError, SystemCallError
        return false
      end
    end

    # true if a tar has an index that fits it; the same places as open_for
    def self.exists_for? (tar_path, stat, index_dir: nil, file: nil)
      index = open_for(tar_path, stat, index_dir: index_dir, file: file)
      if index.nil?
        return false
      end
      index.close
      return true
    end

    #
    # true if the tar open as file has, just before the content an entry
    # points at, the header of a file of the same size (and, with time,
    # of the same time). A pax header just before that header is read
    # too: what it gives (a fraction of a second dropped, a size or time
    # too large for the header) is what the index has, not the header.
    #
    # The name is compared too, so that an index of another tar with the
    # same places is not taken: the name in the pax header, else the name
    # in the header (a GNU long name is kept before the header, and the
    # header holds only its first 100 bytes: those must agree). A hard
    # link points at the content of its target, under the header of the
    # target: there the name of the header must be one the index has at
    # the same place (index, if given; without it the name is not
    # compared).
    #
    def self.header_agrees? (file, entry, time: true, index: nil)
      found = member_at(file, entry.offset)
      if found.nil? or found[0] != entry.size
        return false
      end
      if time and found[1] != entry.mtime
        return false
      end
      return ( index.nil? or name_agrees?(entry, found[2], found[3], index) )
    end

    # whether the name the tar gives the content at the place of entry is that of entry, or of
    # another entry of the index at the same place (entry is a hard link to it)
    def self.name_agrees? (entry, name, long, index)
      if name.nil?
        return true
      end
      name = name.b
      name = name[2..-1] while name.start_with?("./")
      name = name.sub(/\A\/+/n, "")
      wanted = entry.name.b
      if name == wanted or ( long and wanted.start_with?(name) )
        return true
      end
      other = index.find(name)
      return ( not other.nil? and other.offset == entry.offset and other.size == entry.size )
    end

    #
    # [size, time, name, whether the name may be cut short] that a tar gives the content at offset, or nil if there
    # is no sound header of a file just before it.
    #
    def self.member_at (file, offset)
      header_at = offset - Header::BLOCK_SIZE
      if header_at < 0
        return nil
      end
      start = [header_at - ( PAX_BLOCKS + 1 ) * Header::BLOCK_SIZE, 0].max
      begin
        data   = file.pread(offset - start, start)
        header = Header.parse(data.byteslice(header_at - start, Header::BLOCK_SIZE).to_s, header_at)
      rescue Error, EOFError, SystemCallError
        return nil
      end
      unless CONTENT_TYPES.include?(header.typeflag)
        return nil
      end
      pax = pax_before(data, start, header_at)
      # a name that fills the field may be the start of a GNU long name
      long = ( header.name.bytesize >= 99 )
      if pax.nil?
        return [header.size, header.mtime, header.full_name, long]
      end
      begin
        given = pax["path"]
        given = header.full_name if given.nil? or given.empty?
        return [Scanner.pax_size(pax, header), Scanner.pax_mtime(pax, header), given, long]
      rescue Error
        return nil
      end
    end

    #
    # The records of a pax header that ends just at header_at, or nil.
    # It is looked for over the PAX_BLOCKS blocks before; a longer one is
    # not found, and the member then does not agree (the safe side).
    #
    def self.pax_before (data, start, header_at)
      1.upto(PAX_BLOCKS) { |blocks|
        at = header_at - ( blocks + 1 ) * Header::BLOCK_SIZE
        break if at < start
        begin
          header = Header.parse(data.byteslice(at - start, Header::BLOCK_SIZE), at)
        rescue Error
          next
        end
        unless header.typeflag == "x" and
               Header.padded(header.size) == blocks * Header::BLOCK_SIZE
          next
        end
        begin
          return Scanner.parse_pax(data.byteslice(at - start + Header::BLOCK_SIZE, header.size), at)
        rescue Error
          return nil
        end
      }
      return nil
    end

    private_class_method :member_at, :pax_before, :name_agrees?, :read_old_indexes, :collect_sha256, :rebuild_unlocked, :in_first_writable

    #
    # Whether an index fits a tar, when that had to be read from the tar,
    # is remembered: a copy that keeps another time would otherwise be
    # read again at every listing. The key holds the identity, size and
    # time of both files, so a new index or a new tar is looked at anew.
    #
    @fit_memory = {}
    @fit_lock   = Mutex.new

    def self.remembered_fit (key)
      @fit_lock.synchronize {
        return @fit_memory[key]
      }
    end

    def self.remember_fit (key, verdict)
      @fit_lock.synchronize {
        @fit_memory.clear if @fit_memory.size >= FIT_MEMORY
        @fit_memory[key] = verdict
      }
      return verdict
    end

    def self.forget_fits
      @fit_lock.synchronize {
        @fit_memory.clear
      }
      return nil
    end

    attr_reader :path, :tar_size, :tar_mtime, :count, :directory_count

    def initialize (path)
      @path = path
      @file    = File.open(path, "rb")
      @stat    = @file.stat
      @size    = @stat.size
      @retimed = false
      begin
        read_header
      rescue
        @file.close
        raise
      end
    end

    def close
      @file.close unless @file.closed?
      return nil
    end

    #
    # true if the index fits a tar (its stat, and the tar open as file).
    #
    #   1. the size of the tar must agree
    #   2. if the time agrees too, it fits; nothing is read
    #   3. if only the time differs (the tar was copied without its time),
    #      a few lines spread over the index are looked at in the tar
    #      (header_agrees?); it fits if there are some and all agree
    #
    def fits? (file, stat)
      verdict = verdict_without_reading(stat)
      if verdict.nil?
        verdict = remember_verdict(stat, self.agrees_with_tar?(file))
      end
      return verdict
    end

    #
    # fits?, with the tar given by its path. It is opened only if it must
    # be read, and must then be the file that stat describes.
    #
    def fits_tar_at? (tar_path, stat, file = nil)
      unless file.nil?
        return self.fits?(file, stat)
      end
      verdict = verdict_without_reading(stat)
      unless verdict.nil?
        return verdict
      end
      agrees = false
      begin
        File.open(tar_path, "rb") { |opened|
          found  = opened.stat
          agrees = ( found.dev == stat.dev and found.ino == stat.ino and self.agrees_with_tar?(opened) )
        }
      rescue SystemCallError
        return false
      end
      return remember_verdict(stat, agrees)
    end

    #
    # true if the index fitted its tar only by reading the tar (rule 3 of
    # fits?): it was made for another time of the tar. Reads through such
    # an index check the header of every member they read.
    #
    def retimed?
      return @retimed
    end

    # true if the lines sampled from the index agree with the headers in the tar
    def agrees_with_tar? (file)
      begin
        list = self.sample(SAMPLES)
      rescue FormatError
        return false
      end
      if list.empty?
        return false
      end
      return list.all? { |entry| Index.header_agrees?(file, entry, index: self) }
    end

    #
    # Up to count entries spread evenly over the file: the first line, and
    # the lines that begin after evenly spaced places. Read with a few
    # small reads, not through the whole index.
    #
    def sample (count)
      found = {}
      first = line_at(@data_start)
      unless first.nil? or first[0].empty?
        found[@data_start] = first[0]
      end
      span = @size - @data_start
      1.upto(count - 1) { |k|
        line = line_after(@data_start + span * k / count)
        break if line.nil?
        found[line[1]] = line[0] unless line[0].empty?
      }
      return found.keys.sort.map { |position| parse(found[position]) }
    end

    # the entry of that name, or nil
    def find (name)
      target         = name.b
      position, line = search(target)
      if line.nil?
        found = line_at(position)
        line  = found[0] unless found.nil?
      end
      if line.nil? or key_of(line) != target
        return nil
      end
      return parse(line)
    end

    #
    # Yields the entries in name order. With a prefix, only the entries
    # whose name starts with it; only that part of the file is read.
    # With from, the entries before that name are skipped.
    #
    # A line that can not be read raises FormatError; with bad, it is
    # given to bad (the FormatError) instead, and the others are read on.
    #
    def each (prefix = nil, from = nil, bad: nil)
      unless block_given?
        return enum_for(:each, prefix, from, bad: bad)
      end
      scan_lines(prefix, from) { |_name, line|
        begin
          entry = parse(line)
        rescue FormatError => error
          raise if bad.nil?
          bad.call(error)
          next
        end
        yield entry
      }
      return self
    end

    #
    # One level of the tree under a directory prefix ("" for the top,
    # otherwise ending with "/"): [names of the subdirectories, entries of
    # the files right under it], each in name order. The subdirectories
    # come from the table of directories; of the member lines, only those
    # between the ranges of the subdirectories are read.
    #
    def children (prefix)
      prefix = prefix.b
      range  = directory_range(prefix)
      if range.nil?
        return [], []
      end
      subdirectories = child_directories(prefix)
      files    = []
      position = range[0]
      gaps     = []
      stop     = range[0] + range[1]
      subdirectories.sort_by { |_name, start, _bytes| start }.each { |_name, start, bytes|
        if start < position or start + bytes > stop
          raise FormatError, "the table of directories does not agree with the members: #{@path}"
        end
        gaps << [position, start]
        position = start + bytes
      }
      gaps << [position, stop]
      gaps.each { |from, to|
        each_line_between(@data_start + from, @data_start + to) { |line|
          entry = parse(line)
          name  = entry.name.b
          unless name.start_with?(prefix) and not name.index("/", prefix.bytesize)
            raise FormatError, "the table of directories does not agree with the members: #{@path}"
          end
          files << entry
        }
      }
      return subdirectories.map { |name, _start, _bytes| TarStore.name_text(name) }, files
    end

    #
    # [name (bytes), size of the line with its newline] of each member line,
    # in the order of the file. A last line without its newline counts as
    # if it had one: verify reports that on its own (last_line_complete?).
    #
    def each_line_size
      unless block_given?
        return enum_for(:each_line_size)
      end
      scan_lines(nil, nil) { |name, line| yield name, line.bytesize + 1 }
      return self
    end

    # false if the last member line has no newline (the file was cut)
    def last_line_complete?
      return ( @data_start >= @size or read_range(@size - 1, 1) == "\n" )
    end

    # the lines of the table of directories, as in the file (verify compares them)
    def directory_lines
      # the fields this version knows: those a later tarstore adds after them are passed over
      return read_range(@directory_start, @directory_end - @directory_start).lines.map { |line|
        fields = line.chomp("\n").split("\t", -1)
        ( fields.size > 4 ) ? fields[0, 4].join("\t") + "\n" : line
      }
    end

    # true if some member is under the directory prefix (ending with "/"; "" for the top)
    def directory? (prefix)
      return ( not directory_range(prefix.b).nil? )
    end

    private

    #
    # [start, bytes] of the member lines under a directory prefix, counted
    # from the first member line; nil if no member is under it.
    #
    def directory_range (prefix)
      if prefix.empty?
        return ( @count > 0 ) ? [0, @size - @data_start] : nil
      end
      unless prefix.end_with?("/")
        return nil
      end
      target         = Index.split_directory(prefix)
      position, line = search_directories(target)
      if line.nil? and position < @directory_end
        found = line_at(position)
        line  = found[0] unless found.nil?
      end
      if line.nil?
        return nil
      end
      parent, name, start, bytes = parse_directory(line)
      unless parent == target[0] and name == target[1]
        return nil
      end
      return [start, bytes]
    end

    # [[name, start, bytes], ...] of the directories right under prefix, in name order
    def child_directories (prefix)
      found = []
      position, _line = search_directories([prefix, "".b])
      each_line_between(position, @directory_end) { |line|
        parent, name, start, bytes = parse_directory(line)
        break unless parent == prefix
        found << [name, start, bytes]
      }
      return found
    end

    # Index.parse_line, with the path of the index in its error, as in the others here
    def parse (line)
      begin
        return Index.parse_line(line)
      rescue FormatError => error
        raise error.exception("#{error.message}: #{@path}")
      end
    end

    def parse_directory (line)
      fields = line.split("\t", -1)
      unless fields.size >= 4
        raise FormatError, "invalid directory line: #{@path}"
      end
      begin
        start = Integer(fields[2], 10)
        bytes = Integer(fields[3], 10)
      rescue ArgumentError
        raise FormatError, "invalid directory line: #{@path}"
      end
      if start < 0 or bytes <= 0 or start + bytes > @size - @data_start
        raise FormatError, "invalid directory line: #{@path}"
      end
      return Index.unescape(fields[0]), Index.unescape(fields[1]), start, bytes
    end

    def directory_key (line)
      fields = line.split("\t", 3)
      return [Index.unescape(fields[0]), Index.unescape(fields[1].to_s)]
    end

    #
    # Yields the lines between two line starts, read CHUNK_SIZE at a time.
    # The range must end with a whole line.
    #
    def each_line_between (from, to)
      position = from
      rest     = "".b
      while position < to
        chunk     = read_range(position, [CHUNK_SIZE, to - position].min)
        position += chunk.bytesize
        lines     = ( rest + chunk ).split("\n", -1)
        rest      = lines.pop
        lines.each { |line| yield line }
      end
      unless rest.empty?
        raise FormatError, "a line is cut: #{@path}"
      end
      return nil
    end

    #
    # The lines from the first name >= prefix and from, in name order, with
    # their names; it stops at the first name without the prefix. The first
    # read is small (a jump often needs only a few lines), and each next
    # read is twice as large, up to CHUNK_SIZE.
    #
    def scan_lines (prefix, from)
      prefix   = prefix.b if prefix
      start    = [prefix, ( from.nil? ) ? nil : from.b].compact.max
      position = ( start.nil? ) ? @data_start : lower_bound(start)
      length   = LINE_GUESS
      rest     = "".b
      while position < @size
        chunk     = read_range(position, length)
        position += chunk.bytesize
        length    = [length * 2, CHUNK_SIZE].min
        lines     = ( rest + chunk ).split("\n", -1)
        rest      = lines.pop
        lines.each { |line|
          name = key_of(line)
          if prefix and not name.start_with?(prefix)
            return nil
          end
          yield name, line
        }
      end
      unless rest.empty?
        name = key_of(rest)
        if prefix.nil? or name.start_with?(prefix)
          yield name, rest
        end
      end
      return nil
    end

    # true or false when the stat (or a remembered verdict) tells; nil when the tar must be read
    def verdict_without_reading (stat)
      @retimed = false
      unless @tar_size == stat.size
        return false
      end
      if @tar_mtime == stat.mtime.to_i
        return true
      end
      verdict  = Index.remembered_fit(fit_key(stat))
      @retimed = ( verdict == true )
      return verdict
    end

    def remember_verdict (stat, verdict)
      Index.remember_fit(fit_key(stat), verdict)
      @retimed = verdict
      return verdict
    end

    def fit_key (stat)
      return [@path.b, @stat.dev, @stat.ino, @stat.size, @stat.mtime.to_i, @stat.mtime.nsec,
              stat.dev, stat.ino, stat.size, stat.mtime.to_i, stat.mtime.nsec]
    end

    def read_header
      head     = read_range(0, LINE_GUESS)
      position = 0
      values   = {}
      loop do
        newline = head.index("\n", position)
        if newline.nil?
          raise FormatError, "invalid index header: #{@path}"
        end
        line     = head[position...newline]
        position = newline + 1
        # a key added later may have any value; the known ones are integers
        match    = /\A#([a-z][a-z0-9-]*) ([^\t]*)\z/n.match(line)
        if match.nil? or values.key?(match[1]) or
           ( KNOWN_HEAD.include?(match[1]) and not match[2].match?(/\A-?\d+\z/) )
          raise FormatError, "invalid index header: #{@path}"
        end
        # the version first: another version may have another head
        if values.empty?
          unless match[1] == "tarstore-index"
            raise FormatError, "invalid index header: #{@path}"
          end
          version = match[2].to_i
          if version > VERSION
            raise NewerIndexError, "the index was made by a later tarstore (version #{version}); " +
                                   "it is left as it is: #{@path}"
          end
          unless version == VERSION
            raise FormatError, "unsupported index version #{version}: #{@path}"
          end
        end
        values[match[1]] = match[2]
        break if match[1] == "directories"
      end
      HEAD_KEYS.each { |key|
        unless values.key?(key)
          raise FormatError, "invalid index header: #{@path}"
        end
      }
      # only the time of the tar may be negative (before 1970)
      values.each { |key, value|
        if KNOWN_HEAD.include?(key) and value.start_with?("-") and key != "tar-mtime"
          raise FormatError, "invalid index header: #{@path}"
        end
      }
      @tar_size        = values["tar-size"].to_i
      @tar_mtime       = values["tar-mtime"].to_i
      directory_bytes  = values["directory-bytes"].to_i
      @directory_count = values["directories"].to_i
      @directory_start = position
      @directory_end   = position + directory_bytes
      line, @data_start = entries_line(head, directory_bytes > 0)
      @count = header_value(line, "entries")
      return true
    end

    #
    # The "#entries" line at the end of the table, and the start of the
    # line after it. With after_table, the byte before it must end the
    # table (a newline); it is read in the same read. The head already read
    # is used when it holds the line.
    #
    def entries_line (head, after_table)
      start  = ( after_table ) ? @directory_end - 1 : @directory_end
      skip   = @directory_end - start
      text   = ( start < head.bytesize ) ? head.byteslice(start..-1) : "".b
      length = LINE_GUESS
      loop do
        if skip == 1 and not text.empty? and text[0] != "\n"
          raise FormatError, "invalid index header: #{@path}"
        end
        newline = text.index("\n", skip)
        unless newline.nil?
          return text[skip...newline], start + newline + 1
        end
        if start + text.bytesize >= @size
          raise FormatError, "invalid index header: #{@path}"
        end
        text    = read_range(start, length)
        length *= 2
      end
    end

    # the number of the "#entries" line
    def header_value (line, key)
      unless line =~ /\A#([a-z-]+) (\d+)\z/ and $1 == key
        raise FormatError, "invalid index header: #{@path}"
      end
      return $2.to_i
    end

    def read_range (position, length)
      length = [length, @size - position].min
      if length < 0
        length = 0
      end
      begin
        return TarStore.read_exactly(@file, length, position, "index #{@path}")
      rescue TruncatedError => error
        # tarstore replaces an index by a rename and never cuts one: this is not an index it wrote
        raise FormatError, error.message
      end
    end

    # [the line that starts at position (without the newline), start of the next line]
    def line_at (position)
      if position >= @size
        return nil
      end
      length = LINE_GUESS
      loop do
        chunk   = read_range(position, length)
        newline = chunk.index("\n")
        if newline
          return [chunk[0, newline], position + newline + 1]
        end
        if position + chunk.bytesize >= @size
          return [chunk, @size]
        end
        length *= 2
      end
    end

    #
    # The first line that begins after position, in one read if it fits:
    # [the line, its start, start of the next line]. nil if there is none.
    #
    def line_after (position)
      length = LINE_GUESS
      loop do
        chunk = read_range(position, length)
        last  = ( position + chunk.bytesize >= @size )
        first = chunk.index("\n")
        if first.nil?
          return nil if last
        else
          start = position + first + 1
          return nil if start >= @size
          second = chunk.index("\n", first + 1)
          if second
            return [chunk[( first + 1 )...second], start, position + second + 1]
          end
          if last
            return [chunk[( first + 1 )..-1], start, @size]
          end
        end
        length *= 2
      end
    end

    def key_of (line)
      tab = line.index("\t")
      return Index.unescape(( tab.nil? ) ? line : line[0, tab])
    end

    #
    # The first line whose name is >= target: [its position, the line].
    # The line is nil when it was not read (it lies at the upper bound, or
    # there is no such line and the position is the end of the file).
    #
    #   low  : a line start; every line before it is < target
    #   high : a line start (or the end); the line there is >= target
    #
    def search (target)
      return search_between(@data_start, @size, target) { |line| key_of(line) }
    end

    # search over the table of directories, by [parent, name]
    def search_directories (target)
      return search_between(@directory_start, @directory_end, target) { |line| directory_key(line) }
    end

    # search over the lines from low to high, by the key the block gives of a line
    def search_between (low, high, target, &key)
      # down to a few lines, which are then compared one by one
      while high - low > LINE_GUESS
        found = line_after(( low + high ) / 2)
        if found.nil? or found[1] >= high
          break
        end
        line, start, following = found
        if ( key.call(line) <=> target ) < 0
          low = following
        else
          high = start
        end
      end
      chunk  = read_range(low, high - low)
      offset = 0
      while offset < chunk.bytesize
        newline = chunk.index("\n", offset) || chunk.bytesize
        line    = chunk[offset...newline]
        if ( key.call(line) <=> target ) >= 0
          return [low + offset, line]
        end
        offset = newline + 1
      end
      return [high, nil]
    end

    def lower_bound (target)
      return search(target)[0]
    end

  end

  #
  # The same interface as Index, kept in memory. Used only when the index
  # file can not be written anywhere.
  #
  class MemoryIndex

    def initialize (entries)
      @entries = entries.sort_by { |entry| entry.name.b }
      @keys    = @entries.map { |entry| entry.name.b }
    end

    def count
      return @entries.size
    end

    def close
      return nil
    end

    def find (name)
      target = name.b
      i = @keys.bsearch_index { |key| key >= target }
      if i.nil? or @keys[i] != target
        return nil
      end
      return @entries[i]
    end

    def each (prefix = nil, from = nil)
      unless block_given?
        return enum_for(:each, prefix, from)
      end
      prefix = prefix.b if prefix
      start  = [prefix, ( from.nil? ) ? nil : from.b].compact.max
      i = ( start.nil? ) ? 0 : ( @keys.bsearch_index { |key| key >= start } || @keys.size )
      while i < @keys.size
        if prefix and not @keys[i].start_with?(prefix)
          break
        end
        yield @entries[i]
        i += 1
      end
      return self
    end

    # as Index#children; the names under a directory are together in name order
    def children (prefix)
      prefix = prefix.b
      dirs   = []
      files  = []
      each(prefix) { |entry|
        rest  = entry.name.b[prefix.bytesize..-1]
        slash = rest.index("/")
        if slash.nil?
          files << entry
        else
          name = rest[0, slash]
          dirs << name unless dirs.last == name
        end
      }
      return dirs.sort.map { |name| TarStore.name_text(name) }, files
    end

    def directory? (prefix)
      each(prefix.b) { |_entry|
        return true
      }
      return false
    end

  end

end
