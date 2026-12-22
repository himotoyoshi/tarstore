require_relative "../helper"
require_relative "../../lib/tarstore/mount"

class TestMount < TarStoreTest

  def setup
    super
    @root  = build_store
    @store = TarStore::Store.new(@root)
    @now   = 0.0
    @mount = TarStore::Mount.new(@store, clock: lambda { @now })
  end

  def teardown
    @store.close
    super
  end

  def names (path)
    return @mount.entries(path).map { |name, attributes| [name, attributes.directory] }
  end

  def test_the_tree_is_the_one_of_the_store
    assert_equal [["cam", true], ["other", true]], names("")
    assert_equal [["2021", true], ["2022", true]], names("cam")
    assert_equal [["0900.jpg", false], ["0910.jpg", false], ["0920.jpg", false]], names("cam/2021/01/02")
    assert_nil @mount.entries("cam/2021/01/02/0900.jpg")
    assert_nil @mount.entries("nothing")
    # the tars and their late tars are not shown as files
    refute names("cam").any? { |name, _| name.include?(".tar") }
  end

  def test_attributes
    root = @mount.attributes("")
    assert_equal [1, true], [root.ino, root.directory]
    file = @mount.attributes("cam/2021/01/02/0910.jpg")
    assert_equal [false, 10], [file.directory, file.size]
    assert_equal TarStore::Mount.ino_of("cam/2021/01/02/0910.jpg"), file.ino
    assert @mount.attributes("cam/2021/数字").directory
    assert_nil @mount.attributes("cam/2021/01/02/0930.jpg")
    assert_nil @mount.attributes("cam/2021.tar")
    # the same, whether the directory was listed first or not
    listed = TarStore::Mount.new(@store)
    listed.entries("cam/2021/01/02")
    assert_equal file, listed.attributes("cam/2021/01/02/0910.jpg")
    assert_nil listed.attributes("cam/2021/01/02/0930.jpg")
  end

  def test_reading
    file = @mount.open("cam/2021/01/02/0910.jpg")
    # the late tar wins over the base tar, the loose file over both
    assert_equal "late- 0910", @mount.read(file, 0, 4096)
    assert_equal "0910", @mount.read(file, 6, 100)
    assert_equal "", @mount.read(file, 10, 100)
    assert_equal "", @mount.read(file, 50, 100)
    assert_equal "LOOSE 0900", @mount.read(@mount.open("cam/2021/01/02/0900.jpg"), 0, 100)
    assert_nil @mount.open("cam/2021/01/02")
    assert_nil @mount.open("")
  end

  def test_ignored_names_are_not_there
    write_file(File.join(@root, "cam/2022/01/01/Desktop.ini"), "x")
    write_file(File.join(@root, "cam/2022/01/01/._0900.jpg"), "x")
    assert_equal [["0900.jpg", false]], names("cam/2022/01/01")
    assert_nil @mount.attributes("cam/2022/01/01/Desktop.ini")
    assert_nil TarStore::Mount.new(@store).attributes("cam/2022/01/01/desktop.ini")
    assert_nil @mount.open("cam/2022/01/01/._0900.jpg")
    everything = TarStore::Mount.new(@store, ignore: [])
    assert_equal 3, everything.entries("cam/2022/01/01").size
  end

  def test_a_listing_is_remembered_for_the_cache_time
    assert_equal 1, @mount.entries("cam/2022/01/01").size
    write_file(File.join(@root, "cam/2022/01/01/1000.jpg"), "new")
    @now = 59.0
    assert_equal 1, @mount.entries("cam/2022/01/01").size
    assert_nil @mount.attributes("cam/2022/01/01/1000.jpg")
    @now = 60.0
    assert_equal 2, @mount.entries("cam/2022/01/01").size
    assert_equal 3, @mount.attributes("cam/2022/01/01/1000.jpg").size

    uncached = TarStore::Mount.new(@store, cache: 0)
    uncached.entries("cam/2022/01/01")
    write_file(File.join(@root, "cam/2022/01/01/1100.jpg"), "newer")
    assert_equal 5, uncached.attributes("cam/2022/01/01/1100.jpg").size
    assert_raises(ArgumentError) { TarStore::Mount.new(@store, cache: -1) }
  end

  def test_a_name_too_long_for_the_kernel_is_not_shown
    long = "x" * 256
    write_file(File.join(@root, "cam/2022/01/01", long[0, 250] + ".jpg"), "ok")
    builder = TarBuilder.new
    builder.long_name("2023/" + long)
    builder.file("2023/" + long[0, 90], "long")
    builder.file("2023/short", "short")
    builder.finish.write(File.join(@root, "cam/2023.tar"))
    index_tar(File.join(@root, "cam/2023.tar"))
    assert_equal [["short", false]], names("cam/2023")
    assert_nil TarStore::Mount.new(@store).attributes("cam/2023/" + long)
    assert_equal 2, names("cam/2022/01/01").size
  end

  # a tar may hold both a/ and a: the name is a directory, whether listed or not
  def test_a_name_that_is_both_a_file_and_a_directory
    builder = TarBuilder.new
    builder.file("2023/a", "a file")
    builder.file("2023/a/b", "under it")
    builder.finish.write(File.join(@root, "cam/2023.tar"))
    index_tar(File.join(@root, "cam/2023.tar"))
    [TarStore::Mount.new(@store), TarStore::Mount.new(@store, cache: 0)].each { |mount|
      assert mount.attributes("cam/2023/a").directory
      assert_nil mount.open("cam/2023/a")
      assert_equal "under it", mount.read(mount.open("cam/2023/a/b"), 0, 100)
      assert_equal [["a", true]], mount.entries("cam/2023").map { |name, attributes| [name, attributes.directory] }
      assert mount.attributes("cam/2023/a").directory
    }
  end

  # a directory that the reader may not read is "not allowed", not "not there"
  def test_a_directory_that_can_not_be_read
    skip "root reads every directory" if Process.euid == 0
    secret = File.join(@root, "cam/2022/secret")
    write_file(File.join(secret, "x.txt"), "x")
    File.chmod(0o000, secret)
    begin
      assert @mount.attributes("cam/2022/secret").directory
      assert_raises(Errno::EACCES) { @mount.entries("cam/2022/secret") }
      assert_raises(Errno::EACCES) { TarStore::Mount.new(@store).attributes("cam/2022/secret/x.txt") }
      # what is not there in a directory that can be read is still not there
      assert_nil TarStore::Mount.new(@store).attributes("cam/2022/none/x.txt")
      assert_nil TarStore::Mount.new(@store).attributes("cam/2022/01/none.txt")
    ensure
      File.chmod(0o755, secret)
    end
  end

  # a directory on disk has its own time; one only in tars has the time of the mount
  def test_the_times_of_directories
    loose = File.join(@root, "cam/2022/01")
    File.utime(Time.at(1_500_000_000), Time.at(1_500_000_000), loose)
    File.utime(Time.at(1_400_000_000), Time.at(1_400_000_000), @root)
    mounted = TarStore::Mount.new(@store)
    assert_equal 1_500_000_000, mounted.attributes("cam/2022/01").mtime
    assert_equal 1_400_000_000, mounted.attributes("").mtime
    assert_in_delta Time.now.to_i, mounted.attributes("cam/2021/数字").mtime, 5
    listed = TarStore::Mount.new(@store).entries("cam/2022").to_h
    assert_equal 1_500_000_000, listed["01"].mtime
    only_in_tars = TarStore::Mount.new(@store).entries("cam/2021").to_h
    assert_in_delta Time.now.to_i, only_in_tars["数字".b].mtime, 5
  end

  # the part of a time under one second is kept for what is on disk, and 0 in a tar
  def test_times_under_one_second
    file = File.join(@root, "cam/2022/01/01/0900.jpg")
    directory = File.join(@root, "cam/2022/01")
    File.utime(Time.at(1_500_000_000, 123_456_789, :nsec), Time.at(1_500_000_000, 123_456_789, :nsec), file)
    File.utime(Time.at(1_500_000_000, 987_654_321, :nsec), Time.at(1_500_000_000, 987_654_321, :nsec), directory)
    nsec = File.mtime(file).nsec   # what the file system keeps of it
    mounted = TarStore::Mount.new(@store)
    assert_equal [1_500_000_000, nsec], mounted.attributes("cam/2022/01/01/0900.jpg").to_a[3, 2]
    assert_equal [1_500_000_000, File.mtime(directory).nsec], mounted.attributes("cam/2022/01").to_a[3, 2]
    listed = TarStore::Mount.new(@store).entries("cam/2022/01/01").to_h
    assert_equal nsec, listed["0900.jpg"].nsec
    in_a_tar = TarStore::Mount.new(@store).entries("cam/2021/01/02").to_h
    assert_equal 0, in_a_tar["0910.jpg"].nsec
  end

  def test_the_space_of_the_file_system
    if RUBY_PLATFORM.include?("linux")
      size, blocks, files, free_files = TarStore::Mount.statvfs(@root)
      assert_operator size, :>, 0
      assert_operator blocks, :>, 0
      assert_operator files, :>=, free_files
    else
      assert_nil TarStore::Mount.statvfs(@root)
    end
    assert_nil TarStore::Mount.statvfs(File.join(@root, "no such directory"))
  end

  # r-- : listed or looked in, "not allowed" both ways; --x : names can be looked up, not listed
  def test_a_directory_that_can_be_read_but_not_searched
    skip "root reads every directory" if Process.euid == 0
    only_read   = File.join(@root, "cam/2022/r")
    only_search = File.join(@root, "cam/2022/x")
    write_file(File.join(only_read, "f.txt"), "f")
    write_file(File.join(only_search, "g.txt"), "g")
    File.chmod(0o444, only_read)
    File.chmod(0o111, only_search)
    begin
      assert_raises(Errno::EACCES) { TarStore::Mount.new(@store).entries("cam/2022/r") }
      assert_raises(Errno::EACCES) { TarStore::Mount.new(@store).attributes("cam/2022/r/f.txt") }
      assert_raises(Errno::EACCES) { TarStore::Mount.new(@store).entries("cam/2022/x") }
      assert_equal 1, TarStore::Mount.new(@store).attributes("cam/2022/x/g.txt").size
      assert_nil TarStore::Mount.new(@store).attributes("cam/2022/x/none.txt")
    ensure
      File.chmod(0o755, only_read, only_search)
    end
  end

  def test_ino_is_the_same_each_time
    assert_equal 1, TarStore::Mount.ino_of("")
    assert_equal TarStore::Mount.ino_of("a/b"), TarStore::Mount.ino_of("a/b".dup.force_encoding("UTF-8"))
    refute_equal TarStore::Mount.ino_of("a/b"), TarStore::Mount.ino_of("a/c")
    assert_operator TarStore::Mount.ino_of("a/b"), :>=, 2
    assert_operator TarStore::Mount.ino_of("a/b"), :<, 2 ** 63
  end

end
