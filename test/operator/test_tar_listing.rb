require_relative "../helper"

#
# Every part of tarstore lists the tars of a directory the same way
# (Names.tars_in): a tar name that can not be looked at is never taken
# as missing, so an older tar does not show through unseen.
#
# A bad name is made by letting File.lstat raise Errno::EIO for it.
#
class TarListingTest < TarStoreTest

  def setup
    super
    @bad      = {}
    @original = File.method(:lstat)
    bad       = @bad
    original  = @original
    File.define_singleton_method(:lstat) { |path|
      bad.key?(path.to_s.b) ? raise(Errno::EIO, path.to_s) : original.call(path)
    }
    @root      = make_store
    @directory = File.join(@root, "2020")
    write_file(File.join(@directory, "x.txt"), "OLD")
    write_file(File.join(@directory, "y.txt"), "y")
    TarStore.pack(@directory)
    write_file(File.join(@directory, "x.txt"), "NEW!")
    @late = File.join(@root, "2020.tar.repack")
    pack_as(@directory, @late)
  end

  def teardown
    File.define_singleton_method(:lstat, @original)
    super
  end

  def hide (path)
    @bad[path.b] = true
  end

  def test_names_tars_in
    hide(@late)
    names = TarStore.children_of(@root)
    seen  = []
    tars  = TarStore::Names.tars_in(@root, names) { |directory, path, error|
      seen << [directory, path, error.class]
    }
    assert_equal [["2020".b, @late, Errno::EIO]], seen
    assert_equal [[-1, @directory + ".tar"]], tars["2020".b]
    assert_raises(Errno::EIO) { TarStore::Names.tars_in(@root, names) }
  end

  # nil only for what is not there; what can not be looked at is raised
  def test_link_stat_does_not_take_an_error_for_missing
    assert_nil TarStore.link_stat(File.join(@root, "nothing"))
    assert_nil TarStore.link_stat(File.join(@root, "2020/x.txt/below"))
    hide(@late)
    assert_raises(Errno::EIO) { TarStore.link_stat(@late) }
  end

  # 2020.1.tar is the tar of a directory 2020.1, not a second tar of 2020
  def test_the_names_of_the_tars
    names = TarStore::Names
    assert_equal ["2020".b, -1], names.parse_tar_name("2020.tar")
    assert_equal ["2020".b, 1], names.parse_tar_name("2020.tar.repack")
    assert_equal ["2020.1".b, -1], names.parse_tar_name("2020.1.tar")
    assert_nil names.parse_tar_name("2020.tar.repack.idx")
    assert_nil names.parse_tar_name("2020.tar.new")
    assert_nil names.parse_tar_name(".tarstore-part-2020.tar.repack")
    assert_equal "2020.tar.repack", names.repack_name("2020")
    ["2020.tar.repack", "2020.tar.repack.idx", "2020.TAR.REPACK", "2020.tar.repack.par2"].each { |name|
      assert names.reserved_at?(name, 1, 1), name
    }
    assert_nil names.tar_name_problem("2021.01")
  end

  # x.txt is "NEW!" as D.tar.repack holds it; D.tar alone would let it go as "OLD"
  def test_prune_does_not_go_by_a_late_tar_it_can_not_see
    write_file(File.join(@directory, "x.txt"), "OLD")
    hide(@late)
    result = TarStore.prune(@directory)
    refute result.ok?
    assert_match(/can not look at .*2020\.tar\.repack/, result.events[0].detail)
    assert File.file?(File.join(@directory, "x.txt"))
    assert File.file?(File.join(@directory, "y.txt"))

    result = TarStore.prune(store: @root)
    refute result.ok?
    assert File.file?(File.join(@directory, "x.txt"))
  end

  def test_seal_fails_for_a_directory_whose_tars_it_can_not_see
    write_file(File.join(@directory, "z.txt"), "late")
    hide(@late)
    result = TarStore.seal(@root, seal_after: 0, include_last: true)
    refute result.ok?
    assert_equal [:fail], result.events.map { |event| event.action }
  end

  def test_unpack_stops_on_a_late_tar_it_can_not_see
    TarStore.prune(@directory)
    hide(@late)
    error = assert_raises(TarStore::Error) { TarStore.unpack(@directory + ".tar") }
    assert_match(/later tar can not be looked at/, error.message)
    refute File.exist?(File.join(@directory, "x.txt"))
  end

  def test_repack_stops_on_a_tar_it_can_not_see
    hide(@late)
    result = TarStore.repack(@directory)
    refute result.ok?
    assert_match(/can not look at/, result.events[0].detail)
  end

end

#
# A member name that no path can reach (D/./x, D/a//b) is not listed or
# counted by the store, as it can not be read either (Names.visible_member?).
#
class UnreachableMemberTest < TarStoreTest

  def test_the_store_lists_only_what_it_can_read
    root = make_store
    tar  = TarBuilder.new
    tar.file("D/ok.txt", "ok")
    tar.file("D/./dot.txt", "dot")
    tar.file("D/a//b.txt", "b")
    tar.finish.write(File.join(root, "D.tar"), index: true)
    store = TarStore::Store.new(root)
    begin
      assert_equal ["D/ok.txt"], store.names
      assert_equal ["D/ok.txt"], store.names(prefix: "D/")
      assert_equal 1, store.status[0].packed
    ensure
      store.close
    end
  end

end
