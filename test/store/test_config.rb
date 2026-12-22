require_relative "../helper"

class TestConfig < TarStoreTest

  def write_config (text)
    File.binwrite(File.join(@dir, "tarstore.yml"), text)
    return @dir
  end

  def load_config (text)
    return TarStore::Config.load(write_config(text))
  end

  def test_no_file_gives_the_defaults
    config = TarStore::Config.load(@dir)
    assert_nil config.path
    assert_nil config.depth
    assert_nil config.seal_after
    assert_equal false, config.remove_sealed
    assert_nil config.remove_after
    assert_nil config.time_pattern
    assert_equal 0, config.time_skip
    assert_nil config.time_zone
  end

  def test_all_settings
    config = load_config(<<~TEXT)
      # the settings of this store
      depth: 2                  # which level becomes tars
      seal_after: 259200

      remove_sealed: false
      remove_after : 2592000
      time_pattern: "%Y/%m/%d/%H%M"   # how a path tells its time
      time_skip: 1
      time_zone: "+09:00"
    TEXT
    assert_equal File.join(@dir, "tarstore.yml"), config.path
    assert_equal [2, 259200, false, 2592000, "%Y/%m/%d/%H%M", 1, 9 * 3600],
                 [config.depth, config.seal_after, config.remove_sealed, config.remove_after,
                  config.time_pattern, config.time_skip, config.time_zone]
  end

  def test_values
    assert_equal true, load_config("remove_sealed: true\n").remove_sealed
    assert_equal "%Y#%m", load_config("time_pattern: '%Y#%m'  # quoted, so the # stays\n").time_pattern
    assert_equal "%Y/%m", load_config("time_pattern: %Y/%m # not quoted\r\n").time_pattern
    assert_equal "a b", load_config("time_pattern: a b\n").time_pattern
    assert_equal(-( 3 * 3600 + 30 * 60 ), load_config("time_zone: -03:30").time_zone)
    assert_equal 0, load_config("time_zone: UTC").time_zone
    assert_equal 9 * 3600, load_config("time_zone: +0900").time_zone
    assert_equal 0, load_config("seal_after: 0").seal_after
  end

  def test_series_depth
    assert_equal 0, load_config("depth: 2\n").series_depth
    assert_equal 3, load_config("depth: 4\nseries_depth: 3\n").series_depth
    assert_equal 2, load_config("series_depth: 2\n").series_depth
    assert_raises(TarStore::ConfigError) { load_config("depth: 2\nseries_depth: 2\n") }
    assert_raises(TarStore::ConfigError) { load_config("series_depth: 3\ndepth: 2\n") }
  end

  def test_mistakes_are_errors
    ["depth: 0\n", "depth: two\n", "depth: -1\n", "depth:\n", "depth: 2.5\n",
     "remove_sealed: yes\n", "seal_after: 3 days\n", "time_zone: JST\n", "time_pattern: \"\"\n",
     "time_pattern: \"%Y\n", "time_pattern: \"%Y\" junk\n",
     "depth 2\n", "- depth: 2\n", "  nested:\n    depth: 2\n",
     "depth: 2\ndepth: 3\n"].each { |text|
      assert_raises(TarStore::ConfigError, text.inspect) { load_config(text) }
    }
    # a setting this version does not know: passed over by readers, a stop for writers
    config = load_config("depht: 2\n")
    error  = assert_raises(TarStore::ConfigError) { config.check_for_writing }
    assert_match(/unknown setting: depht/, error.message)
    error = assert_raises(TarStore::ConfigError) { load_config("depth: 2\n\nwhat is this\n") }
    assert_match(/tarstore\.yml:3: not a "key: value" line/, error.message)
  end

  def test_config_error_is_a_tarstore_error
    assert_operator TarStore::ConfigError, :<, TarStore::Error
  end

end

