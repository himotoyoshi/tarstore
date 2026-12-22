require_relative "../helper"
require_relative "../../lib/tarstore/server"
require "stringio"

class TestWebDAV < TarStoreTest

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
  def request (path, method: "PROPFIND", body: nil, prefix: "", app: @app, **headers)
    env = { "REQUEST_METHOD" => method, "PATH_INFO" => path, "SCRIPT_NAME" => prefix,
            "rack.errors" => @errors }
    unless body.nil?
      env["rack.input"]     = StringIO.new(body.b)
      env["CONTENT_LENGTH"] = body.bytesize.to_s
    end
    headers.each { |key, value| env["HTTP_" + key.to_s.upcase] = value }
    status, response_headers, response = app.call(env)
    text = "".b
    response.each { |part| text << part }
    return status, response_headers, text
  end

  def hrefs_of (xml)
    return xml.scan(%r{<D:href>([^<]*)</D:href>}).flatten
  end

  def test_options
    status, headers, body = request("/", method: "OPTIONS")
    assert_equal 200, status
    assert_equal "1", headers["dav"]
    assert_equal "OPTIONS, GET, HEAD, PROPFIND", headers["allow"]
    assert_equal "", body
  end

  def test_writing_methods_are_refused
    ["PUT", "DELETE", "MKCOL", "COPY", "MOVE", "PROPPATCH", "LOCK", "UNLOCK"].each { |method|
      status, headers, = request("/cam/2021/01/03/0900.jpg", method: method)
      assert_equal [405, "OPTIONS, GET, HEAD, PROPFIND"], [status, headers["allow"]], method
    }
  end

  def test_depth_one_lists_the_directory
    status, headers, body = request("/cam/2021/01/02/", depth: "1")
    assert_equal 207, status
    assert_equal "application/xml; charset=\"utf-8\"", headers["content-type"]
    hrefs = hrefs_of(body)
    assert_equal "/cam/2021/01/02/", hrefs[0]
    assert_includes hrefs, "/cam/2021/01/02/0900.jpg"
    assert_equal hrefs[1..-1].sort, hrefs[1..-1]
    assert_includes body, "<D:resourcetype><D:collection/></D:resourcetype>"
  end

  def test_the_properties_of_a_file_match_get
    get = TarStore::Server.new(@root)
    _, headers, = request("/cam/2021/01/03/0900.jpg", method: "GET", app: get)
    get.store.close
    status, _, body = request("/cam/2021/01/03/0900.jpg", depth: "0")
    assert_equal 207, status
    assert_equal ["/cam/2021/01/03/0900.jpg"], hrefs_of(body)
    assert_includes body, "<D:getcontentlength>#{headers["content-length"]}</D:getcontentlength>"
    assert_includes body, "<D:getlastmodified>#{headers["last-modified"]}</D:getlastmodified>"
    assert_includes body, "<D:getetag>#{headers["etag"].gsub("\"", "&quot;")}</D:getetag>"
    assert_includes body, "<D:getcontenttype>image/jpeg</D:getcontenttype>"
    assert_includes body, "<D:displayname>0900.jpg</D:displayname>"
  end

  def test_depth_zero_on_a_directory_without_a_slash
    status, _, body = request("/cam/2021/01", depth: "0")
    assert_equal 207, status
    assert_equal ["/cam/2021/01/"], hrefs_of(body)
  end

  def test_infinite_depth_is_refused
    [nil, "infinity"].each { |depth|
      headers = ( depth ) ? { depth: depth } : {}
      status, _, body = request("/cam/", **headers)
      assert_equal 403, status
      assert_includes body, "propfind-finite-depth"
    }
  end

  def test_prop_asks_for_some
    xml = <<~XML
      <?xml version="1.0"?>
      <a:propfind xmlns:a="DAV:" xmlns:z="urn:x"><a:prop>
        <a:getcontentlength/><a:quota-used-bytes/><z:custom/>
      </a:prop></a:propfind>
    XML
    status, _, body = request("/cam/2021/01/03/0900.jpg", depth: "0", body: xml)
    assert_equal 207, status
    found, missing = body.split("<D:status>HTTP/1.1 200 OK</D:status>")
    assert_includes found, "<D:getcontentlength>10</D:getcontentlength>"
    refute_includes found, "getcontenttype"
    assert_includes missing, "<D:quota-used-bytes/>"
    assert_includes missing, "<N0:custom/>"
    assert_includes missing, "HTTP/1.1 404 Not Found"
  end

  def test_propname_and_allprop
    body = request("/cam/2021/01/03/0900.jpg", depth: "0",
                   body: "<propfind xmlns=\"DAV:\"><propname/></propfind>")[2]
    assert_includes body, "<D:getetag/>"
    body = request("/cam/2021/01/03/0900.jpg", depth: "0",
                   body: "<D:propfind xmlns:D=\"DAV:\"><D:allprop/></D:propfind>")[2]
    assert_includes body, "<D:getcontentlength>10</D:getcontentlength>"
  end

  def test_bad_and_large_bodies
    assert_equal 400, request("/cam/", depth: "1", body: "<x/>")[0]
    assert_equal 400, request("/cam/", depth: "1", body: "<D:propfind xmlns:D=\"DAV:\"><D:prop>")[0]
    assert_equal 413, request("/cam/", depth: "1", body: " " * 70000)[0]
  end

  def test_the_files_of_the_store_and_missing_paths_are_not_found
    ["/cam/2021.tar", "/cam/2021.tar.idx", "/tarstore.yml", "/cam/nothing", "/cam/../cam/"].each { |path|
      assert_equal 404, request(path, depth: "0")[0], path
    }
    body = request("/cam/", depth: "1")[2]
    refute_match(/\.tar(\.idx)?</, body)
  end

  def test_namespaces_follow_the_elements
    parse = lambda { |text| TarStore::Server.parse_propfind(text) }
    # each property with its own default namespace, as neon (davfs2, cadaver) writes it
    assert_equal [:prop, [["DAV:", "getcontentlength"], ["http://apache.org/dav/props/", "executable"]]],
                 parse.call('<propfind xmlns="DAV:"><prop><getcontentlength xmlns="DAV:"/>' \
                            '<executable xmlns="http://apache.org/dav/props/"/></prop></propfind>')
    assert_equal [:prop, [["DAV:", "getetag"], ["urn:x", "x"]]],
                 parse.call('<D:propfind xmlns:D="DAV:"><D:prop><D:getetag/><D:x xmlns:D="urn:x"/></D:prop></D:propfind>')
    assert_equal [:prop, [["", "foo"]]], parse.call('<D:propfind xmlns:D="DAV:"><D:prop><foo/></D:prop></D:propfind>')
    assert_nil parse.call('<D:propfind xmlns:D="DAV:"><D:prop><z:foo/></D:prop></D:propfind>')
    assert_nil parse.call('<D:propfind xmlns:D="DAV:" xmlns:z=""><D:prop/></D:propfind>')
  end

  def test_comments_cdata_and_attributes_hide_no_tags
    parse = lambda { |text| TarStore::Server.parse_propfind(text) }
    assert_equal [:propname], parse.call('<propfind xmlns="DAV:"><!-- <allprop/> --><propname/></propfind>')
    assert_equal [:allprop], parse.call('<propfind xmlns="DAV:"><!-- <b>use</b> <prop> --><allprop/></propfind>')
    assert_equal [:prop, [["u", "x"]]],
                 parse.call('<propfind xmlns="DAV:"><prop><x xmlns="u"><![CDATA[<prop>]]></x></prop></propfind>')
    assert_equal [:prop, [["DAV:", "getetag"]]],
                 parse.call('<D:propfind xmlns:D="DAV:"><D:prop a="/>"><D:getetag/></D:prop></D:propfind>')
    assert_equal [:allprop],
                 parse.call(%(<?xml version="1.0"?>\n<!DOCTYPE x>\n<D:propfind xmlns:D="DAV:"><D:allprop/></D:propfind>))
    assert_nil parse.call('<D:propfind xmlns:D="DAV:"><D:allprop/></D:propfind><x/>')
    assert_nil parse.call('<D:propfind xmlns:D="DAV:"><D:allprop/></D:other>')
  end

  def test_a_request_can_not_make_a_huge_answer
    space = "urn:" + "a" * 50000
    many  = (0..64).map { |i| "<z:a#{i}/>" }.join
    body  = %(<D:propfind xmlns:D="DAV:" xmlns:z="#{space}"><D:prop>#{many}</D:prop></D:propfind>)
    assert_equal 400, request("/cam/2021/01/02/", depth: "1", body: body)[0]
    # the same property twice is asked once; the namespace is declared once, at the top
    body = %(<D:propfind xmlns:D="DAV:" xmlns:z="#{space}"><D:prop>#{"<z:a/><D:getetag/>" * 200}</D:prop></D:propfind>)
    status, _, xml = request("/cam/2021/01/02/", depth: "1", body: body)
    assert_equal 207, status
    assert_equal 1, xml.scan(space).size
    assert_operator xml.bytesize, :<, 60000 + 1000 * hrefs_of(xml).size
    assert_equal hrefs_of(xml).size, xml.scan("<N0:a/>").size
  end

  def test_the_answer_is_well_formed_xml
    File.binwrite(File.join(@root, "cam/2022/01/01/a\x01b\rc.txt"), "x")
    body = '<D:propfind xmlns:D="DAV:"><D:prop><D:getetag/><foo/><z:bar xmlns:z="urn:z"/></D:prop></D:propfind>'
    xml = request("/cam/2022/01/01/", depth: "1", body: body)[2]
    refute_match(/[\x00-\x08\x0B-\x1F]/n, xml.delete("\n"))
    assert_includes xml, "<foo/>"
    assert_includes xml, "<N0:bar/>"
    assert_includes xml, 'xmlns:N0="urn:z"'
    refute_includes xml, 'xmlns:R=""'
    # every response has a propstat, even for an empty prop
    xml = request("/cam/2021/01/03/0900.jpg", depth: "0", body: '<D:propfind xmlns:D="DAV:"><D:prop/></D:propfind>')[2]
    assert_includes xml, "<D:propstat><D:prop></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>"
    begin
      require "rexml/document"
    rescue LoadError
      return
    end
    REXML::Document.new(request("/cam/2022/01/01/", depth: "1", body: body)[2].force_encoding("UTF-8"))
  end

  def test_a_file_with_a_slash_is_not_found
    assert_equal 404, request("/cam/2021/01/03/0900.jpg/", depth: "0")[0]
    assert_equal 404, request("/cam/2021/01/03/0900.jpg/", method: "GET")[0]
    assert_equal 207, request("/cam/2021/01/03/", depth: "0")[0]
  end

  def test_ignored_names
    File.binwrite(File.join(@root, "cam/2022/01/01/.DS_Store"), "x")
    File.binwrite(File.join(@root, "cam/2022/01/01/._0900.jpg"), "x")
    ["/cam/2022/01/01/.DS_Store", "/cam/2022/01/01/._0900.jpg", "/cam/._x/0900.jpg"].each { |path|
      assert_equal 404, request(path, depth: "0")[0], path
      assert_equal 404, request(path, method: "GET")[0], path
    }
    body = request("/cam/2022/01/01/", depth: "1")[2]
    refute_includes body, "DS_Store"
    refute_includes body, "._0900"
    json = request("/cam/2022/01/01/?format=json", method: "GET")[2]
    refute_includes json, "DS_Store"

    plain = TarStore::Server.new(@root, ignore: [])
    assert_equal 200, request("/cam/2022/01/01/.DS_Store", method: "GET", app: plain)[0]
    plain.store.close
  end

  def test_href_carries_the_prefix_and_escapes_the_bytes
    name = "\xE5\x9C\xB0 a&b.jpg".b
    File.binwrite(File.join(@root, "cam/2022/01/01/".b + name), "x")
    body = request("/cam/2022/01/01/", depth: "1", prefix: "/data")[2]
    hrefs = hrefs_of(body)
    assert_equal "/data/cam/2022/01/01/", hrefs[0]
    assert_includes hrefs, "/data/cam/2022/01/01/%E5%9C%B0%20a%26b.jpg"
    assert_includes body, "<D:displayname>\xE5\x9C\xB0 a&amp;b.jpg</D:displayname>".b
    # the href comes back to the same file
    status, _, data = request("/cam/2022/01/01/%E5%9C%B0%20a%26b.jpg", method: "GET")
    assert_equal [200, "x"], [status, data]
  end

  def test_a_name_that_is_not_utf8_has_no_displayname
    name = "a\xFF.jpg".b
    begin
      File.binwrite(File.join(@root, "cam/2022/01/01/".b + name), "x")
    rescue Errno::EILSEQ, Errno::EINVAL
      skip "this file system refuses names that are not UTF-8"
    end
    body = request("/cam/2022/01/01/a%FF.jpg", depth: "0")[2]
    assert_equal ["/cam/2022/01/01/a%FF.jpg"], hrefs_of(body)
    refute_includes body, "displayname"
  end

  def test_displayname_is_escaped
    File.binwrite(File.join(@root, "cam/2022/01/01/a&b<c>.txt"), "x")
    body = request("/cam/2022/01/01/a%26b%3Cc%3E.txt", depth: "0")[2]
    assert_includes body, "<D:displayname>a&amp;b&lt;c&gt;.txt</D:displayname>"
  end

  def test_the_root
    status, _, body = request("/", depth: "1")
    assert_equal 207, status
    hrefs = hrefs_of(body)
    assert_equal "/", hrefs[0]
    assert_includes hrefs, "/cam/"
    refute_includes body, "<D:displayname></D:displayname>"
  end

  def etag_of (xml)
    return xml[%r{<D:getetag>([^<]*)</D:getetag>}, 1].to_s.gsub("&quot;", "\"")
  end

  def test_a_prefix_with_bytes_beyond_ascii
    status, _, xml = request("/cam/2021/%E6%95%B0%E5%AD%97/", depth: "1", prefix: "/\xE5\x9C\xB0".b)
    assert_equal 207, status
    assert_includes hrefs_of(xml), "/\xE5\x9C\xB0/cam/2021/%E6%95%B0%E5%AD%97/%EF%BC%91.txt".b
    assert_includes xml, "<D:displayname>\xEF\xBC\x91.txt</D:displayname>".b
  end

  def test_ignored_names_in_any_letter_case
    ["Desktop.ini", "THUMBS.DB", ".ds_store"].each { |name|
      write_file(File.join(@root, "cam/2022/01/01", name), "x")
      assert_equal 404, request("/cam/2022/01/01/" + name, method: "GET")[0], name
    }
    xml = request("/cam/2022/01/01/", depth: "1")[2]
    assert_equal ["/cam/2022/01/01/", "/cam/2022/01/01/0900.jpg"], hrefs_of(xml)
  end

  # a pattern without a wildcard is a name in any letter case; one with a
  # wildcard or an escape goes through File.fnmatch
  def test_ignore_with_names_and_patterns
    ["Keep.jpg", "Skip.JPG", "a.tmp", "B.TMP", "[x].jpg", "x.jpg"].each { |name|
      write_file(File.join(@root, "cam/2022/01/01", name), "x")
    }
    app = TarStore::Server.new(@root, ignore: ["skip.jpg", "*.tmp", "\\[x].jpg", "0900.JPG"])
    xml = request("/cam/2022/01/01/", depth: "1", app: app)[2]
    assert_equal ["/cam/2022/01/01/", "/cam/2022/01/01/Keep.jpg", "/cam/2022/01/01/x.jpg"], hrefs_of(xml)
    app.store.close
  end

  # a large answer comes in a few large parts, not one per file
  def test_a_large_answer_comes_in_parts
    builder = TarBuilder.new
    3000.times { |i| builder.file(format("2024/%05d.jpg", i), "x") }
    builder.finish.write(File.join(@root, "cam/2024.tar"))
    index_tar(File.join(@root, "cam/2024.tar"))
    status, _, response = @app.call("REQUEST_METHOD" => "PROPFIND", "PATH_INFO" => "/cam/2024/",
                                    "SCRIPT_NAME" => "", "HTTP_DEPTH" => "1")
    parts = []
    response.each { |part| parts << part.dup }
    assert_equal 207, status
    assert_operator parts.size, :>, 1
    assert_operator parts.size, :<, 30
    assert parts.all? { |part| part.encoding == Encoding::BINARY }
    xml = parts.join
    assert xml.start_with?("<?xml")
    assert xml.end_with?("</D:multistatus>\n")
    hrefs = hrefs_of(xml)
    assert_equal 3001, hrefs.size
    assert_equal "/cam/2024/02999.jpg", hrefs.last
    assert_equal 3000, xml.scan("<D:getlastmodified>").size
  end

  def test_ignore_takes_an_array_of_strings
    ["._*", nil, [:x]].each { |ignore|
      assert_raises(ArgumentError) { TarStore::Server.new(@root, ignore: ignore) }
    }
  end

  def test_depth_zero_on_a_directory_does_not_list_it
    ["/cam/2021/01/03/", "/cam/2021/", "/cam/", "/other/", "/cam/2021/%E6%95%B0%E5%AD%97/"].each { |path|
      status, _, xml = request(path, depth: "0")
      assert_equal [207, [path]], [status, hrefs_of(xml)], path
    }
    ["/cam/2021/01/04/", "/cam/2021.tar/", "/nothing/"].each { |path|
      assert_equal 404, request(path, depth: "0")[0], path
    }
    store = @app.store
    def store.children (*)
      raise "listed"
    end
    assert_equal 207, request("/cam/2021/01/03/", depth: "0")[0]
  end

  def test_directory_agrees_with_children
    store = @app.store
    ["", "cam", "cam/2021", "cam/2021/01", "cam/2021/01/02", "cam/2021/01/03", "cam/2021/01/04",
     "cam/2021/01/02/0900.jpg", "cam/2022", "other", "nothing", "cam/2021.tar", "cam/2021.1"].each { |path|
      assert_equal ( not store.children(path).nil? ), store.directory?(path), path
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
    assert_equal ["/cam/2023/", "/cam/2023/a.jpg"], hrefs_of(request("/cam/2023/", depth: "1")[2])
    ["/cam/2023/._a.jpg", "/cam/2023/.DS_Store", "/cam/2023/._d/b.jpg"].each { |path|
      assert_equal 404, request(path, depth: "0")[0], path
      assert_equal 404, request(path, method: "GET")[0], path
    }
  end

  def test_links_out_of_the_root_are_not_seen
    outside = File.join(@dir, "outside")
    write_file(File.join(outside, "secret.txt"), "secret")
    File.symlink(outside, File.join(@root, "cam/2022/01/01/linked-directory"))
    File.symlink(File.join(outside, "secret.txt"), File.join(@root, "cam/2022/01/01/file.txt"))
    ["linked-directory/", "linked-directory/secret.txt", "file.txt"].each { |name|
      ["0", "1"].each { |depth|
        assert_equal 404, request("/cam/2022/01/01/" + name, depth: depth)[0], name
      }
    }
    xml = request("/cam/2022/01/01/", depth: "1")[2]
    refute_includes xml, "linked-directory"
    refute_includes xml, "file.txt"
  end

  def test_getetag_stays_when_a_file_moves_into_a_tar
    loose = etag_of(request("/cam/2021/01/02/0900.jpg", depth: "0")[2])
    File.delete(File.join(@root, "cam/2021/01/02/0900.jpg"))
    tar = etag_of(request("/cam/2021/01/02/0900.jpg", depth: "0")[2])
    assert_equal loose, tar
    assert_equal request("/cam/2021/01/02/0900.jpg", method: "GET")[1]["etag"], tar
  end

  def test_a_tar_without_an_index_is_a_file
    builder = TarBuilder.new
    builder.file("2024/a.jpg", "a")
    builder.finish.write(File.join(@root, "cam/2024.tar"))
    xml = request("/cam/", depth: "1")[2]
    assert_includes hrefs_of(xml), "/cam/2024.tar"
    status, _, xml = request("/cam/2024.tar", depth: "0")
    assert_equal 207, status
    assert_includes xml, "<D:getcontenttype>application/x-tar</D:getcontenttype>"
    assert_equal 404, request("/cam/2024/", depth: "0")[0]
  end

  def test_a_name_with_a_percent_goes_there_and_back
    write_file(File.join(@root, "cam/2022/01/01/a%b c.txt"), "pct")
    hrefs = hrefs_of(request("/cam/2022/01/01/", depth: "1")[2])
    assert_includes hrefs, "/cam/2022/01/01/a%25b%20c.txt"
    assert_equal [200, "pct"], request("/cam/2022/01/01/a%25b%20c.txt", method: "GET").values_at(0, 2)
  end

end
