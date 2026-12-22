require_relative "../helper"
require "stringio"

class TestUnpacker < TarStoreTest

  FILES = {
    "01/0900.jpg"   => "jpeg 0900",
    "01/0910.jpg"   => "\xff\xd8 binary \x00 bytes".b,
    "01/empty.dat"  => "",
    "02/obs.csv"    => "time,value\n0900,1.5\n",
    "数字/１.txt"   => "full-width one\n",
    "big.bin"       => "z" * 3000,
  }

  def setup
    super
    @directory = File.join(@dir, "2021")
    FILES.each { |name, content| write_file(File.join(@directory, name), content) }
    File.chmod(0600, File.join(@directory, "02/obs.csv"))
    File.link(File.join(@directory, "01/0900.jpg"), File.join(@directory, "01/0900-copy.jpg"))
    @tar = @directory + ".tar"
    TarStore.pack(@directory)
    @state = tree_state(@directory)
    @out   = File.join(@dir, "out")
    Dir.mkdir(@out)
  end

  # what tar xf would be judged by: names, sizes, contents, times and modes of the files
  def tree_state (directory)
    return Dir.glob("**/*", base: directory).sort.map { |name|
      path = File.join(directory, name)
      next nil unless File.file?(path)
      stat = File.stat(path)
      [name, stat.size, File.binread(path), stat.mtime.to_i, stat.mode & 07777]
    }.compact
  end

  def test_everything_comes_back
    result = TarStore.unpack(@tar, into: @out)
    assert result.ok?, result.problems.inspect
    assert_equal 7, result.written
    assert_equal 1, result.links
    assert_equal 0, result.same
    assert_equal @state, tree_state(File.join(@out, "2021"))
    one = File.stat(File.join(@out, "2021/01/0900.jpg"))
    two = File.stat(File.join(@out, "2021/01/0900-copy.jpg"))
    assert_equal one.ino, two.ino
    assert_empty Dir.glob("**/.tarstore-unpack.*", base: @out, flags: File::FNM_DOTMATCH)
    assert TarStore.verify(@tar).ok?
  end

  # every directory that got a new name is synced (the contents are synced as they are written)
  def test_the_directories_written_into_are_synced
    synced = []
    original = TarStore.method(:sync_directory)
    TarStore.define_singleton_method(:sync_directory) { |directory|
      synced << directory
      original.call(directory)
    }
    begin
      assert TarStore.unpack(@tar, into: @out).ok?
    ensure
      TarStore.define_singleton_method(:sync_directory, original)
    end
    expected = ["", "/2021", "/2021/01", "/2021/02", "/2021/数字"].map { |name| TarStore.full_path(@out) + name }
    assert_equal expected.sort, synced.map { |path| path.unicode_normalize(:nfc) }.sort
  end

  # an index that lacks a member: the member is reported, not left out without a word
  def test_a_member_the_index_lacks_is_reported
    index = @tar + ".idx"
    lines = File.binread(index).lines
    lines.delete_if { |line| line.start_with?("2021/02/obs.csv\t") }
    lines.map! { |line| line.start_with?("#entries ") ? "#entries #{line.split[1].to_i - 1}\n" : line }
    File.binwrite(index, lines.join)
    result = TarStore.unpack(@tar, into: @out)
    refute result.ok?
    assert_equal [["2021/02/obs.csv", "in the tar but not in the index (run: tarstore index)"]], result.problems
    assert_equal 6, result.written
    # with a prefix, only the members under it are looked for
    other = File.join(@dir, "other")
    Dir.mkdir(other)
    assert TarStore.unpack(@tar, into: other, prefix: "2021/01/").ok?
  end

  def test_back_where_it_was_packed_from
    FileUtils.rm_rf(@directory)
    result = TarStore.unpack(@tar)
    assert result.ok?
    assert_equal @state, tree_state(@directory)
  end

  def test_files_that_are_there_are_not_written_over
    File.delete(File.join(@directory, "01/0910.jpg"))
    write_file(File.join(@directory, "02/obs.csv"), "time,value\n0900,9.9\n")     # same size
    write_file(File.join(@directory, "big.bin"), "rewritten after the pack")
    log    = StringIO.new
    result = TarStore.unpack(@tar, log: log)
    refute result.ok?
    assert_equal 1, result.written
    assert_equal 4, result.same
    assert_equal ["2021/02/obs.csv", "2021/big.bin"], result.differing.sort
    assert_equal "time,value\n0900,9.9\n", File.read(File.join(@directory, "02/obs.csv"))
    assert_equal "rewritten after the pack", File.read(File.join(@directory, "big.bin"))
    assert_equal FILES["01/0910.jpg"], File.binread(File.join(@directory, "01/0910.jpg"))
    assert_match(/^write 2021\/01\/0910\.jpg$/, log.string)
    assert_match(/^differs, left as it is: 2021\/big\.bin$/, log.string)

    # again: nothing to write
    again = TarStore.unpack(@tar)
    assert_equal 0, again.written
    assert_equal 5, again.same
  end

  def test_prefix
    result = TarStore.unpack(@tar, prefix: "2021/01/", into: @out)
    assert result.ok?
    assert_equal ["01", "01/0900-copy.jpg", "01/0900.jpg", "01/0910.jpg", "01/empty.dat"],
                 Dir.glob("**/*", base: File.join(@out, "2021")).sort
  end

  def test_dry_run_writes_nothing
    File.delete(File.join(@directory, "01/0910.jpg"))
    result = TarStore.unpack(@tar, dry_run: true)
    assert_equal 1, result.written
    assert_equal 6, result.same
    refute File.exist?(File.join(@directory, "01/0910.jpg"))
    result = TarStore.unpack(@tar, into: @out, dry_run: true)
    assert_equal 7, result.written
    assert_empty Dir.children(@out)
  end

  def test_directory_that_is_a_link_is_not_walked_through
    elsewhere = File.join(@dir, "elsewhere")
    Dir.mkdir(elsewhere)
    Dir.mkdir(File.join(@out, "2021"))
    File.symlink(elsewhere, File.join(@out, "2021/01"))
    result = TarStore.unpack(@tar, into: @out)
    refute result.ok?
    assert_equal 4, result.problems.size
    assert_match(/symbolic link/, result.problems[0][1])
    assert_empty Dir.children(elsewhere)
    assert_equal FILES["big.bin"], File.read(File.join(@out, "2021/big.bin"))
  end

  def test_names_that_would_leave_the_directory
    builder = TarBuilder.new
    builder.file("../escape.txt", "out")
    builder.file("a/../../escape2.txt", "out")
    builder.file("good.txt", "in")
    path   = builder.finish.write(tar_path)
    result = TarStore.unpack(path, into: @out, scan: true)
    assert_equal ["../escape.txt", "a/../../escape2.txt"], result.problems.map { |name, _| name }.sort
    assert_equal ["good.txt"], Dir.children(@out)
    refute File.exist?(File.join(@dir, "escape.txt"))
  end

  def test_tar_whose_content_is_not_what_the_index_says
    File.chmod(0644, @tar)
    offset = TarStore.open(@tar) { |archive| archive.stat("2021/big.bin").offset }
    stat   = File.stat(@tar)
    File.open(@tar, "r+b") { |file| file.pwrite("X", offset + 10) }
    File.utime(stat.atime, stat.mtime, @tar)
    result = TarStore.unpack(@tar, into: @out)
    refute result.ok?
    assert_equal [["2021/big.bin", "the tar does not hold what its index says (hash differs)"]], result.problems
    refute File.exist?(File.join(@out, "2021/big.bin"))
    assert_empty Dir.glob("**/.tarstore-unpack.*", base: @out, flags: File::FNM_DOTMATCH)
    assert_equal 6, result.written
  end

  def test_tar_made_by_another_tool
    path   = fixture_copy("bsdtar-pax.tar")
    result = TarStore.unpack(path, into: @out, scan: true)
    assert result.ok?, result.problems.inspect
    TarStore.open(path, scan: true) { |archive|
      archive.names.each { |name| assert_equal archive.read(name), File.binread(File.join(@out, name)), name }
    }
  end

  def test_command
    File.delete(File.join(@directory, "01/0910.jpg"))
    out    = StringIO.new
    status = TarStore::CLI.run(["unpack", "-n", @tar], out: out, err: StringIO.new)
    assert_equal 0, status
    assert_match(/^would write 2021\/01\/0910\.jpg$/, out.string)
    assert_match(/would write 1 file, 6 already there$/, out.string)

    out    = StringIO.new
    status = TarStore::CLI.run(["unpack", "-q", "-C", @out, @tar, "2021/01/"], out: out, err: StringIO.new)
    assert_equal 0, status
    assert_match(/\Aok   .*2021\.tar: wrote 4 files \(1 as hard links\), 0 already there\n\z/, out.string)

    write_file(File.join(@directory, "big.bin"), "rewritten")
    err    = StringIO.new
    status = TarStore::CLI.run(["unpack", "-q", @tar], out: StringIO.new, err: err)
    assert_equal 1, status
    assert_match(/differs from the file that is there: 2021\/big\.bin/, err.string)
    # without -q it is said once, in the line of the file
    out    = StringIO.new
    err    = StringIO.new
    status = TarStore::CLI.run(["unpack", @tar], out: out, err: err)
    assert_equal 1, status
    assert_match(/^differs, left as it is: 2021\/big\.bin$/, out.string)
    assert_equal "", err.string
    assert_equal 2, TarStore::CLI.run(["unpack"], out: StringIO.new, err: StringIO.new)
  end

