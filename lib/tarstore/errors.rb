module TarStore

  class Error < StandardError
  end

  # the file can not be read as a tar archive (or as an index)
  class FormatError < Error
  end

  # an index of a later version than this tarstore reads: not to be made again
  class NewerIndexError < FormatError
  end

  # the archive ends in the middle of a header or of a member
  class TruncatedError < Error
  end

  # no member of that name
  class NotFound < Error
  end

  #
  # A tar has no index that fits it (none, or one made for another state
  # of the tar). Readers do not build one; tarstore index does.
  #
  class NoIndexError < Error
  end

  #
  # A member read through an index that fitted its tar only by its headers
  # (the tar has another time than the index records) does not have the
  # header the index promises: the index is of another tar.
  #
  class IndexMismatchError < Error
  end

  # a directory could not be packed, or the tar written does not match it
  class PackError < Error
  end

  # the tar to make is already there; nothing was touched
  class ExistsError < PackError
  end

  # with skip_unreadable, not one file of the directory could be read: no tar is made
  class NothingReadError < PackError
  end

  # tarstore.yml can not be understood
  class ConfigError < Error
  end

  # snapshot will not work on that destination; nothing was written there
  class RefusedError < Error
  end

  #
  # The message of an error as tarstore says it. One from the system reads
  # as the others do: "no such file or directory: PATH", not "No such file
  # or directory @ rb_sysopen - PATH".
  #
  def self.message_of (error)
    unless error.is_a?(SystemCallError) and error.class.const_defined?(:Errno)
      return error.message
    end
    base = error.class.new.message
    text = error.message
    unless text.start_with?(base)
      return text
    end
    detail = text[base.size..-1].sub(/\A @ \w+/, "").delete_prefix(" - ")
    base   = base[0].downcase + base[1..-1]
    # a rename names both paths as Ruby writes a pair: "(FROM, TO)"
    pair = detail.match(/\A\((.+), (.+)\)\z/m)
    if not pair.nil?
      detail = "#{pair[1]} -> #{pair[2]}"
    elsif error.is_a?(Errno::EACCES) and not detail.empty?
      # a directory on the way that this user may not enter is the reason, wherever it is
      closed = TarStore.closed_above(detail)
      base  += " (this user may not enter #{closed})" unless closed.nil?
    end
    return ( detail.empty? ) ? base : "#{base}: #{detail}"
  end

  #
  # Why something failed, as a report puts it: the message of an error of
  # this library or of the system, else the class too (a bug shows as one).
  #
  def self.reason_of (error)
    if error.is_a?(Error) or error.is_a?(SystemCallError)
      return message_of(error)
    end
    return "#{error.class}: #{error.message}"
  end

end
