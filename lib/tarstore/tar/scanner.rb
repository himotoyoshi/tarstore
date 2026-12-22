module TarStore

  #
  # Walks a tar file from the beginning, reading headers only, and collects
  # the members that can be read back by name.
  #
  class Scanner

    METADATA_LIMIT = 1 << 20
    # in a GNU sparse extension block, the byte that says another block follows
    SPARSE_EXTENSION_FLAG = 504
    ZERO_CHUNK     = 1 << 20
    NO_END_MARKER  = "no end-of-archive marker (the archive may be cut short)"
    DATA_AFTER_END = "data after the end-of-archive marker (a header may have been wiped out)"

    #
    # A tar that does not end as a tar should (cut between two members, or
    # with a header wiped out) reads without error: only these warnings
    # tell. Such a tar gets no index, is not unpacked, fails verify, and is
    # not opened by a scan (TarStore.open with scan: true).
    #
    END_PROBLEMS = [NO_END_MARKER, DATA_AFTER_END].freeze

    #
    #   entries  : the members that can be read by name (one per name)
    #   warnings : what was left out
    #   files    : the number of regular file members, repeated names included
    #   links    : the number of hard link members
    #   bytes    : the total size of the regular file members
    #   infos    : { name (bytes) => Info } of every member in entries
    #   dirs     : { name (bytes, without the "/") => Info } of the directory
    #              entries, the last one of a name
    #   globals  : the number of pax global headers (their keys are not used)
    #
    Result = Struct.new(:entries, :warnings, :files, :links, :bytes, :infos, :dirs, :globals) do

      # the warning that the tar does not end as a tar should, or nil
      def end_problem
        return warnings.find { |warning| END_PROBLEMS.include?(warning) }
      end

    end

    #
    # What the header of a member says beyond its place: the mode (the
    # permission bits), the owner (numbers and names, from a pax header if
    # it has them) and the time. sequence is the number of the member in
    # the order of the tar: a hard link has the place of its target, so it
    # is this number that tells the members apart.
    #
    # bad: the header fields that could not be read (taken as 0), unless pax gave them
    Info = Struct.new(:mode, :uid, :gid, :uname, :gname, :mtime, :sequence, :bad)

    # a tar that can not be walked raises its Error with the path of the tar first
    def self.scan (file)
      begin
        return new(file).scan
      rescue Error => error
        path = ( file.respond_to?(:path) ) ? file.path : nil
        if path.nil?
          raise
        end
        raise error.exception("#{path}: #{error.message}")
      end
    end

    PAX_SIZE  = /\A\d+\z/
    PAX_MTIME = /\A(-?\d+)(?:\.\d*)?\z/

    #
    # A pax extended header is a sequence of "LENGTH KEY=VALUE\n" records,
    # where LENGTH counts the whole record including itself.
    #
    def self.parse_pax (data, position)
      records = {}
      offset  = 0
      while offset < data.bytesize
        space  = data.index(" ", offset)
        length = ( space.nil? ) ? 0 : data[offset...space].to_i
        if length <= 0 or offset + length > data.bytesize or length < space - offset + 2
          raise FormatError, "invalid pax header at offset #{position}"
        end
        record     = data[space + 1, length - ( space - offset ) - 2]
        key, value = record.split("=", 2)
        if value.nil?
          raise FormatError, "invalid pax header at offset #{position}"
        end
        records[key] = value
        offset += length
      end
      return records
    end

    # a size is plain digits: never negative, so the walk only goes forward
    def self.pax_size (pax, header)
      unless pax.key?("size")
        return header.size
      end
      unless pax["size"].match?(PAX_SIZE)
        raise FormatError, "invalid pax size at offset #{header.position}"
      end
      return pax["size"].to_i
    end

    # seconds, with an optional fraction that is dropped (rounded down)
    def self.pax_mtime (pax, header)
      unless pax.key?("mtime")
        return header.mtime
      end
      match = PAX_MTIME.match(pax["mtime"])
      if match.nil?
        raise FormatError, "invalid pax mtime at offset #{header.position}"
      end
      whole = match[1].to_i
      if match[1].start_with?("-") and pax["mtime"].match?(/\.\d*[1-9]/)
        whole -= 1
      end
      return whole
    end

    def initialize (file)
      @file      = file
      @file_size = file.size
      @entries   = {}
      @warnings  = []
      @files     = 0
      @links     = 0
      @bytes     = 0
      @infos     = {}
      @dirs      = {}
      @globals   = 0
      @sequence  = 0
      # names of the symbolic links, devices, fifos and volume labels passed over
      @passed    = []
    end

    def scan
      position  = 0
      long_name = nil
      long_link = nil
      pax       = {}
      finished  = false
      while position < @file_size
        block = read_at(Header::BLOCK_SIZE, position)
        if Header.zero_block?(block)
          # the end is zeros up to the end of the file; a zeroed header in
          # the middle would otherwise hide every member behind it
          unless zero_until_end?(position + Header::BLOCK_SIZE)
            @warnings << DATA_AFTER_END
          end
          finished = true
          break
        end
        header    = Header.parse(block, position)
        position += Header::BLOCK_SIZE
        case header.typeflag
        when "L"
          long_name = read_metadata(header, position).unpack1("Z*")
          position += Header.padded(header.size)
        when "K"
          long_link = read_metadata(header, position).unpack1("Z*")
          position += Header.padded(header.size)
        when "x"
          pax.update(Scanner.parse_pax(read_metadata(header, position), header.position))
          position += Header.padded(header.size)
        when "g"
          @globals += 1
          check_range(header, position, header.size)
          position += Header.padded(header.size)
        else
          position  = add_member(header, position, long_name, long_link, pax)
          long_name = nil
          long_link = nil
          pax       = {}
        end
      end
      if not finished and @file_size > 0
        @warnings << NO_END_MARKER
      end
      unless @passed.empty?
        shown = @passed.first(3).join(", ") + ( ( @passed.size > 3 ) ? ", ..." : "" )
        what  = ( @passed.size == 1 ) ? "1 member that is" : "#{@passed.size} members that are"
        @warnings << "#{what} not a file (a symbolic link, a device or a fifo) not shown: #{shown}"
      end
      return Result.new(@entries.values, @warnings, @files, @links, @bytes, @infos, @dirs, @globals)
    end

    private

    def zero_until_end? (position)
      while position < @file_size
        length = [ZERO_CHUNK, @file_size - position].min
        data   = read_at(length, position)
        unless data.count("^\0") == 0
          return false
        end
        position += length
      end
      return true
    end

    def read_at (length, position)
      if position + length > @file_size
        raise TruncatedError, "tar is cut short at offset #{position}"
      end
      # the file may still become shorter than its size said
      return TarStore.read_exactly(@file, length, position, "tar")
    end

    def check_range (header, position, size)
      if position + size > @file_size
        raise TruncatedError, "member at offset #{header.position} is cut short"
      end
      return true
    end

    def read_metadata (header, position)
      if header.size > METADATA_LIMIT
        raise FormatError, "extended header at offset #{header.position} is too large"
      end
      check_range(header, position, header.size)
      return read_at(header.size, position)
    end

    def normalize_name (name)
      name = name.b
      while name.start_with?("./")
        name = name[2..-1]
      end
      if name == "."
        return "".b
      end
      return name
    end

    #
    # The name of a member: from the pax header, else from the GNU long
    # name, else from the header. An empty one means "not given". Leading
    # slashes are dropped, as tar xf does.
    #
    def member_name (header, long_name, pax)
      given = [pax["path"], long_name].find { |name| not name.nil? and not name.empty? }
      name  = normalize_name(given || header.full_name)
      if name.start_with?("/")
        name = relative_name(name)
        @warnings << "leading / removed from a member name: #{TarStore.name_text(name)}"
      end
      return name
    end

    # the name without its leading slashes, as member_name gives it
    def relative_name (name)
      return normalize_name(name).sub(/\A\/+/n, "")
    end

    #
    # Handles one real member (anything but a metadata header) and returns
    # the position of the next header.
    #
    def add_member (header, position, long_name, long_link, pax)
      name   = member_name(header, long_name, pax)
      size   = Scanner.pax_size(pax, header)
      mtime  = Scanner.pax_mtime(pax, header)
      label  = TarStore.name_text(name)
      sparse = pax.keys.any? { |key| key.start_with?("GNU.sparse.") }
      @sequence += 1
      info   = info_of(header, pax, mtime)

      if header.typeflag == "S"
        extended = header.sparse_extended?
        while extended
          block     = read_at(Header::BLOCK_SIZE, position)
          position += Header::BLOCK_SIZE
          extended  = ( block.getbyte(SPARSE_EXTENSION_FLAG) != 0 )
        end
      end

      check_range(header, position, size)

      case header.typeflag
      when "0", "\0", "7"
        if sparse
          @warnings << "sparse file is not supported: #{label}"
        elsif name.include?("\0")
          # a pax path can hold NUL; no file system name can (tar xf can not write it either)
          @warnings << "member name with a NUL byte is left out: #{label.inspect}"
        elsif name.empty? or name.end_with?("/")
          # a directory written by an old tar
          add_dir(name, info)
        else
          @files += 1
          @bytes += size
          add_entry(name, position, size, mtime, info)
        end
      when "1"
        @links += 1
        if name.include?("\0")
          @warnings << "member name with a NUL byte is left out: #{label.inspect}"
        elsif size > 0
          add_entry(name, position, size, mtime, info)
        else
          link_to(name, pax["linkpath"] || long_link || header.linkname, mtime, info)
        end
      when "5"
        add_dir(name, info) unless name.include?("\0")
      when "2", "3", "4", "6", "V"
        # symbolic links, devices, fifos, volume labels: not files, so not shown; said once at the end
        @passed << label
      when "S"
        @warnings << "sparse file is not supported: #{label}"
      when "D", "M"
        @warnings << "GNU incremental or multi-volume member is not supported: #{label}"
      else
        @warnings << "unknown member type #{header.typeflag.inspect}: #{label}"
      end

      return position + Header.padded(size)
    end

    # a later member of the same name replaces the earlier one, as tar xf does
    def add_entry (name, offset, size, mtime, info)
      @entries[name] = Entry.new(TarStore.name_text(name), offset, size, mtime, nil)
      @infos[name]   = info
      return true
    end

    def add_dir (name, info)
      name = name.sub(/\/+\z/n, "")
      @dirs[name] = info unless name.empty?
      return true
    end

    # the numbers of a pax header are plain digits; anything else leaves the header's
    def info_of (header, pax, mtime)
      uid = ( pax["uid"].to_s.match?(PAX_SIZE) ) ? pax["uid"].to_i : header.uid
      gid = ( pax["gid"].to_s.match?(PAX_SIZE) ) ? pax["gid"].to_i : header.gid
      bad = header.bad_fields.reject { |field|
        ( field == :uid and pax["uid"].to_s.match?(PAX_SIZE) ) or
          ( field == :gid and pax["gid"].to_s.match?(PAX_SIZE) )
      }
      return Info.new(header.mode, uid, gid, ( pax["uname"] || header.uname ).b,
                      ( pax["gname"] || header.gname ).b, mtime, @sequence, bad)
    end

    # a hard link becomes an entry that points at the content of its target;
    # the target is named as member_name names members, so "/abs/f" finds "abs/f"
    def link_to (name, linkname, mtime, info)
      target = @entries[relative_name(linkname)]
      if target.nil?
        @warnings << "hard link target is not in the archive: " +
                     "#{TarStore.name_text(name)} -> #{TarStore.name_text(linkname.b)}"
        return false
      end
      @entries[name] = Entry.new(TarStore.name_text(name), target.offset, target.size, mtime, nil)
      @infos[name]   = info
      return true
    end

  end

end
