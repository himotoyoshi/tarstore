require_relative "helper"
require_relative "../lib/tarstore/server"
require "stringio"
require "json"

#
# Names that are not valid UTF-8 (Shift_JIS from old Windows machines).
# They are byte strings everywhere: nothing may convert or reject them.
#
class TestByteNames < TarStoreTest

  KANJI   = "2021/\x8a\xbf\x8e\x9a.txt".b      # "漢字" in Shift_JIS
  HYOUJI  = "2021/\x95\x5c\x8e\xa6.txt".b      # "表示": its second byte is a backslash
  UTF8    = "2021/utf8-名前.txt"

  def test_shift_jis_bytes_are_what_we_think
    assert_equal "2021/漢字.txt".encode(Encoding::Windows_31J).b, KANJI
    assert_equal "2021/表示.txt".encode(Encoding::Windows_31J).b, HYOUJI
    refute TarStore.name_text(KANJI).valid_encoding?
  end

  def test_archive
    TarStore.open(fixture_copy("python-gnu-bytes.tar"), scan: true) { |archive|
      assert_equal [UTF8.b, KANJI, HYOUJI], archive.names.map { |name| name.b }
      assert_equal "kanji\n", archive.read(KANJI)
      assert_equal "hyouji\n", archive.read(HYOUJI)
      assert_equal "hyouji\n", archive.read(TarStore.name_text(HYOUJI))
      assert_equal "hyouji\n", archive.read(HYOUJI.dup.force_encoding(Encoding::Windows_31J))
      assert_equal "utf-8\n", archive.read(UTF8)
      assert_equal [KANJI], archive.names(prefix: "2021/\x8a".b).map { |name| name.b }
      assert_equal [[], 3], archive.children("2021/").then { |dirs, files| [dirs, files.size] }
      refute archive.include?("2021/漢字.txt")
      assert_empty archive.warnings
    }
  end

  def test_index_file_keeps_the_bytes_and_escapes_the_backslash
    path = fixture_copy("python-gnu-bytes.tar")
    index_tar(path)
    text = File.binread(path + ".idx")
    assert_includes text, "2021/\x8a\xbf\x8e\x9a.txt\t".b
    assert_includes text, "2021/\x95\\\\\x8e\xa6.txt\t".b
    assert TarStore::Index.fill_hash(path).ok?
  end

  def test_commands
    path = fixture_copy("python-gnu-bytes.tar")
    out  = StringIO.new("".b)
    assert_equal 0, TarStore::CLI.run(["list", path], out: out, err: StringIO.new)
    assert_equal [UTF8.b, KANJI, HYOUJI], out.string.b.split("\n")
    out = StringIO.new("".b)
    assert_equal 0, TarStore::CLI.run(["cat", path, HYOUJI], out: out, err: StringIO.new)
    assert_equal "hyouji\n", out.string
  end

  def build_byte_store
    root = File.join(@dir, "root")
    FileUtils.mkdir_p(File.join(root, "cam"))
    FileUtils.cp(File.join(FIXTURES, "python-gnu-bytes.tar"), File.join(root, "cam/2021.tar"))
    index_tar(File.join(root, "cam/2021.tar"))
    return root
  end

  def test_store
    store = TarStore::Store.new(build_byte_store)
    assert_equal "kanji\n", store.read("cam/".b + KANJI)
    assert_equal "hyouji\n", store.read("cam/".b + HYOUJI)
    assert_equal ["cam/".b + UTF8.b, "cam/".b + KANJI, "cam/".b + HYOUJI], store.names.map { |name| name.b }
    assert_equal [UTF8.b, KANJI, HYOUJI].map { |name| name[5..-1] },
                 store.children("cam/2021").files.map { |file| file.name.b }
    assert_equal "cam/".b + HYOUJI, store.latest.b
    assert_equal 3, TarStore::Store.new(store.root, depth: 2).status[0].packed
    store.close
  end

  def test_server
    app = TarStore::Server.new(build_byte_store)
    get = lambda { |path|
      status, headers, body = app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => path,
                                       "HTTP_ACCEPT" => "application/json")
      [status, headers, body.to_a.join]
    }
    assert_equal [200, "hyouji\n"], get.call("/cam/2021/%95%5C%8E%A6.txt").values_at(0, 2)
    assert_equal [200, "kanji\n"], get.call("/cam/2021/%8A%BF%8E%9A.txt").values_at(0, 2)
    assert_equal 404, get.call("/cam/2021/%E6%BC%A2%E5%AD%97.txt")[0]

    # JSON can not carry the bytes: they show as "?" in a listing
    status, _, body = get.call("/cam/2021/")
    assert_equal 200, status
    names = JSON.parse(body)["files"].map { |file| file["name"] }
    assert_equal 3, names.size
    assert_includes names, "utf8-名前.txt"
    assert_equal 2, names.count { |name| name.include?("?") }
    app.store.close
  end

  def test_packing_such_names_where_the_file_system_allows_them
    directory = File.join(@dir, "2021")
    Dir.mkdir(directory)
    begin
      File.binwrite(File.join(directory, "\x95\x5c\x8e\xa6.txt".b), "hyouji\n")
    rescue SystemCallError
      skip "this file system refuses names that are not UTF-8"
    end
    TarStore.pack(directory)
    TarStore.open(directory + ".tar") { |archive| assert_equal "hyouji\n", archive.read(HYOUJI) }
  end

