require_relative "../helper"

class TestStore < TarStoreTest

  def setup
    super
    @root  = build_store
    @store = TarStore::Store.new(@root)
  end

  def teardown
    @store.close
    super
  end

  def test_loose_file_wins_over_the_tar
    assert_equal "LOOSE 0900", @store.read("cam/2021/01/02/0900.jpg")
    assert_equal :file, @store.source("cam/2021/01/02/0900.jpg")
  end

  def test_late_tar_wins_over_the_base_tar
    assert_equal "late- 0910", @store.read("cam/2021/01/02/0910.jpg")
    assert_equal "late- 0920", @store.read("cam/2021/01/02/0920.jpg")
    assert_equal :tar, @store.source("cam/2021/01/02/0910.jpg")
    assert_equal File.join(@root, "cam/2021.tar.repack"), @store.locate("cam/2021/01/02/0910.jpg").path
  end

  def test_base_tar_and_loose_only
    assert_equal "tar-- 0103", @store.read("cam/2021/01/03/0900.jpg")
    assert_equal "one\n", @store.read("cam/2021/数字/１.txt")
    assert_equal "loose 2022", @store.read("cam/2022/01/01/0900.jpg")
    assert_equal :file, @store.source("cam/2022/01/01/0900.jpg")
    assert_equal "read me\n", @store.read("other/readme.txt")
  end

  def test_stat
    tar = @store.locate("cam/2021/01/03/0900.jpg")
    assert_equal [:tar, 10, TarBuilder::MTIME, "2021/01/03/0900.jpg", "cam/2021/01/03/0900.jpg"],
                 [tar.source, tar.size, tar.mtime, tar.member, tar.name]
    loose = @store.locate("cam/2022/01/01/0900.jpg")
    assert_equal [:file, 0, 10, TarBuilder::MTIME], [loose.source, loose.offset, loose.size, loose.mtime]
  end

  def test_missing
    ["cam/2021/01/02/0930.jpg", "cam/2020/01/01/0900.jpg", "nothing", "cam", "cam/2021",
     "cam/2021/01/02", "cam/2022"].each { |path|
      assert_nil @store.locate(path), path
      refute @store.include?(path)
      assert_nil @store.source(path)
      assert_raises(TarStore::NotFound) { @store.read(path) }
    }
  end

  def test_paths_that_must_not_reach_the_file_system
    write_file(File.join(@dir, "secret.txt"), "secret")
    ["../secret.txt", "cam/../../secret.txt", "/etc/hosts", "", "cam//2021/01/02/0900.jpg",
     "cam/./2022/01/01/0900.jpg", "cam/2022/01/01/0900.jpg/", "cam/2022\0/x"].each { |path|
      assert_nil @store.locate(path), path.inspect
    }
    assert_nil TarStore::Names.split_path("a/../b")
    assert_equal ["a", "b"], TarStore::Names.split_path("a/b")
  end

  def test_open
    assert_equal "tar-- 0103", @store.open("cam/2021/01/03/0900.jpg") { |io| io.read }
    assert_equal "loose 2022", @store.open("cam/2022/01/01/0900.jpg") { |io| io.read }
    assert_equal ["one\n"], @store.open("cam/2021/数字/１.txt") { |io| io.each_line.to_a }
    assert_raises(TarStore::NotFound) { @store.open("nothing") }
  end

  def test_depth
    store = TarStore::Store.new(@root, depth: 2)
    assert_equal "tar-- 0103", store.read("cam/2021/01/03/0900.jpg")
    assert_equal "late- 0910", store.read("cam/2021/01/02/0910.jpg")
    assert_equal "LOOSE 0900", store.read("cam/2021/01/02/0900.jpg")
    assert_equal ["2021", "2022"], store.children("cam").dirs
    store.close

    [1, 3].each { |depth|
      store = TarStore::Store.new(@root, depth: depth)
      assert_nil store.locate("cam/2021/01/03/0900.jpg")
      assert_equal "LOOSE 0900", store.read("cam/2021/01/02/0900.jpg")
      store.close
    }
    assert_raises(ArgumentError) { TarStore::Store.new(@root, depth: 0) }
  end

  def test_store_rooted_at_the_directory_of_the_tars
    store = TarStore::Store.new(File.join(@root, "cam"))
    assert_equal "tar-- 0103", store.read("2021/01/03/0900.jpg")
    assert_equal ["2021", "2022"], store.children.dirs
    store.close
  end

  def test_children
    top = @store.children
    assert_equal [["cam", "other"], []], [top.dirs, top.files]

    cam = @store.children("cam")
    assert_equal [["2021", "2022"], []], [cam.dirs, cam.files]

    year = @store.children("cam/2021")
    assert_equal [["01", "数字"], []], [year.dirs, year.files]

    day = @store.children("cam/2021/01/02")
    assert_empty day.dirs
    assert_equal ["0900.jpg", "0910.jpg", "0920.jpg"], day.files.map { |file| file.name }
    assert_equal [10, 10, 10], day.files.map { |file| file.size }

    assert_equal ["0900.jpg"], @store.children("cam/2021/01/03").files.map { |file| file.name }
    assert_equal ["0900.jpg"], @store.children("cam/2022/01/01").files.map { |file| file.name }
    assert_equal ["readme.txt"], @store.children("other").files.map { |file| file.name }

    assert_nil @store.children("nothing")
    assert_nil @store.children("cam/2020")
    assert_nil @store.children("cam/2021/01/04")
    assert_nil @store.children("../root")
  end

  def test_directory_that_exists_only_as_a_tar
    FileUtils.rm_rf(File.join(@root, "cam/2021"))
    assert_equal ["2021", "2022"], @store.children("cam").dirs
    assert_equal ["01", "数字"], @store.children("cam/2021").dirs
    assert_equal "tar-- 0900", @store.read("cam/2021/01/02/0900.jpg")
  end

  def test_names
    day = ["cam/2021/01/02/0900.jpg", "cam/2021/01/02/0910.jpg", "cam/2021/01/02/0920.jpg"]
    assert_equal day, @store.names(prefix: "cam/2021/01/02/")
    assert_equal day[1, 2], @store.names(prefix: "cam/2021/01/02/091") + @store.names(prefix: "cam/2021/01/02/092")
    assert_equal day + ["cam/2021/01/03/0900.jpg"], @store.names(prefix: "cam/2021/01")
    assert_equal ["cam/2021/数字/１.txt"], @store.names(prefix: "cam/2021/数")

    all = day + ["cam/2021/01/03/0900.jpg", "cam/2021/数字/１.txt", "cam/2022/01/01/0900.jpg"]
    assert_equal all, @store.names(prefix: "cam/")
    assert_equal all, @store.names(prefix: "cam/20")
    assert_equal all, @store.names(prefix: "c")
    assert_equal all + ["other/readme.txt"], @store.names
    assert_equal ["cam/2022/01/01/0900.jpg"], @store.names(prefix: "cam/2022")
    assert_empty @store.names(prefix: "cam/2020")
    assert_empty @store.names(prefix: "../")
  end

  def test_reserved_files_are_not_listed
    @store.read("cam/2021/01/03/0900.jpg")
    assert File.file?(File.join(@root, "cam/2021.tar.idx"))
    File.binwrite(File.join(@root, "cam/2021.tar.list"), "")
    File.binwrite(File.join(@root, "cam/2021.tar.par2"), "")
    File.binwrite(File.join(@root, "cam/2021.tar.vol000+010.par2"), "")
    File.binwrite(File.join(@root, "tarstore.yml"), "depth: 2\n")
    File.binwrite(File.join(@root, "cam/.tarstore-part-2023.tar"), "")
    assert_equal [["2021", "2022"], []], [@store.children("cam").dirs, @store.children("cam").files]
    assert_empty @store.children.files
    refute_includes @store.names.join("\n"), ".tar"
    refute_includes @store.names, "tarstore.yml"
  end

  def test_loose_file_removed_after_it_was_located
    location = @store.locate("cam/2021/01/02/0900.jpg")
    assert_equal :file, location.source
    File.delete(location.path)
    assert_equal "tar-- 0900", @store.read_range(location, 0, location.size)
    assert_equal "0900", @store.read_range(location, 6, 4)

    gone = @store.locate("cam/2022/01/01/0900.jpg")
    File.delete(gone.path)
    assert_raises(TarStore::NotFound) { @store.read_range(gone, 0, gone.size) }
  end

  def make_2020_tar
    builder = TarBuilder.new
    builder.file("2020/12/31/2350.jpg", "tar-- 2020")
    builder.finish.write(File.join(@root, "cam", "2020.tar"), index: true)
  end

  def test_new_tar_is_seen_after_the_listing_expires
    store = TarStore::Store.new(@root, listing_ttl: 0)
    assert_nil store.locate("cam/2020/12/31/2350.jpg")
    make_2020_tar
    assert_equal "tar-- 2020", store.read("cam/2020/12/31/2350.jpg")
    store.close
  end

  def test_a_miss_looks_again_when_the_directory_changed
    assert_nil @store.locate("cam/2020/12/31/2350.jpg")
    # remembered while the directory is as it was: no new look at its tars
    store = @store
    def store.scan_tars (*)
      raise "looked again"
    end
    assert_nil @store.locate("cam/2020/12/31/2351.jpg")
    store.singleton_class.send(:remove_method, :scan_tars)
    # a new tar changes the directory: found at once, not after listing_ttl
    make_2020_tar
    assert_equal "tar-- 2020", @store.read("cam/2020/12/31/2350.jpg")
    assert_equal ["2350.jpg"], @store.children("cam/2020/12/31").files.map(&:name)
  end

  def test_small_cache_of_open_tars
    make_2020_tar
    store = TarStore::Store.new(@root, cache_size: 1)
    5.times {
      assert_equal "tar-- 2020", store.read("cam/2020/12/31/2350.jpg")
      assert_equal "tar-- 0103", store.read("cam/2021/01/03/0900.jpg")
      assert_equal "late- 0920", store.read("cam/2021/01/02/0920.jpg")
    }
    store.close
  end

  def test_threads
    threads = (1..8).map {
      Thread.new {
        200.times {
          assert_equal "tar-- 0103", @store.read("cam/2021/01/03/0900.jpg")
          assert_equal "late- 0910", @store.read("cam/2021/01/02/0910.jpg")
          assert_equal "LOOSE 0900", @store.read("cam/2021/01/02/0900.jpg")
        }
        true
      }
    }
    assert_equal [true] * 8, threads.map { |thread| thread.value }
  end

