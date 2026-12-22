require_relative "helper"
require_relative "../lib/tarstore/server"
require "stringio"
require "timeout"

#
# What code reviews found: each test here failed before its fix. Files
# that change while they are read, names planted by someone else, and
# tars that do not end as they should.
#
class TestPackerHardening < TarStoreTest

  def setup
    super
    @directory = File.join(@dir, "2021")
    write_file(File.join(@directory, "01/0900.jpg"), "jpeg 0900")
    write_file(File.join(@directory, "01/obs.csv"), "time,value\n0900,1.5\n")
    @tar  = @directory + ".tar"
    @part = TarStore::TarWriter.part_of(@tar)
  end

  def assert_pack_error (pattern, packer = nil, &block)
    error = assert_raises(TarStore::PackError) {
      ( packer.nil? ) ? block.call : packer.pack
    }
    assert_match(pattern, error.message)
    refute File.exist?(@tar)
    return error
  end

  # runs the block after the part is written and before it is checked
  def pack_while (&change)
    packer = TarStore::Packer.new(@directory)
    packer.writer.define_singleton_method(:write_part) { |snapshot|
      entries = super(snapshot)
      change.call
      entries
    }
    return packer
  end

  def test_part_that_is_a_symbolic_link_is_not_written
    precious = File.join(@dir, "precious")
    File.binwrite(precious, "keep me")
    File.symlink(precious, @part)
    assert_pack_error(/the part is a symbolic link/) { TarStore.pack(@directory) }
    assert_equal "keep me", File.binread(precious)
  end

  def test_part_with_a_second_name_is_not_written
    other = File.join(@dir, "moved-away.tar")
    File.binwrite(other, "a tar published by an interrupted run")
    File.link(other, @part)
    assert_pack_error(/the part has a second name/) { TarStore.pack(@directory) }
    assert_equal "a tar published by an interrupted run", File.binread(other)
  end

  def test_part_locked_by_another_pack
    File.open(@part, File::WRONLY | File::CREAT, 0644) { |other|
      other.write("the other run is here")
      other.flush
      assert other.flock(File::LOCK_EX | File::LOCK_NB)
      assert_pack_error(/another pack is writing/) { TarStore.pack(@directory) }
      # the other run's part was not cut
      assert_equal "the other run is here", File.binread(@part)
    }
    TarStore.pack(@directory)
    assert TarStore.verify(@tar).ok?
  end

  def test_part_replaced_before_it_is_named
    part = @part
    assert_pack_error(/the part was replaced by something else/, pack_while {
      File.unlink(part)
      File.binwrite(part, "unfinished work of another run")
    })
    assert_equal "unfinished work of another run", File.binread(@part)
  end

  def test_directory_given_through_a_symbolic_link
    link = File.join(@dir, "2021-link")
    File.symlink(@directory, link)
    error = assert_raises(TarStore::PackError) { TarStore.pack(link) }
    assert_match(/the directory is a symbolic link/, error.message)
    refute File.exist?(link + ".tar")
    refute File.exist?(TarStore::TarWriter.part_of(link + ".tar"))
  end

  def test_tar_that_lands_inside_the_directory_through_a_link
    link = File.join(@dir, "alias")
    File.symlink(File.join(@directory, "01"), link)
    error = assert_raises(ArgumentError) { TarStore.pack(@directory, into: File.join(link, "x.tar")) }
    assert_match(/can not be inside the directory/, error.message)
    refute File.exist?(File.join(@directory, "01/.tarstore-part-x.tar"))
  end

  def test_rewrite_in_place_with_the_time_put_back
    path = File.join(@directory, "01/obs.csv")
    assert_pack_error(/changed while it was being packed/, pack_while {
      sleep 0.01
      File.open(path, "r+b") { |file| file.write("time,value\n0900,9.9\n") }
      File.utime(Time.at(TarBuilder::MTIME), Time.at(TarBuilder::MTIME), path)
    })
  end

  def test_file_swapped_for_a_fifo_does_not_hang
    path   = File.join(@directory, "01/obs.csv")
    packer = TarStore::Packer.new(@directory)
    packer.writer.define_singleton_method(:check_space) { |snapshot|
      File.unlink(path)
      File.mkfifo(path)
      true
    }
    error = nil
    Timeout.timeout(5) { error = assert_raises(TarStore::PackError) { packer.pack } }
    assert_match(/changed while it was being packed/, error.message)
    refute File.exist?(@tar)
  end

