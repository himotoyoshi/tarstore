require_relative "../helper"
require_relative "../../lib/tarstore/server"

#
# The listing of a directory as HTML: which of HTML and JSON
# is chosen, and that every link leads back to the file it names.
#
class TestHtmlListing < TarStoreTest

  ODD_NAMES = [
    "日本語 の名前.jpg".b,
    "a:b.jpg".b,
    "50%.txt".b,
    "what?.txt".b,
    "part#1.txt".b,
    "<b>&\"q\".txt".b,
    "\x95\\\x8E\xA6.txt".b,          # Shift_JIS, not valid UTF-8
  ]

  def setup
    super
    @root   = File.join(@dir, "store")
    builder = TarBuilder.new
    ODD_NAMES.each { |name| builder.file("2021/".b + name, "content of ".b + name) }
    builder.file("2021/01/0900.jpg", "in the tar")
    FileUtils.mkdir_p(@root)
    builder.write(File.join(@root, "2021.tar"), index: true)
    write_file(File.join(@root, "2021/loose.txt"), "loose")
    write_file(File.join(@root, "2021/02/1000.jpg"), "loose too")
    write_file(File.join(@root, "2021/.tarstore-extra"), "not shown")
    @app = TarStore::Server.new(@root, depth: 1)
  end

  def teardown
    @app.store.close
    super
  end

  # [status, headers, body as one String]
  def request (path, app: @app, method: "GET", query: nil, accept: nil)
    env = { "REQUEST_METHOD" => method, "PATH_INFO" => path }
    env["QUERY_STRING"] = query unless query.nil?
    env["HTTP_ACCEPT"]  = accept unless accept.nil?
    status, headers, body = app.call(env)
    text = "".b
    body.each { |part| text << part }
    return status, headers, text
  end

  BROWSER = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"

  def kind (**options)
    _, headers, = request("/2021/", **options)
    return headers["content-type"]
  end

  def test_choice_of_format
    html = "text/html; charset=utf-8"
    json = "application/json"
    assert_equal html, kind
    assert_equal html, kind(accept: "*/*")
    assert_equal html, kind(accept: "application/*, */*;q=0.8")
    assert_equal html, kind(accept: BROWSER)
    assert_equal json, kind(accept: "application/json")
    assert_equal json, kind(query: "format=json")
    assert_equal json, kind(accept: "application/json, text/html")
    assert_equal json, kind(accept: BROWSER, query: "format=json")
    assert_equal html, kind(accept: "application/json", query: "x=1&format=html")
  end

  def test_default_given_to_the_server
    app = TarStore::Server.new(@app.store, listing: :json)
    assert_equal "application/json", kind(app: app)
    assert_equal "application/json", kind(app: app, accept: "*/*")
    assert_equal "text/html; charset=utf-8", kind(app: app, accept: BROWSER)
    assert_equal "text/html; charset=utf-8", kind(app: app, query: "format=html")
    assert_raises(ArgumentError) { TarStore::Server.new(@app.store, listing: :xml) }
  end

  def test_vary_on_both
    _, headers, = request("/2021/")
    assert_equal "Accept", headers["vary"]
    _, headers, = request("/2021/", accept: BROWSER)
    assert_equal "Accept", headers["vary"]
  end

  def test_head_has_no_body
    status, headers, body = request("/2021/", method: "HEAD", accept: BROWSER)
    assert_equal 200, status
    assert_equal "text/html; charset=utf-8", headers["content-type"]
    assert_equal "", body
    # the length that GET gives, not 0 (a server would write 0 for a HEAD without it)
    _, get_headers, get_body = request("/2021/", accept: BROWSER)
    assert_equal get_body.bytesize.to_s, get_headers["content-length"]
    assert_equal get_headers["content-length"], headers["content-length"]
  end

  def test_page_is_valid_utf8_and_escaped
    status, _, body = request("/2021/", accept: BROWSER)
    assert_equal 200, status
    text = body.dup.force_encoding(Encoding::UTF_8)
    assert text.valid_encoding?
    assert_includes text, "&lt;b&gt;&amp;&quot;q&quot;.txt"
    refute_includes text, "<b>&"
    assert_includes text, "日本語 の名前.jpg"
    refute_match(/<script|<link|<img|src=/, text)
    assert_includes text, "<h1>Index of /2021/</h1>"
    assert_includes text, "<title>Index of /2021/</title>"
  end

  # the links of the rows (not those of the column heads, which sort)
  def links_of (body)
    return body.b.scan(/<a href="([^"?]*)">/n).flatten
  end

  def sort_links_of (body)
    return body.b.scan(/<a href="(\?[^"]*)">/n).flatten
  end

  def test_links_lead_back
    _, _, body = request("/2021/", accept: BROWSER)
    links = links_of(body)
    assert_equal "../", links.first
    links.each { |link| assert_match(/\A[A-Za-z0-9\-._~%\/]+\z/, link) }
    files = links.reject { |link| link.end_with?("/") }
    assert_equal ODD_NAMES.size + 1, files.size
    found = files.map { |link|
      status, _, content = request("/2021/" + link)
      assert_equal 200, status, link
      name = TarStore::Server.unescape(link)
      assert_equal ( ( name == "loose.txt".b ) ? "loose".b : "content of ".b + name ), content
      name
    }
    assert_equal (ODD_NAMES + ["loose.txt".b]).sort, found.sort
  end

  def test_directories_first_and_in_byte_order
    _, _, body = request("/2021/", accept: BROWSER)
    links = links_of(body)[1..-1]
    assert_equal ["01/", "02/"], links.take(2)
    names = links.drop(2).map { |link| TarStore::Server.unescape(link) }
    assert_equal names.sort, names
    links.take(2).each { |link|
      status, _, inner = request("/2021/" + link, accept: BROWSER)
      assert_equal 200, status
      assert_equal 2, links_of(inner).size
    }
  end

  def test_root_has_no_parent_link
    _, _, body = request("/", accept: BROWSER)
    assert_equal ["2021/"], links_of(body)
    refute_includes body, "Parent Directory"
    assert_includes body, "<h1>Index of /</h1>"
  end

  def test_reserved_names_are_not_shown
    _, _, body = request("/", accept: BROWSER)
    refute_includes body, ".tar"
    _, _, body = request("/2021/", accept: BROWSER)
    refute_includes body, ".tarstore-extra"
  end

  def test_time_and_size
    _, _, body = request("/2021/01/", accept: BROWSER)
    time = Time.at(TarBuilder::MTIME).strftime("%Y-%m-%d %H:%M")
    assert_includes body, "<td class=\"time\">#{time}</td><td class=\"size\" title=\"10 bytes\">10</td>"
    assert_includes body, "<address>0 directories, 1 file &middot; tarstore #{TarStore::VERSION}</address>"
  end

  def test_sizes_as_apache_shows_them
    short = lambda { |size| TarStore::Server::HtmlListing.short_size(size) }
    assert_equal ["0", "1023", "1.0K", "1.5K", "47K", "1023K", "3.1M", "10M", "2.0G", "5.0T"],
                 [0, 1023, 1024, 1536, 48211, 1023 * 1024, 3300000, 10 * 1024 * 1024 - 1,
                  2 << 30, 5 << 40].map(&short)
  end

  def test_column_heads_sort_the_files
    names = lambda { |query|
      _, _, body = request("/2021/", accept: BROWSER, query: query)
      links_of(body).reject { |link| link.end_with?("/") }.map { |link| TarStore::Server.unescape(link) }
    }
    by_name = names.call(nil)
    assert_equal by_name.sort, by_name
    assert_equal by_name.reverse, names.call("C=N;O=D")
    by_size = names.call("C=S;O=A")
    sizes   = by_size.map { |name| ( name == "loose.txt".b ) ? 5 : "content of ".b.bytesize + name.bytesize }
    assert_equal sizes.sort, sizes
    assert_equal by_size.reverse, names.call("C=S&O=D")
    assert_equal by_name, names.call("C=X;O=Z")
    # directories stay first, in name order unless the names are sorted down
    _, _, body = request("/2021/", accept: BROWSER, query: "C=M;O=D")
    assert_equal ["../", "01/", "02/"], links_of(body).take(3)
    _, _, body = request("/2021/", accept: BROWSER, query: "C=N;O=D")
    assert_equal ["../", "02/", "01/"], links_of(body).take(3)
  end

  def test_the_sorted_column_flips_and_the_others_start_ascending
    _, _, body = request("/2021/", accept: BROWSER)
    assert_equal ["?C=N;O=D", "?C=M;O=A", "?C=S;O=A"], sort_links_of(body)
    _, _, body = request("/2021/", accept: BROWSER, query: "C=M;O=A")
    assert_equal ["?C=N;O=A", "?C=M;O=D", "?C=S;O=A"], sort_links_of(body)
    _, _, body = request("/2021/", accept: BROWSER, query: "format=html&C=S;O=D")
    assert_equal ["?C=N;O=A", "?C=M;O=A", "?C=S;O=A"], sort_links_of(body)
    assert_includes body, "Size</a> <span class=\"order\">&darr;</span>"
  end

  def test_directory_without_slash
    env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/2021/01", "SCRIPT_NAME" => "/data",
            "QUERY_STRING" => "format=json" }
    status, headers, = @app.call(env)
    assert_equal [301, "/data/2021/01/?format=json"], [status, headers["location"]]
    status, headers, = @app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/2021/02")
    assert_equal [301, "/2021/02/"], [status, headers["location"]]
    assert_equal 404, @app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/2021/03")[0]
  end

  def test_zero_quality_is_not_asked_for
    assert_equal "text/html; charset=utf-8", kind(accept: "application/json;q=0, text/html")
    assert_equal "text/html; charset=utf-8", kind(accept: "application/json; q=0.0")
    assert_equal "application/json", kind(accept: "application/json;q=0.5")
  end

  def test_store_options_with_a_store
    assert_raises(ArgumentError) { TarStore::Server.new(@app.store, depth: 2) }
  end

  def test_missing_directory
    status, = request("/2026/", accept: BROWSER)
    assert_equal 404, status
  end

end