end

class TestOwners < TarStoreTest

  # pretends to be root, and records what would be given away (always through an open file)
  def as_root
    calls        = []
    process_meta = Process.singleton_class
    process_meta.send(:alias_method, :euid_before_test, :euid)
    process_meta.send(:remove_method, :euid)
    process_meta.send(:define_method, :euid) { 0 }
    File.send(:alias_method, :chown_before_test, :chown)
    File.send(:remove_method, :chown)
    File.send(:define_method, :chown) { |uid, gid|
      calls << [uid, gid, File.basename(self.path).sub(/\A\.tarstore-idx\..*\z/, "index.tmp")]
      0
    }
    begin
      yield calls
    ensure
      process_meta.send(:remove_method, :euid)
      process_meta.send(:alias_method, :euid, :euid_before_test)
      process_meta.send(:remove_method, :euid_before_test)
      File.send(:remove_method, :chown)
      File.send(:alias_method, :chown, :chown_before_test)
      File.send(:remove_method, :chown_before_test)
    end
    return calls
  end

  def test_nothing_is_given_away_by_an_ordinary_user
    skip "running as root" if Process.euid == 0
    path = write_file(File.join(@dir, "a"), "x")
    assert_equal false, TarStore.adopt_owner(path, @dir)
  end

  def test_pack_as_root_gives_the_tar_and_the_index_to_the_owner_of_the_directory
    directory = File.join(@dir, "2021")
    write_file(File.join(directory, "a.txt"), "x")
    stat  = File.stat(directory)
    calls = as_root { TarStore.pack(directory) }
    # the tar is given away while it is still the part, through the handle it was written with
    assert_equal [[stat.uid, stat.gid, ".tarstore-part-2021.tar"], [stat.uid, stat.gid, "index.tmp"]], calls
    assert_equal Process.euid, File.stat(directory + ".tar").uid
  end

  def test_indexes_written_later_follow_the_tar
    builder = TarBuilder.new
    builder.file("a", "x")
    builder.finish.write(tar_path)
    stat = File.stat(tar_path)

    # readers write no index at all
    calls = as_root { TarStore.open(tar_path, scan: true) { |archive| archive.count } }
    assert_empty calls
    refute File.exist?(tar_path + ".idx")

    calls = as_root { TarStore::Index.fill_hash(tar_path) }
    assert_equal [[stat.uid, stat.gid, "index.tmp"]], calls

    calls = as_root { TarStore::CLI.run(["index", tar_path], out: StringIO.new, err: StringIO.new) }
    assert_equal [[stat.uid, stat.gid, "index.tmp"]], calls
  end

  def test_a_missing_reference_is_not_an_error
    path = write_file(File.join(@dir, "a"), "x")
    as_root { assert_equal false, TarStore.adopt_owner(path, File.join(@dir, "nothing")) }
  end

end