end

class TestScannerHardening < TarStoreTest

  def three_members
    builder = TarBuilder.new
    offsets = ["a.txt", "b.txt", "c.txt"].map { |name| builder.file(name, "content of " + name) }
    return builder.finish.write(tar_path), offsets
  end

  def test_header_wiped_out_in_the_middle
    path, offsets = three_members
    File.open(path, "r+b") { |file| file.pwrite("\0" * 512, offsets[1] - 512) }
    result = scan(path)
    assert_equal ["a.txt"], result.entries.map { |entry| entry.name }
    assert_includes result.warnings, TarStore::Scanner::DATA_AFTER_END

    verified = TarStore::Index.fill_hash(path)
    refute verified.ok?
    assert_includes verified.problems, TarStore::Scanner::DATA_AFTER_END
    refute File.exist?(path + ".idx")
    # c.txt is still in the tar, but can not be reached: a scan refuses the tar
    error = assert_raises(TarStore::FormatError) { TarStore.open(path, scan: true) }
    assert_match(/data after the end-of-archive marker/, error.message)
  end

  def test_sound_tar_has_no_such_warning
    path, = three_members
    assert_empty scan(path).warnings
    File.open(path, "ab") { |file| file.write("\0" * 10240) }
    assert_empty scan(path).warnings
  end

  def pax_tar (records, name = "a.txt")
    builder = TarBuilder.new
    builder.pax(records)
    builder.file(name, "hello")
    return builder.finish.write(tar_path)
  end

  def test_pax_size_must_be_plain_digits
    ["-1536", "-1", "0x10", "1_0", "1e3", "", "5.0"].each { |size|
      path  = pax_tar("size" => size)
      error = nil
      Timeout.timeout(5) { error = assert_raises(TarStore::FormatError, size) { scan(path) } }
      assert_match(/invalid pax size/, error.message)
    }
    assert_equal 5, scan(pax_tar("size" => "5")).entries[0].size
  end

  def test_pax_mtime
    { "1609426800" => 1609426800, "1609426800.75" => 1609426800, "1609426800." => 1609426800,
      "-1.5" => -2, "-2.0" => -2, "-3" => -3 }.each { |text, expected|
      assert_equal expected, scan(pax_tar("mtime" => text)).entries[0].mtime, text
    }
    ["1e3", "0x10", "", "abc", "1.5.2"].each { |text|
      assert_raises(TarStore::FormatError, text) { scan(pax_tar("mtime" => text)) }
    }
  end

  def test_empty_names_mean_not_given
    assert_equal ["a.txt"], scan(pax_tar("path" => "")).entries.map { |entry| entry.name }

    builder = TarBuilder.new
    builder.member("././@LongLink", "\0", typeflag: "L")
    builder.file("b.txt", "hello")
    builder.finish.write(tar_path)
    assert_equal ["b.txt"], scan(tar_path).entries.map { |entry| entry.name }
  end

  def test_leading_slash_is_dropped
    builder = TarBuilder.new
    builder.file("/abs/x.txt", "hello")
    builder.pax("path" => "//deep/y.txt")
    builder.file("placeholder", "world")
    builder.finish.write(tar_path)
    result = scan(tar_path)
    assert_equal ["abs/x.txt", "deep/y.txt"], result.entries.map { |entry| entry.name }.sort
    assert_equal 2, result.warnings.grep(/leading \/ removed/).size
    TarStore.open(tar_path, scan: true) { |archive| assert_equal "hello", archive.read("abs/x.txt") }
  end

end

