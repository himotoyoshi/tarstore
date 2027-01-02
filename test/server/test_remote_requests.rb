require_relative "../helper"
require_relative "../../lib/tarstore/server"
require "stringio"

#
# The server has no authentication, so it answers only its own machine
# unless allow_remote: true is given.
#
class TestRemoteRequests < TarStoreTest

  def setup
    super
    @root = build_store
    @app  = TarStore::Server.new(@root)
    @open = TarStore::Server.new(@app.store, allow_remote: true)
  end

  def teardown
    @app.store.close
    super
  end

  FILE = "/cam/2021/01/03/0900.jpg"

  # [status, headers, body as one String]; address nil: no REMOTE_ADDR at all
  def request (address, path = FILE, method: "GET", app: @app, **headers)
    env = { "REQUEST_METHOD" => method, "PATH_INFO" => path, "rack.errors" => StringIO.new }
    env["REMOTE_ADDR"] = address unless address.nil?
    headers.each { |key, value| env["HTTP_" + key.to_s.upcase] = value }
    status, response_headers, body = app.call(env)
    text = "".b
    body.each { |part| text << part }
    return status, response_headers, text
  end

  def test_this_machine_is_answered
    ["127.0.0.1", "127.0.1.1", "127.255.255.254", "::1", "::ffff:127.0.0.1", "::FFFF:127.0.0.1", "", nil].each do |address|
      status, _, body = request(address)
      assert_equal [200, "tar-- 0103"], [status, body], address.inspect
    end
  end

  def test_another_machine_is_refused
    ["192.168.1.5", "10.0.0.1", "203.0.113.7", "0.0.0.0", "128.0.0.1", "1.127.0.0",
     "::", "::2", "fe80::1", "2001:db8::1", "::ffff:192.168.1.5",
     "127.0.0.1.evil", "127.0.0.1\n", "x127.0.0.1", "127.0.0", "localhost", "unix:", "unknown",
     # other ways to write this machine, and things that are no address: not understood, so refused
     "::1%lo0", "fe80::1%lo0", "0:0:0:0:0:0:0:1", "::ffff:7f00:1", "::127.0.0.1", "[::1]", "127.0.0.1:5555",
     "127.0.0.1\0", " 127.0.0.1", "127.999.0.1", "127.0.0.256", "127.0.0.01", "/tmp/sock",
     "127.0.0.\xFF", "\xFF".b, 127, :"127.0.0.1", ["127.0.0.1"]].each do |address|
      status, headers, body = request(address)
      assert_equal 403, status, address.inspect
      assert_match(/allow_remote/, body)
      assert_equal "text/plain", headers["content-type"]
      assert_equal body.bytesize.to_s, headers["content-length"]
      refute_match(/tar--/, body)
    end
  end

  def test_refused_for_every_method_and_path
    [["GET", "/"], ["GET", "/cam/"], ["GET", "/nothing"], ["HEAD", FILE], ["OPTIONS", "/"], ["PROPFIND", "/"],
     ["GET", "/cam/?format=json"]].each do |method, path|
      status, _, body = request("192.168.1.5", path, method: method)
      assert_equal 403, status, [method, path].inspect
      assert_equal "", body if method == "HEAD"
    end
  end

  def test_a_header_does_not_make_a_request_local
    status, = request("192.168.1.5", x_forwarded_for: "127.0.0.1", x_real_ip: "127.0.0.1", forwarded: "for=127.0.0.1")
    assert_equal 403, status
    # and it does not make a local one remote: the proxy on this machine decides
    status, = request("127.0.0.1", x_forwarded_for: "203.0.113.7")
    assert_equal 200, status
  end

  # the name in Host is not looked at: see "Answering other machines" in docs/05-server.md
  def test_the_host_header_is_not_looked_at
    ["evil.example:8080", "192.168.1.5", "localhost", ""].each do |host|
      assert_equal 200, request("127.0.0.1", host: host)[0], host
      assert_equal 403, request("192.168.1.5", host: host)[0], host
    end
    assert_equal 403, request("192.168.1.5", host: "127.0.0.1")[0]
  end

  def test_allow_remote
    ["192.168.1.5", "2001:db8::1", "127.0.0.1", "unknown", nil].each do |address|
      status, _, body = request(address, app: @open)
      assert_equal [200, "tar-- 0103"], [status, body], address.inspect
    end
  end

  def test_allow_remote_is_true_or_false
    [nil, 1, "true", :yes, "127.0.0.1"].each do |value|
      assert_raises(ArgumentError) { TarStore::Server.new(@app.store, allow_remote: value) }
    end
    assert_equal 403, request("10.0.0.1", app: TarStore::Server.new(@app.store, allow_remote: false))[0]
  end

end
