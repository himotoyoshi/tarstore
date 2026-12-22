require_relative "../helper"

#
# Working files of tarstore (.tarstore-prune.*, .tarstore-unpack.*) left in
# a loose directory by a run that stopped are told by status and prune,
# and are never removed nor packed.
#
class LeftOverTest < TarStoreTest

  def setup
    super
    @root = make_store
    write_file(File.join(@root, "2020/01/a.txt"), "a")
    write_file(File.join(@root, "2020/01/b.txt"), "b")
    TarStore.pack(File.join(@root, "2020"))
    # a prune killed between moving b.txt aside and removing it
    File.rename(File.join(@root, "2020/01/b.txt"), File.join(@root, "2020/01/.tarstore-prune.123.abcd"))
  end

  def test_status_tells_them
    store = TarStore::Store.new(@root)
    begin
      status = store.status.find { |found| found.path == "2020" }
    ensure
      store.close
    end
    assert_equal ["2020/01/.tarstore-prune.123.abcd"], status.left_over
    assert_equal 1, status.loose
    code, _out, err = tarstore("status", @root)
    assert_equal 0, code
    assert_match(%r{^tarstore: 2020/01/\.tarstore-prune\.123\.abcd: left by a tarstore run that stopped}, err)
  end

  # a file rewritten with the same size and another time is late, not one for prune
  def test_a_file_rewritten_with_the_same_size_is_late
    File.rename(File.join(@root, "2020/01/.tarstore-prune.123.abcd"), File.join(@root, "2020/01/b.txt"))
    File.binwrite(File.join(@root, "2020/01/a.txt"), "A")
    File.utime(Time.at(1000000000), Time.at(1000000000), File.join(@root, "2020/01/a.txt"))
    store = TarStore::Store.new(@root)
    begin
      status = store.status.find { |found| found.path == "2020" }
    ensure
      store.close
    end
    assert_equal [1, 1], [status.both, status.late]
  end

  # the part of a tar and an index under its working name, beside the tars: told for their directory
  def test_status_tells_those_beside_the_tars
    File.binwrite(File.join(@root, ".tarstore-part-2020.tar.repack"), "x")
    File.binwrite(File.join(@root, ".tarstore-idx.123.abcd.2020.tar.idx"), "x")
    File.binwrite(File.join(@root, ".tarstore-idx.123.abcd.2021.tar.idx"), "x")
    store = TarStore::Store.new(@root)
    begin
      status = store.status.find { |found| found.path == "2020" }
    ensure
      store.close
    end
    assert_equal ["2020/01/.tarstore-prune.123.abcd", ".tarstore-idx.123.abcd.2020.tar.idx", ".tarstore-part-2020.tar.repack"],
                 status.left_over.sort_by { |path| path.start_with?(".") ? "1" + path : "0" + path }
  end

  def test_prune_keeps_them_and_tells_them_even_when_quiet
    code, out, err = tarstore("prune", "-q", File.join(@root, "2020"))
    assert_equal 0, code, out + err
    assert_match(/\.tarstore-prune\.123\.abcd: left by a tarstore run that stopped/, err)
    assert File.exist?(File.join(@root, "2020/01/.tarstore-prune.123.abcd"))
    refute File.exist?(File.join(@root, "2020/01/a.txt"))
  end

  def test_other_names_the_store_keeps_are_not_told
    File.rename(File.join(@root, "2020/01/.tarstore-prune.123.abcd"), File.join(@root, "2020/01/tarstore.yml"))
    code, _out, err = tarstore("status", @root)
    assert_equal 0, code
    refute_match(/left by/, err)
  end

end

#
# An index left under its working name (a tar left without its index can
# only come from an older tarstore, or an index moved away): pack does not
# take the tar as made, and tarstore index takes the sha256 from the left
# index of that very tar, never from one of another tar.
#
class LeftIndexTest < TarStoreTest

  def setup
    super
    @root = make_store
    @directory = File.join(@root, "2020")
    write_file(File.join(@directory, "01/a.txt"), "a")
    write_file(File.join(@directory, "01/b.txt"), "b")
    @tar = @directory + ".tar"
    TarStore.pack(@directory)
    @index = @tar + ".idx"
    @left  = File.join(@root, ".tarstore-idx.123.0123abcd.2020.tar.idx")
    File.rename(@index, @left)
  end

  def sha256_count
    return TarStore::Index.open(@index) { |index| count = 0; index.each { |entry| count += 1 if entry.sha256 }; count }
  end

  def test_pack_does_not_take_the_tar_as_made
    error = assert_raises(TarStore::PackError) { TarStore.pack(@directory) }
    assert_match(/already exists, but: .*2020\.tar has no index/, error.message)
  end

  def test_index_takes_its_sha256
    refute_nil TarStore::Index.rebuild(@tar).index_path
    assert_equal 2, sha256_count
  end

  # the left index of 5.2020.tar also ends with .2020.tar.idx: it is not one of 2020.tar
  def test_the_left_index_of_another_tar_is_not_taken
    other = File.join(@root, ".tarstore-idx.123.0123abcd.5.2020.tar.idx")
    File.rename(@left, other)
    refute_nil TarStore::Index.rebuild(@tar).index_path
    assert_equal 0, sha256_count
  end

end

#
# What status advises for a tar whose index can not be read, and for a
# directory whose name seal can not take.
#
class StatusWordingTest < TarStoreTest

  def setup
    super
    @root = make_store
    File.binwrite(File.join(@root, "tarstore.yml"), "depth: 1\nseal_after: 0\n")
  end

  def status_of (name)
    store = TarStore::Store.new(@root)
    begin
      # a little later: the change time of a file made just now may be ahead of the clock read before
      return store.status(now: Time.now + 10).find { |found| found.path == name }
    ensure
      store.close
    end
  end

  # tarstore index does not write over it: it is not advised, and status says what it is
  def test_an_index_that_can_not_be_read_is_not_said_missing
    write_file(File.join(@root, "2020/a.txt"), "a")
    TarStore.pack(File.join(@root, "2020"))
    index = File.join(@root, "2020.tar.idx")
    File.binwrite(index, File.binread(index).sub("#tarstore-index", "#tarstore-indeX"))
    status = status_of("2020")
    assert_equal 1, status.unindexed
    assert_equal [index], status.unreadable.map(&:first)
    refute_includes status.next, "index"
    code, _out, err = tarstore("status", @root)
    assert_equal 0, code
    assert_match(/2020\.tar\.idx: index can not be read \(.*\): the tar is not read; see tarstore verify/, err)
    refute_match(/has no index/, err)
  end

  # a directory with a dot and a number in its name is sealed like any other
  def test_seal_is_advised_for_a_name_with_a_dot_and_a_number
    old = Time.now - 3600
    ["2021.01", "2022", "2023"].each { |name|
      write_file(File.join(@root, name, "a.txt"), "a", old.to_i)
      File.utime(old, old, File.join(@root, name))
    }
    assert_equal ["seal"], status_of("2021.01").next
    assert_equal ["seal"], status_of("2022").next
  end

end
