require_relative "helper"

#
# Rules that several parts of tarstore apply, each in its own place. A
# part that applied one of them its own way read the same store
# otherwise than the others.
#
class TestSharedRules < TarStoreTest

  # a tar of a directory is a file, never a link or a directory: status sees the directories seal and prune see
  def test_status_takes_only_files_for_tars
    root = make_store
    write_file(File.join(root, "2020/a.txt"), "a")
    write_file(File.join(root, "2021.tar/b.txt"), "b")
    outside = File.join(@dir, "outside")
    write_file(File.join(outside, "2022/c.txt"), "c")
    TarStore.pack(File.join(outside, "2022"))
    File.symlink(File.join(outside, "2022.tar"), File.join(root, "2022.tar"))

    store = TarStore::Store.new(root)
    assert_equal ["2020"], store.status.map { |status| status.path }
    store.close
    keeper = TarStore::Pruner.new
    keeper.send(:use_store, root, nil)
    assert_equal ["2020"], keeper.send(:tar_directories).map { |tar_directory| tar_directory.path }
  end

  # a loose file gone after it was found is read from a tar only if the member has its size and time
  def test_a_member_of_another_time_is_not_read_for_a_loose_file
    root  = build_store
    name  = "cam/2021/01/02/0900.jpg"
    path  = File.join(root, name)
    write_file(path, "LOOSE 0900", TarBuilder::MTIME + 60)
    store = TarStore::Store.new(root)
    location = store.locate(name)
    assert_equal :file, location.source
    File.delete(path)
    assert_raises(TarStore::NotFound) { store.read_range(location, 0, location.size) }
    store.close
  end

  # ----- a directory inside that can not be listed ---------------------------

  def make_store_with_locked_directory
    skip "running as root" if Process.euid == 0
    root = make_store
    write_file(File.join(root, "2021/a.txt"), "a")
    write_file(File.join(root, "2021/sub/b.txt"), "b")
    write_file(File.join(root, "2021/locked/c.txt"), "c")
    return root
  end

  def unlock (root)
    locked = File.join(root, "2021/locked")
    File.chmod(0755, locked) if File.directory?(locked)
  end

  def test_pack_refuses_a_directory_it_can_not_list_whole
    root = make_store_with_locked_directory
    File.chmod(0, File.join(root, "2021/locked"))
    error = assert_raises(TarStore::PackError) { TarStore.pack(File.join(root, "2021")) }
    assert_match(/can not list the directory/, error.message)
    refute File.exist?(File.join(root, "2021.tar"))
  ensure
    unlock(root) if root
  end

  def test_status_counts_the_loose_files_it_can_see
    root = make_store_with_locked_directory
    File.chmod(0, File.join(root, "2021/locked"))
    store = TarStore::Store.new(root)
    assert_equal [2], store.status.map { |tar_directory| tar_directory.loose }
    store.close
  ensure
    unlock(root) if root
  end

  def test_prune_removes_what_it_can_see_and_keeps_the_rest
    root = make_store_with_locked_directory
    TarStore.pack(File.join(root, "2021"))
    File.chmod(0, File.join(root, "2021/locked"))
    result = TarStore.prune(File.join(root, "2021"))
    pruned = result.events[0]
    assert_equal :prune, pruned.action
    assert_equal 2, pruned.removed
    assert_equal [File.join(root, "2021/locked")], pruned.kept.map { |path, _| path }
    assert_match(/a directory that can not be listed: /, pruned.kept[0][1])
    unlock(root)
    assert File.file?(File.join(root, "2021/locked/c.txt"))
  ensure
    unlock(root) if root
  end

  # without hard links the part is renamed: its name is then no longer this pack's to remove
  def test_pack_leaves_the_part_name_alone_after_a_rename
    root      = make_store
    directory = File.join(root, "2021")
    write_file(File.join(directory, "a.txt"), "a")
    part   = File.join(root, ".tarstore-part-2021.tar")
    link   = File.method(:link)
    rename = File.method(:rename)
    File.define_singleton_method(:link) { |*_argv| raise Errno::EPERM, "no hard links here" }
    File.define_singleton_method(:rename) { |from, to|
      rename.call(from, to)
      # another pack makes its part as soon as the name is free
      File.binwrite(part, "ANOTHER") if from == part
      0
    }
    begin
      TarStore.pack(directory)
    ensure
      File.define_singleton_method(:link, link)
      File.define_singleton_method(:rename, rename)
    end
    assert File.file?(File.join(root, "2021.tar"))
    assert_equal "ANOTHER", File.binread(part)
  end

end
