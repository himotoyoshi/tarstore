require "digest"

require_relative "../tarstore"

module TarStore

  #
  # What a mounted store shows: the same tree as the server, read-only.
  # This part knows nothing of FUSE (see TarStore::FUSE for that); it
  # answers with Ruby values, so that it can be tried without a mount.
  #
  #   mount = TarStore::Mount.new(store)
  #   mount.attributes("cam/2025/01/02")        # an Attributes, or nil
  #   mount.entries("cam/2025/01/02")           # [[name, Attributes], ...], or nil
  #   file = mount.open("cam/2025/01/02/0900.jpg")
  #   mount.read(file, 0, 65536)
  #
  # Paths are bytes, without a leading "/"; "" is the root.
  #
  # A directory, once listed, is remembered for cache seconds: what is
  # asked about the names in it is answered from that listing, without
  # looking at the disk or an index again. A file manager asks about every
  # file it shows, one at a time, so this matters for a directory of many
  # files. What changes in the store is seen once the listing is older
  # than that.
  #
  class Mount

    #
    #   ino       : a number of the path, the same each time it is mounted
    #   directory : true for a directory
    #   size, mtime : of a file; a directory has size 0, and the time of
    #                 the directory on disk, or, for one that is only in
    #                 tars, the time the store was mounted (a tar keeps none)
    #   nsec      : the part of mtime under one second (0 where none is kept)
    #
    Attributes = Struct.new(:ino, :directory, :size, :mtime, :nsec)

    # the most names kept in remembered listings, all together
    NAMES_KEPT = 2_000_000

    # longer names can not be used through the kernel (NAME_MAX); they are not shown
    NAME_MAX = 255

    # for how many seconds a listing is remembered, unless told
    CACHE = 60

    attr_reader :cache

    #
    #   store  : a Store
    #   cache  : for how many seconds a listing is remembered (0: not at all)
    #   ignore : names never shown (Ignore::DEFAULT); [] to show everything
    #   clock  : what tells the time, in seconds (for tests)
    #
    def initialize (store, cache: CACHE, ignore: Ignore::DEFAULT, clock: nil)
      unless cache.is_a?(Numeric) and cache >= 0
        raise ArgumentError, "cache should be a number of seconds, 0 or more"
      end
      @store    = store
      @cache    = cache
      @ignore   = Ignore.new(ignore)
      @clock    = clock || lambda { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      @mounted  = Time.now.to_i
      @space    = nil
      # path => [when it was listed, { name => Attributes }], oldest first
      @listings = {}
      @kept     = 0
      # for the listings and the space, when several threads answer
      @lock     = Mutex.new
    end

    # the Attributes of a path, or nil if nothing is there; Errno::EACCES
    # if the directory it would be in can not be read
    def attributes (path)
      path = path.b
      if path.empty?
        return Attributes.new(1, true, 0, *directory_time(path))
      end
      if @ignore.ignored_path?(path)
        return nil
      end
      parent, name = Names.split_last(path)
      listing = remembered(parent)
      unless listing.nil?
        return listing[name]
      end
      if name.bytesize > NAME_MAX
        return nil
      end
      # a name that is both a directory and a file is a directory (Store#locate)
      if @store.directory?(path)
        return Attributes.new(Mount.ino_of(path), true, 0, *directory_time(path))
      end
      location = @store.locate(path)
      unless location.nil?
        return Attributes.new(Mount.ino_of(path), false, location.size, location.mtime, location.nsec || 0)
      end
      # not "no such file" when the truth is "not allowed to look"
      refuse_unreadable(parent, list: false)
      return nil
    end

    # [[name, Attributes], ...] of the names in a directory, or nil if it is
    # not one; Errno::EACCES if it can not be read
    def entries (path)
      path    = path.b
      listing = remembered(path)
      if listing.nil?
        listing = list(path)
        if listing.nil?
          return nil
        end
      end
      return listing.to_a
    end

    #
    # A file to read (a Store::Location), or nil if there is no file at
    # the path. A directory gives nil too (also a name that is both, which
    # is shown as a directory): ask attributes to tell them apart.
    #
    def open (path)
      path = path.b
      attributes = attributes(path)
      if attributes.nil? or attributes.directory
        return nil
      end
      return @store.locate(path)
    end

    # up to size bytes of a file from offset; "" at or after its end
    def read (location, offset, size)
      if offset >= location.size or size <= 0
        return "".b
      end
      return @store.read_range(location, offset, [size, location.size - offset].min)
    end

    #
    # [block size, blocks, files, free files] of the file system the store is on, for
    # statfs, remembered for 10 seconds; nil where that can not be told
    # (only Linux is asked). A file system with no size makes Samba take
    # it for broken.
    #
    def space
      now = @clock.call
      return @lock.synchronize {
        if @space.nil? or now - @space[0] >= 10
          @space = [now, Mount.statvfs(@store.root)]
        end
        @space[1]
      }
    end

    # statvfs(3) through Fiddle: [f_frsize, f_blocks, f_files, f_ffree], or nil
    def self.statvfs (path)
      unless RUBY_PLATFORM.include?("linux")
        return nil
      end
      begin
        require "fiddle"
        @statvfs ||= statvfs_function
        function, layout = @statvfs
        buffer = "\0".b * 256
        if function.call(path.to_s, buffer) != 0
          return nil
        end
        # unsigned long f_bsize, f_frsize; then f_blocks, f_bfree, f_bavail, f_files, ...
        _bsize, frsize, blocks, _bfree, _bavail, files, free_files = buffer.unpack(layout)
        return frsize, blocks, files, free_files
      rescue LoadError, StandardError
        return nil
      end
    end

    #
    # [the function, the layout of its struct]. On 64-bit Linux, all the
    # numbers are unsigned long. On 32-bit Linux, the counts are 64-bit in
    # statvfs64 of glibc (statvfs would fail on a file system of more
    # than 2 ** 32 blocks) and in statvfs of musl.
    #
    def self.statvfs_function
      arguments = [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      if [0].pack("J").bytesize == 8
        return Fiddle::Function.new(Fiddle::Handle::DEFAULT["statvfs"], arguments, Fiddle::TYPE_INT), "L!7"
      end
      name = ( RUBY_PLATFORM.include?("musl") ) ? "statvfs" : "statvfs64"
      return Fiddle::Function.new(Fiddle::Handle::DEFAULT[name], arguments, Fiddle::TYPE_INT), "L2Q5"
    end

    #
    # A number for a path that stays the same from one mount to the next
    # (Samba and others take it for the identity of a file): the first 8
    # bytes of its SHA-1, without the top bit. 1 is the root. Two paths
    # get the same number with a chance of about n * n / 2 ** 64.
    #
    def self.ino_of (path)
      if path.empty?
        return 1
      end
      number = Digest::SHA1.digest(path.b).unpack("Q>")[0] >> 1
      return ( number < 2 ) ? number + 2 : number
    end

    private

    # the remembered listing of a directory, if it is not too old
    def remembered (path)
      if @cache <= 0
        return nil
      end
      now = @clock.call
      return @lock.synchronize {
        found = @listings[path]
        if found.nil?
          nil
        elsif now - found[0] >= @cache
          drop(path)
          nil
        else
          found[1]
        end
      }
    end

    # lists a directory: { name => Attributes }, remembered; nil if it is not one
    def list (path)
      listing = @store.children(path)
      if listing.nil?
        refuse_unreadable(path, list: true)
        return nil
      end
      names = {}
      listing.dirs.each { |name|
        name = name.b
        if visible?(name)
          inner = Names.join_path(path, name)
          names[name] = Attributes.new(Mount.ino_of(inner), true, 0, *directory_time(inner))
        end
      }
      # the store lists no file under the name of a directory
      listing.files.each { |file|
        name = file.name.b
        if visible?(name)
          names[name] = Attributes.new(Mount.ino_of(Names.join_path(path, name)), false, file.size, file.mtime,
                                       file.nsec || 0)
        end
      }
      remember(path, names)
      return names
    end

    #
    # Raises Errno::EACCES if the store has a directory at the path that
    # the user who reads the store may not use: the store itself takes
    # that for no directory. Looking up a name in it needs the right to
    # search it (x); listing it needs the right to read it (r) too.
    #
    def refuse_unreadable (path, list:)
      directory = ( path.empty? ) ? @store.root : File.join(@store.root, path)
      begin
        unless File.lstat(directory).directory?
          return
        end
      rescue SystemCallError
        # not there: nothing to tell
        return
      end
      unless File.executable?(directory)
        raise Errno::EACCES, directory
      end
      if list
        begin
          Dir.open(directory) { |_directory| }
        rescue Errno::EACCES
          raise
        rescue SystemCallError
        end
      end
    end

    # [seconds, nanoseconds] of the time of a directory on disk; the mount time for one only in tars
    def directory_time (path)
      directory = ( path.empty? ) ? @store.root : File.join(@store.root, path)
      begin
        # the root may be given through a link; under it, links are not part of the store
        stat = ( path.empty? ) ? File.stat(directory) : File.lstat(directory)
        if stat.directory?
          return stat.mtime.to_i, stat.mtime.nsec
        end
      rescue SystemCallError
      end
      return @mounted, 0
    end

    def visible? (name)
      return ( name.bytesize <= NAME_MAX and not @ignore.ignored?(name) )
    end

    def remember (path, names)
      if @cache <= 0
        return
      end
      now = @clock.call
      @lock.synchronize {
        drop(path)
        @listings[path] = [now, names]
        @kept += names.size
        # the oldest go first; the newest stays even if it is larger than the limit
        while @kept > NAMES_KEPT and @listings.size > 1
          drop(@listings.first[0])
        end
      }
    end

    # with @lock held
    def drop (path)
      found = @listings.delete(path)
      unless found.nil?
        @kept -= found[1].size
      end
    end

  end

end
