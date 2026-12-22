require_relative "../helper"

#
# The index_dir of a store belongs to that store: a copy of the store with
# the same tarstore.yml does not write over the indexes of the first, and
# a tar reached through a link to its directory has the same index.
#
class IndexDirOwnerTest < TarStoreTest

  def setup
    super
    @indexes = File.join(@dir, "indexes")
    @root    = make_store
    File.binwrite(File.join(@root, "tarstore.yml"), "depth: 1\nindex_dir: #{@indexes}\n")
    write_file(File.join(@root, "2020/a.txt"), "a")
    TarStore.pack(File.join(@root, "2020"))
  end

  def owner_file
    return File.join(@indexes, TarStore::Config::StoreIndexDir::OWNER_FILE)
  end

  def test_the_first_writer_names_its_store
    assert_equal File.realpath(@root) + "\n", File.binread(owner_file)
  end

  def test_a_copy_of_the_store_is_refused
    copy = File.join(@dir, "copy")
    FileUtils.cp_r(@root, copy)
    write_file(File.join(copy, "2021/b.txt"), "b")
    error = assert_raises(TarStore::ConfigError) { TarStore.pack(File.join(copy, "2021")) }
    assert_match(/is the one of the store at .*: a copy of a store needs an index_dir of its own/, error.message)
    refute File.exist?(File.join(copy, "2021.tar"))
    assert_raises(TarStore::ConfigError) { TarStore.repack(store: copy) }
    # reading the copy is not refused
    store = TarStore::Store.new(copy)
    assert_equal "a", store.read("2020/a.txt")
    store.close
    # the first store goes on
    write_file(File.join(@root, "2021/b.txt"), "b")
    TarStore.pack(File.join(@root, "2021"))
  end

  def test_a_tar_through_a_link_has_the_same_index
    cache = File.join(@dir, "cache")
    data  = File.join(@dir, "data")
    write_file(File.join(data, "x/a.txt"), "a")
    TarStore.pack(File.join(data, "x"))
    tar = File.join(data, "x.tar")
    # where the index directory keeps it
    cached = TarStore::Index.candidates(tar, index_dir: cache)[1]
    FileUtils.mkdir_p(File.dirname(cached))
    File.rename(tar + ".idx", cached)
    link = File.join(@dir, "link")
    File.symlink(data, link)
    TarStore.open(File.join(link, "x.tar"), index_dir: cache) { |archive|
      refute archive.scanned?
    }
  end

end

#
# A directory with a tarstore.yml of its own is a store of its own: the
# commands of the store around it do not walk into it, and say so.
#
class NestedStoreTest < TarStoreTest

  def test_a_store_inside_is_not_walked_into
    root = make_store(2)
    File.binwrite(File.join(root, "tarstore.yml"), "depth: 2\nseal_after: 0\n")
    write_file(File.join(root, "A/2020/f"), "1")
    write_file(File.join(root, "B/tarstore.yml"), "depth: 1\n")
    write_file(File.join(root, "B/x/2021/g"), "2")
    result = TarStore.seal(root, include_last: true)
    refute result.ok?
    assert_equal ["A/2020"], result.events.select { |event| event.action == :seal }.map(&:path)
    failed = result.events.find { |event| event.action == :fail }
    assert_equal "B", failed.path
    assert_match(/a store of its own/, failed.detail)
    refute File.exist?(File.join(root, "B/x/2021.tar"))
  end

end
