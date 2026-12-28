require_relative "../helper"
require "stringio"

class TestCLI < TarStoreTest

  # a sample tar, with its index beside it unless index: false
  def build_sample (path = tar_path, index: true)
    builder = TarBuilder.new
    builder.file("2021/01/02/0900.jpg", "jpeg 0900")
    builder.file("2021/01/03/0900.jpg", "\xff\xd8 binary \x00 bytes".b)
    builder.file("2021/数字/１.txt", "one\n")
    builder.finish.write(path, index: index)
    return path
  end

  def test_ls
    path = build_sample
    status, out, err = tarstore("list", path)
    assert_equal [0, ""], [status, err]
    assert_equal "2021/01/02/0900.jpg\n2021/01/03/0900.jpg\n2021/数字/１.txt\n".b, out

    status, out, = tarstore("list", path, "2021/01/03/")
    assert_equal [0, "2021/01/03/0900.jpg\n"], [status, out]

    status, out, = tarstore("list", path, "2022/")
    assert_equal [0, ""], [status, out]
  end

  # every name takes one line: control characters are written out, a backslash is not
  def test_ls_names_with_control_characters
    builder = TarBuilder.new
    builder.file("d/two\nlines", "x")
    builder.file("d/tab\there", "x")
    builder.file("d/back\\slash", "x")
    builder.file("d/bell\a", "x")
    path = tar_path
    builder.finish.write(path, index: true)
    status, out, = tarstore("list", path)
    assert_equal 0, status
    assert_equal ["d/back\\slash", "d/bell\\x07", "d/tab\\there", "d/two\\nlines"], out.lines.map(&:chomp)
  end

  # with -0, each name is written as it is and ended by a NUL byte
  def test_ls_null
    builder = TarBuilder.new
    builder.file("d/two\nlines", "x")
    builder.file("d/back\\nslash", "y")
    builder.file("d/\x95\x5c.txt".b, "z")   # Shift_JIS: the second byte is a backslash
    path = tar_path
    builder.finish.write(path, index: true)
    status, out, err = tarstore("list", "-0", path)
    assert_equal [0, ""], [status, err]
    names = out.b.split("\0")
    assert_equal ["d/back\\nslash", "d/two\nlines", "d/\x95\x5c.txt".b], names.map(&:b)
    assert out.b.end_with?("\0")
    names.each { |name| assert_equal 0, tarstore("cat", path, name)[0] }

    status, out, = tarstore("list", "-l", "--null", path, "d/two")
    time = Time.at(TarBuilder::MTIME).strftime("%Y-%m-%d %H:%M:%S")
    assert_equal [0, "           1 #{time} d/two\nlines\0".b], [status, out.b]
  end

  def test_null_goes_only_with_list
    status, _, err = tarstore("cat", "-0", build_sample, "2021/01/02/0900.jpg")
    assert_equal 2, status
    assert_match(/-0 does not go with cat/, err)
  end

  # verify only reads: recording hashes is index --fill-hash
  def test_verify_writes_nothing
    path = build_sample
    FileUtils.rm_f(path + ".idx")
    status, _, err = tarstore("verify", "--fill-hash", path)
    assert_equal 2, status
    assert_match(/--fill-hash does not go with verify/, err)
    status, = tarstore("verify", path)
    assert_equal 0, status
    refute File.exist?(path + ".idx")
    status, out, = tarstore("index", "--fill-hash", path)
    assert_equal 0, status
    assert_match(/3 members, \d+ bytes, hash recorded for 3\n/, out)
    refute_match(/\t-\n/, File.binread(path + ".idx"))
  end

  def test_ls_long
    status, out, = tarstore("list", "-l", build_sample, "2021/01/02/")
    time = Time.at(TarBuilder::MTIME).strftime("%Y-%m-%d %H:%M:%S")
    assert_equal 0, status
    assert_equal "           9 #{time} 2021/01/02/0900.jpg\n", out
  end

  def test_cat
    path = build_sample
    status, out, err = tarstore("cat", path, "2021/01/03/0900.jpg")
    assert_equal [0, ""], [status, err]
    assert_equal "\xff\xd8 binary \x00 bytes".b, out

    status, out, err = tarstore("cat", path, "nothing")
    assert_equal [1, ""], [status, out]
    assert_match(/no such member in .*\.tar: nothing/, err)
  end

  def test_index_rebuilds_and_keeps_sha256
    path = build_sample
    assert_equal 0, tarstore("index", "--fill-hash", path)[0]
    filled = File.binread(path + ".idx")
    File.binwrite(path + ".idx", filled.sub(/^(2021\/01\/02\/0900\.jpg\t\d+\t\d+\t)\d+/) { $1 + "1" })

    status, out, err = tarstore("index", path)
    assert_equal [0, ""], [status, err]
    assert_equal "ok     #{path}: 3 members, 2 with a hash, in #{path}.idx\n1 ok, 0 NG\n", out
    lines = member_lines(path + ".idx")
    assert_equal "2021/01/02/0900.jpg", lines[0].split("\t")[0]
    assert_equal "-", lines[0].split("\t")[4]
    assert_equal index_parts(filled)[1][1, 2].map(&:chomp), lines[1, 2]
  end

  # a pack stopped between naming the tar and naming its index: index takes the sha256 of the one left
  def test_index_takes_the_sha256_of_an_index_left_by_a_stop
    directory = File.join(@dir, "2021")
    write_file(File.join(directory, "a.txt"), "a")
    write_file(File.join(directory, "b.txt"), "b")
    TarStore.pack(directory)
    tar  = directory + ".tar"
    left = File.join(@dir, ".tarstore-idx.123.0123456789abcdef.2021.tar.idx")
    File.rename(tar + ".idx", left)
    status, out, = tarstore("index", tar)
    assert_equal 0, status
    assert_match(/2 members, 2 with a hash/, out)
    assert File.exist?(left)
  end

  # an index that lists a member the tar does not hold is kept: the tar may have lost it
  def test_index_keeps_an_index_that_lists_more_than_the_tar
    path = build_sample
    tarstore("index", "--fill-hash", path)
    text = File.binread(path + ".idx")
    File.binwrite(path + ".idx", text.sub("2021/01/02/0900.jpg", "2021/01/02/renamed.jpg"))
    damaged = File.binread(path + ".idx")
    status, out, = tarstore("index", path)
    assert_equal 1, status
    assert_match(/the index lists 1 member that the tar does not hold \(2021\/01\/02\/renamed\.jpg\)/, out)
    assert_equal damaged, File.binread(path + ".idx")
  end

  # one that can not be read is not written over: its sha256 would be lost
  def test_index_does_not_write_over_an_index_it_can_not_read
    path = build_sample
    tarstore("index", "--fill-hash", path)
    text = File.binread(path + ".idx")
    File.binwrite(path + ".idx", text.sub("#tar-size", "#tar-sizX"))
    status, out, = tarstore("index", path)
    assert_equal 1, status
    assert_match(/can not be read .*move it away to make the index again/, out)
    assert_equal text.sub("#tar-size", "#tar-sizX"), File.binread(path + ".idx")
    # once it is moved away, the index is made
    File.rename(path + ".idx", path + ".idx.old")
    assert_equal 0, tarstore("index", path)[0]
  end

  # a sha256 is kept only for a member of the same name, place, size and
  # time; the time of the tar itself does not matter
  def test_index_drops_sha256_of_a_member_that_differs
    path = build_sample
    tarstore("index", "--fill-hash", path)
    text = File.binread(path + ".idx")
    File.binwrite(path + ".idx", text.sub(/^(2021\/01\/03\/0900\.jpg\t\d+\t\d+\t)\d+/) { $1 + "1" })
    File.utime(Time.at(1800000000), Time.at(1800000000), path)
    status, out, = tarstore("index", path)
    assert_equal 0, status
    assert_match(/3 members, 2 with a hash/, out)
  end

  def test_index_reports_warnings_and_broken_tars
    builder = TarBuilder.new
    builder.file("a", "x")
    builder.hard_link("b", "missing")
    builder.finish.write(tar_path)
    status, _, err = tarstore("index", tar_path)
    assert_equal 0, status
    assert_match(/hard link target/, err)

    File.binwrite(tar_path("bad.tar"), "not a tar file\n" * 100)
    status, out, = tarstore("index", tar_path("bad.tar"))
    assert_equal 1, status
    assert_match(/^NG     .*bad\.tar: /, out)
    refute File.exist?(tar_path("bad.tar") + ".idx")
  end

  def test_verify
    good = build_sample
    bad  = tar_path("bad.tar")
    File.binwrite(bad, File.binread(good)[0, 700])

    status, out, = tarstore("verify", good)
    assert_equal 0, status
    assert_equal 2, out.lines.size
    # no index: the shape of the tar is checked, its contents are not
    assert_match(/\Aok     .*test\.tar: 3 members, \d+ bytes, contents of 3 not checked \(no hash\)\n\z/,
                 out.lines[0])
    assert_equal "1 ok, 0 NG\n", out.lines[1]

    status, out, = tarstore("index", "--fill-hash", good, bad)
    assert_equal 1, status
    lines = out.lines
    assert_match(/\Aok     .*hash recorded for 3\n\z/, lines[0])
    assert_match(/\ANG     .*bad\.tar\n\z/, lines[1])
    assert_match(/\A {7}.*cut short/, lines[2])
    assert_equal "1 ok, 1 NG\n", lines[-1]
  end

  def test_index_dir_option
    skip "root writes in any directory" if Process.euid == 0
    data  = File.join(@dir, "data")
    cache = File.join(@dir, "cache")
    Dir.mkdir(data)
    path = build_sample(File.join(data, "2021.tar"), index: false)
    File.chmod(0555, data)
    begin
      status, = tarstore("index", "--index-dir", cache, path)
      assert_equal 0, status
      assert File.file?(File.join(cache, TarStore.real_place(path) + ".idx"))
      status, out, err = tarstore("list", "--index-dir", cache, path, "2021/01/02/")
      assert_equal [0, "2021/01/02/0900.jpg\n", ""], [status, out, err]
    ensure
      File.chmod(0755, data)
    end
  end

  # an option is given by its whole name
  def test_an_abbreviated_option_is_refused
    status, _out, err = tarstore("list", "--lon", @dir)
    assert_equal 2, status
    assert_match(/unknown option: --lon \(give the whole name of an option\)/, err)
  end

  # a name with a newline is one line in the report
  def test_a_newline_in_a_name_is_escaped_in_the_report
    directory = File.join(@dir, "a\nb")
    write_file(File.join(directory, "x.txt"), "x")
    status, out, _err = tarstore("pack", directory)
    assert_equal 1, status
    assert_equal 2, out.lines.size
    assert_match(/a\\nb can not be packed/, out)
  end

  # in a store, pack -o names the tar of the directory, not of another one
  def test_pack_output_in_a_store_must_be_the_tar_of_the_directory
    root = make_store
    write_file(File.join(root, "2021/a.txt"), "a")
    status, out, _err = tarstore("pack", "-o", File.join(root, "2022.tar"), File.join(root, "2021"))
    assert_equal 1, status
    assert_match(/would be read as the tar of another directory/, out)
    # the name repack gives its new tar is not for pack
    status, out, = tarstore("pack", "-o", File.join(root, "2021.tar.repack"), File.join(root, "2021"))
    assert_equal 1, status
    assert_match(/the tar of 2021 is 2021\.tar/, out)
    status, = tarstore("pack", "-o", File.join(root, "2021.tar"), File.join(root, "2021"))
    assert_equal 0, status
  end

  # a lock file this user may not write is locked through a read-only handle
  def test_a_read_only_lock_file
    skip "root writes in any directory" if Process.euid == 0
    root = make_store(2)
    write_file(File.join(root, "cam/2021/a.txt"), "a")
    File.binwrite(File.join(root, ".tarstore.lock"), "")
    File.chmod(0444, File.join(root, ".tarstore.lock"))
    File.chmod(0555, root)
    begin
      status, out, = tarstore("pack", File.join(root, "cam/2021"))
      assert_equal 0, status, out
      File.chmod(0755, root)
      File.unlink(File.join(root, ".tarstore.lock"))
      File.chmod(0555, root)
      write_file(File.join(root, "cam/2022/a.txt"), "a")
      status, out, = tarstore("pack", File.join(root, "cam/2022"))
      assert_equal 1, status
      assert_match(/can make \.tarstore\.lock in it once/, out)
    ensure
      File.chmod(0755, root)
    end
  end

  # a directory that can not be listed is said by list and status, and is a failure
  def test_a_directory_that_can_not_be_listed
    skip "root reads any directory" if Process.euid == 0
    root = make_store
    write_file(File.join(root, "2020/a/1"), "x")
    write_file(File.join(root, "2021/b/2"), "y")
    locked = File.join(root, "2021/b")
    File.chmod(0, locked)
    begin
      status, out, err = tarstore("list", root)
      assert_equal 1, status
      assert_match(/2020\/a\/1/, out)
      assert_match(/2021\/b: can not be listed/, err)
      status, _out, err = tarstore("status", root)
      assert_equal 1, status
      assert_match(/2021\/b: can not be listed/, err)
    ensure
      File.chmod(0755, locked)
    end
  end

  # a tar packed without its index is not read by the store: the pack is not done
  def test_pack_without_a_place_for_the_index_is_ng
    directory = File.join(@dir, "2021")
    write_file(File.join(directory, "a.txt"), "a")
    original = TarStore::Index.method(:prepare_somewhere)
    TarStore::Index.define_singleton_method(:prepare_somewhere) { |*_, **_| nil }
    out = StringIO.new
    begin
      status = TarStore::CLI.run(["pack", directory], out: out, err: StringIO.new)
    ensure
      TarStore::Index.define_singleton_method(:prepare_somewhere, original)
    end
    assert_equal 1, status
    assert_match(/\ANG +.*2021: no place to write the index: no tar is made/, out.string)
    refute File.exist?(directory + ".tar")
  end

  def test_reading_a_tar_without_an_index
    path = build_sample(index: false)
    ["list", "cat"].each { |command|
      arguments = ( command == "list" ) ? [path] : [path, "2021/01/02/0900.jpg"]
      status, out, err = tarstore(command, *arguments)
      assert_equal 0, status, command
      refute_empty out, command
      assert_match(/test\.tar has no index: make one with tarstore index \(or give --index-dir, if the indexes are in an index directory\); reading the whole tar/, err, command)
    }
    path = build_sample(File.join(@dir, "2021.tar"), index: false)
    status, out, err = tarstore("unpack", "-n", path)
    assert_equal 0, status
    assert_match(/would write 3 files/, out)
    assert_match(/no index/, err)
    refute File.exist?(path + ".idx")
  end

  def test_usage_errors
    [[], ["bogus"], ["list"], ["list", "a", "b", "c"], ["cat"], ["cat", "a", "b", "c"], ["index"], ["verify"],
     ["list", "--no-such-option", "a"]].each { |argv|
      status, out, err = tarstore(*argv)
      assert_equal [2, ""], [status, out], argv.inspect
      assert_match(/usage: tarstore/, err)
    }
  end

  # an error of the system reads as the others, wherever it is told
  def test_system_errors_are_said_plainly
    error = assert_raises(Errno::ENOENT) { File.open(File.join(@dir, "none")) }
    assert_equal "no such file or directory: #{File.join(@dir, "none")}", TarStore.message_of(error)
    assert_equal TarStore.message_of(error), TarStore.reason_of(error)
    assert_equal "permission denied", TarStore.message_of(Errno::EACCES.new)
    # a directory behind one that this user may not enter is said so, not "not a directory"
    unless Process.euid == 0
      closed = File.join(@dir, "closed")
      FileUtils.mkdir_p(File.join(closed, "st", "2020"))
      File.chmod(0, closed)
      begin
        # said the same way whatever looked first: the directory, tarstore.yml, or a tar
        [["prune"], ["status"], ["snapshot"], ["seal"], ["list"], ["unpack", "-n"]].each { |command|
          target    = ( command[0] == "list" or command[0] == "unpack" ) ? "2020.tar" : "2020"
          arguments = command + [File.join(closed, "st", target)]
          arguments << File.join(@dir, "dest") if command == ["snapshot"]
          out = StringIO.new
          err = StringIO.new
          assert_equal 1, TarStore::CLI.run(arguments, out: out, err: err), command.join(" ")
          assert_match(/permission denied \(this user may not enter #{Regexp.escape(closed)}\)(: \S+)?$/,
                       out.string + err.string, command.join(" "))
        }
      ensure
        File.chmod(0755, closed)
      end
    end
    # a rename names both paths, not as a Ruby pair
    error = assert_raises(Errno::ENOENT) { File.rename(File.join(@dir, "a"), File.join(@dir, "b")) }
    assert_equal "no such file or directory: #{File.join(@dir, "a")} -> #{File.join(@dir, "b")}",
                 TarStore.message_of(error)
    # a file that can not be read is named once
    error = TarStore::TarWriter::ReadError.new("/x/y", Errno::EACCES.new("/x/y"))
    assert_equal "can not read /x/y: permission denied", error.message
  end

  # snapshot says a missing depth as every command does
  def test_snapshot_with_no_depth
    source = File.join(@dir, "source")
    Dir.mkdir(source)
    status, _, err = tarstore("snapshot", source, File.join(@dir, "dest"))
    assert_equal 2, status
    assert_equal "tarstore: the source has no depth: give --depth or write it in tarstore.yml\n", err
  end

  def test_missing_file
    status, _, err = tarstore("list", tar_path("none.tar"))
    assert_equal 1, status
    # said as the other messages are, not as Ruby says it
    assert_equal "tarstore: no such file or directory: #{tar_path("none.tar")}\n", err
  end

  def test_help_and_version
    status, out, = tarstore("--help")
    assert_equal 0, status
    assert_match(/usage: tarstore/, out)
    status, out, = tarstore("--version")
    assert_equal [0, TarStore::VERSION + "\n"], [status, out]
  end

  def test_executable
    path   = build_sample
    script = File.expand_path("../../bin/tarstore", __dir__)
    out    = IO.popen([RbConfig.ruby, script, "cat", path, "2021/数字/１.txt"], &:read)
    assert_equal "one\n", out
    assert $?.success?
  end

  def test_index_writes_nothing_for_a_cut_tar_and_goes_on_after_a_failure
    builder = TarBuilder.new
    builder.file("D/1.txt", "one")
    builder.file("D/2.txt", "two")
    good = builder.finish.write(tar_path("good.tar"))
    cut  = tar_path("cut.tar")
    # cut between the two members: it reads without error, only the end tells
    File.binwrite(cut, File.binread(good)[0, 512 * 2])
    status, out, = tarstore("index", cut)
    assert_equal 1, status
    assert_match(/^NG     .*cut\.tar: no index written/, out)
    refute File.exist?(cut + ".idx")

    status, = tarstore("index", tar_path("missing.tar"), good)
    assert_equal 1, status
    assert File.exist?(good + ".idx")
    status, out, = tarstore("verify", tar_path("missing.tar"), good)
    assert_equal 1, status
    assert_match(/ok   .*good\.tar/, out)
  end


  def test_mount_options
    # 027 and 0027 are the same mask; the mount itself is not reached (no such store)
    ["027", "0027"].each { |mask|
      status, _, err = tarstore("mount", "--umask", mask, File.join(@dir, "none"), @dir)
      assert_equal [1, "tarstore: not a directory: #{File.join(@dir, "none")}\n"], [status, err], mask
    }
    ["00027", "9", "abc"].each { |mask|
      assert_equal 2, tarstore("mount", "--umask", mask, @dir, @dir)[0], mask
    }
    assert_equal 2, tarstore("mount", "--cache", "-1", @dir, @dir)[0]
    assert_equal 2, tarstore("mount", @dir)[0]
    ["-1", "65", "x"].each { |count|
      assert_equal 2, tarstore("mount", "--threads", count, @dir, @dir)[0], count
    }
    status, _, err = tarstore("mount", "--threads", "8", File.join(@dir, "none"), @dir)
    assert_equal [1, "tarstore: not a directory: #{File.join(@dir, "none")}\n"], [status, err]
    assert_equal 2, tarstore("list", "--threads", "8", @dir)[0]
  end

end