class TestStoreSettings < TarStoreTest

  def setup
    super
    @root = build_store
  end

  def configure (text)
    File.binwrite(File.join(@root, "tarstore.yml"), text)
  end

  def test_depth_comes_from_the_file
    configure("depth: 2\n")
    store = TarStore::Store.new(@root)
    assert_equal 2, store.depth
    assert_equal "tar-- 0103", store.read("cam/2021/01/03/0900.jpg")
    store.close

    configure("depth: 3\n")
    store = TarStore::Store.new(@root)
    assert_nil store.locate("cam/2021/01/03/0900.jpg")
    store.close

    # a tarstore.yml that can not be looked at is not taken for none
    unless Process.euid == 0
      inner = File.join(@root, "cam")
      FileUtils.mkdir_p(inner)
      File.write(File.join(inner, "tarstore.yml"), "depth: 1\n")
      File.chmod(0600, inner)
      begin
        error = assert_raises(TarStore::ConfigError) { TarStore::Config.load(inner) }
        assert_equal "can not look for tarstore.yml: permission denied (this user may not enter #{inner})", error.message
      ensure
        File.chmod(0755, inner)
        File.unlink(File.join(inner, "tarstore.yml"))
      end
    end

    # a depth given must agree with the file
    error = assert_raises(ArgumentError) { TarStore::Store.new(@root, depth: 2) }
    assert_equal "depth 2 was given, but #{File.join(File.expand_path(@root), "tarstore.yml")} says 3", error.message
    store = TarStore::Store.new(@root, depth: 3)
    assert_equal 3, store.depth
    store.close
  end

  def test_the_settings_file_is_never_listed_or_read_as_data
    configure("depth: 2\n")
    store = TarStore::Store.new(@root)
    assert_equal ["cam", "other"], store.children.dirs
    assert_empty store.children.files
    refute_includes store.names, "tarstore.yml"
    store.close
  end

  def test_broken_settings_stop_the_store
    configure("depth: two\n")
    assert_raises(TarStore::ConfigError) { TarStore::Store.new(@root) }
    # a setting of a later tarstore: read, but not written
    configure("depth: 2\nlater_setting: 1\n")
    TarStore::Store.new(@root).close
    assert_raises(TarStore::ConfigError) { TarStore.repack(store: @root) }
    File.delete(File.join(@root, "tarstore.yml"))
    assert_raises(ArgumentError) { TarStore::Store.new(@root, time_zone: "JST") }
  end

  def jst (*fields)
    return Time.new(*fields, "+09:00")
  end

  def timed_store
    return TarStore::Store.new(@root, time_pattern: "%Y/%m/%d/%H%M", time_skip: 1, time_zone: "+09:00")
  end

  def test_time_of
    store = timed_store
    assert_equal jst(2021, 1, 2, 9, 10, 0), store.time_of("cam/2021/01/02/0910.jpg")
    assert_equal jst(2021, 1, 2, 9, 10, 0), store.time_of("anything/2021/01/02/0910_suffix.png")
    assert_equal 9 * 3600, store.time_of("cam/2021/01/02/0910.jpg").utc_offset
    assert_nil store.time_of("cam/2021/数字/１.txt")
    assert_nil store.time_of("other/readme.txt")
    assert_nil store.time_of("cam")
    assert_nil store.time_of("cam/2021/13/45/9999.jpg")
    store.close

    plain = TarStore::Store.new(@root)
    assert_nil plain.time_of("cam/2021/01/02/0910.jpg")
    assert_raises(ArgumentError) { plain.names(from: jst(2021, 1, 1, 0, 0, 0)) }
    plain.close
  end

  def test_time_patterns
    store = TarStore::Store.new(@root, time_pattern: "%Y%m%d_%H%M%S", time_zone: "UTC")
    assert_equal Time.utc(2021, 1, 2, 9, 10, 30), store.time_of("20210102_091030.csv")
    store.close
    store = TarStore::Store.new(@root, time_pattern: "%Y/%j/%H", time_zone: "UTC")
    assert_equal Time.utc(2021, 2, 1, 5, 0, 0), store.time_of("2021/032/05.nc")
    store.close
    store = TarStore::Store.new(@root, time_pattern: "%Y/%m")
    assert_equal Time.new(2021, 3, 1), store.time_of("2021/03/whatever.txt")
    store.close
  end

  def test_names_between_two_times
    store = timed_store
    day   = ["cam/2021/01/02/0900.jpg", "cam/2021/01/02/0910.jpg", "cam/2021/01/02/0920.jpg"]
    assert_equal day, store.names(from: jst(2021, 1, 2, 0, 0, 0), to: jst(2021, 1, 3, 0, 0, 0))
    assert_equal day[1, 2], store.names(from: jst(2021, 1, 2, 9, 10, 0), to: jst(2021, 1, 2, 9, 30, 0))
    assert_equal day[0, 2], store.names(from: jst(2021, 1, 2, 9, 0, 0), to: jst(2021, 1, 2, 9, 20, 0))
    assert_equal day + ["cam/2021/01/03/0900.jpg"], store.names(to: jst(2022, 1, 1, 0, 0, 0))
    assert_equal ["cam/2021/01/03/0900.jpg", "cam/2022/01/01/0900.jpg"],
                 store.names(from: jst(2021, 1, 3, 0, 0, 0))
    assert_equal ["cam/2022/01/01/0900.jpg"],
                 store.names(prefix: "cam/2022/", from: jst(2016, 1, 1, 0, 0, 0), to: jst(2026, 1, 1, 0, 0, 0))
    assert_empty store.names(from: jst(2021, 1, 2, 9, 30, 0), to: jst(2021, 1, 2, 9, 0, 0))
    assert_empty store.names(from: jst(2020, 1, 1, 0, 0, 0), to: jst(2020, 12, 31, 0, 0, 0))
    # the same instant given in another zone
    assert_equal day[1, 1], store.names(from: Time.utc(2021, 1, 2, 0, 10, 0), to: Time.utc(2021, 1, 2, 0, 20, 0))
    store.close
  end

  def test_names_are_in_order_of_time_across_directories
    write_file(File.join(@root, "b-cam/2021/01/02/0905.jpg"), "x")
    store = timed_store
    assert_equal ["cam/2021/01/02/0900.jpg", "b-cam/2021/01/02/0905.jpg", "cam/2021/01/02/0910.jpg",
                  "cam/2021/01/02/0920.jpg"],
                 store.names(from: jst(2021, 1, 2, 0, 0, 0), to: jst(2021, 1, 3, 0, 0, 0))
    store.close
  end

  # with a pattern that covers the whole path, the search is narrowed to the common start
  def test_time_range_without_time_skip
    store = TarStore::Store.new(File.join(@root, "cam"), time_pattern: "%Y/%m/%d/%H%M", time_zone: "+09:00")
    assert_equal ["2021/01/02/0910.jpg", "2021/01/02/0920.jpg"],
                 store.names(from: jst(2021, 1, 2, 9, 10, 0), to: jst(2021, 1, 2, 10, 0, 0))
    assert_equal ["2021/01/02/0920.jpg", "2021/01/03/0900.jpg", "2022/01/01/0900.jpg"],
                 store.names(from: jst(2021, 1, 2, 9, 15, 0), to: jst(2022, 6, 1, 0, 0, 0))
    assert_equal "2021/01/02/", store.send(:time_prefix, jst(2021, 1, 2, 0, 0, 0), jst(2021, 1, 3, 0, 0, 0))
    assert_equal "202", store.send(:time_prefix, jst(2021, 1, 2, 0, 0, 0), jst(2022, 6, 1, 0, 0, 0))
    store.close
  end

  def test_latest
    store = TarStore::Store.new(@root)
    assert_equal "other/readme.txt", store.latest
    assert_equal "cam/2022/01/01/0900.jpg", store.latest("cam")
    assert_equal "cam/2021/数字/１.txt", store.latest("cam/2021")
    assert_equal "cam/2021/01/03/0900.jpg", store.latest("cam/2021/01")
    assert_equal "cam/2021/01/02/0920.jpg", store.latest("cam/2021/01/02")
    assert_nil store.latest("nothing")
    assert_equal Encoding::UTF_8, store.latest("cam/2021").encoding

    # an empty newest directory is passed over
    FileUtils.mkdir_p(File.join(@root, "cam/2023/01/01"))
    assert_equal "cam/2022/01/01/0900.jpg", store.latest("cam")
    store.close
  end

  def test_status
    store   = TarStore::Store.new(@root, depth: 2)
    tar_directories = store.status
    assert_equal ["cam/2021", "cam/2022"], tar_directories.map { |status| status.path }
    year = tar_directories[0]
    # packed: 0900 0910 0920 0103 and the text file; loose: 0900, same size as in the tar
    assert_equal [1, 5, 1, 0, 2], [year.loose, year.packed, year.both, year.late, year.tars]
    assert_equal File.size(File.join(@root, "cam/2021.tar")) + File.size(File.join(@root, "cam/2021.tar.repack")),
                 year.tar_bytes
    assert_equal [1, 0, 0, 0, 0, 0, 0, 0, 0, false, false], tar_directories[1].to_a[1..11]
    # a late tar to merge, a loose file the tar holds; the last directory of the series is not sealed yet
    assert_equal ["repack", "prune"], year.next
    assert_equal [], tar_directories[1].next

    write_file(File.join(@root, "cam/2021/01/02/0930.jpg"), "arrived late")
    write_file(File.join(@root, "cam/2021/01/03/0900.jpg"), "another size")
    year = store.status[0]
    assert_equal [3, 5, 1, 2], [year.loose, year.packed, year.both, year.late]

    FileUtils.rm_rf(File.join(@root, "cam/2021"))
    year = store.status[0]
    assert_equal ["cam/2021", 0, 5, 0, 0, 2], year.to_a[0, 6]
    store.close

    assert_raises(ArgumentError) { TarStore::Store.new(@root).status }
  end

  def test_status_at_depth_one
    store = TarStore::Store.new(File.join(@root, "cam"), depth: 1)
    assert_equal [["2021", 1, 5, 1, 0, 2], ["2022", 1, 0, 0, 0, 0]],
                 store.status.map { |tar_directory| tar_directory.to_a[0, 6] }
    store.close
  end

  def test_status_command
    configure("depth: 2\n")
    out    = StringIO.new
    err    = StringIO.new
    status = TarStore::CLI.run(["status", @root], out: out, err: err)
    assert_equal [0, ""], [status, err.string]
    lines = out.string.lines.map { |line| line.split }
    assert_equal ["directory", "loose", "packed", "both", "late", "tars", "tar", "bytes", "no", "index",
                  "hidden", "bytes", "next"], lines[0]
    assert_equal ["cam/2021", "1", "5", "1", "0", "2"], lines[1][0, 6]
    assert_equal ["repack,", "prune"], lines[1][-2..-1]
    assert_equal ["cam/2022", "1", "0", "0", "0", "0", "0", "0", "0"], lines[2]
    assert_equal "next: repack (1 directory), prune (1 directory)\n", out.string.lines[-1]

    File.delete(File.join(@root, "tarstore.yml"))
    err = StringIO.new
    assert_equal 2, TarStore::CLI.run(["status", @root], out: StringIO.new, err: err)
    assert_match(/the store has no depth/, err.string)
    # as seal says it: the message, without the whole usage
    refute_match(/usage: tarstore/, err.string)
    # a root that is not there is said as such
    error = assert_raises(TarStore::Error) { TarStore::Store.new(File.join(@root, "nothing")).status }
    assert_match(/not a directory/, error.message)
    out = StringIO.new
    assert_equal 0, TarStore::CLI.run(["status", "--depth", "2", @root], out: out, err: StringIO.new)
    assert_equal 4, out.string.lines.size
    # not a directory: nothing wrong with the command line
    assert_equal 1, TarStore::CLI.run(["status", File.join(@root, "nothing")], out: StringIO.new, err: StringIO.new)

    configure("depht: 2\n")
    err = StringIO.new
    assert_equal 1, TarStore::CLI.run(["status", @root], out: StringIO.new, err: err)
    assert_match(/unknown setting: depht/, err.string)
  end

end
