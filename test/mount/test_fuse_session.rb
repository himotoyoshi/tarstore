require_relative "../helper"
require_relative "../../lib/tarstore/fuse"

# the requests of the kernel, given by hand: what goes through /dev/fuse
class TestFUSESession < TarStoreTest

  F = TarStore::FUSE

  # stands for /dev/fuse: gives the requests, keeps the answers, then says unmounted
  class Device
    attr_reader :answers
    def initialize (requests)
      @requests = requests.dup
      @answers  = []
    end
    def sysread (_size)
      raise Errno::ENODEV if @requests.empty?
      return @requests.shift
    end
    def syswrite (data)
      @answers << data
      return data.bytesize
    end
  end

  def setup
    super
    @root    = build_store
    @store   = TarStore::Store.new(@root)
    @session = F::Session.new(Device.new([]), TarStore::Mount.new(@store), uid: 1000, gid: 100, errors: nil)
    @unique  = 0
  end

  def teardown
    @store.close
    super
  end

  def request (opcode, nodeid, body = "".b)
    @unique += 1
    return [40 + body.bytesize, opcode, @unique, nodeid, 0, 0, 0, 0].pack("LLQQLLLL") + body.b
  end

  # [errno, body] of the answer; checks its header
  def ask (opcode, nodeid = 1, body = "".b)
    answer = @session.handle(request(opcode, nodeid, body))
    length, error, unique = answer.unpack("LlQ")
    assert_equal [answer.bytesize, @unique], [length, unique]
    return -error, answer.byteslice(16..-1)
  end

  def init (minor = 31, flags = F::ASYNC_READ | F::AUTO_INVAL_DATA | F::MAX_PAGES)
    return ask(F::INIT, 0, [7, minor, 131072, flags].pack("LLLL"))
  end

  # [nodeid, attr values] of a name
  def lookup (parent, name)
    errno, body = ask(F::LOOKUP, parent, name + "\0")
    assert_equal 0, errno
    nodeid, _generation, entry_valid = body.unpack("QQQ")
    return nodeid, body.byteslice(40, 88).unpack("QQQqqqLLLLLLLLLL"), entry_valid
  end

  def walk (path)
    path.split("/").inject(1) { |nodeid, name| lookup(nodeid, name)[0] }
  end

  # the attributes carry the part of the time under one second
  def test_times_under_one_second
    file = File.join(@root, "cam/2022/01/01/0900.jpg")
    File.utime(Time.at(1_500_000_000, 123_456_789, :nsec), Time.at(1_500_000_000, 123_456_789, :nsec), file)
    nsec = File.mtime(file).nsec
    init
    _nodeid, attr, _valid = lookup(walk("cam/2022/01/01"), "0900.jpg")
    assert_equal [1_500_000_000] * 3 + [nsec] * 3, attr[3, 6]
  end

  def test_nothing_is_answered_before_init
    assert_equal F::EIO, ask(F::GETATTR)[0]
  end

  def test_init_with_a_new_kernel
    errno, body = init
    assert_equal 0, errno
    assert_equal 64, body.bytesize
    major, minor, readahead, flags, _bg, _congestion, max_write, _gran, pages = body.unpack("LLLLSSLLS")
    assert_equal [7, 31, 131072, 4096, 256], [major, minor, readahead, max_write, pages]
    assert_equal F::ASYNC_READ | F::AUTO_INVAL_DATA | F::MAX_PAGES, flags
    assert_equal 31, @session.minor
  end

  # the kernel of CentOS 6 (2.6.32) speaks 7.13: the short answer, no larger reads
  def test_init_with_an_old_kernel
    errno, body = init(13, F::ASYNC_READ)
    assert_equal 0, errno
    assert_equal 24, body.bytesize
    assert_equal [7, 13, F::ASYNC_READ], body.unpack("LLxxxxL")
    # what is not offered is not taken
    assert_equal 0, init(13, 0)[1].unpack("LLLL")[3]
    # 7.36 and later are answered as 7.31
    assert_equal 31, init(40)[1].unpack("LL")[1]
  end

  def test_a_kernel_too_old_is_refused
    assert_equal F::EPROTO, init(8)[0]
    assert_nil @session.minor
  end

  def test_lookup_and_getattr
    init
    nodeid, attr, valid = lookup(1, "cam")
    assert_operator nodeid, :>=, 2
    assert_equal 60, valid
    assert_equal F::S_IFDIR | 0o555, attr[9]
    assert_equal [1000, 100], attr[11, 2]
    file, attr = lookup(walk("cam/2021/01/02"), "0910.jpg")
    assert_equal [TarStore::Mount.ino_of("cam/2021/01/02/0910.jpg"), 10, 1], attr[0, 3]
    assert_equal F::S_IFREG | 0o444, attr[9]
    # a second lookup gives the same node
    assert_equal file, lookup(walk("cam/2021/01/02"), "0910.jpg")[0]
    errno, body = ask(F::GETATTR, file)
    assert_equal [0, 60], [errno, body.unpack("Q")[0]]
    assert_equal 10, body.byteslice(16, 88).unpack("QQ")[1]
    assert_equal 0, ask(F::GETATTR, 1)[0]
    assert_equal F::ENOENT, ask(F::GETATTR, 9999)[0]
  end

  # a name that is not there is a node 0, kept by the kernel as long as a listing
  def test_lookup_of_nothing
    init
    nodeid, _attr, valid = lookup(walk("cam/2022/01/01"), "desktop.ini")
    assert_equal [0, 60], [nodeid, valid]
    assert_equal 0, lookup(1, "nothing")[0]
  end

  def test_umask_and_cache_time
    session = F::Session.new(Device.new([]), TarStore::Mount.new(@store, cache: 1.5), umask: 0o027, errors: nil)
    session.handle(request(F::INIT, 0, [7, 31, 0, 0].pack("LLLL")))
    answer  = session.handle(request(F::LOOKUP, 1, "cam\0"))
    _nodeid, _generation, entry_valid, attr_valid, entry_nsec = answer.byteslice(16..-1).unpack("QQQQL")
    assert_equal [1, 1, 500_000_000], [entry_valid, attr_valid, entry_nsec]
    assert_equal F::S_IFDIR | 0o550, answer.byteslice(16 + 40, 88).unpack("QQQqqqLLLL")[9]
  end

  # a tar repaired (par2) or copied back keeps the size and time of its
  # members: the pages the kernel keeps of the old tar must be dropped
  def test_a_tar_put_back_under_its_name
    init
    file = walk("cam/2021/01/03/0900.jpg")
    open_flags = lambda {
      errno, body = ask(F::OPEN, file, [0, 0].pack("LL"))
      assert_equal 0, errno
      fh, flags = body.unpack("QL")
      assert_equal [0, "tar-- 0103"], ask(F::READ, file, [fh, 0, 4096, 0].pack("QQLL"))
      ask(F::RELEASE, file, [fh, 0].pack("QL"))
      flags
    }
    assert_equal F::KEEP_CACHE, open_flags.call
    assert_equal F::KEEP_CACHE, open_flags.call
    tar   = File.join(@root, "cam/2021.tar")
    stat  = File.stat(tar)
    other = tar + ".new"
    File.binwrite(other, File.binread(tar))
    File.utime(stat.atime, stat.mtime, other)
    File.rename(other, tar)
    assert_equal 0, open_flags.call
    assert_equal F::KEEP_CACHE, open_flags.call
    # a loose file is told by its own inode
    loose = walk("cam/2022/01/01/0900.jpg")
    fh    = ask(F::OPEN, loose, [0, 0].pack("LL"))[1].unpack("Q")[0]
    ask(F::RELEASE, loose, [fh, 0].pack("QL"))
    path  = File.join(@root, "cam/2022/01/01/0900.jpg")
    stat  = File.stat(path)
    File.binwrite(path + ".new", File.binread(path))
    File.utime(stat.atime, stat.mtime, path + ".new")
    File.rename(path + ".new", path)
    assert_equal 0, ask(F::OPEN, loose, [0, 0].pack("LL"))[1].unpack("QL")[1]
  end

  def test_reading_a_file
    init
    file = walk("cam/2021/01/02/0910.jpg")
    errno, body = ask(F::OPEN, file, [0, 0].pack("LL"))
    assert_equal 0, errno
    fh, flags = body.unpack("QL")
    assert_equal F::KEEP_CACHE, flags
    assert_equal [0, "late- 0910"], ask(F::READ, file, [fh, 0, 4096, 0].pack("QQLL"))
    assert_equal [0, "0910"], ask(F::READ, file, [fh, 6, 4096, 0].pack("QQLL"))
    assert_equal [0, ""], ask(F::READ, file, [fh, 10, 4096, 0].pack("QQLL"))
    assert_equal 0, ask(F::RELEASE, file, [fh, 0].pack("QL"))[0]
    assert_equal F::EBADF, ask(F::READ, file, [fh, 0, 4096, 0].pack("QQLL"))[0]
    # a name beyond ASCII
    one = walk("cam/2021/数字/１.txt")
    fh  = ask(F::OPEN, one, [0, 0].pack("LL"))[1].unpack("Q")[0]
    assert_equal [0, "one\n"], ask(F::READ, one, [fh, 0, 100, 0].pack("QQLL"))
  end

  def test_open_for_writing_and_a_directory
    init
    file = walk("cam/2021/01/02/0910.jpg")
    assert_equal F::EROFS, ask(F::OPEN, file, [1, 0].pack("LL"))[0]
    assert_equal F::EROFS, ask(F::OPEN, file, [2, 0].pack("LL"))[0]
    assert_equal F::EISDIR, ask(F::OPEN, walk("cam"), [0, 0].pack("LL"))[0]
    assert_equal F::ENOTDIR, ask(F::OPENDIR, file, [0, 0].pack("LL"))[0]
  end

  # [[name, ino, offset of the next, type], ...] of a READDIR answer
  def dirents (body)
    entries = []
    position = 0
    while position < body.bytesize
      ino, offset, length, type = body.byteslice(position, 24).unpack("QQLL")
      entries << [body.byteslice(position + 24, length), ino, offset, type]
      position += ( 24 + length + 7 ) & ~7
    end
    return entries
  end

  def test_reading_a_directory
    init
    directory = walk("cam/2021/01/02")
    fh = ask(F::OPENDIR, directory, [0, 0].pack("LL"))[1].unpack("Q")[0]
    errno, body = ask(F::READDIR, directory, [fh, 0, 4096, 0].pack("QQLL"))
    assert_equal 0, errno
    entries = dirents(body)
    assert_equal [".", "..", "0900.jpg", "0910.jpg", "0920.jpg"], entries.map { |entry| entry[0] }
    assert_equal [1, 2, 3, 4, 5], entries.map { |entry| entry[2] }
    assert_equal [F::DT_DIR, F::DT_DIR, F::DT_REG, F::DT_REG, F::DT_REG], entries.map { |entry| entry[3] }
    assert_equal TarStore::Mount.ino_of("cam/2021/01/02/0900.jpg"), entries[2][1]
    # a small buffer: the rest comes from the offset the kernel was given
    first = dirents(ask(F::READDIR, directory, [fh, 0, 70, 0].pack("QQLL"))[1])
    assert_equal [".", ".."], first.map { |entry| entry[0] }
    rest  = dirents(ask(F::READDIR, directory, [fh, 2, 4096, 0].pack("QQLL"))[1])
    assert_equal ["0900.jpg", "0910.jpg", "0920.jpg"], rest.map { |entry| entry[0] }
    assert_equal [0, ""], ask(F::READDIR, directory, [fh, 5, 4096, 0].pack("QQLL"))
    assert_equal 0, ask(F::RELEASEDIR, directory, [fh, 0].pack("QL"))[0]
    assert_equal F::EBADF, ask(F::READDIR, directory, [fh, 0, 4096, 0].pack("QQLL"))[0]
    # the root
    fh = ask(F::OPENDIR, 1, [0, 0].pack("LL"))[1].unpack("Q")[0]
    assert_equal [".", "..", "cam", "other"], dirents(ask(F::READDIR, 1, [fh, 0, 4096, 0].pack("QQLL"))[1]).map { |entry| entry[0] }
  end

  def test_what_would_write_is_refused
    init
    [F::SETATTR, F::MKDIR, F::UNLINK, F::RMDIR, F::RENAME, F::WRITE, F::CREATE, F::SETXATTR].each { |opcode|
      assert_equal F::EROFS, ask(opcode, 1, "\0" * 64)[0], opcode
    }
    assert_equal F::EINVAL, ask(F::READLINK, 1)[0]
    assert_equal F::ENOSYS, ask(F::GETXATTR, 1, "\0" * 16)[0]
    assert_equal F::ENOSYS, ask(99, 1)[0]
    assert_equal [0, ""], ask(F::ACCESS, 1, [4, 0].pack("LL"))
    assert_equal F::EROFS, ask(F::ACCESS, 1, [2, 0].pack("LL"))[0]
    errno, body = ask(F::STATFS)
    assert_equal [0, 80], [errno, body.bytesize]
  end

  # the size of the file system the store is on, nothing free; Samba takes a size of 0 for broken
  def test_statfs
    mount = TarStore::Mount.new(@store)
    def mount.space
      return 4096, 1000, 50, 20
    end
    session = F::Session.new(Device.new([]), mount, errors: nil)
    session.handle(request(F::INIT, 0, [7, 13, 0, 0].pack("LLLL")))
    body = session.handle(request(F::STATFS, 1)).byteslice(16..-1)
    assert_equal [1000, 0, 0, 50, 20, 4096, 255, 4096], body.unpack("QQQQQLLL")
    # where it can not be told
    def mount.space
      return nil
    end
    body = session.handle(request(F::STATFS, 1)).byteslice(16..-1)
    assert_equal [0, 0, 0, 0, 0, 4096, 255, 4096], body.unpack("QQQQQLLL")
  end

  def test_forget
    init
    file = walk("cam/2021/01/02/0910.jpg")
    lookup(walk("cam/2021/01/02"), "0910.jpg")
    count = @session.node_count
    assert_nil @session.handle(request(F::FORGET, file, [1].pack("Q")))
    assert_equal count, @session.node_count
    assert_nil @session.handle(request(F::FORGET, file, [1].pack("Q")))
    assert_equal count - 1, @session.node_count
    assert_equal F::ENOENT, ask(F::GETATTR, file)[0]
    # several at once
    directory = walk("cam/2021/01/02")
    other     = walk("other")
    batch = [2, 0, directory, 99, other, 99].pack("LLQQQQ")
    assert_nil @session.handle(request(F::BATCH_FORGET, 0, batch))
    assert_equal F::ENOENT, ask(F::GETATTR, other)[0]
    # the root is never forgotten
    assert_nil @session.handle(request(F::FORGET, 1, [5].pack("Q")))
    assert_equal 0, ask(F::GETATTR, 1)[0]
    assert_nil @session.handle(request(F::INTERRUPT, 0, [1].pack("Q")))
  end

  # the kernel may remember millions of files: one of them costs one path, and no count while it is looked up once
  def test_the_table_of_nodes_is_kept_small
    init
    file = walk("cam/2021/01/02/0910.jpg")
    paths, ids, counts = [:@paths, :@ids, :@counts].map { |name| @session.instance_variable_get(name) }
    assert_equal({}, counts)
    assert paths[file].frozen?
    # opened once, the session remembers which file on disk it came from
    fh = ask(F::OPEN, file, [0, 0].pack("LL"))[1].unpack("Q")[0]
    assert_equal 0, ask(F::RELEASE, file, [fh, 0].pack("QL"))[0]
    assert @session.instance_variable_get(:@sources).key?(file)
    assert_same paths[file], ids.keys.find { |key| key == paths[file] }
    # a second lookup is counted, and the count goes away with it
    lookup(walk("cam/2021/01/02"), "0910.jpg")
    assert_equal 2, counts[file]
    assert_equal 5, counts.size
    count = @session.node_count
    assert_nil @session.handle(request(F::FORGET, file, [1].pack("Q")))
    refute counts.key?(file)
    assert_equal count, @session.node_count
    # forgetting nothing takes nothing away
    assert_nil @session.handle(request(F::FORGET, file, [0].pack("Q")))
    assert_equal count, @session.node_count
    assert_nil @session.handle(request(F::FORGET, file, [1].pack("Q")))
    assert_equal count - 1, @session.node_count
    refute ids.key?("cam/2021/01/02/0910.jpg".b)
    refute paths.key?(file)
    refute @session.instance_variable_get(:@sources).key?(file)
    # looked up again, it is a new node: a number is never used twice
    again = lookup(walk("cam/2021/01/02"), "0910.jpg")[0]
    refute_equal file, again
    assert_equal count, @session.node_count
  end

  def test_run_until_unmounted
    requests = [request(F::INIT, 0, [7, 13, 0, 0].pack("LLLL")), request(F::LOOKUP, 1, "cam\0"),
                request(F::FORGET, 2, [1].pack("Q")), request(F::GETATTR, 1)]
    device  = Device.new(requests)
    session = F::Session.new(device, TarStore::Mount.new(@store), errors: nil)
    session.run
    assert_equal 3, device.answers.size
    assert device.answers.all? { |answer| answer.unpack("Ll")[1] == 0 }
    # DESTROY ends it at once
    device  = Device.new([request(F::INIT, 0, [7, 13, 0, 0].pack("LLLL")), request(F::DESTROY, 0),
                          request(F::GETATTR, 1)])
    F::Session.new(device, TarStore::Mount.new(@store), errors: nil).run
    assert_equal 2, device.answers.size
  end

  # stands for /dev/fuse read by several threads at the same time
  class SharedDevice < Device
    def initialize (requests)
      super
      @lock = Mutex.new
    end
    def sysread (size)
      return @lock.synchronize { super }
    end
    def syswrite (data)
      return @lock.synchronize { super }
    end
  end

  # a read of a large file goes to another thread; the rest is answered at once meanwhile
  def test_large_reads_go_to_other_threads
    slow = TarStore::Mount.new(@store)
    def slow.read (location, offset, size)
      sleep 0.3
      return super
    end
    [[0, 1.2], [4, 0.9]].each { |threads, limit|
      # every file counts as large here
      session = F::Session.new(SharedDevice.new([]), slow, errors: nil, large: 0)
      session.handle(request(F::INIT, 0, [7, 13, 0, 0].pack("LLLL")))
      file  = lookup_in(session, "cam/2021/01/02/0910.jpg")
      fh    = session.handle(request(F::OPEN, file, [0, 0].pack("LL"))).byteslice(16, 8).unpack("Q")[0]
      reads = Array.new(4) { request(F::READ, file, [fh, 0, 4096, 0, 0, 0].pack("QQLLLL")) }
      device = SharedDevice.new(reads + [request(F::GETATTR, 1)])
      session.instance_variable_set(:@device, device)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      session.run(threads)
      took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      assert_equal 5, device.answers.size
      assert device.answers.all? { |answer| answer.unpack("Ll")[1] == 0 }
      bodies = device.answers.map { |answer| answer.byteslice(16..-1) }
      assert_equal 4, bodies.count("late- 0910")
      if threads == 0
        assert_operator took, :>=, limit
        # in the order asked
        assert_equal "late- 0910", bodies[0]
      else
        assert_operator took, :<, limit
        # the GETATTR did not wait for the reads
        assert_equal 16 + 104, device.answers[0].bytesize
      end
    }
    # a small file is read at once, in the thread that takes the requests
    session = F::Session.new(SharedDevice.new([]), slow, errors: nil)
    session.handle(request(F::INIT, 0, [7, 13, 0, 0].pack("LLLL")))
    file = lookup_in(session, "cam/2021/01/02/0910.jpg")
    fh   = session.handle(request(F::OPEN, file, [0, 0].pack("LL"))).byteslice(16, 8).unpack("Q")[0]
    device = SharedDevice.new([request(F::READ, file, [fh, 0, 4096, 0, 0, 0].pack("QQLLLL")), request(F::GETATTR, 1)])
    session.instance_variable_set(:@device, device)
    session.run(4)
    assert_equal "late- 0910", device.answers[0].byteslice(16..-1)
  end

  # a thread that reads large files meets an error beyond StandardError: that read fails, the rest go on
  def test_a_read_that_fails_badly
    broken = TarStore::Mount.new(@store)
    def broken.read (location, offset, size)
      @times = ( @times || 0 ) + 1
      raise NoMemoryError, "simulated" if @times == 1
      return super
    end
    errors  = StringIO.new
    session = F::Session.new(SharedDevice.new([]), broken, errors: errors, large: 0)
    session.handle(request(F::INIT, 0, [7, 13, 0, 0].pack("LLLL")))
    file = lookup_in(session, "cam/2021/01/02/0910.jpg")
    fh   = session.handle(request(F::OPEN, file, [0, 0].pack("LL"))).byteslice(16, 8).unpack("Q")[0]
    reads  = Array.new(3) { request(F::READ, file, [fh, 0, 4096, 0, 0, 0].pack("QQLLLL")) }
    device = SharedDevice.new(reads)
    session.instance_variable_set(:@device, device)
    session.run(1)
    assert_equal [-F::EIO, 0, 0], device.answers.map { |answer| answer.unpack("Ll")[1] }.sort
    assert_match(/NoMemoryError: simulated/, errors.string)
  end

  # the connection taken away (fusectl abort) ends the session as an unmount does
  def test_an_aborted_connection_ends
    device = SharedDevice.new([])
    def device.sysread (_size)
      raise Errno::ECONNABORTED
    end
    assert_nil F::Session.new(device, TarStore::Mount.new(@store), errors: nil).run(2)
  end

  def lookup_in (session, path)
    path.split("/").inject(1) { |nodeid, name|
      session.handle(request(F::LOOKUP, nodeid, name + "\0")).byteslice(16, 8).unpack("Q")[0]
    }
  end

  # the answers of the requests, each asked by one of several threads at the same time
  def ask_from_threads (session, requests, threads = 8)
    queue = Queue.new
    requests.each { |request| queue << request }
    answers = Queue.new
    # no thread begins before all are there
    start   = Queue.new
    workers = Array.new(threads) {
      Thread.new {
        start.pop
        loop {
          request = begin
            queue.pop(true)
          rescue ThreadError
            break
          end
          answers << session.handle(request)
        }
      }
    }
    threads.times { start << true }
    workers.each { |worker| worker.join }
    return Array.new(answers.size) { answers.pop }
  end

  #
  # The tables of nodes and handles stay right when many threads use them.
  # Session#run answers these requests on one thread (only large reads go
  # to others), so the requests are given to Session#handle from threads
  # here: the tables must not depend on that.
  #
  def test_the_tables_with_several_threads
    session = F::Session.new(SharedDevice.new([]), TarStore::Mount.new(@store), errors: nil)
    session.handle(request(F::INIT, 0, [7, 13, 0, 0].pack("LLLL")))
    # Ruby seldom changes the thread in the middle of a few lines: here it is asked to, after each
    # look into the tables, so that a table used without the lock would be seen to go wrong
    [:@ids, :@paths, :@counts, :@handles].each { |name|
      table = session.instance_variable_get(name)
      def table.[] (key)
        found = super
        Thread.pass
        return found
      end
      def table.fetch (*arguments)
        found = super
        Thread.pass
        return found
      end
    }
    names = ["cam", "other"]
    requests = []
    2000.times { |i| requests << request(F::LOOKUP, 1, names[i % 2] + "\0") }
    500.times { requests << request(F::OPENDIR, 1, [0, 0].pack("LL")) }
    answers = ask_from_threads(session, requests.shuffle(random: Random.new(1)))
    assert_equal 2500, answers.size
    assert answers.all? { |answer| answer.unpack("Ll")[1] == 0 }
    # each name got one node, looked up 1000 times
    lookups = answers.select { |answer| answer.bytesize == 16 + 40 + 88 }
    assert_equal 2000, lookups.size
    ids = lookups.map { |answer| answer.byteslice(16, 8).unpack("Q")[0] }.uniq
    assert_equal 2, ids.size
    assert_equal 3, session.node_count
    assert_equal [1000, 1000], ids.map { |id| session.instance_variable_get(:@counts)[id] }
    handles = answers.select { |answer| answer.bytesize == 16 + 16 }.map { |answer| answer.byteslice(16, 8).unpack("Q")[0] }
    assert_equal 500, handles.uniq.size
    # all the lookups but one are forgotten from several threads, with new lookups among them
    forgets = []
    ids.each { |id| 999.times { forgets << request(F::FORGET, id, [1].pack("Q")) } }
    more = Array.new(200) { |i| request(F::LOOKUP, 1, names[i % 2] + "\0") }
    answers = ask_from_threads(session, ( forgets + more ).shuffle(random: Random.new(2)))
    # no node went away and came back under another number
    assert_equal ids.sort, answers.compact.map { |answer| answer.byteslice(16, 8).unpack("Q")[0] }.uniq.sort
    assert_equal 3, session.node_count
    assert_equal [101, 101], ids.map { |id| session.instance_variable_get(:@counts)[id] }
    # forgetting the rest, from several threads, leaves the root only
    forgets = []
    ids.each { |id| 101.times { forgets << request(F::FORGET, id, [1].pack("Q")) } }
    assert_equal [nil], ask_from_threads(session, forgets).uniq
    assert_equal 1, session.node_count
    assert_empty session.instance_variable_get(:@counts)
  end

  #
  # A node goes away with its last forget while other threads look the
  # same name up: each thread forgets only what it was given, as the
  # kernel does, so in the end nothing is left.
  #
  def test_the_last_forget_among_lookups
    session = F::Session.new(SharedDevice.new([]), TarStore::Mount.new(@store), errors: nil)
    session.handle(request(F::INIT, 0, [7, 13, 0, 0].pack("LLLL")))
    [:@ids, :@paths, :@counts].each { |name|
      table = session.instance_variable_get(name)
      def table.[] (key)
        found = super
        Thread.pass
        return found
      end
      def table.fetch (*arguments)
        found = super
        Thread.pass
        return found
      end
    }
    names  = ["cam", "other"]
    unique = 0
    lock   = Mutex.new
    make   = lambda { |opcode, nodeid, body|
      number = lock.synchronize { unique += 1 }
      [40 + body.bytesize, opcode, number, nodeid, 0, 0, 0, 0].pack("LLQQLLLL") + body.b
    }
    given   = Array.new(8) { [] }
    workers = Array.new(8) { |n|
      Thread.new {
        300.times { |i|
          answer = session.handle(make.call(F::LOOKUP, 1, names[( n + i ) % 2] + "\0"))
          errno, id = answer.unpack("x4l")[0], answer.byteslice(16, 8).unpack("Q")[0]
          given[n] << [errno, id]
          session.handle(make.call(F::FORGET, id, [1].pack("Q")))
        }
      }
    }
    workers.each { |worker| worker.join }
    answers = given.flatten(1)
    assert_equal 2400, answers.size
    assert answers.all? { |errno, id| errno == 0 and id > 1 }
    # the nodes did go away and come back, under new numbers
    assert_operator answers.map { |_, id| id }.uniq.size, :>, 2
    assert_equal 1, session.node_count
    assert_empty session.instance_variable_get(:@counts)
    assert_equal [""], session.instance_variable_get(:@ids).keys
    assert_equal [1], session.instance_variable_get(:@paths).keys
  end

  #
  # Every table of the session is used only by a thread that holds the
  # lock. This is checked at each use, so it does not depend on when Ruby
  # changes the thread.
  #
  def test_the_tables_are_used_only_with_the_lock
    init
    lock   = @session.instance_variable_get(:@lock)
    broken = []
    uses   = Hash.new(0)
    [:@ids, :@paths, :@counts, :@handles, :@sources].each { |name|
      table = @session.instance_variable_get(name)
      [:[], :[]=, :fetch, :delete, :key?, :size].each { |method|
        table.define_singleton_method(method) { |*arguments|
          uses[name] += 1
          broken << [name, method] unless lock.owned?
          super(*arguments)
        }
      }
    }
    dir  = walk("cam/2021/01/02")
    file = lookup(dir, "0910.jpg")[0]
    lookup(dir, "0910.jpg")
    assert_equal 0, ask(F::LOOKUP, dir, "nothing\0")[1].unpack("Q")[0]
    assert_equal 0, ask(F::GETATTR, file)[0]
    2.times {
      fh = ask(F::OPEN, file, [0, 0].pack("LL"))[1].unpack("Q")[0]
      assert_equal [0, "late- 0910"], ask(F::READ, file, [fh, 0, 4096, 0].pack("QQLL"))
      assert_equal 0, ask(F::RELEASE, file, [fh, 0].pack("QL"))[0]
      assert_equal F::EBADF, ask(F::READ, file, [fh, 0, 4096, 0].pack("QQLL"))[0]
    }
    fh = ask(F::OPENDIR, dir, [0, 0].pack("LL"))[1].unpack("Q")[0]
    assert_equal 0, ask(F::READDIR, dir, [fh, 0, 4096, 0].pack("QQLL"))[0]
    assert_equal 0, ask(F::RELEASEDIR, dir, [fh, 0].pack("QL"))[0]
    assert_equal 0, ask(F::STATFS)[0]
    # a request for a node that is not there, and one that fails with a note
    assert_equal F::ENOENT, ask(F::GETATTR, 9999)[0]
    mount = @session.instance_variable_get(:@mount)
    def mount.entries (path)
      return nil.include?(path)
    end
    assert_equal F::EIO, ask(F::OPENDIR, dir, [0, 0].pack("LL"))[0]
    assert_nil @session.handle(request(F::FORGET, file, [1].pack("Q")))
    assert_nil @session.handle(request(F::BATCH_FORGET, 0, [2, 0].pack("LL") + [file, 1, dir, 1].pack("QQQQ")))
    assert_operator @session.node_count, :>, 1
    assert_equal [], broken.uniq
    # the check did look at every table
    assert_equal [:@counts, :@handles, :@ids, :@paths, :@sources], uses.keys.sort
  end

  # a count larger than the body of BATCH_FORGET holds is not followed
  def test_a_batch_forget_with_a_wrong_count
    init
    file = walk("cam/2021/01/02/0910.jpg")
    count = @session.node_count
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_nil @session.handle(request(F::BATCH_FORGET, 0, [2**25, 0].pack("LL") + [file, 1].pack("QQ")))
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2
    assert_equal count - 1, @session.node_count
    assert_nil @session.handle(request(F::BATCH_FORGET, 0, [5].pack("L")))
    assert_nil @session.handle(request(F::BATCH_FORGET, 0))
    assert_equal count - 1, @session.node_count
  end

  # a name is one component: an empty one, or one with a slash, is no such name and makes no node
  def test_lookup_of_a_name_that_is_no_component
    init
    cam   = walk("cam")
    count = @session.node_count
    ["", "2021/01", "/", "2021/", "/2021", ".", ".."].each { |name|
      errno, body = ask(F::LOOKUP, cam, name + "\0")
      assert_equal [0, 0], [errno, body.unpack("Q")[0]], name.inspect
    }
    assert_equal count, @session.node_count
    assert_empty @session.instance_variable_get(:@counts)
  end

  # a lookup that fails while its answer is made is not counted: the kernel never forgets it
  def test_a_lookup_that_fails_is_not_counted
    init
    file = walk("cam/2021/01/02/0910.jpg")
    dir  = walk("cam/2021/01/02")
    @session.instance_variable_get(:@counts).clear
    fail_once = true
    @session.define_singleton_method(:attr) { |attributes|
      if fail_once
        fail_once = false
        raise "broken"
      end
      super(attributes)
    }
    assert_equal F::EIO, ask(F::LOOKUP, dir, "0910.jpg\0")[0]
    assert_empty @session.instance_variable_get(:@counts)
    assert_equal file, lookup(dir, "0910.jpg")[0]
  end

  # anything that goes wrong in one request (here a bug) fails that request only
  def test_an_unexpected_error_fails_one_request
    broken = TarStore::Mount.new(@store)
    def broken.entries (path)
      return nil.include?(path)
    end
    errors  = StringIO.new
    session = F::Session.new(Device.new([]), broken, errors: errors)
    session.handle(request(F::INIT, 0, [7, 13, 0, 0].pack("LLLL")))
    answer  = session.handle(request(F::OPENDIR, 1, [0, 0].pack("LL")))
    assert_equal [16, -F::EIO], answer.unpack("Ll")
    assert_match(/NoMethodError/, errors.string)
    assert_equal 0, session.handle(request(F::GETATTR, 1)).unpack("Ll")[1]
    # a place to write failures that is gone stops nothing
    closed  = IO.pipe.tap { |reader, writer| reader.close }[1]
    session = F::Session.new(Device.new([]), broken, errors: closed)
    session.handle(request(F::INIT, 0, [7, 13, 0, 0].pack("LLLL")))
    assert_equal [16, -F::EIO], session.handle(request(F::OPENDIR, 1, [0, 0].pack("LL"))).unpack("Ll")
    closed.close
  end

  # a file that changed or went away while it was read
  def test_a_directory_that_can_not_be_read_is_eacces
    skip "root reads every directory" if Process.euid == 0
    init
    secret = File.join(@root, "cam/2022/secret")
    write_file(File.join(secret, "x.txt"), "x")
    File.chmod(0o000, secret)
    begin
      directory = walk("cam/2022/secret")
      assert_equal F::EACCES, ask(F::OPENDIR, directory, [0, 0].pack("LL"))[0]
      assert_equal F::EACCES, ask(F::LOOKUP, directory, "x.txt\0")[0]
    ensure
      File.chmod(0o755, secret)
    end
  end

  def test_a_file_gone_while_read_is_eio
    init
    store = @store
    def store.read_range (*)
      raise TarStore::NotFound, "file disappeared or changed while reading"
    end
    file = walk("cam/2021/01/02/0910.jpg")
    fh   = ask(F::OPEN, file, [0, 0].pack("LL"))[1].unpack("Q")[0]
    assert_equal F::EIO, ask(F::READ, file, [fh, 0, 100, 0].pack("QQLL"))[0]
  end

  def test_the_parent_entry_has_the_number_of_the_parent
    init
    directory = walk("cam/2021/01/02")
    fh = ask(F::OPENDIR, directory, [0, 0].pack("LL"))[1].unpack("Q")[0]
    entries = dirents(ask(F::READDIR, directory, [fh, 0, 4096, 0].pack("QQLL"))[1])
    assert_equal [TarStore::Mount.ino_of("cam/2021/01/02"), TarStore::Mount.ino_of("cam/2021/01")],
                 entries[0, 2].map { |entry| entry[1] }
    fh = ask(F::OPENDIR, walk("cam"), [0, 0].pack("LL"))[1].unpack("Q")[0]
    assert_equal 1, dirents(ask(F::READDIR, walk("cam"), [fh, 0, 4096, 0].pack("QQLL"))[1])[1][1]
  end

  def test_cache_times_the_kernel_can_take
    [[0.9999999999, 0, 999_999_999], [1e30, 365 * 24 * 3600, 0], [0, 0, 0]].each { |cache, seconds, nsec|
      session = F::Session.new(Device.new([]), TarStore::Mount.new(@store, cache: cache), errors: nil)
      session.handle(request(F::INIT, 0, [7, 31, 0, 0].pack("LLLL")))
      body = session.handle(request(F::LOOKUP, 1, "cam\0")).byteslice(16..-1)
      assert_equal [seconds, seconds, nsec, nsec], body.unpack("x16QQLL"), cache.to_s
    }
  end

  def test_a_failure_is_eio_and_written
    errors  = StringIO.new
    store   = @store
    def store.read_range (*)
      raise TarStore::Error, "broken"
    end
    session = F::Session.new(Device.new([]), TarStore::Mount.new(store), errors: errors)
    session.handle(request(F::INIT, 0, [7, 13, 0, 0].pack("LLLL")))
    file = 1
    ["cam", "2021", "01", "02", "0910.jpg"].each { |name|
      file = session.handle(request(F::LOOKUP, file, name + "\0")).byteslice(16, 8).unpack("Q")[0]
    }
    fh = session.handle(request(F::OPEN, file, [0, 0].pack("LL"))).byteslice(16, 8).unpack("Q")[0]
    answer = session.handle(request(F::READ, file, [fh, 0, 100, 0].pack("QQLL")))
    assert_equal [16, -F::EIO], answer.unpack("Ll")
    assert_match(/broken/, errors.string)
  end

end
