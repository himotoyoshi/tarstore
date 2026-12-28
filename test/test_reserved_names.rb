require_relative "helper"
require_relative "../lib/tarstore/server"
require "stringio"

#
# Files whose names the store keeps for itself (x.tar, .tarstore-*,
# tarstore.yml, ...) found inside a directory that is packed.
#
# Without a store that has a depth, all of them are the store's: pack
# leaves them out, so they stay loose, prune keeps them, and the store
# neither lists nor reads them. A tar made before this, which holds such
# names, does not show them either.
#
# In a store with a depth, the tar files (x.tar, x.tar.idx, x.tar.list, x.tar.par2)
# are the store's only at the level of the tars; below it they are plain
# files. The working files and settings stay the store's.
#
class TestReservedNames < TarStoreTest

  TAR_FILES = ["inner.tar", "a.tar.idx", "Old.TAR", "a.tar.par2", "a.tar.vol00+01.par2"]
  WORKING   = [".tarstore-x", "tarstore.yml"]
  RESERVED  = TAR_FILES + WORKING

  def setup
    super
    @root      = File.join(@dir, "store")
    @directory = File.join(@root, "cam", "2021")
    write_file(File.join(@directory, "01/0900.jpg"), "jpeg")
    RESERVED.each { |name| write_file(File.join(@directory, "01", name), "kept #{name}") }
    write_file(File.join(@directory, "backup.tar/inside.txt"), "in a directory with a reserved name")
  end

  def make_store_with_depth
    write_file(File.join(@root, "tarstore.yml"), "depth: 2\n")
  end

  # 2021.01 is a directory like any other: its tar is 2021.01.tar
  def test_a_directory_with_a_dot_and_a_number_in_its_name_is_packed
    dotted = File.join(@root, "cam", "2021.01")
    write_file(File.join(dotted, "a.txt"), "a")
    TarStore.pack(dotted)
    assert File.exist?(dotted + ".tar")
  end

  # a name ending in .part (a download, for example) is a file like any other
  def test_a_part_file_of_the_user_is_packed
    write_file(File.join(@directory, "01/movie.part"), "half a download")
    result = TarStore.pack(@directory)
    TarStore.open(result.path) { |archive|
      assert_equal "half a download", archive.read("2021/01/movie.part")
    }
  end

  def test_pack_leaves_them_out
    result = TarStore.pack(@directory)
    TarStore.open(result.path) { |archive|
      assert_equal ["2021/01/0900.jpg"], archive.names
    }
    expected = RESERVED.map { |name| "2021/01/" + name } + ["2021/backup.tar"]
    assert_equal expected.sort, result.left.map { |left| left.name }.sort
  end

  def test_pack_in_a_store_with_a_depth_takes_the_tar_files
    make_store_with_depth
    result = TarStore.pack(@directory)
    TarStore.open(result.path) { |archive|
      expected = ["2021/01/0900.jpg", "2021/backup.tar/inside.txt"] +
                 TAR_FILES.map { |name| "2021/01/" + name }
      assert_equal expected.sort, archive.names.sort
    }
    assert_equal WORKING.map { |name| "2021/01/" + name }.sort, result.left.map { |left| left.name }.sort
  end

  def test_pack_at_another_level_leaves_out_what_falls_on_the_tar_level
    make_store_with_depth
    directory = File.join(@root, "cam")
    write_file(File.join(directory, "2020.tar"), "a tar at the level of the tars")
    result = TarStore.pack(directory, into: File.join(@dir, "cam.tar"))
    assert_includes result.left.map { |left| left.name }, "cam/2020.tar"
    assert_includes result.left.map { |left| left.name }, "cam/2021/01/.tarstore-x"
    refute_includes result.left.map { |left| left.name }, "cam/2021/01/inner.tar"
  end

  def test_prune_keeps_them_and_their_directory
    TarStore.pack(@directory)
    result = TarStore.prune(@directory, log: StringIO.new)
    assert result.ok?
    assert_equal 1, result.removed
    RESERVED.each { |name| assert File.file?(File.join(@directory, "01", name)), name }
    assert File.file?(File.join(@directory, "backup.tar/inside.txt"))
    reasons = result.events.first.kept.map { |_, reason| reason }.uniq
    # .tarstore-x is also told as what a stopped run may have left
    assert_equal ["left by a tarstore run that stopped, or in use by one running now",
                  "a name the store keeps for itself"].sort, reasons.sort
  end

  def test_prune_in_a_store_with_a_depth_removes_the_tar_files
    make_store_with_depth
    TarStore.pack(@directory)
    result = TarStore.prune(@directory, log: StringIO.new)
    assert result.ok?
    assert_equal TAR_FILES.size + 2, result.removed
    TAR_FILES.each { |name| refute File.exist?(File.join(@directory, "01", name)), name }
    refute File.exist?(File.join(@directory, "backup.tar"))
    WORKING.each { |name| assert File.file?(File.join(@directory, "01", name)), name }
  end

  def test_unpack_writes_the_tar_files_back_only_in_their_place
    make_store_with_depth
    tar = TarStore.pack(@directory).path
    TarStore.prune(@directory)
    result = TarStore.unpack(tar)
    assert result.ok?, result.problems.inspect
    assert_equal TAR_FILES.size + 2, result.written
    TAR_FILES.each { |name|
      assert_equal "kept #{name}", File.binread(File.join(@directory, "01", name)), name
    }
    assert File.file?(File.join(@directory, "backup.tar/inside.txt"))

    # elsewhere, the names are not where the store sees them: not written
    out = File.join(@dir, "out")
    Dir.mkdir(out)
    result = TarStore.unpack(tar, into: out)
    assert_equal 1, result.written
    assert_equal TAR_FILES.size + 1, result.problems.size
    assert_equal ["2021"], Dir.children(out)
  end

  def test_unpack_without_a_depth_does_not_write_them
    builder = TarBuilder.new
    builder.file("2021/01/0900.jpg", "jpeg")
    builder.file("2021/01/inner.tar", "inner")
    FileUtils.rm_rf(@directory)
    tar = File.join(@root, "cam", "2021.tar")
    builder.finish.write(tar, index: true)
    result = TarStore.unpack(tar)
    assert_equal [1, ["2021/01/inner.tar"]], [result.written, result.problems.map(&:first)]
    refute File.exist?(File.join(@directory, "01", "inner.tar"))
  end

  def new_sealer (**options)
    return TarStore::Sealer.new(@root, seal_after: 0, include_last: true,
                                now: Time.now + 3600, log: StringIO.new, **options)
  end

  # pack, unpack and prune learn the depth only from tarstore.yml; seal
  # must agree with them, so a depth given only to seal does not count
  def test_a_depth_given_only_to_seal_keeps_the_tar_files_out
    result = new_sealer(depth: 2).seal
    assert result.ok?, result.events.map(&:detail).inspect
    TarStore.open(File.join(@root, "cam", "2021.tar")) { |archive|
      assert_equal ["2021/01/0900.jpg"], archive.names
    }
    refute File.exist?(File.join(@root, "cam", "2021.tar.repack"))
    RESERVED.each { |name| assert File.file?(File.join(@directory, "01", name)), name }
  end

  def test_seal_refuses_a_depth_other_than_that_of_the_store
    make_store_with_depth
    error = assert_raises(ArgumentError) { new_sealer(depth: 3) }
    assert_equal "depth 3 was given, but #{File.join(File.expand_path(@root), "tarstore.yml")} says 2", error.message
    assert_raises(ArgumentError) { TarStore.prune(store: @root, depth: 3) }
    assert new_sealer(depth: 2)
  end

  # a tar made by another tool, holding reserved names
  def build_old_tar
    FileUtils.rm_rf(@directory)
    builder = TarBuilder.new
    builder.file("2021/01/0900.jpg", "jpeg")
    builder.file("2021/01/inner.tar", "inner")
    builder.file("2021/tarstore.yml", "settings")
    builder.file("2021/backup.tar/inside.txt", "inside")
    builder.write(File.join(@root, "cam", "2021.tar"), index: true)
  end

  def test_store_without_a_depth_neither_lists_nor_reads_them
    build_old_tar
    write_file(File.join(@root, "cam", ".tarstore-loose"), "loose")
    store = TarStore::Store.new(@root)
    begin
      assert_equal ["0900.jpg"], store.children("cam/2021/01").files.map(&:name)
      assert_equal ["01"], store.children("cam/2021").dirs
      assert_empty store.children("cam/2021").files
      assert_nil store.children("cam/2021/backup.tar")
      assert_equal ["cam/2021/01/0900.jpg"], store.names(prefix: "cam/")
      ["cam/2021/01/inner.tar", "cam/2021/tarstore.yml", "cam/2021/backup.tar/inside.txt",
       "cam/2021.tar", "cam/2021.tar.idx", "cam/.tarstore-loose"].each { |path|
        assert_nil store.locate(path), path
        assert_raises(TarStore::NotFound, path) { store.read(path) }
      }
      assert_equal "jpeg", store.read("cam/2021/01/0900.jpg")
    ensure
      store.close
    end
  end

  def test_store_with_a_depth_shows_tar_files_below_the_tars
    build_old_tar
    write_file(File.join(@root, "cam", ".tarstore-loose"), "loose")
    write_file(File.join(@root, "cam", "2021", "02", "plain.tar.list"), "list")
    store = TarStore::Store.new(@root, depth: 2)
    begin
      assert_equal ["0900.jpg", "inner.tar"], store.children("cam/2021/01").files.map(&:name)
      assert_equal ["01", "02", "backup.tar"], store.children("cam/2021").dirs
      assert_empty store.children("cam/2021").files
      assert_equal ["inside.txt"], store.children("cam/2021/backup.tar").files.map(&:name)
      assert_equal ["cam/2021/01/0900.jpg", "cam/2021/01/inner.tar", "cam/2021/02/plain.tar.list",
                    "cam/2021/backup.tar/inside.txt"], store.names(prefix: "cam/")
      assert_equal "inner", store.read("cam/2021/01/inner.tar")
      assert_equal "inside", store.read("cam/2021/backup.tar/inside.txt")
      assert_equal "list", store.read("cam/2021/02/plain.tar.list")
      ["cam/2021/tarstore.yml", "cam/2021.tar", "cam/2021.tar.idx", "cam/.tarstore-loose"].each { |path|
        assert_nil store.locate(path), path
      }
      tar_directory = store.status.first
      assert_equal [1, 3], [tar_directory.loose, tar_directory.packed]
    ensure
      store.close
    end
  end

  def test_server_lists_only_what_the_store_shows
    build_old_tar
    app = TarStore::Server.new(@root, depth: 2)
    begin
      texts = ["/cam/2021/01/", "/cam/2021/", "/cam/"].map { |path|
        _, _, body = app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => path)
        text = String.new
        body.each { |part| text << part }
        refute_match(/tarstore\.yml|2021\.tar/, text, path)
        text
      }
      assert_match(/inner\.tar/, texts[0])
      assert_match(/backup\.tar/, texts[1])
      status, _, body = app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/cam/2021/01/inner.tar")
      text = String.new
      body.each { |part| text << part }
      assert_equal [200, "inner"], [status, text]
      assert_equal 404, app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/cam/2021/tarstore.yml")[0]
    ensure
      app.store.close
    end
  end

end
