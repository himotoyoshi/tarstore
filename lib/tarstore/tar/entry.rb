module TarStore

  #
  # One line of an index.
  #
  #   name   : member name (tagged as UTF-8, bytes are never changed)
  #   offset : position of the content in the tar file
  #   size   : length of the content in bytes
  #   mtime  : modification time in epoch seconds
  #   sha256 : hex digest of the content, or nil if not computed yet
  #
  Entry = Struct.new(:name, :offset, :size, :mtime, :sha256)

  #
  # Names are compared and ordered as byte strings (String#b), so that the
  # encoding tag of the caller's string never matters. They are tagged as
  # UTF-8 here, without changing a byte.
  #
  def self.name_text (bytes)
    return bytes.dup.force_encoding(Encoding::UTF_8)
  end

  #
  # An absolute path, tagged like every name here. Paths come in with
  # the encoding of the locale (plain bytes under LANG=C, as in cron) and
  # names from the index as UTF-8; joined as they are, Ruby refuses the
  # mix as soon as both hold non-ASCII bytes.
  #
  def self.full_path (path)
    return name_text(File.expand_path(path.to_s))
  end

  # "1 tar", "2 tars": a count with its noun
  def self.count_of (count, noun)
    return ( count == 1 ) ? "#{count} #{noun}" : "#{count} #{noun}s"
  end

  #
  # The absolute path with the real path of its directory (links on the
  # way resolved), the last name kept as it is. Where the directory can
  # not be resolved, the absolute path.
  #
  def self.real_place (path)
    full = File.expand_path(path.to_s)
    begin
      directory = File.realpath(File.dirname(full))
    rescue SystemCallError
      return name_text(full)
    end
    return name_text(File.join(directory, File.basename(full)))
  end

  # the names in a directory, tagged like every name here
  def self.children_of (directory)
    return Dir.children(directory).map { |name| name_text(name) }
  end

end
