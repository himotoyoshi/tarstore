require_relative "../helper"

#
# Every command that writes a tar or an index in a store takes the lock of
# the store (.tarstore.lock at its root), as seal and prune --store do.
# Inside a run that holds it (seal, prune --store), the same lock is taken
# again without waiting.
#
class TestStoreLocks < TarStoreTest

  def setup
    super
    @root = make_store
    write_file(File.join(@root, "2021/a.txt"), "AAAA")
    TarStore.pack(File.join(@root, "2021"))
    @tar = File.join(@root, "2021.tar")
    write_file(File.join(@root, "2022/b.txt"), "BBBB")
  end

  # the lock held by another run (another process, as far as flock tells)
  def while_locked
    File.open(File.join(@root, ".tarstore.lock"), File::RDWR | File::CREAT) { |lock|
      assert lock.flock(File::LOCK_EX | File::LOCK_NB)
      yield
    }
  end

  def assert_busy
    error = assert_raises(TarStore::Error) { yield }
    assert_match(/is writing in/, error.message)
  end

  def test_writers_wait_for_no_one_and_are_refused
    outside = File.join(@dir, "outside/2023")
    write_file(File.join(outside, "c.txt"), "CCCC")
    while_locked {
      assert_busy { TarStore.pack(File.join(@root, "2022")) }
      # by where the tar goes, not where the directory is
      assert_busy { TarStore.pack(outside, into: File.join(@root, "2023.tar")) }
      assert_busy { TarStore.prune(File.join(@root, "2021")) }
      assert_busy { TarStore::Index.fill_hash(@tar) }
      assert_busy { TarStore::Index.rebuild(@tar) }
      refute File.exist?(File.join(@root, "2022.tar"))
      refute File.exist?(File.join(@root, "2023.tar"))
      assert File.exist?(File.join(@root, "2021/a.txt"))

      # what only reads, and what is outside the store, goes on
      assert TarStore.verify(@tar).ok?
      assert TarStore.prune(File.join(@root, "2021"), dry_run: true).ok?
      TarStore.pack(outside)
      assert File.exist?(outside + ".tar")

      ["pack", "index", "index --fill-hash", "prune"].each { |command|
        target = { "pack" => File.join(@root, "2022"), "prune" => File.join(@root, "2021") }[command] || @tar
        status, out, err = tarstore(*command.split, target)
        assert_equal 1, status, command
        assert_match(/is writing in/, out + err, command)
      }
    }
    TarStore.pack(File.join(@root, "2022"))
    assert File.exist?(File.join(@root, "2022.tar"))
  end

  # seal and prune --store hold the lock while they pack and record hashes
  def test_the_lock_is_taken_again_inside_a_run
    File.binwrite(File.join(@root, "tarstore.yml"), "depth: 1\nseal_after: 0\n")
    result = TarStore.prune(store: @root)
    assert result.ok?
    refute File.exist?(File.join(@root, "2021/a.txt"))
    TarStore.with_directory_lock(@root, "busy") {
      TarStore.pack(File.join(@root, "2022"))
      assert TarStore::Index.fill_hash(@tar).ok?
    }
    assert File.exist?(File.join(@root, "2022.tar"))
  end

  # the name of the tar was given to another tar while it was being read: its index is not written
  def test_no_index_for_a_tar_put_in_its_place
    File.unlink(@tar + ".idx")
    other = File.join(@dir, "other.tar")
    FileUtils.cp(@tar, other)
    File.chmod(0644, other)
    File.open(other, "ab") { |file| file.write("\0" * 10240) }
    verifier = TarStore::Verifier.new(@tar, fill: true)
    swap     = proc { File.rename(other, @tar) }
    # right after the contents were read
    verifier.define_singleton_method(:check_contents) { |*arguments|
      missing = super(*arguments)
      swap.call
      missing
    }
    result = verifier.verify
    refute File.exist?(@tar + ".idx")
    refute result.ok?
    assert_match(/hash not recorded: another file has the name/, result.problems.join("\n"))
  end

end

#
# Where the file system has no locks (flock fails, as on some NFS mounts),
# a command goes on unlocked, and says so on standard error.
#
class TestNoLocks < TarStoreTest

  # flock fails as a file system without locks makes it fail
  module NoFlock
    def flock (*)
      raise Errno::ENOLCK
    end
  end

  def without_locks
    File.prepend(NoFlock) unless File.ancestors.include?(NoFlock)
    NoFlock.send(:define_method, :flock) { |*| raise Errno::ENOLCK }
    begin
      yield
    ensure
      # back to the flock of File
      NoFlock.send(:define_method, :flock) { |*arguments| super(*arguments) }
    end
  end

  def test_a_run_without_locks_goes_on_and_says_so
    root = make_store
    write_file(File.join(root, "2021/a.txt"), "AAAA")
    status, out, err = without_locks { tarstore("pack", File.join(root, "2021")) }
    assert_equal 0, status, out + err
    assert File.file?(File.join(root, "2021.tar"))
    lines = err.lines.grep(/can not be locked/)
    assert_equal 2, lines.size, err
    assert lines.any? { |line| line.include?(File.join(root, ".tarstore.lock")) }
    assert lines.any? { |line| line.include?(".tarstore-part-2021.tar") }
    assert_match(/not kept apart from other tarstore runs/, lines[0])
    assert_empty TarStore.take_lock_notes
  end

  def test_nothing_is_said_where_locks_work
    root = make_store
    write_file(File.join(root, "2021/a.txt"), "AAAA")
    status, _out, err = tarstore("pack", File.join(root, "2021"))
    assert_equal 0, status
    refute_match(/can not be locked/, err)
  end

end