end

#
# Unpacking a tar of a store that has late tars, and long names.
#
#
# A file named as a hard link, and a directory replaced while unpacking.
#
class TestUnpackChecks < TarStoreTest

  def unpack_built (builder)
    tar = File.join(@dir, "D.tar")
    builder.finish.write(tar, index: true)
    into = File.join(@dir, "out")
    FileUtils.mkdir_p(into)
    return TarStore.unpack(tar, into: into)
  end

  # a symbolic link is not written, and that is said; the files are ok
  def test_a_symbolic_link_is_told
    builder = TarBuilder.new
    builder.file("D/a", "a")
    builder.member("D/l", typeflag: "2", linkname: "a")
    result = unpack_built(builder)
    assert result.ok?
    assert_equal 1, result.written
    assert_equal ["1 member that is not a file (a symbolic link, a device or a fifo) not shown: D/l"], result.notes
    status, _out, err = tarstore("unpack", "-C", File.join(@dir, "out2").tap { |d| Dir.mkdir(d) }, File.join(@dir, "D.tar"))
    assert_equal 0, status
    assert_match(/not a file .* D\/l/, err)
  end

  # a sparse file is not restored: the unpack is not ok
  def test_a_sparse_file_is_a_failure
    builder = TarBuilder.new
    builder.file("D/a", "a")
    builder.member("D/s", "data", typeflag: "S")
    result = unpack_built(builder)
    refute result.ok?
    assert_equal [["D/s", "not restored: sparse file is not supported"]], result.problems
  end

  # a hard link whose target is not in the tar: not restored
  def test_a_hard_link_without_its_target_is_a_failure
    builder = TarBuilder.new
    builder.file("D/a", "a")
    builder.hard_link("D/b", "D/gone")
    result = unpack_built(builder)
    refute result.ok?
    assert_equal [["D/b -> D/gone", "not restored: hard link target is not in the archive"]], result.problems
  end

  # a hard link to the first name gets the content of the tar there: it must be what the index says
  def test_a_hard_link_is_checked_against_the_index
    builder = TarBuilder.new
    builder.file("D/a", "good content")
    builder.hard_link("D/b", "D/a")
    tar = File.join(@dir, "D.tar")
    builder.finish.write(tar)
    entries = File.open(tar, "rb") { |file| TarStore::Scanner.scan(file).entries }
    File.open(tar, "rb") { |file| TarStore::Index.fill_digests(file, entries) }
    first = entries.find { |entry| entry.name == "D/a" }
    File.open(tar, "r+b") { |file| file.seek(first.offset); file.write("BAD!") }
    first.sha256 = nil
    stat = File.stat(tar)
    TarStore::Index.write(tar + ".idx", entries.sort_by { |entry| entry.name.b }, stat.size, stat.mtime.to_i)
    into = File.join(@dir, "out")
    Dir.mkdir(into)
    result = TarStore.unpack(tar, into: into)
    refute result.ok?
    assert_equal [["D/b", "the tar does not hold what its index says (hash differs)"]], result.problems
    refute File.exist?(File.join(into, "D/b"))
  end

  # a directory on the way replaced by a symbolic link while unpacking: nothing goes through it
  def test_a_directory_replaced_meanwhile_is_not_followed
    builder = TarBuilder.new
    builder.file("D/sub/f1", "one")
    builder.file("D/sub/f2", "two")
    tar = File.join(@dir, "D.tar")
    builder.finish.write(tar, index: true)
    into      = File.join(@dir, "out")
    elsewhere = File.join(@dir, "elsewhere")
    Dir.mkdir(into)
    Dir.mkdir(elsewhere)
    log = Object.new
    log.define_singleton_method(:puts) { |text|
      if text.include?("D/sub/f1") and not File.symlink?(File.join(into, "D/sub"))
        File.rename(File.join(into, "D/sub"), File.join(into, "D/sub.moved"))
        File.symlink(elsewhere, File.join(into, "D/sub"))
      end
    }
    result = TarStore.unpack(tar, into: into, log: log)
    refute result.ok?
    assert_equal ["D/sub/f2"], result.problems.map { |name, _| name }
    assert_empty Dir.children(elsewhere)
  end

