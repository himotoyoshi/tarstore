module TarStore

  #
  # The settings of a store, read from ROOT/tarstore.yml.
  #
  #   depth: 2                        # which level of directories becomes tars
  #   series_depth: 0                 # how many leading levels name a series
  #                                   # (a camera, a product); the newest directory
  #                                   # of each series is left open by seal
  #   seal_after: 259200              # seconds of quiet before a directory is packed
  #   remove_sealed: false            # remove the loose files after packing
  #   remove_after: 2592000           # ... this many seconds after the tar was made
  #   time_pattern: "%Y/%m/%d/%H%M"   # how a path tells its time (strptime)
  #   time_skip: 0                    # leading path components the pattern skips
  #   time_zone: "+09:00"             # the zone of those times (default: local)
  #   index_dir: /var/tarstore-index  # where indexes go when they can not be
  #                                   # beside the tar (an absolute path)
  #
  # The file holds nothing but "key: value" lines and # comments: no
  # nesting, no lists, no multi-line values. It is read here without a
  # YAML library, and any language can read it by splitting lines at ":".
  #
  class Config

    FILE_NAME = "tarstore.yml"

    KEYS = {
      "depth"         => :positive,
      "series_depth"  => :count,
      "seal_after"    => :count,
      "remove_sealed" => :boolean,
      "remove_after"  => :count,
      "time_pattern"  => :string,
      "time_skip"     => :count,
      "time_zone"     => :zone,
      "index_dir"     => :absolute,
    }.freeze

    attr_reader :path, :depth, :series_depth, :seal_after, :remove_sealed, :remove_after,
                :time_pattern, :time_skip, :time_zone, :index_dir

    # the settings of a store; the defaults if it has no tarstore.yml
    # the path of the file is kept absolute: every message names it the same way
    def self.load (root)
      path = File.join(TarStore.full_path(root), FILE_NAME)
      unless file_in?(TarStore.full_path(root))
        return new({}, nil)
      end
      return new(parse(File.binread(path), path), path)
    end

    #
    # true if the directory has a tarstore.yml. One that can not be looked
    # at (a directory above that this user can not enter) is a ConfigError,
    # not a store without settings.
    #
    def self.file_in? (directory)
      path = File.join(directory, FILE_NAME)
      begin
        return File.stat(path).file?
      rescue Errno::ENOENT, Errno::ENOTDIR
        return false
      rescue Errno::EACCES => error
        # said by the directory that is closed, without the path: a tarstore.yml may not be there at all
        raise ConfigError, "can not look for #{FILE_NAME}: #{TarStore.message_of(error).delete_suffix(": #{path}")}"
      rescue SystemCallError => error
        raise ConfigError, "can not look for #{FILE_NAME}: #{TarStore.message_of(error)}"
      end
    end

    #
    # Where a path stands in the store above it: [the root, its depth,
    # the level of the path, the Config] from the nearest tarstore.yml
    # above, where level 1 is right under the root. depth is nil if
    # tarstore.yml gives none. nil if there is no tarstore.yml above.
    #
    # A path that reaches into a store only through a symbolic link (its
    # real path has a tarstore.yml above, the path as given has none) is a
    # ConfigError: the lock and the settings of that store would be passed
    # by.
    #
    def self.store_above (path)
      found = walk_up(TarStore.full_path(path))
      if found.nil?
        real = TarStore.real_path_of(path)
        unless real.nil? or real == TarStore.full_path(path)
          through = walk_up(real)
          unless through.nil?
            raise ConfigError, "#{path} is in the store #{through[0]} through a symbolic link: " +
                               "give its path in the store"
          end
        end
      end
      return found
    end

    # store_above for a full path, without the test of links
    def self.walk_up (full)
      below  = []
      parent = full
      64.times {
        below.unshift(File.basename(parent))
        upper = File.dirname(parent)
        break if upper == parent
        parent = upper
        if file_in?(parent)
          config = load(parent)
          return [parent, config.depth, below.size, config]
        end
      }
      return nil
    end
    private_class_method :walk_up

    #
    # [depth, level] of a path in the store above it, for telling which
    # tar files in it are plain files (Names.reserved_at?). Without a
    # store, or with a tarstore.yml that can not be read: [nil, 1], no
    # depth, so that no tar file name is taken for a plain file.
    #
    def self.place_in_store (path)
      store = store_above_or_nil(path)
      return ( store.nil? ) ? [nil, 1] : [store[1], store[2]]
    end

    #
    # The directory of indexes for a path (a tar, or where one goes): the
    # one of the store above it (Config#index_dir_given), else the one
    # given. A tarstore.yml that can not be read leaves the one given:
    # reading a tar does not stop on the settings of a store.
    #
    def self.index_dir_for (path, given)
      store = store_above_or_nil(path)
      return ( store.nil? ) ? given : store[3].index_dir_given(given)
    end

    #
    # The same, before tars or indexes are written or removed there: the
    # settings must all be known (check_for_writing), and the directory of
    # indexes must be the one of this store (StoreIndexDir#claim).
    #
    def self.index_dir_to_write (path, given)
      store = store_above(path)
      store[3].check_for_writing unless store.nil?
      index_dir = ( store.nil? ) ? given : store[3].index_dir_given(given)
      index_dir.claim if index_dir.respond_to?(:claim)
      return index_dir
    end

    #
    # A setting this version does not know may be one of a later tarstore
    # that changes how the store is written: reading passes over it,
    # writing stops (ConfigError).
    #
    def check_for_writing
      unless @unknown.empty?
        raise ConfigError, "#{where}: unknown setting: #{@unknown.join(", ")} " +
                           "(it is passed over when reading; a command that writes stops)"
      end
      return true
    end

    # store_above, but nil for a tarstore.yml that can not be read
    def self.store_above_or_nil (path)
      begin
        return store_above(path)
      rescue ConfigError
        return nil
      end
    end
    private_class_method :store_above_or_nil

    # { key => value as text } of the "key: value" lines
    def self.parse (text, path = FILE_NAME)
      values = {}
      TarStore.name_text(text).scrub("?").each_line.with_index(1) { |line, number|
        indented = line.match?(/\A[ \t]+\S/)
        line = line.strip
        next if line.empty? or line.start_with?("#")
        # the file is flat: an indented line would be read as a setting of its own
        if indented
          raise ConfigError, "#{path}:#{number}: an indented line (the settings are not nested)"
        end
        match = /\A([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.*)\z/.match(line)
        if match.nil?
          raise ConfigError, "#{path}:#{number}: not a \"key: value\" line"
        end
        if values.key?(match[1])
          raise ConfigError, "#{path}:#{number}: #{match[1]} is given twice"
        end
        values[match[1]] = unquote(match[2], path, number)
      }
      return values
    end

    # a value without its quotes, or without the comment that follows it
    def self.unquote (text, path, number)
      quote = text[0]
      if quote == "\"" or quote == "'"
        close = text.index(quote, 1)
        rest  = ( close.nil? ) ? nil : text[( close + 1 )..-1].strip
        if close.nil? or not ( rest.empty? or rest.start_with?("#") )
          raise ConfigError, "#{path}:#{number}: quotes do not match"
        end
        return text[1...close]
      end
      return text.sub(/\s+#.*\z/, "").strip
    end

    # the offset of a zone such as "+09:00" or "UTC", in seconds
    def self.zone_offset (text)
      if text == "UTC" or text == "Z"
        return 0
      end
      match = /\A([+-])(\d\d):?(\d\d)\z/.match(text)
      if match.nil?
        return nil
      end
      seconds = match[2].to_i * 3600 + match[3].to_i * 60
      return ( match[1] == "-" ) ? -seconds : seconds
    end

    def initialize (values, path)
      @path          = path
      @depth         = nil
      @series_depth  = 0
      @seal_after    = nil
      @remove_sealed = false
      @remove_after  = nil
      @time_pattern  = nil
      @time_skip     = 0
      @time_zone     = nil
      @index_dir     = nil
      # settings of a later tarstore: a reader passes over them, a writer stops (check_for_writing)
      @unknown       = []
      values.each { |key, text|
        kind = KEYS[key]
        if kind.nil?
          @unknown << key
          next
        end
        instance_variable_set("@" + key, convert(key, kind, text))
      }
      unless @depth.nil? or @series_depth < @depth
        raise ConfigError, "#{where}: series_depth should be less than depth"
      end
    end

    #
    # The depth to work with: the one given, else the one of the file.
    # ArgumentError if there is none, or if the two differ. of names the
    # store in the messages.
    #
    def depth_given (depth, of = "the store")
      found = depth || @depth
      unless found.is_a?(Integer) and found >= 1
        raise ArgumentError, "#{of} has no depth: give it or write it in #{FILE_NAME}"
      end
      unless @depth.nil? or @depth == found
        raise ArgumentError, "depth #{found} was given, but #{where} says #{@depth}"
      end
      return found
    end

    #
    # The directory of indexes to work with. With index_dir in the file, that
    # one: a directory given (index_dir, or else TARSTORE_INDEX_DIR) that is
    # another one raises ArgumentError, as indexes put in two places would
    # leave old ones behind where the tars are made again. Without it, the
    # one given (nil leaves TARSTORE_INDEX_DIR to Index.candidates).
    #
    def index_dir_given (given)
      if @index_dir.nil?
        return given
      end
      named = "index_dir"
      if given.nil? or given.empty?
        given = ENV["TARSTORE_INDEX_DIR"]
        named = "TARSTORE_INDEX_DIR"
      end
      unless given.nil? or given.empty? or File.expand_path(given) == File.expand_path(@index_dir)
        raise ArgumentError, "#{named} gives #{given}, but #{where} says index_dir: #{@index_dir}"
      end
      return StoreIndexDir.new(@index_dir, File.dirname(@path))
    end

    #
    # The index_dir of a tarstore.yml: a directory of indexes that belongs
    # to one store. An index in it is named by the path of its tar under
    # the root of the store, so it is found again when the store is moved,
    # or reached through another path. Used as the path of the directory.
    #
    class StoreIndexDir < String

      # the file in the directory of indexes that names the store it belongs to
      OWNER_FILE = ".tarstore-store"

      attr_reader :root

      def initialize (path, root)
        super(path)
        @root = root
      end

      # the real path of the root of the store
      def real_root
        if @real_root.nil?
          begin
            @real_root = TarStore.name_text(File.realpath(@root.to_s))
          rescue SystemCallError
            @real_root = TarStore.full_path(@root)
          end
        end
        return @real_root
      end

      #
      # Before a command writes or removes indexes here: the directory
      # must be the one of this store. A copy of a store (or a second
      # store) with the same index_dir would else remove and write over
      # the indexes of the first. The first writer writes the real path of
      # its root in OWNER_FILE (write: false only checks); a store at
      # another place is refused.
      #
      def claim (write: true)
        owner_file = File.join(self, OWNER_FILE)
        begin
          owner = File.binread(owner_file).chomp
        rescue Errno::ENOENT
          owner = nil
        rescue SystemCallError => error
          raise ConfigError, "index_dir #{self}: #{OWNER_FILE} can not be read: #{TarStore.message_of(error)}"
        end
        if owner.nil?
          write_owner(owner_file) if write
          return true
        end
        unless owner.b == real_root.b
          raise ConfigError, "index_dir #{self} is the one of the store at #{TarStore.name_text(owner)} " +
                             "(as its #{OWNER_FILE} says): a copy of a store needs an index_dir of its own; " +
                             "if the store was moved here, write #{real_root} in that file"
        end
        return true
      end

      private

      # a directory of indexes that can not be made or written is told when an index is written there
      def write_owner (owner_file)
        begin
          FileUtils.mkdir_p(self)
          temporary = TarStore.temporary_beside(owner_file, "owner")
          File.open(temporary, File::WRONLY | File::CREAT | File::EXCL, 0644) { |file|
            file.write(real_root + "\n")
            file.fsync
          }
          TarStore.reached("written under a working name", temporary)
          begin
            File.link(temporary, owner_file)
            TarStore.reached("named without replacing (link)", owner_file)
          rescue Errno::EEXIST
            # another writer claimed it meanwhile: its claim is checked
            File.unlink(temporary)
            return claim
          ensure
            TarStore.remove_quietly(temporary) if File.exist?(temporary)
          end
          TarStore.sync_directory(self)
        rescue SystemCallError
          return false
        end
        return true
      end

    end

    private

    # the file the messages name: its path, or its name when it was not read from a file
    def where
      return @path || FILE_NAME
    end

    def convert (key, kind, text)
      case kind
      when :positive, :count
        least = ( kind == :positive ) ? 1 : 0
        unless text.match?(/\A\d+\z/) and text.to_i >= least
          raise ConfigError, "#{where}: #{key} should be an integer of #{least} or more"
        end
        return text.to_i
      when :boolean
        case text
        when "true"
          return true
        when "false"
          return false
        end
        raise ConfigError, "#{where}: #{key} should be true or false"
      when :absolute
        unless text.start_with?("/")
          raise ConfigError, "#{where}: #{key} should be an absolute path"
        end
        return text
      when :zone
        offset = Config.zone_offset(text)
        if offset.nil?
          raise ConfigError, "#{where}: #{key} should look like +09:00"
        end
        return offset
      else
        if text.empty?
          raise ConfigError, "#{where}: #{key} is empty"
        end
        return text
      end
    end

  end

end
