require_relative "../helper"

#
# A disk that is full: what is left must be read as before, and the same
# command run again must finish the work. A full disk is made by letting
# a write raise ENOSPC. (Runs killed at each step: test_crash_points.rb.)
#
class FullDiskTest < TarStoreTest

  def setup
    super
    @saved_env = ENV["TARSTORE_INDEX_DIR"]
    ENV.delete("TARSTORE_INDEX_DIR")
    @root = make_store
    @d    = File.join(@root, "D")
    write_file(File.join(@d, "a.txt"), "A" * 1000)
    write_file(File.join(@d, "b.txt"), "B" * 2000)
    write_file(File.join(@d, "sub/c.txt"), "C" * 3000)
    @tar = File.join(@root, "D.tar")
  end

  def teardown
    if @saved_env.nil?
      ENV.delete("TARSTORE_INDEX_DIR")
    else
      ENV["TARSTORE_INDEX_DIR"] = @saved_env
    end
    super
  end

  # what the store shows under D: name => content
  def view
    store = TarStore::Store.new(@root)
    begin
      return store.names(prefix: "D/").map { |name| [name, store.read(name)] }.to_h
    ensure
      store.close
    end
  end

  # the names beside D (the tars, indexes and working files)
  def beside
    return Dir.children(@root).reject { |name| ["D", "tarstore.yml", ".tarstore.lock"].include?(name) }.sort
  end

  # replaces an instance method of a class for the block (the original as original_NAME)
  def replacing (klass, name, body)
    klass.send(:alias_method, "original_#{name}", name)
    klass.send(:define_method, name, &body)
    begin
      yield
    ensure
      klass.send(:alias_method, name, "original_#{name}")
      klass.send(:remove_method, "original_#{name}")
    end
  end

  # the same, for a method of an object (a module or a class)
  def replacing_on (object, name, body)
    meta = object.singleton_class
    meta.send(:alias_method, "original_#{name}", name)
    meta.send(:define_method, name, &body)
    begin
      yield
    ensure
      meta.send(:alias_method, name, "original_#{name}")
      meta.send(:remove_method, "original_#{name}")
    end
  end

  def packed_without_hashes
    TarStore.pack(@d)
    # an index without hashes, as tarstore index makes for a tar of another tool
    File.unlink(@tar + ".idx")
    TarStore::Index.rebuild(@tar)
    assert_match(/\t-\n/, File.binread(@tar + ".idx"))
  end

  # ----- a full disk --------------------------------------------------------

  def full_disk
    return proc { |*| raise Errno::ENOSPC, "test" }
  end

  def test_pack_on_a_full_disk_makes_no_tar
    before = view
    error = replacing(TarStore::TarWriter, :copy_content, full_disk) {
      assert_raises(TarStore::PackError) { TarStore.pack(@d) }
    }
    assert_match(/can not write the part: no space left/i, error.message)
    # the part is removed at once: the disk gets its space back
    assert_equal [], beside
    assert_equal before, view
    TarStore.pack(@d)
    assert TarStore.verify(@tar).ok?
    assert_equal ["D.tar", "D.tar.idx"], beside
  end

  def test_no_room_for_the_index_makes_no_tar
    before = view
    error = replacing_on(TarStore::Index, :prepare, full_disk) {
      assert_raises(TarStore::PackError) { TarStore.pack(@d) }
    }
    assert_match(/no place to write the index/, error.message)
    assert_equal [], beside
    assert_equal before, view
  end

  def test_repack_on_a_full_disk_changes_nothing
    TarStore.pack(@d)
    FileUtils.rm_rf(@d)
    write_file(File.join(@d, "a.txt"), "A-late")
    names  = beside
    before = view
    result = replacing(TarStore::TarWriter, :copy_content, full_disk) { TarStore.repack(store: @root) }
    refute result.ok?
    # the old tar stays, and the part of the new one is removed at once
    assert_equal names, beside
    assert_equal before, view
    assert TarStore.repack(store: @root).ok?
    assert_equal ["D.tar", "D.tar.idx"], beside
    assert_equal before, view
  end

  # the hashes are recorded before any file is removed: when they can not be, nothing is removed
  def test_prune_with_no_room_for_the_hashes
    packed_without_hashes
    index  = File.binread(@tar + ".idx")
    before = view
    result = replacing_on(TarStore::Index, :write, full_disk) { TarStore.prune(@d) }
    refute result.ok?
    assert_match(/nothing removed: no space left/i, result.events[0].detail)
    assert File.file?(File.join(@d, "a.txt"))
    assert_equal index, File.binread(@tar + ".idx")
    assert_equal before, view
    assert TarStore.prune(@d).ok?
    refute File.exist?(File.join(@d, "a.txt"))
    assert_equal before, view
  end

end
