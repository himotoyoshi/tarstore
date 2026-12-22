require_relative "../helper"
require "stringio"

class TestPacker < TarStoreTest

  LONG      = "名前1番_フォルダー_" + "あ" * 30 + "/0900.jpg"                       # over 100 bytes
  VERY_LONG = "名前1番_" + "い" * 40 + "/" + "う" * 40 + "/" + "え" * 40 + "/x.txt"  # over 255 bytes

  FILES = {
    "01/02/0900.jpg"  => "jpeg 0900",
    "01/02/0910.jpg"  => "\xff\xd8 binary \x00 bytes".b,
    "01/02/empty.dat" => "",
    "01/02/obs.csv"   => "time,value\n0900,1.5\n",
    "数字/１.txt"     => "full-width one\n",
    "数字/２.txt"     => "full-width two\n",
    LONG              => "long name",
    VERY_LONG         => "very long name",
    "block.bin"       => "x" * 512,
    "blocks.bin"      => "y" * 1500,
  }

  def setup
    super
    @directory = File.join(@dir, "2021")
    FILES.each { |name, content| write_file(File.join(@directory, name), content) }
    Dir.mkdir(File.join(@directory, "empty-directory"))
    File.link(File.join(@directory, "01/02/0900.jpg"), File.join(@directory, "01/02/0900-copy.jpg"))
    File.symlink("01/02/0910.jpg", File.join(@directory, "latest.jpg"))
    @tar = @directory + ".tar"
  end

  def members
    return FILES.keys.map { |name| "2021/" + name } + ["2021/01/02/0900-copy.jpg"]
  end

  def tree_state (directory)
    return Dir.glob("**/*", File::FNM_DOTMATCH, base: directory).sort.map { |name|
      stat = File.lstat(File.join(directory, name))
      [name, stat.ftype, stat.size, stat.mtime.to_i]
    }
  end

  def test_pack
    before = tree_state(@directory)
    result = TarStore.pack(@directory)

    assert_equal @tar, result.path
    assert_equal [FILES.size + 1, 1], [result.files, result.links]
    assert_equal FILES.values.map { |content| content.bytesize }.sum, result.bytes
    assert_equal ["2021/latest.jpg"], result.skipped
    assert_equal @tar + ".idx", result.index_path

    assert File.file?(@tar)
    refute File.exist?(TarStore::TarWriter.part_of(@tar))
    assert_equal 0444, File.stat(@tar).mode & 0777
    assert_equal 0, File.size(@tar) % 10240
    assert_equal before, tree_state(@directory)

    TarStore.open(@tar) { |archive|
      assert_equal members.sort_by { |name| name.b }, archive.names
      FILES.each { |name, content| assert_equal content.b, archive.read("2021/" + name), name }
      assert_equal "jpeg 0900", archive.read("2021/01/02/0900-copy.jpg")
      assert_equal TarBuilder::MTIME, archive.stat("2021/01/02/obs.csv").mtime
      assert_empty archive.warnings
    }
  end

  def test_index_has_sha256_and_verify_passes
    TarStore.pack(@directory)
    lines = member_lines(@tar + ".idx").map { |line| line.split("\t") }
    assert_equal members.size, lines.size
    lines.each { |fields| assert_match(/\A[0-9a-f]{64}\z/, fields[4]) }
    csv = lines.find { |fields| fields[0] == "2021/01/02/obs.csv" }
    assert_equal Digest::SHA256.hexdigest(FILES["01/02/obs.csv"]), csv[4]

    result = TarStore.verify(@tar)
    assert result.ok?, result.problems.inspect
    assert_empty result.notes
    assert_equal 0, result.filled
  end

  # the tar must be a plain tar: the system's own tar extracts it back to the same tree
  def test_tar_extracts_with_the_system_tar
    TarStore.pack(@directory)
    out = File.join(@dir, "extracted")
    Dir.mkdir(out)
    unless system("tar", "-xf", @tar, "-C", out)
      skip "no tar command"
    end
    expected = tree_state(@directory).reject { |name, _| name == "latest.jpg" }
    actual   = tree_state(File.join(out, "2021"))
    # directory sizes depend on the file system
    strip = lambda { |state| state.map { |name, type, size, mtime| [name, type, ( type == "directory" ) ? 0 : size, mtime] } }
    assert_equal strip.call(expected), strip.call(actual)
    FILES.each { |name, content| assert_equal content.b, File.binread(File.join(out, "2021", name)), name }
    assert_equal File.stat(File.join(out, "2021/01/02/0900.jpg")).ino,
                 File.stat(File.join(out, "2021/01/02/0900-copy.jpg")).ino
    assert File.directory?(File.join(out, "2021/empty-directory"))
  end

  # the same with GNU tar, which is what the tars will meet on the servers
  def test_tar_extracts_with_gnu_tar
    gtar = TarStoreTest.gnu_tar
    skip "no GNU tar" if gtar.nil?
    TarStore.pack(@directory)
    out = File.join(@dir, "extracted-gnu")
    Dir.mkdir(out)
    messages = IO.popen([gtar, "-xf", @tar, "-C", out, :err => [:child, :out]]) { |io| io.read }
    assert $?.success?, messages
    assert_empty messages
    expected = tree_state(@directory).reject { |name, _| name == "latest.jpg" }
    actual   = tree_state(File.join(out, "2021"))
    strip = lambda { |state| state.map { |name, type, size, mtime| [name, type, ( type == "directory" ) ? 0 : size, mtime] } }
    assert_equal strip.call(expected), strip.call(actual)
    FILES.each { |name, content| assert_equal content.b, File.binread(File.join(out, "2021", name)), name }
    assert_equal File.stat(File.join(out, "2021/01/02/0900.jpg")).ino,
                 File.stat(File.join(out, "2021/01/02/0900-copy.jpg")).ino
    assert File.directory?(File.join(out, "2021/empty-directory"))

    # and GNU tar finds nothing odd in it: its own listing agrees with verify
    list = IO.popen({ "LC_ALL" => "C" }, [gtar, "-tvf", @tar, :err => [:child, :out]]) { |io| io.read }
    assert $?.success?, list
    File.binwrite(@tar + ".list", list)
    result = TarStore.verify(@tar)
    assert result.ok?, result.problems.inspect
    assert_empty result.notes.grep(/only the count/)

    # a late tar (files only, no directory entries) extracts over the same tree
    write_file(File.join(@directory, "01/02/0930.jpg"), "arrived late")
    late = @directory + ".tar.repack"
    TarStore.pack(@directory, into: late, only: ["2021/01/02/0930.jpg"])
    messages = IO.popen([gtar, "-xf", late, "-C", out, :err => [:child, :out]]) { |io| io.read }
    assert $?.success?, messages
    assert_equal "arrived late", File.read(File.join(out, "2021/01/02/0930.jpg"))
  end

  # the times and modes of the directories come back too, with either tar
  def test_directory_times_come_back
    old = Time.at(TarBuilder::MTIME - 86400)
    File.chmod(0750, File.join(@directory, "01/02"))
    ( Dir.glob("**/", base: @directory).map { |name| File.join(@directory, name) } + [@directory] ).each { |path|
      File.utime(old, old, path)
    }
    TarStore.pack(@directory)
    directories = lambda { |root|
      Dir.glob("**/", base: root).sort.map { |name|
        stat = File.stat(File.join(root, name))
        [name, stat.mtime.to_i, stat.mode & 0777]
      }
    }
    expected = directories.call(@directory)
    assert_equal [old.to_i], expected.map { |_, mtime, _| mtime }.uniq
    [TarStoreTest.gnu_tar, "bsdtar"].compact.each { |tar|
      out = File.join(@dir, "extracted-" + File.basename(tar))
      Dir.mkdir(out)
      next unless system(tar, "-xf", @tar, "-C", out, :err => File::NULL)
      assert_equal expected, directories.call(File.join(out, "2021")), tar
    }
  end

  def test_order
    TarStore.pack(@directory, into: File.join(@dir, "by-name.tar"), order: :name)
    TarStore.open(File.join(@dir, "by-name.tar")) { |archive|
      plain = archive.entries.reject { |entry| entry.name == "2021/01/02/0900-copy.jpg" }
      assert_equal plain.map { |entry| entry.offset }.sort, plain.map { |entry| entry.offset }
    }
    TarStore.pack(@directory, into: File.join(@dir, "by-inode.tar"), order: :inode)
    # by inode within each directory, and the files of a directory before the directories inside it
    TarStore.open(File.join(@dir, "by-inode.tar")) { |archive|
      written = archive.entries.sort_by { |entry| [entry.offset, entry.name.b] }
      written.group_by { |entry| File.dirname(entry.name) }.each { |directory, entries|
        inodes = entries.map { |entry| File.stat(File.join(@dir, entry.name)).ino }
        assert_equal inodes.sort, inodes, directory
      }
      offsets = Hash.new { |table, directory| table[directory] = [] }
      written.each { |entry| offsets[File.dirname(entry.name)] << entry.offset }
      assert offsets["2021"].max < offsets["2021/01/02"].min
    }
    assert_raises(ArgumentError) { TarStore.pack(@directory, order: :size) }
  end

  def test_large_files_are_copied_in_chunks
    big = (1..300000).map { |i| "line #{i}\n" }.join
    write_file(File.join(@directory, "big.csv"), big)
    assert_operator big.bytesize, :>, 2 * TarStore::TarWriter::CHUNK_SIZE
    TarStore::Packer.pack(@directory, slurp_limit: 100)
    TarStore.open(@tar) { |archive|
      assert_equal big, archive.read("2021/big.csv")
      assert_equal "y" * 1500, archive.read("2021/blocks.bin")
      assert_equal "jpeg 0900", archive.read("2021/01/02/0900.jpg")
    }
    assert TarStore.verify(@tar).ok?
  end

  def test_existing_tar_is_never_replaced
    File.binwrite(@tar, "do not touch")
    error = assert_raises(TarStore::PackError) { TarStore.pack(@directory) }
    assert_match(/already exists/, error.message)
    assert_equal "do not touch", File.binread(@tar)
    refute File.exist?(TarStore::TarWriter.part_of(@tar))
  end

  def test_leftover_part_is_replaced
    File.binwrite(TarStore::TarWriter.part_of(@tar), "garbage from an interrupted run" * 1000)
    TarStore.pack(@directory)
    refute File.exist?(TarStore::TarWriter.part_of(@tar))
    assert TarStore.verify(@tar).ok?
  end

  def test_tar_inside_the_directory_is_refused
    assert_raises(ArgumentError) { TarStore.pack(@directory, into: File.join(@directory, "self.tar")) }
    assert_raises(TarStore::PackError) { TarStore.pack(File.join(@dir, "no-such-directory")) }
    assert_raises(TarStore::PackError) { TarStore.pack(File.join(@directory, "block.bin")) }
  end

  def test_unreadable_file_stops_the_pack
    skip "running as root" if Process.uid == 0
    path = File.join(@directory, "01/02/obs.csv")
    File.chmod(0000, path)
    begin
      error = assert_raises(TarStore::PackError) { TarStore.pack(@directory) }
      assert_match(/can not read .*obs\.csv/, error.message)
      refute File.exist?(@tar)
      refute File.exist?(@tar + ".idx")
    ensure
      File.chmod(0644, path)
    end
  end

  # runs the block after the part is written and before the directory is listed again
  def pack_while (&change)
    packer = TarStore::Packer.new(@directory)
    packer.writer.define_singleton_method(:write_part) { |snapshot|
      entries = super(snapshot)
      change.call
      entries
    }
    return packer
  end

  def assert_refused (packer)
    error = assert_raises(TarStore::PackError) { packer.pack }
    assert_match(/changed while it was being packed/, error.message)
    refute File.exist?(@tar)
    refute File.exist?(@tar + ".idx")
    # the part of a refused pack is removed at once
    refute File.exist?(TarStore::TarWriter.part_of(@tar))
  end

  def test_file_added_while_packing
    assert_refused(pack_while { write_file(File.join(@directory, "01/02/0920.jpg"), "late") })
    # nothing is lost: the next run packs everything
    TarStore.pack(@directory)
    TarStore.open(@tar) { |archive| assert_equal "late", archive.read("2021/01/02/0920.jpg") }
  end

  def test_file_removed_while_packing
    assert_refused(pack_while { File.delete(File.join(@directory, "01/02/obs.csv")) })
  end

  def test_file_rewritten_while_packing
    assert_refused(pack_while { write_file(File.join(@directory, "01/02/obs.csv"), "time,value\n0900,9.9\n", TarBuilder::MTIME + 1) })
  end

  def test_file_replaced_by_one_of_the_same_size_and_time
    assert_refused(pack_while {
      path = File.join(@directory, "01/02/obs.csv")
      File.rename(path, path + ".old")
      write_file(path, "time,value\n0900,9.9\n")
      File.delete(path + ".old")
    })
  end

  def test_a_tar_that_does_not_read_back_is_refused
    packer = TarStore::Packer.new(@directory)
    part   = TarStore::TarWriter.part_of(@tar)
    packer.writer.define_singleton_method(:write_part) { |snapshot|
      entries = super(snapshot)
      offset  = entries.find { |entry| entry.name == "2021/blocks.bin" }.offset
      File.open(part, "r+b") { |file|
        file.seek(offset + 700)
        file.write("Z")
      }
      entries
    }
    error = assert_raises(TarStore::PackError) { packer.pack }
    assert_match(/content differs from what was read: 2021\/blocks\.bin/, error.message)
    refute File.exist?(@tar)
  end

  def test_trailing_slash_and_relative_directory
    Dir.chdir(@dir) {
      result = TarStore.pack("2021/")
      assert_equal File.realpath(@tar), File.realpath(result.path)
    }
    TarStore.open(@tar) { |archive| assert archive.include?("2021/01/02/obs.csv") }
  end

  def test_command
    out    = StringIO.new
    err    = StringIO.new
    status = TarStore::CLI.run(["pack", @directory], out: out, err: err)
    assert_equal 0, status
    assert_match(/^ok     .*2021\.tar: #{FILES.size + 1} files, \d+ bytes, 1 of them hard links\n1 ok, 0 skip, 0 NG\n\z/, out.string)
    assert_match(/^tarstore: .*2021\/latest\.jpg: left out of .*2021\.tar \(a symbolic link\)$/, err.string)

    out    = StringIO.new
    status = TarStore::CLI.run(["pack", @directory], out: out, err: StringIO.new)
    assert_equal 1, status
    assert_match(/^NG     .*already exists/, out.string)

    other  = File.join(@dir, "other.tar")
    status = TarStore::CLI.run(["pack", "-o", other, "--order", "name", @directory], out: StringIO.new, err: StringIO.new)
    assert_equal 0, status
    assert TarStore.verify(other).ok?

    assert_equal 2, TarStore::CLI.run(["pack"], out: StringIO.new, err: StringIO.new)
    assert_equal 2, TarStore::CLI.run(["pack", "--order", "size", @directory], out: StringIO.new, err: StringIO.new)
  end

  def test_store_reads_a_packed_directory
    TarStore.pack(@directory)
    FileUtils.rm_rf(@directory)
    store = TarStore::Store.new(@dir)
    assert_equal "time,value\n0900,1.5\n", store.read("2021/01/02/obs.csv")
    assert_equal :tar, store.source("2021/数字/１.txt")
    # an empty directory is in the tar (tar xf brings it back) but not in the
    # index, which lists files only: it does not show in a listing
    assert_equal ["01", "名前1番_" + "い" * 40, "名前1番_フォルダー_" + "あ" * 30, "数字"].sort_by { |name| name.b },
                 store.children("2021").dirs
    store.close
  end

end

class TestHeaderBuild < TarStoreTest

  def parse (block)
    return TarStore::Header.parse(block, 0)
  end

  def test_round_trip
    header = parse(TarStore::Header.build("a/b.txt", :size => 1234, :mtime => 1609426800, :mode => 0100644))
    assert_equal ["a/b.txt", 1234, 1609426800, "0", "a/b.txt"],
                 [header.name, header.size, header.mtime, header.typeflag, header.full_name]
    refute header.posix?
  end

  def test_numbers
    assert_equal "0000644\0", TarStore::Header.format_number(0644, 8)
    assert_equal "00000000000\0", TarStore::Header.format_number(0, 12)
    assert_equal "77777777777\0", TarStore::Header.format_number(( 1 << 33 ) - 1, 12)
    [1 << 33, ( 1 << 40 ) + 5, -1, -1609426800, 2097152].each { |value|
      [8, 12].each { |width|
        next if width == 8 and value.abs >= ( 1 << 40 )
        field = TarStore::Header.format_number(value, width)
        assert_equal width, field.bytesize
        assert_equal value, TarStore::Header.parse_number(field, 0), value.to_s
      }
    }
    assert_raises(ArgumentError) { TarStore::Header.format_number(1 << 70, 8) }
  end

  def test_large_size_and_ids
    block  = TarStore::Header.build("big", :size => 9 << 30, :uid => 3000000, :gid => 3000000, :mtime => -5)
    header = parse(block)
    assert_equal [9 << 30, -5], [header.size, header.mtime]
  end

  def test_long_name_record
    name   = "d" * 150 + "/f"
    record = TarStore::Header.long_name(name)
    assert_equal 1024, record.bytesize
    header = parse(record[0, 512])
    assert_equal ["L", name.bytesize + 1], [header.typeflag, header.size]
    assert_equal name, record[512, name.bytesize]
  end

end
