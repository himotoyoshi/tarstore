require_relative "../helper"
require_relative "../../lib/tarstore/server"
require "stringio"

#
# Server with listing: :none: files are served to who knows
# their path, and nothing tells a directory from a path where nothing is.
#
class TestHiddenListing < TarStoreTest

  def setup
    super
    @root   = build_store
    @app    = TarStore::Server.new(@root, listing: :none)
    @shown  = TarStore::Server.new(@root)
    @errors = StringIO.new
  end

  def teardown
    @app.store.close
    @shown.store.close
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

  def test_files_are_served_as_before
    ["/cam/2021/01/03/0900.jpg", "/cam/2021/01/02/0910.jpg", "/cam/2022/01/01/0900.jpg"].each { |path|
      assert_equal request(path, app: @shown), request(path), path
      assert_equal request(path, method: "HEAD", app: @shown), request(path, method: "HEAD"), path
    }
    path = "/cam/2021/01/03/0900.jpg"
    status, headers, body = request(path, range: "bytes=0-4")
    assert_equal [206, "tar--", "bytes 0-4/10"], [status, body, headers["content-range"]]
    etag = request(path)[1]["etag"]
    assert_equal 304, request(path, if_none_match: etag)[0]
  end

  def test_directories_are_not_found
    ["/", "/cam/", "/cam/2021/", "/cam/2021/01/02/", "/cam/2022/", "/other/",
     "/cam", "/cam/2021", "/cam/2021/01/02", "/other"].each { |path|
      assert_equal [404, "not found\n"], request(path).values_at(0, 2), path
      assert_equal 404, request(path, method: "HEAD")[0], path
      assert_equal 404, request(path + "?format=json", accept: "application/json")[0], path
    }
    assert_equal 200, request("/cam/", app: @shown)[0]
    assert_equal 301, request("/cam", app: @shown)[0]
  end

  def test_a_directory_can_not_be_told_from_nothing
    missing = request("/nothing/")
    ["/", "/cam/", "/cam/2021/01/", "/cam/2022/", "/nothing/", "/cam/nothing/"].each { |path|
      assert_equal missing, request(path), path
      assert_equal missing, request(path.chomp("/") + "?a=1"), path unless path == "/"
      assert_equal request("/nothing", method: "HEAD"), request(path, method: "HEAD"), path
    }
    assert_equal missing, request("/cam/2021/01/03/0900.jpg/")
  end

  def test_there_is_no_webdav
    status, headers, body = request("/", method: "OPTIONS")
    assert_equal [200, "", "OPTIONS, GET, HEAD"], [status, body, headers["allow"]]
    refute headers.key?("dav")
    refute headers.key?("ms-author-via")

    ["/", "/cam/", "/cam/2021/01/03/0900.jpg", "/nothing/", "/._x"].each { |path|
      status, headers, = request(path, method: "PROPFIND", depth: "1")
      assert_equal [405, "OPTIONS, GET, HEAD"], [status, headers["allow"]], path
    }
    status, headers, = request("/cam/2021/01/03/0900.jpg", method: "PUT")
    assert_equal [405, "OPTIONS, GET, HEAD"], [status, headers["allow"]]
  end

  def test_a_tar_without_an_index_is_not_served
    File.binwrite(File.join(@root, "cam/2019.tar"), "not a tar file\n" * 100)
    assert_equal 200, request("/cam/2019.tar", app: @shown)[0]
    assert_equal request("/cam/nothing.tar"), request("/cam/2019.tar")
    assert_equal 404, request("/cam/2019.TAR")[0]
    assert_equal 404, request("/cam/2021.tar")[0]
  end

  def test_a_tar_below_the_tar_level_is_a_plain_file
    write_file(File.join(@root, "cam/2022/data.tar"), "a plain file\n")
    File.binwrite(File.join(@root, "cam/2019.tar"), "not a tar file\n" * 100)
    app = TarStore::Server.new(@root, listing: :none, depth: 2)
    begin
      assert_equal [200, "a plain file\n"], request("/cam/2022/data.tar", app: app).values_at(0, 2)
      assert_equal 404, request("/cam/2019.tar", app: app)[0]
    ensure
      app.store.close
    end
  end

  def test_the_choices_of_listing
    assert_raises(ArgumentError) { TarStore::Server.new(@root, listing: :hidden) }
    assert_raises(ArgumentError) { TarStore::Server.new(@root, listing: "none") }
  end

end
