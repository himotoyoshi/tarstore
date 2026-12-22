require_relative "../helper"
require_relative "../../lib/tarstore/server"
require "stringio"

#
# follow_links: true, as for a directory of links that gathers stores kept in
# other places, shown by one server.
#
class TestFollowLinks < TarStoreTest

  def setup
    super
    # store A: depth 1, one tar and a loose year
    @a = File.join(@dir, "disk1/images")
    File.binwrite(File.join(FileUtils.mkdir_p(@a)[0], "tarstore.yml"), "depth: 1\n")
    write_file(File.join(@a, "2020/01/x.jpg"), "a-2020")
    TarStore.pack(File.join(@a, "2020"))
    TarStore.prune(File.join(@a, "2020"))
    write_file(File.join(@a, "2021/01/y.jpg"), "a-2021")
    # store B: depth 2, its tars one level further down
    @b = File.join(@dir, "disk2/cam")
    File.binwrite(File.join(FileUtils.mkdir_p(@b)[0], "tarstore.yml"), "depth: 2\n")
    write_file(File.join(@b, "site1/2021/01/z.jpg"), "b-2021")
    TarStore.pack(File.join(@b, "site1/2021"))
    TarStore.prune(File.join(@b, "site1/2021"))
    # the hub: links only, no tarstore.yml
    @hub = File.join(@dir, "hub")
    Dir.mkdir(@hub)
    File.symlink(@a, File.join(@hub, "images"))
    File.symlink(@b, File.join(@hub, "cam"))
  end

  def request (app, path, method: "GET", **headers)
    path, query = path.split("?", 2)
    env = { "REQUEST_METHOD" => method, "PATH_INFO" => path, "QUERY_STRING" => query.to_s,
            "rack.errors" => StringIO.new }
    headers.each { |key, value| env["HTTP_" + key.to_s.upcase] = value }
    status, response_headers, body = app.call(env)
    text = "".b
    body.each { |part| text << part }
    return status, response_headers, text
  end

  def test_a_hub_of_linked_stores
    app = TarStore::Server.new(@hub, follow_links: true)
    assert_equal [200, "a-2020"], request(app, "/images/2020/01/x.jpg").values_at(0, 2)
    assert_equal [200, "a-2021"], request(app, "/images/2021/01/y.jpg").values_at(0, 2)
    assert_equal [200, "b-2021"], request(app, "/cam/site1/2021/01/z.jpg").values_at(0, 2)
    root = JSON.parse(request(app, "/?format=json")[2])
    assert_equal ["cam", "images"], root["dirs"]
    images = JSON.parse(request(app, "/images/?format=json")[2])
    assert_equal ["2020", "2021"], images["dirs"]
    assert_empty images["files"]
    # the settings and the tars of the stores stay hidden
    assert_equal 404, request(app, "/cam/tarstore.yml")[0]
    assert_equal 404, request(app, "/images/2020.tar")[0]
    status, _, xml = request(app, "/cam/site1/", method: "PROPFIND", depth: "1")
    assert_equal 207, status
    assert_includes xml, "<D:href>/cam/site1/2021/</D:href>"
    app.store.close
  end

  def test_links_are_not_followed_by_default
    app = TarStore::Server.new(@hub)
    assert_equal 404, request(app, "/images/2020/01/x.jpg")[0]
    assert_empty JSON.parse(request(app, "/?format=json")[2])["dirs"]
    app.store.close
  end

  def test_a_link_back_up_is_not_followed
    File.symlink("..", File.join(@a, "2021/up"))
    File.symlink(@a, File.join(@a, "2021/01/home"))
    app = TarStore::Server.new(@hub, follow_links: true)
    assert_equal ["01"], JSON.parse(request(app, "/images/2021/?format=json")[2])["dirs"]
    assert_empty JSON.parse(request(app, "/images/2021/01/?format=json")[2])["dirs"]
    ["/images/2021/up/", "/images/2021/up/2021/01/y.jpg", "/images/2021/01/home/"].each { |path|
      assert_equal 404, request(app, path)[0], path
    }
    app.store.close
  end

  def test_two_links_in_a_ring
    File.symlink(File.join(@b, "site1"), File.join(@a, "2021/to_b"))
    File.symlink(File.join(@a, "2021"), File.join(@b, "site1/to_a"))
    app = TarStore::Server.new(@hub, follow_links: true)
    # each link alone is fine
    assert_equal 200, request(app, "/images/2021/to_b/2021/01/z.jpg")[0]
    assert_equal 200, request(app, "/cam/site1/to_a/01/y.jpg")[0]
    # but not round the ring
    assert_equal 404, request(app, "/images/2021/to_b/to_a/")[0]
    assert_equal ["2021"], JSON.parse(request(app, "/images/2021/to_b/?format=json")[2])["dirs"]
    app.store.close
  end

  def test_the_whole_tree_has_an_end
    File.symlink("..", File.join(@a, "2021/up"))
    File.symlink(File.join(@b, "site1"), File.join(@a, "2021/to_b"))
    File.symlink(File.join(@a, "2021"), File.join(@b, "site1/to_a"))
    store = TarStore::Store.new(@hub, follow_links: true)
    names = store.names
    assert_includes names, "images/2020/01/x.jpg"
    assert_includes names, "cam/site1/2021/01/z.jpg"
    assert_operator names.size, :<, 20
    store.close
  end

  def test_files_and_directories_outside_are_read_but_a_linked_tar_is_not
    outside = write_file(File.join(@dir, "elsewhere/note.txt"), "note")
    File.symlink(outside, File.join(@hub, "note.txt"))
    File.symlink(File.join(@a, "2020.tar"), File.join(@b, "site1/2020.tar"))
    app = TarStore::Server.new(@hub, follow_links: true)
    assert_equal [200, "note"], request(app, "/note.txt").values_at(0, 2)
    assert_equal 404, request(app, "/cam/site1/2020/01/x.jpg")[0]
    refute_includes request(app, "/cam/site1/?format=json")[2], "2020"
    app.store.close
  end

  def test_a_tar_made_behind_a_link_is_seen_at_once
    write_file(File.join(@a, "2019/01/w.jpg"), "a-2019")
    [[@hub, "/images/2019/01/w.jpg", { follow_links: true }],
     [File.join(@dir, "link_to_a"), "/2019/01/w.jpg", {}]].each { |root, path, options|
      File.symlink(@a, root) unless File.exist?(root)
      app = TarStore::Server.new(root, **options)
      assert_equal 200, request(app, path)[0]
      app.store.close
    }
    apps = [TarStore::Server.new(@hub, follow_links: true), TarStore::Server.new(File.join(@dir, "link_to_a"))]
    paths = ["/images/2019/01/w.jpg", "/2019/01/w.jpg"]
    # a listing of the directory that holds the tars: its tars are remembered now
    apps.zip(["/images/?format=json", "/?format=json"]) { |app, listing| assert_equal 200, request(app, listing)[0] }
    apps.zip(paths) { |app, path| assert_equal 200, request(app, path)[0] }
    # the tar directory is the link itself (depth 1 behind hub/images, or the root)
    TarStore.pack(File.join(@a, "2019"))
    TarStore.prune(File.join(@a, "2019"))
    apps.zip(paths) { |app, path|
      assert_equal [200, "a-2019"], request(app, path).values_at(0, 2), path
      assert_equal :tar, app.store.source(path[1..-1])
      app.store.close
    }
  end

  def test_the_way_to_a_directory_is_looked_up_once_for_its_links
    directory = File.join(@a, "2021/01")
    50.times { |i| File.symlink(File.join(@b, "site1"), File.join(directory, "l#{i}")) }
    store = TarStore::Store.new(@hub, follow_links: true)
    calls = 0
    meta  = store.singleton_class
    meta.send(:define_method, :chain_of) { |parts| calls += 1; super(parts) }
    meta.send(:private, :chain_of)
    assert_equal 50, store.children("images/2021/01").dirs.size
    # a few for the directory itself, not one for each link
    assert_operator calls, :<=, 10
    store.close
  end

  def test_a_link_replaced_by_its_directory_is_seen_at_once
    elsewhere = File.join(FileUtils.mkdir_p(File.join(@dir, "elsewhere"))[0], "site1")
    FileUtils.mv(File.join(@b, "site1"), elsewhere)
    File.symlink(elsewhere, File.join(@b, "site1"))
    store = TarStore::Store.new(@b)
    assert_nil store.source("site1/2021/01/z.jpg")
    # the link gives way to the directory it pointed at
    File.delete(File.join(@b, "site1"))
    File.rename(elsewhere, File.join(@b, "site1"))
    assert_equal :tar, store.source("site1/2021/01/z.jpg")
    store.close
  end

end