class TestVerifierHardening < TarStoreTest

  def indexed_tar
    builder = TarBuilder.new
    ["a", "b", "c", "d", "e"].each { |name| builder.file(name + ".txt", "content of " + name) }
    path = builder.finish.write(tar_path, index: true)
    assert TarStore.verify(path).ok?
    return path
  end

  def rewrite_index (path)
    File.binwrite(path + ".idx", yield(*index_parts(File.binread(path + ".idx"))).join)
    return path
  end

  def test_index_out_of_order
    path   = rewrite_index(indexed_tar) { |head, body| head + body.reverse }
    result = TarStore.verify(path)
    refute result.ok?
    assert_equal 1, result.problems.grep(/index is not sorted by name/).size
  end

  def test_index_with_a_name_twice
    path   = rewrite_index(indexed_tar) { |head, body| head + body + [body[-1]] }
    result = TarStore.verify(path)
    refute result.ok?
    assert_equal 1, result.problems.grep(/not sorted by name, or has a name twice/).size
    assert_equal 1, result.problems.grep(/index says 5 entries but has 6/).size
  end

  # a member line taken out, the table of directories left as it was: listings would be wrong
  def test_index_with_a_table_that_does_not_agree
    builder = TarBuilder.new
    ["d/a.txt", "d/b.txt", "e.txt"].each { |name| builder.file(name, "content of " + name) }
    path = builder.finish.write(tar_path, index: true)
    assert TarStore.verify(path).ok?
    rewrite_index(path) { |head, body| head[0..-2] + ["#entries 2\n"] + body.reject { |line| line.start_with?("d/a.txt\t") } }
    result = TarStore.verify(path)
    refute result.ok?
    assert_equal 1, result.problems.grep(/table of directories that does not agree/).size
  end

  # the last newline lost: that is what verify says, not that the table is wrong
  def test_index_without_its_last_newline
    path = indexed_tar
    File.binwrite(path + ".idx", File.binread(path + ".idx").chomp("\n"))
    result = TarStore.verify(path)
    refute result.ok?
    assert_equal 1, result.problems.grep(/index ends without a newline/).size
    assert_empty result.problems.grep(/table of directories/)
  end

  def test_index_with_a_wrong_count
    path   = rewrite_index(indexed_tar) { |head, body| head[0..-2] + ["#entries 99\n"] + body }
    result = TarStore.verify(path)
    refute result.ok?
    assert_equal 1, result.problems.grep(/index says 99 entries but has 5/).size
  end

  def test_tar_list_with_numeric_owners
    builder = TarBuilder.new
    builder.file("a.jpg", "jpeg a")
    path = builder.finish.write(tar_path)
    # bsdtar: the third field is the uid, not the size
    File.binwrite(path + ".list", "-rw-r--r--  0 501    0           6 Jan  1  2021 a.jpg\n")
    result = TarStore.verify(path)
    assert result.ok?, result.problems.inspect
    assert_equal 1, result.notes.grep(/only the count was compared/).size
    # GNU tar: owner/group, also when they are numbers
    File.binwrite(path + ".list", "-rw-r--r-- 501/20           6 2021-01-01 00:00 a.jpg\n")
    result = TarStore.verify(path)
    assert result.ok?, result.problems.inspect
    assert_empty result.notes.grep(/only the count/)
    File.binwrite(path + ".list", "-rw-r--r-- 501/20           7 2021-01-01 00:00 a.jpg\n")
    refute TarStore.verify(path).ok?
  end

end

