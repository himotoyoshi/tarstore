require "etc"
require "socket"

require_relative "mount"

module TarStore

  #
  # A read-only FUSE file system in plain Ruby, for Linux: the requests of
  # the kernel are read from /dev/fuse and answered there, with no gem and
  # no libfuse library. Only fusermount (of the fuse package) is needed, to
  # mount. See Session for the requests answered.
  #
  # The kernel and this agree on the version of the protocol when they
  # start (INIT): 7.9 and later are taken, and what a newer kernel offers
  # (larger reads, keeping read data between opens) is used when it is there.
  #
  module FUSE

    ROOT_ID = 1

    # the requests (include/uapi/linux/fuse.h)
    LOOKUP       = 1
    FORGET       = 2
    GETATTR      = 3
    SETATTR      = 4
    READLINK     = 5
    SYMLINK      = 6
    MKNOD        = 8
    MKDIR        = 9
    UNLINK       = 10
    RMDIR        = 11
    RENAME       = 12
    LINK         = 13
    OPEN         = 14
    READ         = 15
    WRITE        = 16
    STATFS       = 17
    RELEASE      = 18
    FSYNC        = 20
    SETXATTR     = 21
    GETXATTR     = 22
    LISTXATTR    = 23
    REMOVEXATTR  = 24
    FLUSH        = 25
    INIT         = 26
    OPENDIR      = 27
    READDIR      = 28
    RELEASEDIR   = 29
    FSYNCDIR     = 30
    ACCESS       = 34
    CREATE       = 35
    INTERRUPT    = 36
    DESTROY      = 38
    BATCH_FORGET = 42
    FALLOCATE    = 43
    RENAME2      = 45
    COPY_FILE_RANGE = 47
    TMPFILE      = 51

    # the requests that would change something
    WRITING = [SETATTR, SYMLINK, MKNOD, MKDIR, UNLINK, RMDIR, RENAME, LINK, WRITE, SETXATTR,
               REMOVEXATTR, CREATE, FALLOCATE, RENAME2, COPY_FILE_RANGE, TMPFILE].freeze

    # the requests that get no answer
    UNANSWERED = [FORGET, BATCH_FORGET, INTERRUPT].freeze

    # error numbers of Linux (other systems number some of them otherwise)
    ENOENT  = 2
    EIO     = 5
    EBADF   = 9
    EACCES  = 13
    ENOTDIR = 20
    EISDIR  = 21
    EINVAL  = 22
    EROFS   = 30
    ENOSYS  = 38
    EPROTO  = 71

    # flags of INIT
    ASYNC_READ      = 1 << 0
    AUTO_INVAL_DATA = 1 << 12
    MAX_PAGES       = 1 << 22

    # flags of the answer to OPEN
    KEEP_CACHE = 1 << 1

    # the newest minor version of the protocol this knows, and the oldest it takes
    MINOR        = 31
    OLDEST_MINOR = 9

    # the most bytes asked for in one READ, when the kernel lets it be more than 128 KiB
    PAGES     = 256
    PAGE_SIZE = 4096

    # a request is read with a buffer of this size (the kernel wants room for a WRITE of max_write)
    BUFFER_SIZE = 135168
    MAX_WRITE   = 4096

    S_IFDIR = 0o040000
    S_IFREG = 0o100000
    DT_DIR  = 4
    DT_REG  = 8

    HEADER_SIZE = 40

    YEAR = 365 * 24 * 3600

    #
    # Answers the requests of the kernel for one mount until the store is
    # unmounted. One thread takes every request and answers it at once,
    # except a read of a large file: that goes to other threads, so that
    # while a large file is read, a directory can still be listed. (More
    # threads for everything would be slower: answering a request is
    # mostly Ruby, and Ruby runs one thread at a time.)
    #
    #   LOOKUP, GETATTR, OPEN, READ, RELEASE, OPENDIR, READDIR, RELEASEDIR,
    #   STATFS, ACCESS, FORGET, BATCH_FORGET, INIT, DESTROY: answered
    #   every request that would change something: EROFS
    #   READLINK: EINVAL (there are no links); the others: ENOSYS
    #
    # A name that is not there is answered with a time for which the
    # kernel may remember that, so that a file manager that looks again
    # and again for desktop.ini does not come here each time.
    #
    class Session

      # an error number to answer with
      class Failure < StandardError
        attr_reader :errno
        def initialize (errno)
          super("error #{errno}")
          @errno = errno
        end
      end

      #
      #   device : the open /dev/fuse (anything with sysread and syswrite)
      #   mount  : a Mount
      #   uid, gid : the owner shown for every file
      #   umask  : taken away from 0444 for files and 0555 for directories
      #   errors : where failures are written (nil: nowhere)
      #   large  : a file of more bytes than this is read by the other threads
      #
      def initialize (device, mount, uid: Process.euid, gid: Process.egid, umask: 0o022, errors: $stderr,
                      large: LARGE)
        @device  = device
        @mount   = mount
        @large   = large
        @uid     = uid
        @gid     = gid
        @umask   = umask
        @errors  = errors
        # the kernel takes whole seconds and nanoseconds (0 .. 999999999); a year is more than enough
        cache    = [mount.cache, YEAR].min
        @valid   = cache.floor
        @nsec    = [( ( cache - @valid ) * 1_000_000_000 ).floor, 999_999_999].min
        # nodeid => path, path => nodeid: one entry of each for every file and
        # directory the kernel remembers, so they are kept small (one frozen
        # String serves both)
        @paths   = { ROOT_ID => "".b.freeze }
        @ids     = { @paths[ROOT_ID] => ROOT_ID }
        # nodeid => how many lookups the kernel holds, where that is more than
        # one: most nodes are looked up once, and are not written down here
        @counts  = {}
        # nodeid => [device, inode] of the file read for it when it was last opened
        # (the loose file, or the tar): a tar repaired or made again under its
        # name changes it, while the size and time of the member stay the same
        @sources = {}
        @next_id = ROOT_ID + 1
        # file handles: fh => a Store::Location, or the entries of a directory
        @handles = {}
        @next_fh = 1
        @minor   = nil
        @keep_cache = false
        @finished   = false
        # for the tables above, when several threads answer
        @lock       = Mutex.new
      end

      # the minor version agreed on with the kernel (nil before INIT)
      attr_reader :minor

      # how many nodes the kernel knows of, the root among them
      def node_count
        return @lock.synchronize { @paths.size }
      end

      #
      # Answers requests until the store is unmounted. threads is how many
      # threads read large files; with 0, this thread answers everything,
      # one request after another.
      #
      def run (threads = 0)
        queue   = Queue.new
        workers = Array.new(threads) {
          Thread.new {
            Thread.current.report_on_exception = false
            while ( request = queue.pop )
              reply(request)
            end
          }
        }
        begin
          until @finished
            begin
              request = @device.sysread(BUFFER_SIZE)
            rescue Errno::EINTR, Errno::EAGAIN, Errno::ENOENT
              # a signal, or a request taken back by the kernel meanwhile
              next
            rescue Errno::ENODEV, Errno::ECONNABORTED, EOFError
              # unmounted, or the connection was taken away (fusectl abort)
              break
            end
            if threads > 0 and large_read?(request)
              queue << request
            else
              reply(request)
            end
          end
        ensure
          workers.size.times { queue << nil }
          workers.each(&:join)
        end
        return nil
      end

      # the answer to one request (bytes), or nil when it gets none
      def handle (request)
        if request.bytesize < HEADER_SIZE
          return nil
        end
        length, opcode, unique, nodeid, _uid, _gid, _pid, _rest = request.unpack("LLQQLLLL")
        body = request.byteslice(HEADER_SIZE, length - HEADER_SIZE).to_s
        if @minor.nil? and opcode != INIT
          return answer(unique, EIO)
        end
        if UNANSWERED.include?(opcode)
          received(opcode, nodeid, body)
          return nil
        end
        begin
          return answer(unique, 0, respond(opcode, nodeid, body))
        rescue Errno::ENOENT, NotFound
          return answer(unique, ENOENT)
        rescue Errno::EACCES
          return answer(unique, EACCES)
        rescue Failure => failure
          return answer(unique, failure.errno)
        rescue StandardError => error
          # whatever goes wrong with one request (a broken index, a bug) fails that request only
          path = @lock.synchronize { @paths[nodeid] }
          note("#{path.inspect}: #{error.class}: #{TarStore.message_of(error)}")
          return answer(unique, EIO)
        end
      end

      private

      #
      # Answers one request. handle fails a request on any StandardError;
      # here the rest (out of memory, too deep) fails it too, so that a
      # thread that reads large files never dies and leaves reads waiting.
      #
      def reply (request)
        begin
          answer = handle(request)
        rescue SignalException, SystemExit
          raise
        rescue Exception => error
          note("#{error.class}: #{TarStore.message_of(error)}")
          answer = answer(request.unpack("x8Q")[0], EIO)
        end
        unless answer.nil?
          write(answer)
        end
      end

      # a READ of a file larger than @large
      def large_read? (request)
        if request.bytesize < HEADER_SIZE + 8 or request.unpack("xxxxL")[0] != READ
          return false
        end
        fh       = request.byteslice(HEADER_SIZE, 8).unpack("Q")[0]
        location = @lock.synchronize { @handles[fh] }
        return ( location.is_a?(Store::Location) and location.size > @large )
      end

      def refuse (errno)
        raise Failure.new(errno)
      end

      def write (answer)
        begin
          @device.syswrite(answer)
        rescue Errno::ENOENT
          # the request was taken back meanwhile (interrupted)
        rescue Errno::ENODEV, Errno::ECONNABORTED
          @finished = true
        rescue StandardError => error
          # the kernel did not take the answer: that request fails, the others go on
          note("an answer was not taken: #{TarStore.message_of(error)}")
        end
      end

      # writes a failure; a place to write that is gone (a closed pipe) stops nothing
      def note (text)
        if @errors
          begin
            @errors.puts "tarstore: #{text}"
          rescue StandardError
          end
        end
      end

      def answer (unique, errno, body = "".b)
        if errno != 0
          body = "".b
        end
        # what was read from a file may come tagged otherwise; the answer is bytes
        body = body.b unless body.encoding == Encoding::BINARY
        return [16 + body.bytesize, -errno, unique].pack("LlQ") + body
      end

      # the body of the answer to a request that gets one; raises Failure for an error
      def respond (opcode, nodeid, body)
        case opcode
        when INIT       then return init(body)
        when LOOKUP     then return lookup(nodeid, body)
        when GETATTR    then return getattr(nodeid)
        when OPEN       then return open_file(nodeid, body)
        when READ       then return read(body)
        when RELEASE, RELEASEDIR then return release(body)
        when OPENDIR    then return open_directory(nodeid)
        when READDIR    then return read_directory(body)
        when STATFS     then return statfs
        when ACCESS     then return access(body)
        when DESTROY
          @finished = true
          return "".b
        when READLINK   then refuse(EINVAL)
        end
        if WRITING.include?(opcode)
          refuse(EROFS)
        end
        refuse(ENOSYS)
      end

      def received (opcode, nodeid, body)
        case opcode
        when FORGET
          @lock.synchronize { forget(nodeid, body.unpack("Q")[0].to_i) }
        when BATCH_FORGET
          # no more than the body holds, whatever the count says
          count = [body.unpack("L")[0].to_i, ( body.bytesize - 8 ) / 16].min
          @lock.synchronize {
            count.times { |i|
              id, lookups = body.byteslice(8 + i * 16, 16).to_s.unpack("QQ")
              forget(id, lookups.to_i) unless id.nil?
            }
          }
        end
        # INTERRUPT: not acted on; the request is answered when it is done, which is soon
      end

      def init (body)
        major, minor, max_readahead, flags = body.unpack("LLLL")
        if major.nil? or major < 7 or ( major == 7 and minor < OLDEST_MINOR )
          note("the kernel speaks FUSE #{major}.#{minor}, 7.#{OLDEST_MINOR} or later is needed")
          refuse(EPROTO)
        end
        if major > 7
          # the kernel asks again with 7
          return [7, MINOR].pack("LL") + "\0".b * 16
        end
        @minor = [minor, MINOR].min
        wanted = flags & ( ASYNC_READ | AUTO_INVAL_DATA )
        pages  = 0
        if @minor >= 28 and flags & MAX_PAGES != 0
          wanted |= MAX_PAGES
          pages   = PAGES
        end
        @keep_cache = ( wanted & AUTO_INVAL_DATA != 0 )
        readahead = [max_readahead, 131072].min
        # max_background 16, congestion_threshold 12
        head = [7, @minor, readahead, wanted, 16, 12, MAX_WRITE].pack("LLLLSSL")
        if @minor < 23
          return head
        end
        # time_gran 1, max_pages, the rest unused
        return head + [1, pages, 0].pack("LSS") + "\0".b * 32
      end

      def lookup (parent, body)
        name = body.split("\0", 2)[0].to_s.b
        path = child_path(parent, name)
        # a name is one component (the kernel sends no other): anything else is no such name
        attributes = ( name.empty? or name.include?("/") ) ? nil : @mount.attributes(path)
        if attributes.nil?
          # no such name, remembered by the kernel as long as a listing is here
          return [0, 0, @valid, 0, @nsec, 0].pack("QQQQLL") + attr(Mount::Attributes.new(0, false, 0, 0))
        end
        # made before the lookup is counted: a failure here must not leave a count that the kernel never takes back
        packed = attr(attributes)
        id = @lock.synchronize {
          found = @ids[path]
          if found.nil?
            # the first lookup: a count of one is not written down
            found = node_for(path)
          else
            @counts[found] = @counts.fetch(found, 1) + 1
          end
          found
        }
        return [id, 0, @valid, @valid, @nsec, @nsec].pack("QQQQLL") + packed
      end

      def getattr (nodeid)
        attributes = @mount.attributes(path_of(nodeid))
        if attributes.nil?
          refuse(ENOENT)
        end
        return [@valid, @nsec, 0].pack("QLL") + attr(attributes)
      end

      def open_file (nodeid, body)
        flags = body.unpack("L")[0].to_i
        if flags & 3 != 0
          refuse(EROFS)
        end
        path     = path_of(nodeid)
        location = @mount.open(path)
        if location.nil?
          attributes = @mount.attributes(path)
          refuse( ( attributes and attributes.directory ) ? EISDIR : ENOENT )
        end
        fh   = add_handle(location)
        keep = ( @keep_cache and same_source?(nodeid, location) )
        return [fh, ( keep ) ? KEEP_CACHE : 0, 0].pack("QLL")
      end

      def read (body)
        fh, offset, size = body.unpack("QQL")
        location = @lock.synchronize { @handles[fh] }
        unless location.is_a?(Store::Location)
          refuse(EBADF)
        end
        begin
          return @mount.read(location, offset, size)
        rescue NotFound
          # it was there when opened: it changed or went away while it was read
          refuse(EIO)
        end
      end

      def release (body)
        fh = body.unpack("Q")[0]
        @lock.synchronize { @handles.delete(fh) }
        return "".b
      end

      def open_directory (nodeid)
        path    = path_of(nodeid)
        entries = @mount.entries(path)
        if entries.nil?
          refuse( ( @mount.attributes(path) ) ? ENOTDIR : ENOENT )
        end
        parent = ( path.empty? ) ? "".b : Names.split_last(path)[0]
        list   = [[".".b, Mount.ino_of(path), DT_DIR], ["..".b, Mount.ino_of(parent), DT_DIR]]
        entries.each { |name, attributes|
          list << [name, attributes.ino, ( attributes.directory ) ? DT_DIR : DT_REG]
        }
        return [add_handle(list), 0, 0].pack("QLL")
      end

      def read_directory (body)
        fh, offset, size = body.unpack("QQL")
        list = @lock.synchronize { @handles[fh] }
        unless list.is_a?(Array)
          refuse(EBADF)
        end
        out   = "".b
        index = offset
        while index < list.size
          name, ino, type = list[index]
          length = 24 + name.bytesize
          padded = ( length + 7 ) & ~7
          if out.bytesize + padded > size
            break
          end
          # the offset of an entry tells where the next one is
          out << [ino, index + 1, name.bytesize, type].pack("QQLL") << name << "\0".b * ( padded - length )
          index += 1
        end
        return out
      end

      #
      # the size of the file system the store is on, with no block free
      # (nothing can be written); the inodes as they are there (df -i)
      #
      def statfs
        size, blocks, files, free_files = @mount.space
        if size.nil? or size <= 0
          size, blocks, files, free_files = PAGE_SIZE, 0, 0, 0
        end
        # blocks, bfree, bavail, files, ffree, bsize, namelen, frsize, padding, spare[6]
        return [blocks, 0, 0, files, free_files || 0, size, Mount::NAME_MAX, size, 0].pack("QQQQQLLLL") + "\0".b * 24
      end

      # only sent without default_permissions
      def access (body)
        mask = body.unpack("L")[0].to_i
        if mask & 2 != 0
          refuse(EROFS)
        end
        return "".b
      end

      # struct fuse_attr
      def attr (attributes)
        if attributes.directory
          mode  = S_IFDIR | ( 0o555 & ~@umask )
          links = 2
        else
          mode  = S_IFREG | ( 0o444 & ~@umask )
          links = 1
        end
        size  = attributes.size
        mtime = attributes.mtime
        nsec  = attributes.nsec || 0
        return [attributes.ino, size, ( size + 511 ) / 512, mtime, mtime, mtime,
                nsec, nsec, nsec, mode, links, @uid, @gid, 0, PAGE_SIZE, 0].pack("QQQqqqLLLLLLLLLL")
      end

      def path_of (nodeid)
        path = @lock.synchronize { @paths[nodeid] }
        if path.nil?
          refuse(ENOENT)
        end
        return path
      end

      def child_path (parent, name)
        return Names.join_path(path_of(parent), name)
      end

      # with @lock held
      def node_for (path)
        id = @ids[path]
        if id.nil?
          id = @next_id
          @next_id += 1
          # frozen, a Hash takes the String itself as a key, and makes no copy of it
          path = path.freeze
          @ids[path] = id
          @paths[id] = path
        end
        return id
      end

      # with @lock held
      def forget (id, lookups)
        if id == ROOT_ID or not @paths.key?(id)
          return
        end
        left = @counts.fetch(id, 1) - lookups
        if left > 1
          @counts[id] = left
          return
        end
        if left == 1
          @counts.delete(id)
          return
        end
        @counts.delete(id)
        @sources.delete(id)
        @ids.delete(@paths.delete(id))
      end

      #
      # Whether a file is opened from the same file on disk as the last time
      # (the first time counts as the same: the kernel holds no pages yet).
      # If not, the kernel must drop the pages it keeps: they are the old
      # contents, though the size and the time did not change.
      #
      def same_source? (nodeid, location)
        source = [location.device, location.inode]
        return @lock.synchronize {
          before = @sources[nodeid]
          @sources[nodeid] = source
          before.nil? or before == source
        }
      end

      def add_handle (value)
        return @lock.synchronize {
          fh = @next_fh
          @next_fh += 1
          @handles[fh] = value
          fh
        }
      end

    end

    # how many threads read large files, by default
    THREADS = 4

    # a file of more bytes than this is read by those threads (a read of a smaller one is short)
    LARGE = 1024 * 1024

    # the programs that mount for a user, the newer first
    FUSERMOUNT = ["fusermount3", "fusermount"].freeze

    def self.fusermount
      directories = ENV["PATH"].to_s.split(File::PATH_SEPARATOR) + ["/bin", "/usr/bin", "/sbin", "/usr/sbin"]
      not_allowed = nil
      FUSERMOUNT.each { |name|
        directories.each { |directory|
          path = File.join(directory, name)
          if File.file?(path)
            if File.executable?(path)
              return path
            end
            not_allowed ||= path
          end
        }
      }
      unless not_allowed.nil?
        raise Error, "this user may not run #{not_allowed} (on some systems, only the group fuse may run it)"
      end
      raise Error, "fusermount was not found (it comes with the fuse package)"
    end

    #
    # Mounts an empty FUSE file system at a directory with fusermount, and
    # gives the open /dev/fuse to answer its requests on. options is the
    # -o of fusermount ("ro,allow_other,...").
    #
    def self.mount (mountpoint, options)
      program = fusermount
      ours, theirs = UNIXSocket.pair
      begin
        pid = Process.spawn({ "_FUSE_COMMFD" => theirs.fileno.to_s }, program, "-o", options, "--",
                            mountpoint, theirs.fileno => theirs)
        theirs.close
        begin
          device = ours.recv_io(File, "r+")
        rescue SocketError, SystemCallError, EOFError
          device = nil
        end
        _, status = Process.wait2(pid)
        if device.nil? or not status.success?
          device.close if device
          raise Error, "can not mount #{mountpoint} (#{program} failed)"
        end
        return device
      ensure
        ours.close
        theirs.close unless theirs.closed?
      end
    end

    #
    # The settings of the store, checked before anything is mounted, as the
    # other commands check them: a broken tarstore.yml (ConfigError), or a
    # depth or a directory of indexes that it does not take (ArgumentError).
    # The store itself is made only in the process that answers.
    #
    def self.check_settings (root, store_options)
      config = Config.load(root)
      unless store_options[:depth].nil?
        config.depth_given(store_options[:depth])
      end
      config.index_dir_given(store_options[:index_dir])
      return true
    end

    #
    # Mounts a store read-only at a directory and answers for it until it
    # is unmounted (fusermount -u, or the signal INT or TERM to this
    # process; a second signal stops the answering at once, if the mount
    # is still in use). True if it ended without a failure, false if not.
    #
    # The answering is done by a child process. Run as root, user must be
    # given: that process reads the store as that user, with the user's
    # groups, and root only mounts and unmounts. Then other users may read
    # the mount (allow_other), as Samba needs. Everyone who can reach the
    # mount can read all that this user can read in the store: files are
    # shown with the mode 444 less umask, whatever their own modes are.
    #
    #   cache         : for how many seconds a listing is remembered (Mount),
    #                   and the list of the tars of a directory (listing_ttl
    #                   of the Store, unless it is given)
    #   ignore        : names never shown (Mount)
    #   umask         : see Session
    #   threads       : how many threads read large files (0: none, all in one)
    #   allow_other   : let other users read the mount; a user other than
    #                   root needs user_allow_other in /etc/fuse.conf
    #   store_options : the other options are for Store.new (depth:, index_dir:, ...)
    #
    def self.serve (root, mountpoint, cache: Mount::CACHE, ignore: Ignore::DEFAULT, umask: 0o022,
                    allow_other: false, user: nil, threads: THREADS, out: $stdout, err: $stderr,
                    **store_options)
      unless RUBY_PLATFORM.include?("linux")
        raise Error, "mount works on Linux only"
      end
      account, allow_other = account_for(user, allow_other, Process.euid)
      mountpoint = File.expand_path(mountpoint)
      unless File.directory?(mountpoint)
        raise Error, "not a directory: #{mountpoint}"
      end
      # the kernel lists a mount by its real path: with a link in the path given,
      # the mount would not be found again, and so not unmounted
      mountpoint = File.realpath(mountpoint)
      check_settings(root, store_options)
      options = ["ro", "nosuid", "nodev", "default_permissions", "fsname=tarstore", "subtype=tarstore"]
      options << "allow_other" if allow_other
      # the signals are taken before anything is mounted: a signal at any time after that unmounts
      signals    = 0
      child      = nil
      mark       = nil
      unmounting = false
      # the answering was stopped from here, by the second signal
      killed     = false
      unmount_now = lambda {
        unless unmounting
          unmounting = true
          Thread.new { unmount_ours(mountpoint, mark) }
        end
      }
      stopping = lambda { |_signal|
        signals += 1
        if child.nil?
          # not answering yet: the code below sees the signal and stops
        elsif signals == 1
          unmount_now.call
        else
          # still in use after the first: stop answering now (the kernel then fails what is asked)
          killed = true
          begin
            Process.kill("KILL", child)
          rescue SystemCallError
          end
        end
      }
      previous = ["INT", "TERM"].map { |signal| [signal, trap(signal, &stopping)] }
      device   = nil
      status   = nil
      begin
        device = mount(mountpoint, options.join(","))
        # which mount is ours: only that one is ever unmounted
        mark = topmost(mountpoint)
        if signals > 0
          return true
        end
        child = fork {
          code = 1
          begin
            # the parent unmounts on these; this one ends when the kernel says so
            trap("INT", "IGNORE")
            trap("TERM", "IGNORE")
            unless account.nil?
              Process.initgroups(account.name, account.gid)
              Process::GID.change_privilege(account.gid)
              Process::UID.change_privilege(account.uid)
            end
            # a store this user can not read would be shown as an empty tree: refuse it now
            begin
              Dir.open(root) { |_directory| }
            rescue SystemCallError => error
              who = ( account.nil? ) ? "this user" : "the user #{account.name}"
              raise Error, "#{who} can not read the store #{root}: #{TarStore.message_of(error)}"
            end
            store   = Store.new(root, **{ listing_ttl: cache }.merge(store_options))
            session = Session.new(device, Mount.new(store, cache: cache, ignore: ignore), umask: umask, errors: err)
            out.puts "tarstore: #{root} is mounted at #{mountpoint}"
            out.flush
            session.run(threads)
            code = 0
          rescue Exception => error
            begin
              err.puts "tarstore: #{TarStore.message_of(error)}"
            rescue StandardError
            end
          ensure
            begin
              err.flush
            rescue StandardError
            end
            exit!(code)
          end
        }
        device.close
        device = nil
        # a signal that came while forking
        if signals > 0
          unmount_now.call
        end
        _, status = Process.wait2(child)
        # stopped from outside, it could not say why itself (not said when it was stopped from here)
        stopped = ( killed ) ? nil : stopped_message(status, mountpoint)
        unless stopped.nil?
          begin
            err.puts "tarstore: #{stopped}"
          rescue StandardError
          end
        end
      ensure
        previous.each { |signal, handler| trap(signal, handler) }
        device.close if device and not device.closed?
        # whatever ended this (the child by itself, an error, a signal): the mount should not stay
        unless device.nil? and child.nil? and mark.nil?
          mark ||= topmost(mountpoint)
          unmount_ours(mountpoint, mark) unless mark.nil?
        end
      end
      # success? is nil for a process that a signal ended
      return ( status.nil? or status.success? == true )
    end

    #
    # What to say when the process that answers has ended (a
    # Process::Status): nil if it ended by itself (it then said why, if
    # it failed), a text if a signal stopped it. The kernel stops a
    # process with KILL when the server has no memory left.
    #
    def self.stopped_message (status, mountpoint)
      unless status.signaled?
        return nil
      end
      name = Signal.signame(status.termsig) || status.termsig.to_s
      return "the process that answers the kernel was stopped by the signal #{name}: unmounting #{mountpoint}"
    end

    #
    # [the account to read the store as (nil: the one who runs this),
    # allow_other] for a user name given or not, and the user who runs this
    #
    def self.account_for (user, allow_other, euid)
      if user.nil?
        if euid == 0
          raise ArgumentError, "run as root, give --user NAME: the user whose rights the store is read with " +
                               "(--user root to read it as root)"
        end
        return nil, allow_other
      end
      unless euid == 0
        raise ArgumentError, "a user to read the store as can only be given when run as root"
      end
      begin
        account = Etc.getpwnam(user)
      rescue ArgumentError
        raise ArgumentError, "no such user: #{user}"
      end
      # the mount is root's: without allow_other, not even that user could read it
      return account, true
    end

    #
    # [mount id, device] of the mount on top at a directory, if it is a
    # mount of tarstore; nil otherwise. From /proc/self/mountinfo (or the
    # text given): "ID PARENT MAJOR:MINOR ROOT MOUNTPOINT ... - TYPE SOURCE ...".
    #
    def self.topmost (mountpoint, mountinfo = nil)
      begin
        mountinfo ||= File.read("/proc/self/mountinfo")
      rescue SystemCallError
        return nil
      end
      found = nil
      mountinfo.each_line { |line|
        fields = line.split(" ")
        separator = fields.index("-")
        if separator.nil? or fields.size < 5
          next
        end
        # mountinfo writes space, tab, newline and backslash as \040, \011, \012, \134
        point = fields[4].gsub(/\\([0-7]{3})/) { $1.to_i(8).chr }
        if point.b == mountpoint.b
          # a later line is a mount over an earlier one
          found = [fields[0], fields[2], fields[separator + 1]]
        end
      }
      if found.nil? or found[2] != "fuse.tarstore"
        return nil
      end
      return found[0, 2]
    end

    #
    # Unmounts the mount marked, lazily if it is busy, but only while it is
    # still the one on top at the directory: never one that was under it,
    # or one made there later. False if nothing was unmounted.
    #
    def self.unmount_ours (mountpoint, mark)
      if mark.nil? or topmost(mountpoint) != mark
        return false
      end
      return unmount(mountpoint, quiet: true)
    end

    # unmounts whatever is on top at the directory, lazily if it is busy; false if that failed
    def self.unmount (mountpoint, quiet: false)
      redirect = { [:out, :err] => ( quiet ) ? File::NULL : :err }
      return system(fusermount, "-u", "-z", "--", mountpoint, redirect) == true
    end

  end

end
