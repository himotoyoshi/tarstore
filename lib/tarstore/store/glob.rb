module TarStore

  #
  # A pattern of paths in a store, as a shell gives them (File.fnmatch with
  # FNM_PATHNAME and FNM_EXTGLOB), matched against the whole path:
  #
  #   *      any part of a name, not across "/"
  #   **/    any number of directories, none too
  #   ?      one character
  #   [a-z]  one character of the set
  #   {a,b}  one of the choices
  #   \*     the character * itself
  #
  # As in the shell, a name that starts with "." is matched only by a
  # pattern that starts with "." there. Upper and lower case differ.
  #
  # It also tells which directories can hold a path that matches, so that
  # the others are not listed at all.
  #
  class Glob

    FLAGS = File::FNM_PATHNAME | File::FNM_EXTGLOB
    # the characters that make a part of the pattern more than a name
    SPECIAL = /[*?\[{\\]/

    attr_reader :pattern

    def initialize (pattern)
      unless pattern.is_a?(String) and not pattern.empty?
        raise ArgumentError, "a pattern must be a String that is not empty"
      end
      @pattern = pattern
      @parts   = pattern.split("/", -1)
      # a choice that holds a "/" ({a,b/c}) spans parts: no directory is passed over then
      @whole   = pattern.match?(/\{[^}]*\/[^}]*\}/)
    end

    # true if the path (a String in the store) matches
    def match? (path)
      return Glob.fnmatch(@pattern, path)
    end

    #
    # The directories at the start of the pattern that hold no wildcard, as
    # components ([] for none): where every path that matches lies.
    #
    def start
      if @whole
        return []
      end
      found = []
      @parts[0...-1].each { |part|
        break if part.empty? or part.match?(SPECIAL)
        found << part
      }
      return found
    end

    #
    # False if no path under the directory of these components can match;
    # true if one may.
    #
    def may_hold? (parts)
      if @whole
        return true
      end
      parts.each_with_index { |part, index|
        wanted = @parts[index]
        if wanted == "**"
          return true
        end
        # the last part of the pattern is a file: a directory can not be it
        if wanted.nil? or index >= @parts.size - 1
          return false
        end
        unless Glob.fnmatch(wanted, TarStore.name_text(part))
          return false
        end
      }
      return true
    end

    # File.fnmatch, byte for byte when the path is not UTF-8
    def self.fnmatch (pattern, path)
      if path.encoding == Encoding::UTF_8 and path.valid_encoding?
        return File.fnmatch?(pattern, path, FLAGS)
      end
      return File.fnmatch?(pattern.b, path.b, FLAGS)
    end

  end

end