class TestStoreHardening < TarStoreTest

  def setup
    super
    @root    = build_store
    @outside = File.join(@dir, "outside")
    write_file(File.join(@outside, "secret.txt"), "not for the web")
    builder = TarBuilder.new
    builder.file("2020/01/01/0900.jpg", "outside tar")
    builder.finish.write(File.join(@outside, "2020.tar"))
    @store = TarStore::Store.new(@root)
  end

  def teardown
    @store.close
    super
  end

  def get (path, app)
    env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "rack.errors" => StringIO.new }
    status, _, body = app.call(env)
    text = "".b
    body.each { |part| text << part }
    return status, text
  end

  def test_links_are_not_followed
    File.symlink(@outside, File.join(@root, "cam/out"))
    File.symlink(File.join(@outside, "secret.txt"), File.join(@root, "cam/2022/secret.txt"))
    File.symlink(File.join(@outside, "2020.tar"), File.join(@root, "cam/2020.tar"))
    # a link to a file inside the store is a link all the same
    File.symlink("readme.txt", File.join(@root, "other/alias.txt"))

    ["cam/out/secret.txt", "cam/2022/secret.txt", "cam/2020/01/01/0900.jpg", "other/alias.txt"].each { |path|
      refute @store.include?(path), path
      assert_raises(TarStore::NotFound, path) { @store.read(path) }
    }
    assert_nil @store.children("cam/out")
    assert_nil @store.children("cam/2020")
    assert_equal ["2021", "2022"], @store.children("cam").dirs
    assert_equal ["readme.txt"], @store.children("other").files.map { |file| file.name }
    assert_empty @store.names.grep(/secret|out\/|2020|alias/)
    assert_empty @store.names(prefix: "cam/out/")

    app = TarStore::Server.new(@store)
    ["/cam/out/secret.txt", "/cam/out/", "/cam/2022/secret.txt", "/cam/2020/01/01/0900.jpg"].each { |path|
      assert_equal 404, get(path, app)[0], path
    }
    assert_equal [200, "loose 2022"], get("/cam/2022/01/01/0900.jpg", app)
  end

  def test_loop_of_links_ends
    File.symlink(".", File.join(@root, "cam/2022/again"))
    File.symlink("..", File.join(@root, "cam/2022/01/up"))
    names = nil
    Timeout.timeout(5) { names = @store.names(prefix: "cam/2022/") }
    assert_equal ["cam/2022/01/01/0900.jpg"], names
  end

  def test_root_given_through_a_link
    link = File.join(@dir, "root-link")
    File.symlink(@root, link)
    store = TarStore::Store.new(link)
    begin
      assert_equal "LOOSE 0900", store.read("cam/2021/01/02/0900.jpg")
      assert_equal "tar-- 0103", store.read("cam/2021/01/03/0900.jpg")
      assert_equal ["cam", "other"], store.children("").dirs
      assert_includes store.names, "other/readme.txt"
    ensure
      store.close
    end
  end

  def test_loose_file_that_became_shorter
    path     = File.join(@root, "cam/2022/01/01/0900.jpg")
    location = @store.locate("cam/2022/01/01/0900.jpg")
    File.binwrite(path, "short")
    assert_raises(TarStore::NotFound) { @store.read_range(location, 0, location.size) }
    # a file that is also in a tar is read from there instead
    path     = File.join(@root, "cam/2021/01/02/0900.jpg")
    location = @store.locate("cam/2021/01/02/0900.jpg")
    File.binwrite(path, "short")
    assert_equal "tar-- 0900", @store.read_range(location, 0, location.size)
  end

  def test_root_tagged_as_bytes
    store = TarStore::Store.new(@root.b)
    begin
      assert_equal "one\n", store.read("cam/2021/数字/１.txt")
      assert_includes store.names(prefix: "cam/2021/数字/"), "cam/2021/数字/１.txt"
    ensure
      store.close
    end
  end

  def test_reserved_names_in_another_case
    app = TarStore::Server.new(@store)
    File.binwrite(File.join(@root, "tarstore.yml"), "depth: 2\n")
    ["/cam/2021.TAR", "/cam/2021.Tar", "/TARSTORE.YML", "/cam/2021.tar", "/tarstore.yml"].each { |path|
      assert_equal 404, get(path, app)[0], path
    }
  end

end

class TestReadingHardening < TarStoreTest

  def test_archive_pread_past_the_end
    builder = TarBuilder.new
    builder.file("a.txt", "hello")
    path = builder.finish.write(tar_path)
    TarStore.open(path, scan: true) { |archive|
      size = File.size(path)
      assert_equal "hello", archive.pread(5, 512)
      assert_raises(TarStore::TruncatedError) { archive.pread(100, size - 10) }
      assert_raises(TarStore::TruncatedError) { archive.pread(10, size + 100) }
    }
  end

  def test_entry_io_separators
    File.binwrite(tar_path, "one\n\ntwo\nthree")
    File.open(tar_path, "rb") { |file|
      io = TarStore::EntryIO.new(file, 0, file.size)
      assert_raises(ArgumentError) { io.gets("") }
      assert_raises(ArgumentError) { io.each_line("") { } }
      assert_equal "one\n", io.gets
      assert_equal "\ntwo\nthree", io.gets(nil)
      assert_nil io.gets(nil)
    }
  end

  def test_entry_io_on_a_file_cut_short
    File.binwrite(tar_path, "only ten b")
    File.open(tar_path, "rb") { |file|
      assert_raises(TarStore::TruncatedError) { TarStore::EntryIO.new(file, 0, 100).read }
      assert_raises(TarStore::TruncatedError) { TarStore::EntryIO.new(file, 50, 20).gets }
    }
  end

end