end

class TestUnpackInAStore < TarStoreTest

  # a late tar D.tar.repack holding x with newer content than D.tar, all loose files pruned
  def store_with_a_late_tar
    root = make_store
    write_file(File.join(root, "2020/01/x.txt"), "OLD")
    write_file(File.join(root, "2020/01/y.txt"), "y")
    TarStore.pack(File.join(root, "2020"))
    TarStore.prune(File.join(root, "2020"))
    write_file(File.join(root, "2020/01/x.txt"), "NEW!")
    pack_as(File.join(root, "2020"), File.join(root, "2020.tar.repack"))
    TarStore.prune(File.join(root, "2020"))
    return root
  end

  def test_unpack_of_the_base_tar_does_not_bring_back_older_content
    root   = store_with_a_late_tar
    result = TarStore.unpack(File.join(root, "2020.tar"))
    refute result.ok?
    assert_equal ["2020/01/x.txt"], result.problems.map { |name, _| name }
    assert_match(/2020\.tar\.repack holds a newer content/, result.problems[0][1])
    refute File.exist?(File.join(root, "2020/01/x.txt"))
    assert_equal "y", File.read(File.join(root, "2020/01/y.txt"))
    store = TarStore::Store.new(root)
    assert_equal "NEW!", store.read("2020/01/x.txt")
    store.close
  end

  def test_unpack_in_the_right_order_is_all_ok
    root = store_with_a_late_tar
    assert TarStore.unpack(File.join(root, "2020.tar.repack")).ok?
    result = TarStore.unpack(File.join(root, "2020.tar"))
    assert result.ok?, result.problems.inspect
    assert_equal 1, result.newer
    assert_equal "NEW!", File.read(File.join(root, "2020/01/x.txt"))
    status, out, = tarstore("unpack", File.join(root, "2020.tar"))
    assert_equal 0, status
    assert_match(/1 newer in D\.tar\.repack/, out)
  end

  def test_long_names_unpack_and_index
    name      = "f" * 240
    directory = File.join(@dir, "2021")
    write_file(File.join(directory, name), "long")
    TarStore.pack(directory)
    FileUtils.rm_rf(directory)
    result = TarStore.unpack(directory + ".tar")
    assert result.ok?, result.problems.inspect
    assert_equal "long", File.read(File.join(directory, name))

    long = File.join(@dir, "g" * 229)
    write_file(File.join(long, "a.txt"), "a")
    refute_nil TarStore.pack(long).index_path
    # longer: the working name of the tar that repack writes would not fit in a name
    longer = File.join(@dir, "h" * 230)
    write_file(File.join(longer, "a.txt"), "a")
    error = assert_raises(TarStore::PackError) { TarStore.pack(longer) }
    assert_match(/longer than 229 bytes/, error.message)
  end

