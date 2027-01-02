require_relative "../helper"
require_relative "../../lib/tarstore/server"
require "stringio"
require "json"

class TestServer < TarStoreTest

  def setup
    super
    @root   = build_store
    @app    = TarStore::Server.new(@root)
    @errors = StringIO.new
  end

  def teardown
    @app.store.close
    super
  end

  # [status, headers, body as one String]
  def request (path, method: "GET", app: @app, **headers)
    env = { "REQUEST_METHOD" => method, "PATH_INFO" => path, "rack.errors" => @errors }
    headers.each { |key, value| env["HTTP_" + key.to_s.upcase] = value }
    status, response_headers, body = app.call(env)
    text = "".b
    body.each { |part| text << part }
    return status, response_headers, text
  end

  def escape (path)
    return path.b.gsub(/[^A-Za-z0-9\/._-]/) { |byte| format("%%%02X", byte.ord) }
  end

  def test_file_from_a_tar
    status, headers, body = request("/cam/2021/01/03/0900.jpg")
    assert_equal [200, "tar-- 0103"], [status, body]
    assert_equal "image/jpeg", headers["content-type"]
    assert_equal "10", headers["content-length"]
    assert_equal Time.at(TarBuilder::MTIME).httpdate, headers["last-modified"]
    assert_equal format("\"%x-%x\"", TarBuilder::MTIME, 10), headers["etag"]
    assert_equal "bytes", headers["accept-ranges"]
    assert_equal "public, max-age=86400", headers["cache-control"]
  end

  def test_loose_file
    status, headers, body = request("/cam/2022/01/01/0900.jpg")
    assert_equal [200, "loose 2022"], [status, body]
    assert_equal "image/jpeg", headers["content-type"]
    refute headers.key?("cache-control")
  end

  def test_precedence
    assert_equal "LOOSE 0900", request("/cam/2021/01/02/0900.jpg")[2]
    assert_equal "late- 0910", request("/cam/2021/01/02/0910.jpg")[2]
  end

  def test_etag_is_the_same_loose_and_in_the_tar
    loose = request("/cam/2021/01/02/0900.jpg")[1]
    File.delete(File.join(@root, "cam/2021/01/02/0900.jpg"))
    tar = request("/cam/2021/01/02/0900.jpg")
    assert_equal "tar-- 0900", tar[2]
    assert_equal loose["etag"], tar[1]["etag"]
    assert_equal loose["last-modified"], tar[1]["last-modified"]
  end

  def test_japanese_path
    status, headers, body = request(escape("/cam/2021/数字/１.txt"))
    assert_equal [200, "one\n", "text/plain"], [status, body, headers["content-type"]]
    assert_equal 200, request("/cam/2021/数字/１.txt")[0]
    assert_equal 404, request(escape("/cam/2021/数字/1.txt"))[0]
  end

  def test_head
    status, headers, body = request("/cam/2021/01/03/0900.jpg", method: "HEAD")
    assert_equal [200, "", "10"], [status, body, headers["content-length"]]
  end

  def test_not_found
    write_file(File.join(@dir, "secret.txt"), "secret")
    ["/nothing", "/cam/2021/01/02/0930.jpg", "/../secret.txt", "/cam/../../secret.txt",
     "/%2e%2e/secret.txt", "/cam/%2E%2E/%2E%2E/secret.txt", "//cam/2022/01/01/0900.jpg",
     "/cam//2022/01/01/0900.jpg", "/cam/2022/01/01/0900.jpg%00", "/cam/2026", "cam/2022/01/01/0900.jpg",
     ""].each { |path|
      status, _, body = request(path)
      assert_equal 404, status, path
      refute_includes body, "secret"
    }
  end

  def test_the_files_of_the_store_itself_are_not_served
    request("/cam/2021/01/03/0900.jpg")
    File.binwrite(File.join(@root, "tarstore.yml"), "depth: 2\n")
    File.binwrite(File.join(@root, "cam/2021.tar.list"), "list")
    File.binwrite(File.join(@root, "cam/2021.tar.par2"), "par2")
    ["cam/2021.tar", "cam/2021.tar.repack", "cam/2021.tar.idx", "cam/2021.tar.list", "cam/2021.tar.par2", "tarstore.yml"].each { |path|
      assert File.file?(File.join(@root, path)), path
      assert_equal 404, request("/" + path)[0], path
    }
    # the other names that tarstore keeps for itself, and other letter case
    File.binwrite(File.join(@root, "cam/2021.tar.repack.idx"), "idx")
    [".tarstore.lock", ".tarstore.snapshot", ".tarstore-prune.1234", "cam/.tarstore-part-2023.tar", "cam/.tarstore.lock",
     "cam/2021.tar.repack.idx", "TARSTORE.YML", "Tarstore.yml", "cam/2021.TAR", "cam/2021.Tar.Idx", "cam/.TARSTORE-x"].each { |path|
      file = File.join(@root, path)
      File.binwrite(file, "kept") unless File.exist?(file)
      status, _, body = request("/" + path)
      assert_equal 404, status, path
      refute_includes body, "kept"
    }
    listed = JSON.parse(request("/cam/", accept: "application/json")[2])
    refute_empty listed["dirs"]
    assert_empty ( listed["dirs"] + listed["files"].map { |file| file["name"] } ).grep(/tarstore|\.tar/i)
  end

  def test_other_methods
    status, headers, = request("/cam/2021/01/03/0900.jpg", method: "POST")
    assert_equal [405, "OPTIONS, GET, HEAD"], [status, headers["allow"]]
    assert_equal 405, request("/cam/2021/01/03/0900.jpg", method: "DELETE")[0]
  end

  def test_there_is_no_webdav
    status, headers, = request("/", method: "OPTIONS")
    assert_equal [200, "OPTIONS, GET, HEAD"], [status, headers["allow"]]
    refute headers.key?("dav")
    refute headers.key?("ms-author-via")
    ["/", "/cam/", "/cam/2021/01/03/0900.jpg"].each { |path|
      status, headers, = request(path, method: "PROPFIND", depth: "1")
      assert_equal [405, "OPTIONS, GET, HEAD"], [status, headers["allow"]], path
    }
  end

  def test_not_modified
    path = "/cam/2021/01/03/0900.jpg"
    etag = request(path)[1]["etag"]

    status, headers, body = request(path, if_none_match: etag)
    assert_equal [304, ""], [status, body]
    assert_equal etag, headers["etag"]
    refute headers.key?("content-type")
    refute headers.key?("content-length")

    assert_equal 304, request(path, if_none_match: "\"other\", W/#{etag}")[0]
    assert_equal 304, request(path, if_none_match: "*")[0]
    assert_equal 200, request(path, if_none_match: "\"other\"")[0]

    assert_equal 304, request(path, if_modified_since: Time.at(TarBuilder::MTIME).httpdate)[0]
    assert_equal 304, request(path, if_modified_since: Time.at(TarBuilder::MTIME + 60).httpdate)[0]
    assert_equal 200, request(path, if_modified_since: Time.at(TarBuilder::MTIME - 60).httpdate)[0]
    assert_equal 200, request(path, if_modified_since: "nonsense")[0]
    assert_equal 200, request(path, if_none_match: "\"other\"",
                                    if_modified_since: Time.at(TarBuilder::MTIME).httpdate)[0]
  end

  def test_range
    path = "/cam/2021/01/03/0900.jpg"            # "tar-- 0103"
    status, headers, body = request(path, range: "bytes=0-4")
    assert_equal [206, "tar--", "5", "bytes 0-4/10"],
                 [status, body, headers["content-length"], headers["content-range"]]

    assert_equal [206, "0103"], request(path, range: "bytes=6-").values_at(0, 2)
    assert_equal [206, "103"], request(path, range: "bytes=-3").values_at(0, 2)
    assert_equal [206, "tar-- 0103"], request(path, range: "bytes=-100").values_at(0, 2)
    assert_equal [206, "0103"], request(path, range: "bytes=6-999").values_at(0, 2)
    assert_equal [206, "t"], request(path, range: "bytes=0-0").values_at(0, 2)

    status, headers, = request(path, range: "bytes=10-")
    assert_equal [416, "bytes */10"], [status, headers["content-range"]]
    assert_equal 416, request(path, range: "bytes=-0")[0]

    ["bytes=0-1,3-4", "bytes=5-2", "lines=0-1", "bytes=-", "nonsense"].each { |range|
      assert_equal [200, "tar-- 0103"], request(path, range: range).values_at(0, 2), range
    }

    etag = request(path)[1]["etag"]
    assert_equal 206, request(path, range: "bytes=0-4", if_range: etag)[0]
    assert_equal [200, "tar-- 0103"], request(path, range: "bytes=0-4", if_range: "\"old\"").values_at(0, 2)

    assert_equal [206, "LOOSE"], request("/cam/2021/01/02/0900.jpg", range: "bytes=0-4").values_at(0, 2)
    assert_equal ["", "5"],
                 request(path, method: "HEAD", range: "bytes=0-4").then { |_, h, b| [b, h["content-length"]] }
  end

  def test_large_files_are_sent_in_chunks
    content = (1..20000).map { |i| "line #{i}\n" }.join
    builder = TarBuilder.new
    builder.file("2020/big.csv", content)
    builder.finish.write(File.join(@root, "cam/2020.tar"), index: true)
    write_file(File.join(@root, "cam/2022/big.csv"), content)
    app = TarStore::Server.new(@root, inline_limit: 1000)

    ["/cam/2020/big.csv", "/cam/2022/big.csv"].each { |path|
      env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => path }
      status, headers, body = app.call(env)
      assert_instance_of TarStore::Server::FileBody, body
      parts = []
      body.each { |part| parts << part }
      assert_operator parts.size, :>, 2
      assert_equal [200, content.bytesize.to_s, content], [status, headers["content-length"], parts.join]

      status, _, text = request(path, app: app, range: "bytes=100000-100999")
      assert_equal [206, content[100000, 1000]], [status, text]
      assert_equal content[-5000..-1], request(path, app: app, range: "bytes=-5000")[2]
    }
    assert_equal "tar-- 0103", request("/cam/2021/01/03/0900.jpg", app: app)[2]
    app.store.close
  end

  def test_content_types
    write_file(File.join(@root, "other/DATA.CSV"), "a,b\n")
    write_file(File.join(@root, "other/grid.nc"), "CDF")
    write_file(File.join(@root, "other/unknown.xyz"), "?")
    write_file(File.join(@root, "other/noext"), "?")
    assert_equal "text/csv", request("/other/DATA.CSV")[1]["content-type"]
    assert_equal "application/x-netcdf", request("/other/grid.nc")[1]["content-type"]
    assert_equal "application/octet-stream", request("/other/unknown.xyz")[1]["content-type"]
    assert_equal "application/octet-stream", request("/other/noext")[1]["content-type"]

    app = TarStore::Server.new(@root, types: { ".xyz" => "chemical/x-xyz" }, cache_control: nil)
    assert_equal "chemical/x-xyz", request("/other/unknown.xyz", app: app)[1]["content-type"]
    refute request("/cam/2021/01/03/0900.jpg", app: app)[1].key?("cache-control")
    app.store.close
  end

  def test_listing
    status, headers, body = request("/cam/2021/01/02/", accept: "application/json")
    assert_equal [200, "application/json", "no-cache"],
                 [status, headers["content-type"], headers["cache-control"]]
    assert_equal body.bytesize.to_s, headers["content-length"]
    data = JSON.parse(body)
    assert_equal "cam/2021/01/02/", data["path"]
    assert_empty data["dirs"]
    assert_equal [{ "name" => "0900.jpg", "size" => 10, "mtime" => TarBuilder::MTIME },
                  { "name" => "0910.jpg", "size" => 10, "mtime" => TarBuilder::MTIME },
                  { "name" => "0920.jpg", "size" => 10, "mtime" => TarBuilder::MTIME }], data["files"]

    assert_equal({ "path" => "cam/", "dirs" => ["2021", "2022"], "files" => [] },
                 JSON.parse(request("/cam/", accept: "application/json")[2]))
    assert_equal({ "path" => "", "dirs" => ["cam", "other"], "files" => [] },
                 JSON.parse(request("/", accept: "application/json")[2]))
    assert_equal ["01", "数字"], JSON.parse(request("/cam/2021/", accept: "application/json")[2])["dirs"]
    assert_equal ["１.txt"], JSON.parse(request(escape("/cam/2021/数字/"), accept: "application/json")[2])["files"].map { |file| file["name"] }

    assert_equal [200, ""], request("/cam/", method: "HEAD").values_at(0, 2)
    ["/nothing/", "/cam/2020/", "/../", "/cam/../../", "/cam/2021.tar/", "/cam//"].each { |path|
      assert_equal 404, request(path)[0], path
    }
  end

  # an error of the disk is 500 with a line in the log, and it is not remembered
  def test_a_file_that_can_not_be_read_is_an_internal_error
    skip "root can read every file" if Process.euid == 0
    file = File.join(@root, "cam/2022/small.csv")
    write_file(file, "a,b\n")
    assert_equal [200, "a,b\n"], request("/cam/2022/small.csv").values_at(0, 2)
    File.chmod(0, file)
    status, headers, body = request("/cam/2022/small.csv")
    assert_equal [500, "internal error\n", "15"], [status, body, headers["content-length"]]
    assert_match(/tarstore: Errno::EACCES/, @errors.string)
    refute_match(/TarStore::/, @errors.string)
    File.chmod(0o644, file)
    assert_equal [200, "a,b\n"], request("/cam/2022/small.csv").values_at(0, 2)
  end

  #
  # A directory that the server may not use is not "not found": a program
  # that copies the tree would leave it out without an error. It is 500,
  # with a line in the log, as a file that can not be read is.
  #
  def test_a_directory_that_can_not_be_read_is_an_internal_error
    skip "root can read every directory" if Process.euid == 0
    locked = File.join(@root, "other/locked")
    write_file(File.join(locked, "in/a.txt"), "a\n")
    assert_equal [200, "a\n"], request("/other/locked/in/a.txt").values_at(0, 2)
    fresh = lambda { |**options| TarStore::Server.new(@root, listing_ttl: 0, **options) }
    begin
      # no right at all, only to pass through (x), only to list (r)
      [[0, [500, 500, 500]], [0o100, [500, 200, 200]], [0o400, [500, 500, 500]]].each { |mode, expected|
        File.chmod(mode, locked)
        app = fresh.call
        @errors.truncate(0)
        @errors.rewind
        got = ["/other/locked/", "/other/locked/in/", "/other/locked/in/a.txt"].map { |path| request(path, app: app)[0] }
        assert_equal expected, got, format("%o", mode)
        assert_match(/tarstore: Errno::EACCES: .*other\/locked/, @errors.string)
        status, headers, body = request("/other/locked/", app: app, accept: "application/json")
        assert_equal [500, "internal error\n", "text/plain"], [status, body, headers["content-type"]]
        assert_equal [500, ""], request("/other/locked/", app: app, method: "HEAD").values_at(0, 2)
        # a name that is not there in it can not be told from one that is
        assert_equal ( mode == 0o100 ) ? 404 : 500, request("/other/locked/nothing.txt", app: app)[0]
        # without the slash, the answer leads to the one above
        assert_equal [301, "/other/locked/"], request("/other/locked", app: app).then { |st, h, _| [st, h["location"]] }
        # the directory above lists it, and the rest of the store is answered
        assert_includes JSON.parse(request("/other/", app: app, accept: "application/json")[2])["dirs"], "locked"
        assert_equal 200, request("/cam/2021/01/03/0900.jpg", app: app)[0]
        assert_equal 404, request("/other/nothing/", app: app)[0]
        assert_equal 404, request("/other/nothing/a.txt", app: app)[0]
        # with listings off, a file in it is 500 too, and a directory is 404 as every directory is
        none = fresh.call(listing: :none)
        assert_equal [( mode == 0o100 ) ? 200 : 500, 404],
                     [request("/other/locked/in/a.txt", app: none)[0], request("/other/locked/", app: none)[0]]
        none.store.close
        app.store.close
      }
      # a path that the store does not take, and a link on the way, are not looked at
      File.chmod(0, locked)
      File.symlink(locked, File.join(@root, "other/link"))
      app = fresh.call
      ["/other/locked/../locked/", "/other/locked//a", "/other/link/", "/other/link/in/a.txt", "/other/locked/.DS_Store"].each { |path|
        assert_equal 404, request(path, app: app)[0], path
      }
      app.store.close
    ensure
      File.chmod(0o755, locked)
    end
    # the failure is not remembered
    app = fresh.call
    assert_equal [200, "a\n"], request("/other/locked/in/a.txt", app: app).values_at(0, 2)
    assert_equal 200, request("/other/locked/", app: app)[0]
    app.store.close
  end

  # a large file is opened before the status is sent: one that can not be read is 500, not 200 with a body cut short
  def test_a_large_file_that_can_not_be_read_is_an_internal_error
    content = "0123456789" * 500
    app     = TarStore::Server.new(@root, inline_limit: 1000)

    # the index says that the member is larger than the tar
    tar  = File.join(@root, "cam/2019.tar")
    File.binwrite(tar, "not a tar file\n" * 100)
    stat = File.stat(tar)
    TarStore::Index.write(tar + ".idx", [TarStore::Entry.new("2019/big.csv", 512, 5000, 0, nil)],
                          stat.size, stat.mtime.to_i)
    status, headers, body = request("/cam/2019/big.csv", app: app)
    assert_equal [500, "internal error\n"], [status, body]
    assert_equal "15", headers["content-length"]
    assert_match(/tarstore: TarStore::TruncatedError: .*2019\.tar is cut short/, @errors.string)
    # a part that the tar does have is sent
    assert_equal [206, 800], request("/cam/2019/big.csv", app: app, range: "bytes=0-799").then { |s, _, b| [s, b.bytesize] }
    assert_equal 500, request("/cam/2019/big.csv", app: app, range: "bytes=0-1999")[0]

    # a file that the server may not open
    file = File.join(@root, "cam/2022/big.csv")
    write_file(file, content)
    assert_equal [200, content], request("/cam/2022/big.csv", app: app).values_at(0, 2)
    unless Process.euid == 0
      File.chmod(0, file)
      @errors.truncate(0)
      @errors.rewind
      status, _, body = request("/cam/2022/big.csv", app: app)
      assert_equal [500, "internal error\n"], [status, body]
      assert_match(/tarstore: Errno::EACCES/, @errors.string)
      File.chmod(0o644, file)
      # the failure is not remembered
      assert_equal [200, content], request("/cam/2022/big.csv", app: app).values_at(0, 2)
    end
    app.store.close
  end

  # the file of a large body is closed by each, and by close when each is never called
  def test_the_file_of_a_large_body_is_closed
    content = "0123456789" * 500
    write_file(File.join(@root, "cam/2022/big.csv"), content)
    app = TarStore::Server.new(@root, inline_limit: 1000)
    env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/cam/2022/big.csv" }

    body = app.call(env)[2]
    file = body.instance_variable_get(:@file)
    refute file.closed?
    assert_nil body.close
    assert file.closed?
    assert_nil body.close

    body = app.call(env)[2]
    file = body.instance_variable_get(:@file)
    text = "".b
    body.each { |part| text << part }
    assert_equal content, text
    assert file.closed?
    assert_nil body.close

    # HEAD opens nothing
    status, headers, body = app.call(env.merge("REQUEST_METHOD" => "HEAD"))
    assert_equal [200, content.bytesize.to_s], [status, headers["content-length"]]
    refute_instance_of TarStore::Server::FileBody, body
    app.store.close
  end

  def test_broken_tar_is_an_internal_error
    # an index that fits the tar by its size and time, but points past its end
    tar  = File.join(@root, "cam/2019.tar")
    File.binwrite(tar, "not a tar file\n" * 100)
    stat = File.stat(tar)
    TarStore::Index.write(tar + ".idx", [TarStore::Entry.new("2019/01/01/0900.jpg", 1 << 20, 10, 0, nil)],
                          stat.size, stat.mtime.to_i)
    status, _, body = request("/cam/2019/01/01/0900.jpg")
    assert_equal [500, "internal error\n"], [status, body]
    assert_match(/tarstore: TarStore::TruncatedError/, @errors.string)
    assert_equal 200, request("/cam/2021/01/03/0900.jpg")[0]
  end

  def test_broken_tar_without_an_index_is_a_plain_file
    File.binwrite(File.join(@root, "cam/2019.tar"), "not a tar file\n" * 100)
    assert_equal 404, request("/cam/2019/01/01/0900.jpg")[0]
    status, headers, body = request("/cam/2019.tar")
    assert_equal [200, "application/x-tar", "not a tar file\n" * 100],
                 [status, headers["content-type"], body]
    assert_empty @errors.string
  end

  def test_unescape
    assert_equal "/a b/%zz/\xE6\x95\xB0".b, TarStore::Server.unescape("/a%20b/%zz/%E6%95%b0")
    assert_equal "/a+b".b, TarStore::Server.unescape("/a+b")
  end

  def test_given_a_store
    store = TarStore::Store.new(@root, depth: 2)
    app   = TarStore::Server.new(store)
    assert_same store, app.store
    assert_equal "tar-- 0103", request("/cam/2021/01/03/0900.jpg", app: app)[2]
    store.close
  end

  # the responses obey the Rack specification, when the rack gem is at hand
  def test_rack_lint
    begin
      require "rack"
      require "rack/lint"
      require "rack/mock"
    rescue LoadError
      skip "the rack gem is not installed"
    end
    mock = Rack::MockRequest.new(Rack::Lint.new(@app))
    assert_equal "tar-- 0103", mock.get("/cam/2021/01/03/0900.jpg").body
    assert_equal 206, mock.get("/cam/2021/01/03/0900.jpg", "HTTP_RANGE" => "bytes=0-3").status
    etag = mock.get("/cam/2021/01/03/0900.jpg").headers["etag"]
    assert_equal 304, mock.get("/cam/2021/01/03/0900.jpg", "HTTP_IF_NONE_MATCH" => etag).status
    assert_equal 200, mock.head("/cam/2021/01/03/0900.jpg").status
    assert_equal 200, mock.get("/cam/2021/").status
    assert_equal 404, mock.get("/nothing").status
    assert_equal 405, mock.post("/cam/2021/01/03/0900.jpg").status
    assert_equal 416, mock.get("/cam/2021/01/03/0900.jpg", "HTTP_RANGE" => "bytes=99-").status
    # HEAD has no body, whatever the answer
    response = mock.head("/cam")
    assert_equal [301, "/cam/", ""], [response.status, response.headers["location"], response.body]
    assert_equal [404, ""], mock.head("/nothing").then { |r| [r.status, r.body] }
    assert_equal [416, ""], mock.head("/cam/2021/01/03/0900.jpg", "HTTP_RANGE" => "bytes=99-").then { |r| [r.status, r.body] }
    assert_equal [200, ""], mock.head("/cam/2021/").then { |r| [r.status, r.body] }
    assert_equal [200, "OPTIONS, GET, HEAD"], mock.request("OPTIONS", "/").then { |r| [r.status, r.headers["allow"]] }
    assert_equal 200, mock.get("/cam/2021/", "HTTP_ACCEPT" => "application/json").status
    # another machine: 403, with and without a body
    assert_equal 403, mock.get("/cam/2021/01/03/0900.jpg", "REMOTE_ADDR" => "192.168.1.5").status
    assert_equal [403, ""], mock.head("/cam/2021/", "REMOTE_ADDR" => "192.168.1.5").then { |r| [r.status, r.body] }
    # a file sent in pieces, whole and as a range
    content = "0123456789" * 500
    write_file(File.join(@root, "cam/2022/big.csv"), content)
    large = TarStore::Server.new(@app.store, inline_limit: 1000)
    mock  = Rack::MockRequest.new(Rack::Lint.new(large))
    assert_equal content, mock.get("/cam/2022/big.csv").body
    assert_equal [206, content[10, 2000]], mock.get("/cam/2022/big.csv", "HTTP_RANGE" => "bytes=10-2009").then { |r| [r.status, r.body] }
  end

  # HEAD gives the headers of GET, without the body
  def test_head_has_no_body
    get_status, get_headers, get_body = request("/cam")
    status, headers, body = request("/cam", method: "HEAD")
    assert_equal [301, "/cam/"], [get_status, get_headers["location"]]
    refute_empty get_body
    assert_equal [301, "/cam/", ""], [status, headers["location"], body]
    assert_equal [404, ""], request("/nothing", method: "HEAD").values_at(0, 2)
  end