class TestTemporaryFileHardening < TarStoreTest

  def test_index_is_not_written_through_a_planted_link
    builder = TarBuilder.new
    builder.file("a.txt", "hello")
    path   = builder.finish.write(tar_path)
    victim = write_file(File.join(@dir, "victim.conf"), "important settings\n")
    planted = File.join(File.dirname(path), ".tarstore-idx.#{Process.pid}.known.#{File.basename(path)}.idx")
    File.symlink(victim, planted)
    with_known_suffix("known") {
      assert_raises(Errno::EEXIST) { TarStore::Index.write(path + ".idx", [], 0, 0) }
      # the index command, which can not save its index there, does not write through it
      out = StringIO.new
      TarStore::CLI.run(["index", path], out: out, err: StringIO.new)
    }
    assert_equal "important settings\n", File.read(victim)
    assert File.symlink?(planted)
    refute File.exist?(path + ".idx")
  end

  # a link under the name of the index is not written through, nor over (a reader follows it)
  def test_index_leaves_a_link_under_its_own_name
    builder = TarBuilder.new
    builder.file("a.txt", "hello")
    path   = builder.finish.write(tar_path)
    victim = write_file(File.join(@dir, "victim.conf"), "important settings\n")
    File.symlink(victim, path + ".idx")
    out    = StringIO.new
    status = TarStore::CLI.run(["index", path], out: out, err: StringIO.new)
    assert_equal 1, status
    assert_match(/is a symbolic link: it is not written over/, out.string)
    assert File.symlink?(path + ".idx")
    assert_equal "important settings\n", File.read(victim)
    assert_empty Dir.children(@dir).grep(/\A\.tarstore-idx\./)
  end

  def test_unpack_leaves_a_file_that_has_its_temporary_name
    directory = packed_directory("2021", { "01/a.jpg" => "jpeg a", "02/b.jpg" => "jpeg b" })
    out       = File.join(@dir, "out")
    FileUtils.mkdir_p(File.join(out, "2021/01"))
    taken  = write_file(File.join(out, "2021/01/.tarstore-unpack.#{Process.pid}.known.a.jpg"), "someone else's file")
    result = with_known_suffix("known") { TarStore.unpack(directory + ".tar", into: out) }
    refute result.ok?
    assert_equal ["2021/01/a.jpg"], result.problems.map { |name, _| name }
    assert_equal "someone else's file", File.read(taken)
    assert_equal "jpeg b", File.read(File.join(out, "2021/02/b.jpg"))
  end

end

class TestPublishingHardening < TarStoreTest

  def setup
    super
    @directory = File.join(@dir, "2021")
    write_file(File.join(@directory, "a.jpg"), "jpeg a")
    @tar = @directory + ".tar"
  end

  def test_tar_is_read_only_the_moment_it_gets_its_name
    seen   = nil
    packer = TarStore::Packer.new(@directory)
    tar    = @tar
    original = TarStore.method(:sync_directory)
    TarStore.define_singleton_method(:sync_directory) { |directory|
      seen = File.stat(tar).mode & 0777 if File.exist?(tar)
      original.call(directory)
    }
    begin
      packer.pack
    ensure
      TarStore.define_singleton_method(:sync_directory, original)
    end
    assert_equal 0444, seen
  end

  def test_name_taken_at_the_last_moment
    packer = TarStore::Packer.new(@directory)
    tar    = @tar
    packer.writer.define_singleton_method(:verify_part) { |entries|
      File.binwrite(tar, "put there by someone else")
      super(entries)
    }
    assert_raises(TarStore::ExistsError) { packer.pack }
    assert_equal "put there by someone else", File.binread(@tar)
    refute File.exist?(TarStore::TarWriter.part_of(@tar))      # nothing is left to be skipped over forever
  end

  def test_part_left_as_a_second_name_of_the_tar_is_dropped
    TarStore.pack(@directory)
    File.link(@tar, TarStore::TarWriter.part_of(@tar))         # a run killed between naming the tar and removing the part
    assert_raises(TarStore::ExistsError) { TarStore.pack(@directory) }
    refute File.exist?(TarStore::TarWriter.part_of(@tar))
    assert TarStore.verify(@tar).ok?
    assert_equal 1, File.stat(@tar).nlink

    # the part of another run is another file: not touched
    File.binwrite(TarStore::TarWriter.part_of(@tar), "work of another run")
    assert_raises(TarStore::ExistsError) { TarStore.pack(@directory) }
    assert_equal "work of another run", File.binread(TarStore::TarWriter.part_of(@tar))
  end

  def test_something_else_under_the_name_of_the_tar_is_not_already_done
    Dir.mkdir(@tar)
    error = assert_raises(TarStore::PackError) { TarStore.pack(@directory) }
    refute_kind_of TarStore::ExistsError, error
    Dir.rmdir(@tar)
    File.symlink("nowhere", @tar)
    error = assert_raises(TarStore::PackError) { TarStore.pack(@directory) }
    refute_kind_of TarStore::ExistsError, error
    out = StringIO.new
    assert_equal 1, TarStore::CLI.run(["pack", "--skip-existing", @directory], out: out, err: StringIO.new)
    refute_match(/^skip/, out.string)
  end

