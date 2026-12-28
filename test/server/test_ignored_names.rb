require_relative "../helper"
require_relative "../../lib/tarstore/server"
require "json"
require "stringio"

#
# The names the server never shows (ignore:), and what it shows of links
# and of names with bytes that a URL escapes.
#
class TestIgnoredNames < TarStoreTest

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
  def request (path, method: "GET", app: @app)
    path, query = path.split("?", 2)
    env = { "REQUEST_METHOD" => method, "PATH_INFO" => path, "QUERY_STRING" => query.to_s,
            "SCRIPT_NAME" => "", "rack.errors" => @errors }
    status, headers, response = app.call(env)
    text = "".b
    response.each { |part| text << part }
    return status, headers, text
  end

  # the names of the directories and of the files in the JSON listing of a directory
  def names_at (path, app: @app)
    status, _, json = request(path + "?format=json", app: app)
    assert_equal 200, status, path
    listing = JSON.parse(json)
    return listing["dirs"] + listing["files"].map { |file| file["name"] }
  end

  def test_ignored_names
    File.binwrite(File.join(@root, "cam/2022/01/01/.DS_Store"), "x")
    File.binwrite(File.join(@root, "cam/2022/01/01/._0900.jpg"), "x")
    ["/cam/2022/01/01/.DS_Store", "/cam/2022/01/01/._0900.jpg", "/cam/._x/0900.jpg"].each { |path|
      assert_equal 404, request(path)[0], path
      assert_equal 404, request(path, method: "HEAD")[0], path
    }
    assert_equal ["0900.jpg"], names_at("/cam/2022/01/01/")
    html = request("/cam/2022/01/01/")[2]
    refute_includes html, "DS_Store"
    refute_includes html, "._0900"

    plain = TarStore::Server.new(@root, ignore: [])
    assert_equal 200, request("/cam/2022/01/01/.DS_Store", app: plain)[0]
    assert_includes names_at("/cam/2022/01/01/", app: plain), ".DS_Store"
    plain.store.close
  end

  def test_ignored_names_in_any_letter_case
    ["Desktop.ini", "THUMBS.DB", ".ds_store"].each { |name|
      write_file(File.join(@root, "cam/2022/01/01", name), "x")
      assert_equal 404, request("/cam/2022/01/01/" + name)[0], name
    }
    assert_equal ["0900.jpg"], names_at("/cam/2022/01/01/")
  end

  # a pattern without a wildcard is a name in any letter case; one with a
  # wildcard or an escape goes through File.fnmatch
  def test_ignore_with_names_and_patterns
    ["Keep.jpg", "Skip.JPG", "a.tmp", "B.TMP", "[x].jpg", "x.jpg"].each { |name|
      write_file(File.join(@root, "cam/2022/01/01", name), "x")
    }
    app = TarStore::Server.new(@root, ignore: ["skip.jpg", "*.tmp", "\\[x].jpg", "0900.JPG"])
    assert_equal ["Keep.jpg", "x.jpg"], names_at("/cam/2022/01/01/", app: app)
    ["Skip.JPG", "a.tmp", "B.TMP", "%5Bx%5D.jpg", "0900.jpg"].each { |name|
      assert_equal 404, request("/cam/2022/01/01/" + name, app: app)[0], name
    }
    assert_equal 200, request("/cam/2022/01/01/Keep.jpg", app: app)[0]
    app.store.close
  end

  def test_ignore_takes_an_array_of_strings
    ["._*", nil, [:x]].each { |ignore|
      assert_raises(ArgumentError) { TarStore::Server.new(@root, ignore: ignore) }
    }
  end

  def test_ignored_names_inside_a_tar
    builder = TarBuilder.new
    builder.file("2023/a.jpg", "a")
    builder.file("2023/._a.jpg", "x")
    builder.file("2023/.DS_Store", "x")
    builder.file("2023/._d/b.jpg", "x")
    builder.finish.write(File.join(@root, "cam/2023.tar"))
    index_tar(File.join(@root, "cam/2023.tar"))
    assert_equal ["a.jpg"], names_at("/cam/2023/")
    ["/cam/2023/._a.jpg", "/cam/2023/.DS_Store", "/cam/2023/._d/b.jpg", "/cam/2023/._d/"].each { |path|
      assert_equal 404, request(path)[0], path
    }
    assert_equal [200, "a"], request("/cam/2023/a.jpg").values_at(0, 2)
  end

  def test_links_out_of_the_root_are_not_seen
    outside = File.join(@dir, "outside")
    write_file(File.join(outside, "secret.txt"), "secret")
    File.symlink(outside, File.join(@root, "cam/2022/01/01/linked-directory"))
    File.symlink(File.join(outside, "secret.txt"), File.join(@root, "cam/2022/01/01/file.txt"))
    ["linked-directory/", "linked-directory", "linked-directory/secret.txt", "file.txt"].each { |name|
      assert_equal 404, request("/cam/2022/01/01/" + name)[0], name
    }
    assert_equal ["0900.jpg"], names_at("/cam/2022/01/01/")
  end

  def test_a_name_with_a_percent_goes_there_and_back
    write_file(File.join(@root, "cam/2022/01/01/a%b c.txt"), "pct")
    assert_includes names_at("/cam/2022/01/01/"), "a%b c.txt"
    html = request("/cam/2022/01/01/")[2]
    assert_includes html, "a%25b%20c.txt"
    assert_equal [200, "pct"], request("/cam/2022/01/01/a%25b%20c.txt").values_at(0, 2)
  end

  def test_the_etag_stays_when_a_file_moves_into_a_tar
    loose = request("/cam/2021/01/02/0900.jpg")[1]["etag"]
    File.delete(File.join(@root, "cam/2021/01/02/0900.jpg"))
    assert_equal loose, request("/cam/2021/01/02/0900.jpg")[1]["etag"]
  end

  def test_directory_agrees_with_children
    store = @app.store
    ["", "cam", "cam/2021", "cam/2021/01", "cam/2021/01/02", "cam/2021/01/03", "cam/2021/01/04",
     "cam/2021/01/02/0900.jpg", "cam/2022", "other", "nothing", "cam/2021.tar", "cam/2021.1"].each { |path|
      assert_equal ( not store.children(path).nil? ), store.directory?(path), path
    }
  end

end