end

# odd names in a tar, and a file pruned while it is sent
class TestServerOnAChangingStore < TarStoreTest

  def test_names_with_nul_and_unreachable_parts_do_not_break_a_listing
    root    = make_store
    builder = TarBuilder.new
    builder.pax("path" => "D/nu\0l.txt")
    builder.file("D/x", "nul-named")
    builder.file("D/ok.txt", "fine")
    builder.file("D//dbl", "dbl")
    builder.file("D/../up", "up")
    builder.finish.write(File.join(root, "D.tar"))
    status, _, err = tarstore("index", File.join(root, "D.tar"))
    assert_equal 0, status
    assert_match(/NUL byte is left out/, err)
    app = TarStore::Server.new(root)
    ["/D/", "/D/?format=json"].each { |path|
      status, _, body = app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => path.split("?")[0],
                                 "QUERY_STRING" => path.split("?")[1].to_s, "rack.errors" => StringIO.new)
      text = "".b
      body.each { |part| text << part }
      assert_equal 200, status, path
      assert_includes text, "ok.txt"
      refute_includes text, "\"..\""
      refute_includes text, "href=\"../\">..</a>"
    }
    assert_equal ["ok.txt"], app.store.children("D").files.map(&:name)
    assert_empty app.store.children("D").dirs
    app.store.close
  end

  def test_a_large_loose_file_pruned_while_it_is_sent_comes_from_the_tar
    root = make_store
    data = "0123456789" * 1000
    write_file(File.join(root, "2020/big.bin"), data)
    TarStore.pack(File.join(root, "2020"))
    app = TarStore::Server.new(root, inline_limit: 100)
    status, _, body = app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/2020/big.bin",
                               "rack.errors" => StringIO.new)
    assert_equal 200, status
    TarStore.prune(File.join(root, "2020"))
    text = "".b
    body.each { |part| text << part }
    assert_equal data, text
    app.store.close
  end

end