#
# An owner name longer than the 32 bytes of a header is written empty by
# every writer, pack as well as repack and snapshot, never cut.
#
class TestLongOwnerNames < TarStoreTest

  LONG = "u" * 40

  def with_long_names
    user  = Struct.new(:name).new(LONG)
    saved = [Etc.method(:getpwuid), Etc.method(:getgrgid)]
    Etc.define_singleton_method(:getpwuid) { |*| user }
    Etc.define_singleton_method(:getgrgid) { |*| user }
    begin
      yield
    ensure
      Etc.define_singleton_method(:getpwuid, saved[0])
      Etc.define_singleton_method(:getgrgid, saved[1])
    end
  end

  # [uname, gname] of the first two headers (the directory, then its one file)
  def owners_in (tar)
    data = File.binread(tar)
    return [0, 512].map { |at| [data[at + 265, 32].delete("\0"), data[at + 297, 32].delete("\0")] }.uniq
  end

  def test_pack_writes_a_long_name_empty
    directory = File.join(@dir, "D")
    write_file(File.join(directory, "a.txt"), "a")
    with_long_names { TarStore.pack(directory) }
    assert_equal [["".b, "".b]], owners_in(directory + ".tar")
  end

  def test_header_refuses_to_cut_a_name
    assert_raises(ArgumentError) { TarStore::Header.build("a", uname: LONG) }
  end

end

class TestOpenTars < TarStoreTest

  def setup
    super
    @root = File.join(@dir, "root")
    Dir.mkdir(@root)
    @tars = (2016..2023).map { |year|
      builder = TarBuilder.new
      builder.file("#{year}/a.txt", "year #{year}")
      builder.finish.write(File.join(@root, "#{year}.tar"), index: true)
    }
  end

  def archive_of (store, tar)
    return store.send(:use_archive, tar) { |archive| archive }
  end

  def test_the_oldest_tar_is_closed_when_there_are_too_many
    store = TarStore::Store.new(@root, cache_size: 2)
    first = archive_of(store, @tars[0])
    refute first.closed?
    assert_same first, archive_of(store, @tars[0])
    archive_of(store, @tars[1])
    refute first.closed?
    archive_of(store, @tars[2])
    assert first.closed?
    assert_equal "year 2016", store.read("2016/a.txt")
    refute_same first, archive_of(store, @tars[0])
    store.close
  end

  def test_a_tar_in_use_is_closed_when_its_user_is_done
    store = TarStore::Store.new(@root, cache_size: 1)
    held  = nil
    store.send(:use_archive, @tars[0]) { |archive|
      held = archive
      (2017..2023).each { |year| assert_equal "year #{year}", store.read("#{year}/a.txt") }
      refute archive.closed?
      assert_equal 1, archive.count
    }
    assert held.closed?
    assert_equal "year 2016", store.read("2016/a.txt")
    store.close
  end

  def test_the_number_of_open_tars_stays_within_the_limit
    store    = TarStore::Store.new(@root, cache_size: 3)
    archives = []
    4.times {
      @tars.each { |tar| archives << archive_of(store, tar) }
    }
    assert_equal 3, archives.uniq.count { |archive| not archive.closed? }
    store.close
    assert_equal 0, archives.count { |archive| not archive.closed? }
  end

  def test_threads_with_a_small_cache
    store   = TarStore::Store.new(@root, cache_size: 2)
    threads = (1..8).map { |n|
      Thread.new {
        100.times { |i|
          year = 2016 + ( n + i ) % 8
          assert_equal "year #{year}", store.read("#{year}/a.txt")
        }
        true
      }
    }
    assert_equal [true] * 8, threads.map { |thread| thread.value }
    store.close
    assert_raises(ArgumentError) { TarStore::Store.new(@root, cache_size: 0) }
  end

  def test_an_io_from_the_store_has_its_own_handle
    store = TarStore::Store.new(@root, cache_size: 1)
    io    = store.open("2016/a.txt")
    (2017..2023).each { |year| store.read("#{year}/a.txt") }
    store.close
    assert_equal "year 2016", io.read
    io.close
    assert_raises(IOError) { io.rewind; io.read }
    assert_equal "year 2017", TarStore::Store.new(@root).open("2017/a.txt") { |inner| inner.read }
  end

end