end

class TestSealAndPruneHardening < TarStoreTest

  def late_tar (directory, files)
    builder = TarBuilder.new
    files.each { |name, content| builder.file(name, content) }
    return builder.finish.write("#{directory}.tar.repack", index: true)
  end

  def test_directory_that_is_not_at_the_depth_of_its_store
    root = File.join(@dir, "root")
    write_file(File.join(root, "camA/2019/a.jpg"), "jpeg")
    File.write(File.join(root, "tarstore.yml"), "depth: 2\n")
    error = assert_raises(TarStore::PackError) { TarStore.pack(File.join(root, "camA")) }
    assert_match(/camA\.tar would be at level 1 of the store .*root, whose tars are at level 2/, error.message)
    refute File.exist?(File.join(root, "camA.tar"))
    TarStore.pack(File.join(root, "camA"), into: File.join(@dir, "camA.tar"))   # a copy outside the store
    error = assert_raises(TarStore::Error) { TarStore.prune(File.join(root, "camA")) }
    assert_match(/level 1 of the store .*root, whose directories become tars at level 2/, error.message)
    assert File.file?(File.join(root, "camA/2019/a.jpg"))

    # one level deeper is refused too
    write_file(File.join(root, "camA/2019/x/b.jpg"), "jpeg")
    assert_raises(TarStore::PackError) { TarStore.pack(File.join(root, "camA/2019/x")) }

    TarStore.pack(File.join(root, "camA/2019"))
    assert_equal 2, TarStore.prune(File.join(root, "camA/2019")).removed
  end

  def test_file_replaced_between_the_comparison_and_the_removal
    directory = packed_directory
    path      = File.join(directory, "01/a.jpg")
    pruner    = TarStore::Pruner.new
    pruner.define_singleton_method(:difference) { |loose, archives|
      reason = super(loose, archives)
      if loose.path == path
        # as rsync does: a new file under a temporary name, then a rename
        File.binwrite(path + ".new", "written by someone meanwhile")
        File.rename(path + ".new", path)
      end
      reason
    }
    result = pruner.on_directories([directory])
    assert_equal 1, result.removed
    assert_equal [[path, "changed while it was being checked"]], result.events[0].kept
    assert_equal "written by someone meanwhile", File.read(path)
    assert_equal ["a.jpg"], Dir.children(File.join(directory, "01"))
  end

  def test_dry_runs_write_no_index
    directory = packed_directory
    tar       = directory + ".tar"
    File.delete(tar + ".idx")
    TarStore.prune(directory, dry_run: true)
    refute File.exist?(tar + ".idx")
    TarStore.unpack(tar, dry_run: true, scan: true)
    refute File.exist?(tar + ".idx")
    write_file(File.join(directory, "01/late.jpg"), "late")
    TarStore.seal(@dir, depth: 1, seal_after: 0, dry_run: true)
    refute File.exist?(tar + ".idx")
    refute File.exist?(File.join(@dir, ".tarstore.lock"))
  end

  def test_late_tar_without_its_base_tar
    directory = File.join(@dir, "D")
    write_file(File.join(directory, "x"), "new")
    late_tar(directory, { "D/x" => "old" })
    result = TarStore.seal(@dir, depth: 1, seal_after: 0, include_last: true)
    assert_equal ["D"], paths(result, :fail)
    assert_match(/has D\.tar\.repack but no D\.tar/, result.events[0].detail)
    refute File.exist?(directory + ".tar")
  end

  def test_remove_after_zero_removes_in_the_same_run
    directory = File.join(@dir, "D")
    write_file(File.join(directory, "x"), "content")
    result = TarStore.seal(@dir, depth: 1, seal_after: 0, include_last: true,
                           remove_sealed: true, remove_after: 0, now: Time.now)
    assert_equal ["D"], paths(result, :seal)
    assert_equal ["D"], paths(result, :prune)
    refute File.exist?(directory)
    TarStore.open(directory + ".tar") { |archive| assert_equal "content", archive.read("D/x") }
  end

  def test_rewrite_with_the_time_put_back_delays_the_seal
    old = Time.at(TarBuilder::MTIME)
    ["D", "E"].each { |name| write_file(File.join(@dir, name, "x"), "content") }
    Dir.glob("*/", base: @dir).each { |name| File.utime(old, old, File.join(@dir, name)) }
    # everything looks a year old, but it was all written a moment ago
    result = TarStore.seal(@dir, depth: 1, seal_after: 3600)
    assert_empty paths(result, :seal)
    assert_match(/changed \d seconds ago, though the times of its files are older/, result.events[0].detail)
  end

  def test_last_of_a_series_is_found_component_by_component
    ["2021/01", "2021-old/01"].each { |name| write_file(File.join(@dir, name, "x"), "content") }
    result = TarStore.seal(@dir, depth: 2, seal_after: 0)
    # "2021" sorts before "2021-old", though "2021-old/01" sorts before "2021/01" as one string
    assert_equal ["2021/01"], paths(result, :seal)
    assert_equal ["2021-old/01"], paths(result, :skip)
  end

  def test_one_directory_that_raises_does_not_stop_the_rest
    ["A", "B", "C"].each { |name| write_file(File.join(@dir, name, "x"), "content") }
    sealer = TarStore::Sealer.new(@dir, depth: 1, seal_after: 0, include_last: true)
    sealer.define_singleton_method(:list_loose) { |tar_directory|
      raise Encoding::CompatibilityError, "incompatible character encodings" if tar_directory.name == "B"
      super(tar_directory)
    }
    result = sealer.seal
    assert_equal ["A", "C"], paths(result, :seal)
    assert_equal ["B"], paths(result, :fail)
  end

