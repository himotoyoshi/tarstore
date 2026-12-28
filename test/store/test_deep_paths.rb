require_relative "../helper"
require_relative "../../lib/tarstore/server"
require "stringio"

#
# A store without a depth may have a tar at every level. A path of many
# components is compared with the directories on the disk first, so that a
# path that leads nowhere does not cost a look at each of its levels.
#
class TestDeepPaths < TarStoreTest

  DEEP = (1..40).map { |number| "d%02d" % number }

  def setup
    super
    @root = File.join(@dir, "root")
    # root/top/2021.tar holds 2021/d01/.../d40/file.txt; nothing of it is left on the disk
    directory = File.join(@root, "top", "2021")
    write_file(File.join(directory, *DEEP, "file.txt"), "deep")
    write_file(File.join(directory, "near.txt"), "near")
    TarStore.pack(directory)
    FileUtils.rm_rf(directory)
    @store = TarStore::Store.new(@root)
    @path  = ["top", "2021", *DEEP, "file.txt"].join("/")
  end

  def test_a_file_many_directories_down_in_a_tar_is_read
    assert_operator @path.split("/").size, :>, TarStore::Store::DEEP_PATH
    assert_equal "deep", @store.read(@path)
    assert_equal "near", @store.read("top/2021/near.txt")
    assert @store.directory?(File.dirname(@path))
    listing = @store.children(File.dirname(@path))
    assert_equal ["file.txt"], listing.files.map { |file| file.name }
    assert_empty listing.dirs
    assert_includes @store.names(prefix: File.dirname(@path) + "/"), @path
    assert_nil @store.locate(File.dirname(@path) + "/none.txt")
  end

  def test_only_the_levels_that_the_disk_can_have_are_looked_at
    parts = ["top", "2021", *DEEP, "file.txt"]
    # root/top is on the disk, root/top/2021 is not: a tar can be at level 2 or 1
    assert_equal [2, 1], @store.send(:tar_levels, parts.size - 1, parts)
    missing = ["none"] * 2000
    assert_equal [1], @store.send(:tar_levels, missing.size, missing)
    # a short path is not compared with the disk
    short = ["none"] * TarStore::Store::DEEP_PATH
    assert_equal TarStore::Store::DEEP_PATH, @store.send(:tar_levels, short.size, short).size
    # with a depth, there is one level
    assert_equal [2], TarStore::Store.new(@root, depth: 2).send(:tar_levels, missing.size, missing)
  end

  def test_a_path_of_thousands_of_components_is_answered_at_once
    app  = TarStore::Server.new(@store)
    path = "/" + ( ["a"] * 2000 ).join("/")
    ["", "/"].each { |ending|
      env     = { "REQUEST_METHOD" => "GET", "PATH_INFO" => path + ending, "SCRIPT_NAME" => "",
                  "rack.errors" => StringIO.new }
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      status  = app.call(env)[0]
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      assert_equal 404, status
      # it took more than ten seconds before the levels were limited
      assert_operator elapsed, :<, 2.0
    }
    assert_nil @store.locate(path[1..-1])
    refute @store.directory?(path[1..-1])
  end

end