end

class TestArchiveChildren < TarStoreTest

  def test_children_of_a_tar_with_a_large_subdirectory
    builder = TarBuilder.new
    builder.file("top.txt", "t")
    3000.times { |i| builder.file(format("a/%02d/%04d.jpg", i % 7, i), "x") }
    builder.file("a.txt", "a")
    builder.file("b/one.jpg", "1")
    builder.file("b/two.jpg", "2")
    builder.file("c/deep/er/x.jpg", "c")
    builder.finish.write(tar_path, index: true)
    TarStore.open(tar_path) { |archive|
      dirs, files = archive.children("")
      assert_equal ["a", "b", "c"], dirs
      assert_equal ["a.txt", "top.txt"], files.map { |entry| entry.name }

      dirs, files = archive.children("a/")
      assert_equal ["00", "01", "02", "03", "04", "05", "06"], dirs
      assert_empty files

      dirs, files = archive.children("a/03/")
      assert_empty dirs
      assert_equal 3000 / 7 + 1, files.size
      assert_equal "a/03/0003.jpg", files[0].name

      assert_equal [["deep"], []], archive.children("c/")
      assert_equal [[], []], archive.children("nothing/")
    }
  end

end

# a store whose tars are made, made again and pruned while it is open
class TestStoreWhileItChanges < TarStoreTest

  def test_a_tar_made_again_is_read_anew
    root = make_store
    write_file(File.join(root, "2021/a.txt"), "AAAA-old")
    TarStore.pack(File.join(root, "2021"))
    FileUtils.rm_rf(File.join(root, "2021"))
    store = TarStore::Store.new(root, listing_ttl: 0)
    assert_equal "AAAA-old", store.read("2021/a.txt")
    location = store.locate("2021/a.txt")
    # made again under the same name: every offset moves
    File.unlink(File.join(root, "2021.tar"), File.join(root, "2021.tar.idx"))
    write_file(File.join(root, "2021/0.txt"), "x" * 3000)
    write_file(File.join(root, "2021/a.txt"), "AAAA-new-content")
    write_file(File.join(root, "2021/c.txt"), "CCCC")
    TarStore.pack(File.join(root, "2021"))
    FileUtils.rm_rf(File.join(root, "2021"))
    assert_equal "AAAA-new-content", store.read("2021/a.txt")
    assert_equal "AAAA-new-content", store.open("2021/a.txt") { |io| io.read }
    assert store.include?("2021/c.txt")
    # a Location found before is not read at its old offset in the new tar
    assert_raises(TarStore::NotFound) { store.open_file(location) }
    assert_equal "AAAA-new-content", store.read_range(store.locate("2021/a.txt"), 0, 16)
    store.close
  end

  # a directory replaced by a link to elsewhere while its tars are remembered: the tar there is not opened
  def test_a_directory_replaced_by_a_link_does_not_lead_out
    root = make_store(2)
    write_file(File.join(root, "cam/2021/a.txt"), "inside")
    TarStore.pack(File.join(root, "cam/2021"))
    FileUtils.rm_rf(File.join(root, "cam/2021"))
    outside = File.join(@dir, "outside")
    write_file(File.join(outside, "2021/a.txt"), "OUTSIDE")
    TarStore.pack(File.join(outside, "2021"))
    FileUtils.rm_rf(File.join(outside, "2021"))
    store = TarStore::Store.new(root, listing_ttl: 3600)
    assert_equal "inside", store.read("cam/2021/a.txt")
    File.rename(File.join(root, "cam"), File.join(@dir, "cam.moved"))
    File.symlink(outside, File.join(root, "cam"))
    assert_raises(TarStore::NotFound) { store.read("cam/2021/a.txt") }
    store.close
  end

  # a late tar and prune while the tars are remembered: the newer content is read at once
  def test_a_late_tar_made_meanwhile_is_read_at_once
    root = make_store
    write_file(File.join(root, "2021/a.txt"), "old")
    TarStore.pack(File.join(root, "2021"))
    TarStore.prune(File.join(root, "2021"))
    store = TarStore::Store.new(root, listing_ttl: 3600)
    assert_equal "old", store.read("2021/a.txt")
    sleep 0.01
    builder = TarBuilder.new
    builder.file("2021/a.txt", "new")
    builder.finish.write(File.join(root, "2021.tar.repack"), index: true)
    assert_equal "new", store.read("2021/a.txt")
    store.close
  end

  def test_files_packed_and_pruned_meanwhile_are_not_missing
    root  = make_store
    write_file(File.join(root, "2020/x.txt"), "X")
    store = TarStore::Store.new(root)
    assert_equal ["2020"], store.children("").dirs
    assert_equal ["x.txt"], store.children("2020").files.map(&:name)
    TarStore.pack(File.join(root, "2020"))
    TarStore.prune(File.join(root, "2020"))
    assert store.include?("2020/x.txt")
    assert_equal ["x.txt"], store.children("2020").files.map(&:name)
    store.close
  end

  # a loose file pruned between locate and open is read from the tar, as read and the server do
  def test_a_loose_file_pruned_after_it_was_located_is_opened_from_the_tar
    root = make_store
    write_file(File.join(root, "2020/x.txt"), "XXXX")
    TarStore.pack(File.join(root, "2020"))
    store    = TarStore::Store.new(root, listing_ttl: 0)
    location = store.locate("2020/x.txt")
    assert_equal :file, location.source
    TarStore.prune(File.join(root, "2020"))
    file, found = store.open_located(location)
    file.close
    assert_equal :tar, found.source
    # as if open had located it before the prune
    store.define_singleton_method(:locate) { |_path| location }
    assert_equal "XXXX", store.open("2020/x.txt") { |io| io.read }
    store.close
  end

  #
  # 2021.tar (a, b, c), with no loose directory left. Returns the root.
  #
  def store_with_one_tar
    root = make_store
    write_file(File.join(root, "2021/a.txt"), "AAAA-late")
    write_file(File.join(root, "2021/b.txt"), "BBBB")
    write_file(File.join(root, "2021/c.txt"), "CCCC")
    TarStore.pack(File.join(root, "2021"))
    FileUtils.rm_rf(File.join(root, "2021"))
    return root
  end

  # what repack does: a new tar 2021.tar.repack of everything, the old one removed, the new one named 2021.tar
  def made_into_one (root, steps = [:make, :remove_base, :name])
    whole = File.join(@dir, "whole/2021")
    if steps.include?(:make)
      write_file(File.join(whole, "a.txt"), "AAAA-late")
      write_file(File.join(whole, "b.txt"), "BBBB")
      write_file(File.join(whole, "c.txt"), "CCCC")
      FileUtils.mkdir_p(File.join(whole, "d"))
      pack_as(whole, File.join(root, "2021.tar.repack"))
    end
    if steps.include?(:remove_base)
      File.unlink(File.join(root, "2021.tar"), File.join(root, "2021.tar.idx"))
    end
    if steps.include?(:name)
      File.rename(File.join(root, "2021.tar.repack.idx"), File.join(root, "2021.tar.idx"))
      File.rename(File.join(root, "2021.tar.repack"), File.join(root, "2021.tar"))
    end
  end

  def assert_reads_the_whole_directory (store)
    assert_equal "AAAA-late", store.read("2021/a.txt")
    assert_equal "BBBB", store.read("2021/b.txt")
    assert_equal "CCCC", store.read("2021/c.txt")
    assert_equal "CCCC", store.open("2021/c.txt") { |io| io.read }
    assert_equal ["a.txt", "b.txt", "c.txt"], store.children("2021").files.map(&:name)
    assert_equal ["2021/a.txt", "2021/b.txt", "2021/c.txt"], store.names(prefix: "2021/")
    assert store.directory?("2021")
  end

  # the tars a store remembers (for listing_ttl) were made into one meanwhile
  def test_tars_made_into_one_while_their_listing_is_remembered
    root  = store_with_one_tar
    store = TarStore::Store.new(root)
    assert_equal "AAAA-late", store.read("2021/a.txt")
    assert_equal ["a.txt", "b.txt", "c.txt"], store.children("2021").files.map(&:name)
    found = store.locate("2021/c.txt")
    made_into_one(root)
    assert_reads_the_whole_directory(store)
    # a Location found in a tar that is gone is found again (same size and time)
    assert_equal "CCCC", store.read_range(found, 0, 4)
    store.close
  end

  # between the steps: the listing changes again on every look
  def test_each_step_of_making_tars_into_one
    root  = store_with_one_tar
    store = TarStore::Store.new(root)
    assert_equal ["a.txt", "b.txt", "c.txt"], store.children("2021").files.map(&:name)
    made_into_one(root, [:make])
    assert_reads_the_whole_directory(store)
    made_into_one(root, [:remove_base])
    assert_reads_the_whole_directory(store)
    made_into_one(root, [:name])
    assert_reads_the_whole_directory(store)
    store.close
  end

  # an open IO on a member found in a tar that is gone is opened in the new one
  def test_open_after_the_tar_was_made_into_one
    root  = store_with_one_tar
    store = TarStore::Store.new(root)
    assert_equal "CCCC", store.read("2021/c.txt")
    made_into_one(root)
    assert_equal "CCCC", store.open("2021/c.txt") { |io| io.read }
    store.close
  end

  # a tar that is gone for good: not found, and the store does not loop
  def test_tars_removed_for_good
    root  = store_with_one_tar
    store = TarStore::Store.new(root)
    assert_equal "CCCC", store.read("2021/c.txt")
    File.unlink(File.join(root, "2021.tar"), File.join(root, "2021.tar.idx"))
    assert_raises(TarStore::NotFound) { store.read("2021/c.txt") }
    assert_nil store.locate("2021/a.txt")
    assert_nil store.children("2021")
    assert_equal [], store.names(prefix: "2021/")
    assert_equal false, store.directory?("2021")
    store.close
  end

end