end

class TestUnpackerHardening < TarStoreTest

  def test_names_the_store_keeps_for_itself_are_not_written
    builder = TarBuilder.new
    builder.file("D/x.jpg", "good")
    builder.file("D.tar.repack", "a tar nobody verified")
    builder.file("tarstore.yml", "depth: 3\n")
    builder.file("D/sub.tar", "another one")
    builder.file("E/y.jpg", "belongs to another directory")
    path = builder.finish.write(File.join(@dir, "D.tar"))

    result = TarStore.unpack(path, scan: true)
    refute result.ok?
    assert_equal ["D", "D.tar"], Dir.children(@dir).sort
    assert_equal ["x.jpg"], Dir.children(File.join(@dir, "D"))
    assert_equal 4, result.problems.size

    # elsewhere, names of other directories are fine; the reserved ones still are not
    out = File.join(@dir, "out")
    Dir.mkdir(out)
    result = TarStore.unpack(path, into: out, scan: true)
    assert_equal ["D/x.jpg", "E/y.jpg"], Dir.glob("**/*", base: out).select { |name| name.include?(".") }.sort
    assert_equal 3, result.problems.size
  end

  def test_index_that_does_not_agree_with_the_tar
    directory = packed_directory
    tar       = directory + ".tar"
    head, lines = index_parts(File.binread(tar + ".idx"))
    # the two members swapped: same sizes, no sha256, still "belongs" to the tar
    a = lines[0].split("\t")
    b = lines[1].split("\t")
    lines[0] = [a[0], b[1], a[2], a[3], "-\n"].join("\t")
    lines[1] = [b[0], a[1], b[2], b[3], "-\n"].join("\t")
    File.binwrite(tar + ".idx", ( head + lines ).join)
    out = File.join(@dir, "out")
    Dir.mkdir(out)
    result = TarStore.unpack(tar, into: out)
    refute result.ok?
    assert_equal 2, result.problems.size
    assert_match(/index does not agree with the tar/, result.problems[0][1])
    assert_empty Dir.glob("**/*.jpg", base: out)
  end

  def test_tar_that_is_cut_short_is_not_unpacked
    directory = packed_directory
    tar       = directory + ".tar"
    File.chmod(0644, tar)
    File.truncate(tar, 2048)
    out = File.join(@dir, "out")
    Dir.mkdir(out)
    assert_raises(TarStore::FormatError, TarStore::TruncatedError) { TarStore.unpack(tar, into: out) }
    assert_empty Dir.children(out)
  end

  def test_setuid_bits_are_dropped
    block = TarStore::Header.build("tool", typeflag: "0", size: 4, mtime: TarBuilder::MTIME,
                                   mode: 04755, uid: 0, gid: 0)
    path  = TarBuilder.new.raw(block + "tool" + "\0" * 508).finish.write(tar_path)
    out   = File.join(@dir, "out")
    Dir.mkdir(out)
    assert TarStore.unpack(path, into: out, scan: true).ok?
    assert_equal 0755, File.stat(File.join(out, "tool")).mode & 07777
  end

  def test_as_root_the_files_get_the_owner_of_the_tar
    directory = packed_directory
    out       = File.join(@dir, "out")
    Dir.mkdir(out)
    calls  = []
    meta   = Process.singleton_class
    meta.send(:alias_method, :euid_before_test, :euid)
    meta.send(:remove_method, :euid)
    meta.send(:define_method, :euid) { 0 }
    File.send(:alias_method, :chown_before_test, :chown)
    File.send(:remove_method, :chown)
    File.send(:define_method, :chown) { |uid, gid| calls << [:file, uid, gid]; 0 }
    file_meta = File.singleton_class
    file_meta.send(:alias_method, :lchown_before_test, :lchown)
    file_meta.send(:remove_method, :lchown)
    file_meta.send(:define_method, :lchown) { |uid, gid, *paths| calls << [:directory, uid, gid]; paths.size }
    begin
      TarStore.unpack(directory + ".tar", into: out)
    ensure
      meta.send(:remove_method, :euid)
      meta.send(:alias_method, :euid, :euid_before_test)
      meta.send(:remove_method, :euid_before_test)
      File.send(:remove_method, :chown)
      File.send(:alias_method, :chown, :chown_before_test)
      File.send(:remove_method, :chown_before_test)
      file_meta.send(:remove_method, :lchown)
      file_meta.send(:alias_method, :lchown, :lchown_before_test)
      file_meta.send(:remove_method, :lchown_before_test)
    end
    stat = File.stat(directory + ".tar")
    assert_equal [[:directory, stat.uid, stat.gid]] * 2 + [[:file, stat.uid, stat.gid]] * 2, calls.sort_by { |call| call[0] == :directory ? 0 : 1 }
  end

