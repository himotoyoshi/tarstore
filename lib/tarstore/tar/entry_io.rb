module TarStore

  #
  # Reads one member of a tar file as a read-only IO. The content is read
  # a chunk at a time with pread; it is never loaded as a whole unless the
  # caller asks for all of it.
  #
  class EntryIO

    CHUNK_SIZE = 65536

    attr_reader :size

    # with owned, closing the IO closes the file it reads from
    def initialize (file, offset, size, owned = false)
      @owned  = owned
      @file   = file
      @offset = offset
      @size   = size
      @pos    = 0
      @buffer = "".b
    end

    def pos
      return @pos
    end

    alias tell pos

    def eof?
      return @pos >= @size
    end

    def rewind
      @pos    = 0
      @buffer = "".b
      return 0
    end

    def close
      @file.close if @owned and not @file.closed?
      return nil
    end

    #
    # Without a length, the rest of the content ("" at the end).
    # With a length, at most that many bytes (nil at the end).
    #
    def read (length = nil)
      if length.nil?
        return take(@size - @pos)
      end
      unless length.is_a?(Integer) and length >= 0
        raise ArgumentError, "length should be a non-negative integer"
      end
      if length > 0 and self.eof?
        return nil
      end
      return take([length, @size - @pos].min)
    end

    #
    # The next line including the separator, or nil at the end. With nil
    # as the separator, the rest of the content.
    #
    def gets (separator = "\n")
      unless separator.nil? or ( separator.is_a?(String) and not separator.empty? )
        raise ArgumentError, "separator should be a non-empty string or nil"
      end
      if self.eof?
        return nil
      end
      if separator.nil?
        return take(@size - @pos)
      end
      found = @buffer.index(separator)
      while found.nil? and fill
        found = @buffer.index(separator)
      end
      if found.nil?
        return take(@buffer.bytesize)
      end
      return take(found + separator.bytesize)
    end

    def each_line (separator = "\n")
      unless block_given?
        return enum_for(:each_line, separator)
      end
      while line = self.gets(separator)
        yield line
      end
      return self
    end

    private

    # appends the next chunk to the buffer; false when nothing is left
    def fill
      start  = @pos + @buffer.bytesize
      length = [CHUNK_SIZE, @size - start].min
      if length <= 0
        return false
      end
      @buffer << TarStore.read_exactly(@file, length, @offset + start, "archive")
      return true
    end

    def take (length)
      if length > @buffer.bytesize
        start = @pos + @buffer.bytesize
        more  = length - @buffer.bytesize
        @buffer << TarStore.read_exactly(@file, more, @offset + start, "archive")
      end
      data  = @buffer.byteslice(0, length)
      @buffer = @buffer.byteslice(length, @buffer.bytesize - length)
      @pos += length
      return data
    end

  end

end
