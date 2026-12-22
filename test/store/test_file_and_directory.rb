require_relative "../helper"
require_relative "../../lib/tarstore/server"
require "json"

# A name that is a file in one place and a directory in another is a directory everywhere
class TestFileAndDirectory < TarStoreTest

  def setup
    super
    @root = File.join(@dir, "root")
    FileUtils.mkdir_p(File.join(@root, "cam"))
    builder = TarBuilder.new
    builder.file("2021/x", "file in the tar")
    builder.file("2021/y", "file y")
    builder.file("2021/z/inside", "under z")
    builder.finish.write(File.join(@root, "cam", "2021.tar"))
    index_tar(File.join(@root, "cam", "2021.tar"))
    # x is a loose directory; the tar holds a file z too, in 2021.tar.repack
    write_file(File.join(@root, "cam/2021/x/loose"), "loose under x")
    builder = TarBuilder.new
    builder.file("2021/z", "file z")
    # w: a loose file, and a directory in the tar
    builder.file("2021/w/inside", "under w")
    builder.finish.write(File.join(@root, "cam", "2021.tar.repack"))
    index_tar(File.join(@root, "cam", "2021.tar.repack"))
    write_file(File.join(@root, "cam/2021/w"), "loose file w")
  end

  def test_the_store
    store = TarStore::Store.new(@root, depth: 2)
    begin
      listing = store.children("cam/2021")
      assert_equal ["w", "x", "z"], listing.dirs
      assert_equal ["y"], listing.files.map(&:name)
      assert_nil store.locate("cam/2021/x")
      assert_nil store.locate("cam/2021/z")
      assert_nil store.locate("cam/2021/w")
      assert store.directory?("cam/2021/w")
      assert store.locate("cam/2021/y")
      assert_raises(TarStore::NotFound) { store.read("cam/2021/z") }
      assert_equal ["cam/2021/w/inside", "cam/2021/x/loose", "cam/2021/y", "cam/2021/z/inside"], store.names
      assert_equal store.names, store.each.map { |name, _io| name }.sort
      # the files x (in the tar), z (in 2021.tar.repack) and w (loose) are under names of directories
      status = store.status.find { |found| found.path == "cam/2021" }
      assert_equal "file in the tar".bytesize + "file z".bytesize + "loose file w".bytesize, status.hidden
    ensure
      store.close
    end
  end

  def test_the_server
    app = TarStore::Server.new(@root, depth: 2)
    begin
      env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/cam/2021/z", "rack.errors" => StringIO.new }
      status, headers, = app.call(env)
      assert_equal 301, status
      assert_equal "/cam/2021/z/", headers["location"]
      status, headers, = app.call(env.merge("PATH_INFO" => "/cam/2021/w"))
      assert_equal [301, "/cam/2021/w/"], [status, headers["location"]]
      env = env.merge("PATH_INFO" => "/cam/2021/", "HTTP_ACCEPT" => "application/json")
      status, _, body = app.call(env)
      assert_equal 200, status
      text = +""
      body.each { |part| text << part }
      data = JSON.parse(text)
      assert_equal ["w", "x", "z"], data["dirs"]
      assert_equal ["y"], data["files"].map { |file| file["name"] }
    ensure
      app.store.close
    end
  end

end
