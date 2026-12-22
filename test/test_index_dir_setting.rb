require_relative "helper"

#
# index_dir in tarstore.yml: every command and the Store use it, and a
# --index-dir or TARSTORE_INDEX_DIR that points elsewhere is refused.
#
class TestIndexDirSetting < TarStoreTest

  def setup
    super
    @saved_env = ENV["TARSTORE_INDEX_DIR"]
    ENV.delete("TARSTORE_INDEX_DIR")
    @index_dir = File.join(@dir, "indexes")
    @root      = make_store
    File.binwrite(File.join(@root, "tarstore.yml"), "depth: 1\nindex_dir: #{@index_dir}\n")
    write_file(File.join(@root, "2021/a.txt"), "AAAA")
    @tar = File.join(@root, "2021.tar")
    TarStore.pack(File.join(@root, "2021"))
    FileUtils.rm_rf(File.join(@root, "2021"))
    # the index only in the directory of indexes, as for a tar in a directory that can not be written
    File.unlink(@tar + ".idx")
    @place = TarStore::Index.candidates(@tar, index_dir: TarStore::Config.load(@root).index_dir_given(nil))[1]
    FileUtils.mkdir_p(File.dirname(@place))
    File.open(@tar, "rb") { |file|
      scan = TarStore::Scanner.scan(file)
      TarStore::Index.write(@place, scan.entries, file.stat.size, file.stat.mtime.to_i)
    }
  end

  # named by the path of the tar under the root: found again when the store is moved
  def test_an_index_is_named_under_the_root
    assert_equal File.join(@index_dir, "2021.tar.idx"), @place
    refute File.exist?(@tar + ".idx")
    moved = File.join(@dir, "moved")
    File.rename(@root, moved)
    store = TarStore::Store.new(moved)
    begin
      assert_equal "AAAA", store.read("2021/a.txt")
    ensure
      store.close
    end
    assert TarStore.verify(File.join(moved, "2021.tar")).ok?
  end

  def teardown
    if @saved_env.nil?
      ENV.delete("TARSTORE_INDEX_DIR")
    else
      ENV["TARSTORE_INDEX_DIR"] = @saved_env
    end
    super
  end

  # a library caller gets the directory of the store, as the command does
  def test_rebuild_uses_the_setting
    skip "root writes in any directory" if Process.euid == 0
    TarStore::Index.candidates(@tar, index_dir: @index_dir).each { |place| FileUtils.rm_f(place) }
    File.chmod(0555, @root)
    begin
      rebuilt = TarStore::Index.rebuild(@tar)
    ensure
      File.chmod(0755, @root)
    end
    refute_nil rebuilt.index_path
    assert rebuilt.index_path.start_with?(@index_dir + "/"), rebuilt.index_path
  end

  def test_the_setting_is_read
    config = TarStore::Config.load(@root)
    assert_equal @index_dir, config.index_dir
    assert_nil TarStore::Config.load(@dir).index_dir
    assert_raises(TarStore::ConfigError) {
      File.binwrite(File.join(@dir, "tarstore.yml"), "index_dir: relative/path\n")
      TarStore::Config.load(@dir)
    }
  end

  def test_readers_use_the_setting
    store = TarStore::Store.new(@root)
    assert_equal "AAAA", store.read("2021/a.txt")
    store.close
    assert_equal "AAAA", TarStore.open(@tar) { |archive| archive.read("2021/a.txt") }
    status, out, err = tarstore("cat", @tar, "2021/a.txt")
    assert_equal [0, "AAAA", ""], [status, out, err]
    # the index made here has no sha256 yet
    status, _, err = tarstore("index", "--fill-hash", @tar)
    assert_equal 0, status, err
    assert_equal 0, tarstore("verify", @tar)[0]
  end

  def test_the_same_directory_given_again_is_fine
    store = TarStore::Store.new(@root, index_dir: @index_dir + "/")
    assert_equal "AAAA", store.read("2021/a.txt")
    store.close
    ENV["TARSTORE_INDEX_DIR"] = @index_dir
    assert_equal "AAAA", TarStore.open(@tar) { |archive| archive.read("2021/a.txt") }
    status, out, _ = tarstore("--index-dir", @index_dir, "cat", @tar, "2021/a.txt")
    assert_equal [0, "AAAA"], [status, out]
  end

  def test_another_directory_is_refused
    other = File.join(@dir, "other")
    assert_raises(ArgumentError) { TarStore::Store.new(@root, index_dir: other) }
    assert_raises(ArgumentError) { TarStore.open(@tar, index_dir: other) }
    assert_raises(ArgumentError) { TarStore.verify(@tar, index_dir: other) }
    write_file(File.join(@root, "2022/b.txt"), "BBBB")
    assert_raises(ArgumentError) { TarStore.pack(File.join(@root, "2022"), index_dir: other) }
    refute File.exist?(File.join(@root, "2022.tar"))
    ["cat", "verify", "index"].each { |command|
      arguments = ( command == "cat" ) ? [@tar, "2021/a.txt"] : [@tar]
      status, _, err = tarstore("--index-dir", other, command, *arguments)
      # an index_dir that the store does not take is wrong usage
      assert_equal 2, status, command
      # named as it was typed
      assert_match(/\Atarstore: --index-dir gives #{Regexp.escape(other)}, but .* says index_dir: /, err, command)
    }
    status, _, err = tarstore("--index-dir", other, "status", @root)
    assert_equal 2, status
    assert_match(/\Atarstore: --index-dir gives /, err)
    # the file is named by its full path, whatever path was typed
    Dir.chdir(@root) {
      status, _, err = tarstore("--index-dir", other, "status", ".")
      assert_equal 2, status
      assert_includes err, "but #{File.join(Dir.pwd, "tarstore.yml")} says index_dir: "
    }
    # the commands that go through a store say it before they do anything, a dry run too
    File.binwrite(File.join(@root, "tarstore.yml"), "depth: 1\nseal_after: 0\nindex_dir: #{@index_dir}\n")
    [["seal", "-n", @root], ["seal", "--include-last", @root], ["unpack", "--store", @root],
     ["prune", "--store", @root], ["prune", File.join(@root, "2022")], ["repack", "--store", @root],
     ["repack", File.join(@root, "2022")]].each { |argv|
      status, out, err = tarstore("--index-dir", other, *argv)
      assert_equal [2, ""], [status, out], argv.join(" ")
      assert_match(/\Atarstore: --index-dir gives #{Regexp.escape(other)}, but /, err, argv.join(" "))
    }
    refute File.exist?(File.join(@root, "2022.tar"))
    assert File.file?(File.join(@root, "2022/b.txt"))
    # not even the lock file of the store is made
    FileUtils.rm_f(File.join(@root, TarStore::LOCK_NAME))
    ["index --fill-hash", "index", "seal", "pack"].each { |command|
      argv = { "index --fill-hash" => ["index", "--fill-hash", @tar], "index" => ["index", @tar],
               "seal" => ["seal", @root], "pack" => ["pack", File.join(@root, "2022")] }[command]
      status, = tarstore("--index-dir", other, *argv)
      assert_equal 2, status, command
      refute File.exist?(File.join(@root, TarStore::LOCK_NAME)), command
    }
    ENV["TARSTORE_INDEX_DIR"] = other
    assert_raises(ArgumentError) { TarStore::Store.new(@root) }
    assert_raises(ArgumentError) { TarStore.open(@tar) }
  end

  # a tar outside any store is as before
  def test_outside_a_store
    directory = packed_directory("2030")
    other     = File.join(@dir, "other")
    assert_equal "jpeg a", TarStore.open(directory + ".tar", index_dir: other) { |archive| archive.read("2030/01/a.jpg") }
  end

end
