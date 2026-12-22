module TarStore

  #
  # One tar file and its index. Members are read by name.
  #
  class Archive

    attr_reader :path

    #
    #   index_dir  : where indexes go when they can not be beside the tar
    #   follow_links : false to refuse a tar that is a symbolic link
    #   scan       : true to read a tar that has no index that fits it, by
    #                walking the whole tar and keeping the index in memory
    #                (nothing is written). Without it, such a tar raises
    #                NoIndexError: only the commands that manage a store
    #                write indexes (pack, seal, index).
    #
    def initialize (path, index_dir: nil, follow_links: true, scan: false)
      @path      = path
      @index_dir = index_dir
      @file      = File.open(path, ( follow_links ) ? File::RDONLY : File::RDONLY | File::NOFOLLOW)
      @file.binmode
      @opened    = @file.stat
      @warnings  = nil
      @scanned   = false
      begin
        @index = Index.open_for(@path, @file.stat, index_dir: @index_dir, file: @file)
        if @index.nil?
          unless scan
            raise NoIndexError, Index.no_index_text(@path, index_dir: @index_dir)
          end
          @index = scan_index
        end
      rescue
        @file.close
        raise
      end
    end

    # true if the index was built in memory because there was none
    def scanned?
      return @scanned
    end

    #
    # true if the index records another time for the tar (the tar was
    # copied without its time) and fitted it by its headers. Every member
    # read is then checked against its own header first.
    #
    def retimed?
      return ( not @scanned and @index.retimed? )
    end

    def close
      unless @file.closed?
        @file.close
        @index.close
      end
      return nil
    end

    def closed?
      return @file.closed?
    end

    # the device and inode of the tar that was opened
    def device
      return @opened.dev
    end

    def inode
      return @opened.ino
    end

    #
    # True if stat (of the tar's path, now) is of the very tar that was
    # opened, unchanged. A tar is never rewritten, but it can be removed
    # and made again under the same name; its index then tells nothing
    # about the new one.
    #
    def current? (stat)
      return ( stat.dev == @opened.dev and stat.ino == @opened.ino and
               stat.size == @opened.size and stat.mtime == @opened.mtime )
    end

    # the number of members
    def count
      return @index.count
    end

    # the names in byte order
    def names (prefix: nil)
      list = []
      @index.each(prefix) { |entry| list << entry.name }
      return list
    end

    # the entries in name order
    def entries (prefix: nil)
      list = []
      @index.each(prefix) { |entry| list << entry }
      return list
    end

    def include? (name)
      return ( not @index.find(name).nil? )
    end

    # true if some member is under the directory prefix (ending with "/")
    def directory? (prefix)
      return @index.directory?(prefix)
    end

    #
    # The Entry of that name, or nil. Through an index that fitted only by
    # headers, the header of the member is checked first; check: false
    # leaves that to a caller that knows the member by other means (a
    # verify of this same file, which read every header).
    #
    def stat (name, check: true)
      entry = @index.find(name)
      check_header(entry) if check and not entry.nil?
      return entry
    end

    # the content of the member as a binary String
    def read (name)
      return read_entry(fetch(name))
    end

    # the member as a read-only IO (EntryIO)
    def open (name)
      entry = fetch(name)
      io    = EntryIO.new(@file, entry.offset, entry.size)
      unless block_given?
        return io
      end
      return yield(io)
    end

    #
    # Yields [entry, content] in the order the members lie in the tar,
    # which is the fastest order to read them.
    #
    def each (prefix: nil)
      unless block_given?
        return enum_for(:each, prefix: prefix)
      end
      list = self.entries(prefix: prefix).sort_by { |entry| entry.offset }
      list.each { |entry|
        check_header(entry)
        yield entry, read_entry(entry)
      }
      return self
    end

    #
    # One level of the tree under a directory prefix ("" for the top, otherwise
    # ending with "/"): [names of the subdirectories, entries of the files],
    # each in name order. The index reads only this level (Index#children).
    #
    def children (prefix)
      return @index.children(prefix)
    end

    # reads a range of the tar file itself
    def pread (length, offset)
      return TarStore.read_exactly(@file, length, offset, @path)
    end

    #
    # What the scan left out (sparse files, dangling hard links, ...).
    # Scans the tar again if the index was read from a file.
    #
    def warnings
      @warnings ||= Scanner.scan(@file).warnings
      return @warnings
    end

    private

    def fetch (name)
      entry = @index.find(name)
      if entry.nil?
        raise NotFound, "no such member in #{@path}: #{name}"
      end
      check_header(entry)
      return entry
    end

    #
    # Through an index that fitted only by headers, the header of each
    # member is checked before it is read (its time is not compared: a
    # hard link points at its target, under the time of the target).
    #
    def check_header (entry)
      unless self.retimed?
        return true
      end
      unless Index.header_agrees?(@file, entry, time: false, index: @index)
        # a damaged header is not mended by making the index again: verify tells which it is
        raise IndexMismatchError, "the index does not fit #{@path} at #{entry.name} " +
                                  "(a header damaged, or another tar): see tarstore verify"
      end
      return true
    end

    def read_entry (entry)
      return self.pread(entry.size, entry.offset)
    end

    #
    # Walks the tar and keeps its index in memory only. A tar that does not
    # end as a tar should is refused, as tarstore index refuses it: without
    # the end marker, members after the last one read may be missing.
    #
    def scan_index
      result    = Scanner.scan(@file)
      problem   = result.end_problem
      if problem == Scanner::NO_END_MARKER
        raise TruncatedError, "#{@path}: #{problem}"
      elsif not problem.nil?
        raise FormatError, "#{@path}: #{problem}"
      end
      @warnings = result.warnings
      @scanned  = true
      return MemoryIndex.new(result.entries)
    end

  end

end
