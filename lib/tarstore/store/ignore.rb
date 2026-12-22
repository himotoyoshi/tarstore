module TarStore

  #
  # Names that are never shown: the server and the mount leave them out of
  # listings, and a path with one of them in any part is not there.
  # Patterns as File.fnmatch takes them, in any letter case.
  #
  class Ignore

    #
    # Names that the systems which mount a share look for by themselves:
    # looking for them should not reach the disk or an index.
    #
    DEFAULT = ["._*", ".DS_Store", ".localized", ".hidden", ".Spotlight-V100", ".Trashes",
               ".fseventsd", ".TemporaryItems", ".metadata_never_index",
               ".metadata_never_index_unless_rootfs", ".metadata_direct_scope_only", "Icon\r",
               "desktop.ini", "Thumbs.db"].freeze

    def initialize (patterns = DEFAULT)
      unless patterns.is_a?(Array) and patterns.all? { |pattern| pattern.is_a?(String) }
        raise ArgumentError, "ignore should be an array of strings"
      end
      @patterns = patterns.map { |pattern| pattern.b }.freeze
      # a pattern without a wildcard or an escape matches only itself (ignoring
      # case): looked up at once; the others go through File.fnmatch
      literal, @globs = @patterns.partition { |pattern| not pattern.match?(/[*?\[\\{]/n) }
      @names = literal.map { |pattern| pattern.downcase }.to_h { |pattern| [pattern, true] }.freeze
    end

    def empty?
      return @patterns.empty?
    end

    def ignored? (name)
      name = name.b
      # File.fnmatch does not take NUL; no ignored name has one
      if name.include?("\0")
        return false
      end
      # downcase of bytes changes A-Z only, as FNM_CASEFOLD does
      if @names.key?(name.downcase)
        return true
      end
      return @globs.any? { |pattern| File.fnmatch(pattern, name, File::FNM_DOTMATCH | File::FNM_CASEFOLD) }
    end

    # true if any part of a path ("a/b/c") is ignored
    def ignored_path? (path)
      # a path with NUL is not ignored but refused later (File.fnmatch does not take it)
      if @patterns.empty? or path.include?("\0")
        return false
      end
      return path.b.split("/").any? { |part| ignored?(part) }
    end

    # a Store::Listing without the ignored names (nil stays nil)
    def filter (listing)
      if listing.nil? or @patterns.empty?
        return listing
      end
      return Store::Listing.new(listing.dirs.reject { |name| ignored?(name) },
                                listing.files.reject { |file| ignored?(file.name) })
    end

  end

end
