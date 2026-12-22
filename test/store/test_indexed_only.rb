require_relative "../helper"
require_relative "../../lib/tarstore/server"
require "stringio"
require "json"

# Only the admin commands write indexes. A tar without a
# fitting index is shown and served as one plain file, and readers write
# nothing.
class TestIndexedOnly < TarStoreTest

  def setup
    super
    @root  = build_store
    @tar   = File.join(@root, "cam", "2020.tar")
    @cache = File.join(@dir, "cache")
    builder = TarBuilder.new
    builder.file("2020/12/31/2350.jpg", "tar-- 2020")
    builder.finish.write(@tar)
    @bytes = File.binread(@tar)
  end

  # every file under the store and the index directory, with its size
  def snapshot
    return [@root, @dir].map { |top|
      Dir.glob(File.join(top, "**", "*"), File::FNM_DOTMATCH).sort.map { |path|
        [path, File.lstat(path).size]
      }
    }
  end

  def request (app, path, **headers)
    env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "rack.errors" => StringIO.new }
    headers.each { |key, value| env["HTTP_" + key.to_s.upcase] = value }
    status, response_headers, body = app.call(env)
    text = "".b
    body.each { |part| text << part }
    return status, response_headers, text
  end

  def listing (app, path)
    return JSON.parse(request(app, path, accept: "application/json")[2])
  end

  def test_unindexed_tar_is_a_plain_file
    before = snapshot
    app    = TarStore::Server.new(@root, index_dir: @cache)
    cam    = listing(app, "/cam/")
    assert_equal ["2021", "2022"], cam["dirs"]
    assert_equal [{ "name" => "2020.tar", "size" => @bytes.bytesize,
                    "mtime" => File.mtime(@tar).to_i }], cam["files"]
    assert_match(/href="2020\.tar"/, request(app, "/cam/", accept: "text/html")[2])

    status, headers, body = request(app, "/cam/2020.tar")
    assert_equal [200, "application/x-tar", @bytes], [status, headers["content-type"], body]
    status, headers, body = request(app, "/cam/2020.tar", range: "bytes=512-1023")
    assert_equal [206, @bytes[512, 512]], [status, body]
    assert_equal "bytes 512-1023/#{@bytes.bytesize}", headers["content-range"]

    assert_equal 404, request(app, "/cam/2020/12/31/2350.jpg")[0]
    assert_equal 404, request(app, "/cam/2020/")[0]
    assert_equal 404, request(app, "/cam/2021.tar")[0]
    assert_equal "tar-- 0103", request(app, "/cam/2021/01/03/0900.jpg")[2]
    app.store.close
    assert_equal before, snapshot
  end

  # the row of a tar without an index says so, outside its link
  def test_html_listing_marks_a_tar_without_an_index
    old = File.join(@root, "cam/2022/01/01/old.tar")
    File.binwrite(old, @bytes)
    app = TarStore::Server.new(@root, depth: 2, listing_ttl: 0)
    html = request(app, "/cam/", accept: "text/html")[2]
    assert_includes html, "<a href=\"2020.tar\">2020.tar</a><span class=\"note\">(no index)</span></td>"
    assert_equal 1, html.scan("(no index)").size
    assert_includes html, "<a href=\"2021/\">2021/</a></td>"
    # a .tar below the level of the tars is a plain file: no mark
    html = request(app, "/cam/2022/01/01/", accept: "text/html")[2]
    assert_includes html, "<a href=\"old.tar\">old.tar</a></td>"
    refute_includes html, "(no index)"
    # the JSON listing does not change
    assert_equal ["name", "size", "mtime"], listing(app, "/cam/")["files"][0].keys
    # once indexed, the tar is a directory and the mark is gone
    index_tar(@tar)
    html = request(app, "/cam/", accept: "text/html")[2]
    refute_includes html, "(no index)"
    assert_includes html, "<a href=\"2020/\">2020/</a></td>"
    app.store.close
  end

  # an index made for a tar of another size; one that only records
  # another time is tried against the tar (test_copied_tars)
  def test_stale_index_counts_as_none
    index_tar(@tar)
    text = File.binread(@tar + ".idx")
    File.binwrite(@tar + ".idx", text.sub(/^#tar-size (\d+)/) { "#tar-size #{$1.to_i + 512}" })
    before = snapshot
    store  = TarStore::Store.new(@root)
    assert_equal ["2020.tar"], store.children("cam").files.map { |file| file.name }
    assert_nil store.locate("cam/2020/12/31/2350.jpg")
    assert_equal @bytes, store.read("cam/2020.tar")
    assert_raises(TarStore::NoIndexError) { TarStore.open(@tar) }
    store.close
    assert_equal before, snapshot
  end

  def test_index_only_in_the_index_directory
    # made beside the tar, then moved to where the index directory keeps it
    beside = index_tar(@tar)
    cached = File.join(@cache, TarStore.real_place(@tar) + ".idx")
    FileUtils.mkdir_p(File.dirname(cached))
    File.rename(beside, cached)
    store = TarStore::Store.new(@root, index_dir: @cache)
    assert_equal ["2020", "2021", "2022"], store.children("cam").dirs
    assert_empty store.children("cam").files
    assert_equal "tar-- 2020", store.read("cam/2020/12/31/2350.jpg")
    assert_nil store.locate("cam/2020.tar")
    store.close

    # without the index directory, the same tar is a file
    store = TarStore::Store.new(@root)
    assert_equal ["2020.tar"], store.children("cam").files.map { |file| file.name }
    store.close
  end

  def test_an_index_made_later_shows_within_the_listing_time
    store = TarStore::Store.new(@root, listing_ttl: 0.3)
    assert_equal ["2020.tar"], store.children("cam").files.map { |file| file.name }
    status, = run_command("index", @tar)
    assert_equal 0, status
    # still the remembered table
    assert_equal ["2020.tar"], store.children("cam").files.map { |file| file.name }
    sleep 0.4
    assert_empty store.children("cam").files
    assert_equal ["2020", "2021", "2022"], store.children("cam").dirs
    assert_equal "tar-- 2020", store.read("cam/2020/12/31/2350.jpg")
    store.close
  end

  def test_tar_below_the_tar_level_is_a_plain_file
    old = File.join(@root, "cam/2022/01/01/old.tar")
    File.binwrite(old, @bytes)
    index_tar(old)
    # with a depth: a plain file, even with an index, never opened as a tar
    store = TarStore::Store.new(@root, depth: 2)
    assert_equal ["2020.tar"], store.children("cam").files.map { |file| file.name }
    assert_equal ["0900.jpg", "old.tar", "old.tar.idx"],
                 store.children("cam/2022/01/01").files.map { |file| file.name }
    assert_equal @bytes, store.read("cam/2022/01/01/old.tar")
    assert_nil store.children("cam/2022/01/01/old")
    store.close
    # without a depth: every level is that of the tars
    store = TarStore::Store.new(@root)
    assert_equal ["0900.jpg"], store.children("cam/2022/01/01").files.map { |file| file.name }
    assert_equal ["old"], store.children("cam/2022/01/01").dirs
    store.close
  end

  def test_open_needs_an_index_unless_told_to_scan
    before = snapshot
    error  = assert_raises(TarStore::NoIndexError) { TarStore.open(@tar) }
    assert_match(/tarstore index/, error.message)
    TarStore.open(@tar, scan: true) { |archive|
      assert archive.scanned?
      assert_equal "tar-- 2020", archive.read("2020/12/31/2350.jpg")
    }
    assert_equal before, snapshot
  end

  def test_prune_skips_a_tar_directory_without_an_index
    directory = File.join(@root, "cam", "2020")
    write_file(File.join(directory, "12/31/2350.jpg"), "tar-- 2020")
    result = TarStore.prune(directory)
    refute result.ok?
    assert_match(/2020\.tar has no index: make one with tarstore index/, result.events[0].detail)
    assert File.exist?(File.join(directory, "12/31/2350.jpg"))

    err = StringIO.new
    assert_equal 1, TarStore::CLI.run(["prune", directory], out: StringIO.new, err: err)
    assert File.exist?(File.join(directory, "12/31/2350.jpg"))

    index_tar(@tar)
    result = TarStore.prune(directory)
    assert result.ok?
    refute File.exist?(directory)
  end

  def run_command (*argv)
    out = StringIO.new
    err = StringIO.new
    status = TarStore::CLI.run(argv, out: out, err: err)
    return status, out.string, err.string
  end

end