end

#
# unpack --store: every tar of a store, late tars first.
#
class TestUnpackStore < TarStoreTest

  #   cam/2020.tar   x.txt "OLD", y.txt        (and a tar file kept as data)
  #   cam/2020.tar.repack x.txt "NEW!"
  #   cam/2021.tar   z.txt
  # all loose files pruned
  def store_with_late_tars
    root = make_store(2)
    cam  = File.join(root, "cam")
    write_file(File.join(cam, "2020/01/x.txt"), "OLD")
    write_file(File.join(cam, "2020/01/y.txt"), "y")
    write_file(File.join(cam, "2020/01/data.tar"), "not a tar of the store")
    write_file(File.join(cam, "2021/01/z.txt"), "z")
    TarStore.pack(File.join(cam, "2020"))
    TarStore.pack(File.join(cam, "2021"))
    TarStore.prune(store: root)
    write_file(File.join(cam, "2020/01/x.txt"), "NEW!")
    pack_as(File.join(cam, "2020"), File.join(cam, "2020.tar.repack"))
    TarStore.prune(store: root)
    return root
  end

  def files_under (directory)
    return Dir.glob("**/*", base: directory).sort.select { |name|
      File.file?(File.join(directory, name))
    }.map { |name| [name, File.binread(File.join(directory, name))] }.to_h
  end

  EXPECTED = {
    "cam/2020/01/data.tar" => "not a tar of the store",
    "cam/2020/01/x.txt"    => "NEW!",
    "cam/2020/01/y.txt"    => "y",
    "cam/2021/01/z.txt"    => "z",
  }.freeze

  def test_back_in_place
    root   = store_with_late_tars
    result = TarStore.unpack(store: root)
    assert result.ok?, result.events.inspect
    assert_equal ["cam/2020.tar.repack", "cam/2020.tar", "cam/2021.tar"], result.events.map(&:path)
    assert_equal 1, result.events[1].result.newer
    loose = files_under(root).reject { |name, _| name.end_with?(".tar", ".idx", ".yml") or name.include?(".tar.") }
    assert_equal EXPECTED.reject { |name, _| name.end_with?(".tar") }, loose
    assert_equal "not a tar of the store", File.read(File.join(root, "cam/2020/01/data.tar"))
  end

  def test_into_another_directory_in_the_shape_of_the_store
    root   = store_with_late_tars
    before = files_under(root)
    out    = File.join(@dir, "out")
    Dir.mkdir(out)
    status, text, err = tarstore("unpack", "--store", root, "-C", out)
    assert_equal 0, status, text + err
    assert_equal EXPECTED, files_under(out)
    assert_equal before, files_under(root)
    assert_match(/^ok +cam\/2020\.tar: wrote 2 files, 0 already there, 1 newer in D\.tar\.repack$/, text)
    assert_match(/^3 ok, 0 NG$/, text)

    # a second run finds everything there
    status, text, = tarstore("unpack", "--store", root, "-C", out, "-q")
    assert_equal 0, status
    assert_match(/cam\/2021\.tar: wrote 0 files, 1 already there/, text)
  end

  def test_a_dry_run_makes_nothing
    root = store_with_late_tars
    out  = File.join(@dir, "out")
    Dir.mkdir(out)
    status, text, = tarstore("unpack", "--store", root, "-C", out, "-n")
    assert_equal 0, status
    assert_match(/would write 2 files/, text)
    assert_match(/cam\/2020\.tar: would write 2 files, 0 already there, 1 newer in D\.tar\.repack/, text)
    assert_match(/^dry run: 3 ok, 0 NG$/, text)
    assert_empty Dir.children(out)
  end

  def test_a_tar_without_an_index_is_reported_and_the_others_go_on
    root = store_with_late_tars
    File.delete(File.join(root, "cam/2021.tar.idx"))
    out  = File.join(@dir, "out")
    Dir.mkdir(out)
    status, text, = tarstore("unpack", "--store", root, "-C", out)
    assert_equal 1, status
    assert_match(/^NG +cam\/2021\.tar: not unpacked: .*2021\.tar has no index/, text)
    assert_equal "NEW!", File.read(File.join(out, "cam/2020/01/x.txt"))
    refute File.exist?(File.join(out, "cam/2021"))
  end

  def test_the_way_out_is_not_through_a_symbolic_link
    root = store_with_late_tars
    out  = File.join(@dir, "out")
    elsewhere = File.join(@dir, "elsewhere")
    Dir.mkdir(out)
    Dir.mkdir(elsewhere)
    File.symlink(elsewhere, File.join(out, "cam"))
    result = TarStore.unpack(store: root, into: out)
    refute result.ok?
    assert_match(/symbolic link/, result.events[0].detail)
    assert_empty Dir.children(elsewhere)
  end

  def test_usage
    root = store_with_late_tars
    assert_equal 2, tarstore("unpack", "--store", root, File.join(root, "cam/2021.tar"))[0]
    assert_equal 2, tarstore("unpack", "--depth", "2", File.join(root, "cam/2021.tar"))[0]
    assert_raises(ArgumentError) { TarStore.unpack(File.join(root, "cam/2021.tar"), store: root) }
  end

end
