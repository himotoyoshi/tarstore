module TarStore

  #
  # One 512-byte tar header.
  #
  class Header

    BLOCK_SIZE  = 512
    FORMAT      = "Z100 a8 a8 a8 a12 a12 a8 a1 Z100 a6 a2 Z32 Z32 a8 a8 a155"
    ZERO_BLOCK  = ("\0" * BLOCK_SIZE).b.freeze
    POSIX_MAGIC = "ustar\0".b.freeze
    GNU_MAGIC   = "ustar ".b.freeze
    GNU_VERSION = " \0".b.freeze
    BUILD       = "a100 a8 a8 a8 a12 a12 a8 a1 a100 a6 a2 a32 a32 a8 a8 a155 a12"
    NAME_SIZE   = 100
    # in an old GNU sparse header, the byte that says extension blocks follow
    SPARSE_EXTENDED_FLAG = 482
    LONG_LINK   = "././@LongLink"

    attr_reader :position, :name, :size, :mtime, :typeflag, :linkname,
                :mode, :uid, :gid, :uname, :gname

    # the fields (:mode, :uid, :gid) that could not be read, and were taken as 0
    attr_reader :bad_fields

    def self.zero_block? (block)
      return block == ZERO_BLOCK
    end

    # a size rounded up to whole blocks: what a content of that size takes in a tar
    def self.padded (size)
      return ( size + BLOCK_SIZE - 1 ) / BLOCK_SIZE * BLOCK_SIZE
    end

    # the zeros that fill the last block of a content of that size
    def self.padding (size)
      return "\0" * ( padded(size) - size )
    end

    #
    # Parses the header block found at +position+ of the tar file.
    # Raises FormatError if the checksum does not match.
    #
    def self.parse (block, position)
      unless block.bytesize == BLOCK_SIZE
        raise TruncatedError, "header is cut short at offset #{position}"
      end
      fields = block.unpack(FORMAT)
      verify_checksum(block, fields[6], position)
      return new(block, fields, position)
    end

    #
    # A numeric field is either octal digits or, when the top bit of the
    # first byte is set, a big-endian binary number (GNU base-256).
    #
    def self.parse_number (field, position)
      first = field.getbyte(0)
      if first and ( first & 0x80 ) != 0
        value = first & 0x7f
        field.each_byte.drop(1).each { |byte| value = ( value << 8 ) | byte }
        if ( first & 0x40 ) != 0
          value -= 1 << ( 8 * field.bytesize - 1 )
        end
        return value
      end
      text = field.tr("\0", " ").strip
      if text.empty?
        return 0
      end
      unless text.match?(/\A[0-7]+\z/)
        raise FormatError, "invalid number in header at offset #{position}"
      end
      return text.oct
    end

    # a block given is called when the field can not be read
    def self.number_or_zero (field, position)
      begin
        return parse_number(field, position)
      rescue FormatError
        yield if block_given?
        return 0
      end
    end

    def self.verify_checksum (block, field, position)
      text = field.tr("\0 ", "")
      unless text.match?(/\A[0-7]+\z/)
        raise FormatError, "invalid header at offset #{position}"
      end
      stored   = text.oct
      unsigned = block.sum(32) - field.sum(32) + 8 * 0x20
      signed   = unsigned - 256 * block.count("\x80-\xFF".b)
      unless stored == unsigned or stored == signed
        raise FormatError, "header checksum mismatch at offset #{position}"
      end
      return true
    end

    private_class_method :verify_checksum

    #
    # A numeric field of +width+ bytes: octal digits and a NUL, or GNU
    # base-256 when the value does not fit (or is negative).
    #
    def self.format_number (value, width)
      digits = width - 1
      if value >= 0 and value < ( 1 << ( 3 * digits ) )
        return format("%0#{digits}o\0", value)
      end
      unless value >= -( 1 << ( 8 * width - 2 ) ) and value < ( 1 << ( 8 * width - 2 ) )
        raise ArgumentError, "number does not fit in a tar header"
      end
      bytes = []
      rest  = value & ( ( 1 << ( 8 * width ) ) - 1 )
      width.times {
        bytes.unshift(rest & 0xff)
        rest >>= 8
      }
      bytes[0] |= 0x80
      return bytes.pack("C*")
    end

    #
    # Builds a header block in the GNU format. The name and the link name
    # are cut to 100 bytes: longer ones are written before, with long_name.
    # An owner name is never cut, which could make it another one's: one
    # longer than its field is refused (TarWriter::OwnerNames writes it empty).
    #
    def self.build (name, typeflag: "0", size: 0, mtime: 0, mode: 0644, uid: 0, gid: 0,
                    uname: "", gname: "", linkname: "")
      if uname.bytesize > 32 or gname.bytesize > 32
        raise ArgumentError, "an owner name longer than 32 bytes: #{uname.inspect} #{gname.inspect}"
      end
      block = [name.b, format_number(mode & 07777, 8), format_number(uid, 8), format_number(gid, 8),
               format_number(size, 12), format_number(mtime, 12), " " * 8, typeflag, linkname.b,
               GNU_MAGIC, GNU_VERSION, uname.b, gname.b, "", "", "", ""].pack(BUILD)
      block[148, 8] = format("%06o\0 ", block.sum(32))
      return block
    end

    #
    # The GNU record that carries a name too long for the header: a header
    # of type "L" (or "K" for a link name) followed by the name itself.
    #
    def self.long_name (name, typeflag = "L")
      data  = name.b + "\0"
      block = build(LONG_LINK, typeflag: typeflag, size: data.bytesize, mode: 0)
      return block + data + padding(data.bytesize)
    end

    def initialize (block, fields, position)
      @position = position
      @name     = fields[0]
      @size     = Header.parse_number(fields[4], position)
      @mtime    = Header.parse_number(fields[5], position)
      @typeflag = fields[7]
      @linkname = fields[8]
      @magic    = fields[9]
      # not needed to find a member: a field that can not be read is 0, not an error,
      # but it is told (bad_fields): a copy must not give the member root as its owner
      @bad_fields = []
      @mode     = Header.number_or_zero(fields[1], position) { @bad_fields << :mode } & 07777
      @uid      = Header.number_or_zero(fields[2], position) { @bad_fields << :uid }
      @gid      = Header.number_or_zero(fields[3], position) { @bad_fields << :gid }
      @uname    = fields[11]
      @gname    = fields[12]
      @prefix   = fields[15]
      @block    = block
      if @size < 0
        raise FormatError, "negative size in header at offset #{position}"
      end
    end

    def posix?
      return @magic == POSIX_MAGIC
    end

    #
    # The prefix field is joined only for POSIX ustar. In the GNU format
    # the same bytes hold atime, ctime and sparse information.
    #
    def full_name
      unless self.posix?
        return @name
      end
      prefix = @prefix.unpack1("Z*")
      if prefix.empty?
        return @name
      end
      return prefix + "/" + @name
    end

    # old GNU sparse header followed by extension blocks
    def sparse_extended?
      return ( @typeflag == "S" and @block.getbyte(SPARSE_EXTENDED_FLAG) != 0 )
    end

  end

end