end

class TestStoreOpensWhatItFound < TarStoreTest

  def setup
    super
    @root    = build_store
    @outside = write_file(File.join(@dir, "outside.txt"), "not for the web, and long enough")
    @store   = TarStore::Store.new(@root)
    @name    = "cam/2022/01/01/0900.jpg"
    @path    = File.join(@root, @name)
  end

  def teardown
    @store.close
    super
  end

  def swap_for_a_link
    File.delete(@path)
    File.symlink(@outside, @path)
  end

  def test_file_swapped_for_a_link_after_it_was_found
    location = @store.locate(@name)
    swap_for_a_link
    assert_raises(TarStore::NotFound) { @store.read_range(location, 0, location.size) }
    assert_raises(TarStore::NotFound) { @store.open_file(location) }
  end

  def test_file_swapped_for_another_file_is_not_the_one_that_was_found
    location = @store.locate(@name)
    File.rename(@outside, @path)
    assert_raises(TarStore::NotFound) { @store.open_file(location) }
  end

  def test_server_body_read_later
    app   = TarStore::Server.new(@store, inline_limit: 0)
    env   = { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/" + @name, "rack.errors" => StringIO.new }
    status, _, body = app.call(env)
    assert_equal 200, status
    swap_for_a_link
    text = "".b
    assert_raises(TarStore::NotFound) { body.each { |part| text << part } }
    assert_empty text

    status, = app.call(env)
    assert_equal 404, status
  end

  def test_tar_that_is_a_link_is_not_opened
    File.delete(File.join(@root, "cam/2022/01/01/0900.jpg"))
    assert_equal "tar-- 0103", @store.read("cam/2021/01/03/0900.jpg")
    assert_raises(Errno::ELOOP, Errno::EMLINK) {
      link = File.join(@dir, "link.tar")
      File.symlink(File.join(@root, "cam/2021.tar"), link)
      TarStore::Archive.new(link, follow_links: false)
    }
  end

  def test_leftovers_of_prune_and_unpack_are_not_served
    [".tarstore-prune.123.abcdef0123456789", ".tarstore-unpack.123.abcdef0123456789"].each { |name|
      write_file(File.join(@root, "cam/2022/01/01", name), "leftover")
      assert TarStore::Names.reserved?(name), name
    }
    assert_equal ["0900.jpg"], @store.children("cam/2022/01/01").files.map { |file| file.name }
  end

end
