require_relative "../helper"

#
# DirectoryView: one directory as the store shows it, written as one tar.
#
class TestDirectoryView < TarStoreTest

  def setup
    super
    @root = make_store
    @d    = File.join(@root, "D")
    write_file(File.join(@d, "a.txt"), "A-base")
    write_file(File.join(@d, "b.txt"), "B-base")
    write_file(File.join(@d, "sub/c.txt"), "C-base")
    FileUtils.mkdir_p(File.join(@d, "empty"))
    File.chmod(0640, File.join(@d, "a.txt"))
    TarStore.pack(@d)
    FileUtils.rm_rf(@d)
  end

  def member (name, content, mtime = TarBuilder::MTIME + 100)
    opener = proc { |&block| block.call(StringIO.new(content.b)) }
    return TarStore::TarWriter::Member.new(name, :file, 0600, Process.uid, Process.gid, "", "",
                                           mtime, content.bytesize, nil, nil, name, opener)
  end

  # a D.tar.repack of files only, no directory entries: looked in before D.tar
  def late_tar (files)
    tar = File.join(@root, "D.tar.repack")
    TarStore::TarWriter.new(tar).write(files.map { |name, content| member(name, content) })
    return tar
  end

  def tar_directory
    keeper = TarStore::Pruner.new
    return keeper.send(:tar_directory_at, @d) if File.directory?(@d)
    tars = Dir.children(@root).map { |name|
      directory, number = TarStore::Names.parse_tar_name(name)
      ( directory == "D".b ) ? [number, File.join(@root, name)] : nil
    }.compact
    return TarStore::Keeper::TarDirectory.new("D", "D", nil, TarStore::Names.order_tars(tars), ["D"])
  end

  def view
    return TarStore::DirectoryView.new(tar_directory, depth: 1, level: 1)
  end

  # the view written as one tar reads as the store does
  def assert_same_as_the_store (view)
    assert view.ok?, view.problem
    into = File.join(@dir, "out/D.tar")
    FileUtils.mkdir_p(File.dirname(into))
    TarStore::TarWriter.new(into).write(view.members)
    store = TarStore::Store.new(@root)
    names = store.names(prefix: "D/")
    TarStore.open(into) { |archive|
      assert_equal names, archive.names
      names.each { |name|
        assert_equal store.read(name), archive.read(name), name
        assert_equal store.locate(name).mtime, archive.stat(name).mtime, name
      }
    }
    store.close
    return into
  end

  def test_base_tar_alone
    into = assert_same_as_the_store(view)
    listing = `tar tvf #{into}`.lines
    # directory entries, the empty one too, and the mode of the member
    assert listing.any? { |line| line.include?("D/empty/") }
    assert_match(/\A-rw-r-----/, listing.find { |line| line.include?("D/a.txt") })
    assert_equal ["D", "D/a.txt", "D/b.txt", "D/empty", "D/sub", "D/sub/c.txt"],
                 view.members.map(&:name).sort
  end

  def test_the_tar_of_repack_and_loose_files
    late_tar({ "D/a.txt" => "A-late-2", "D/new/d.txt" => "D-late-1" })
    write_file(File.join(@d, "b.txt"), "B-loose")
    write_file(File.join(@d, "sub/e.txt"), "E-loose")
    built = view
    into  = assert_same_as_the_store(built)
    TarStore.open(into) { |archive|
      assert_equal "A-late-2", archive.read("D/a.txt")
      assert_equal "B-loose", archive.read("D/b.txt")
      assert_equal "D-late-1", archive.read("D/new/d.txt")
    }
    # a.txt and b.txt in D.tar: hidden
    assert_equal 2, built.counts.shadowed
    assert_equal :loose, built.shown["D/b.txt".b].source
    assert_equal File.join(@root, "D.tar.repack"), built.shown["D/a.txt".b].source
    # the directory made for D/new, which no tar or loose directory has an entry for
    made = built.members.find { |m| m.name == "D/new" }
    assert_equal [:dir, 0755], [made.kind, made.mode]
  end

  # members the store never shows are left out
  def test_invisible_members
    late_tar({ "D/ok.txt" => "OK", "D/sub/.tarstore.lock" => "x", "D/x.tar" => "not at depth 2",
                  "E/elsewhere.txt" => "outside" })
    built = view
    assert_same_as_the_store(built)
    assert_equal 2, built.counts.invisible
    names = built.members.map(&:name)
    refute_includes names, "D/sub/.tarstore.lock"
    refute_includes names, "E/elsewhere.txt"
  end

  def test_a_file_that_is_a_directory_too
    late_tar({ "D/sub" => "a file where the base tar has a directory" })
    assert_match(/D\/sub is a file, and a directory of D\/sub\/c\.txt/, view.problem)
  end

  def test_a_tar_without_an_index
    late_tar({ "D/a.txt" => "A" })
    File.unlink(File.join(@root, "D.tar.repack.idx"))
    assert_match(/has no index/, view.problem)
  end

  def test_a_change_is_seen
    write_file(File.join(@d, "b.txt"), "B-loose")
    built = view
    assert built.unchanged?
    write_file(File.join(@d, "b.txt"), "B-loose, again", TarBuilder::MTIME + 5)
    refute built.unchanged?
    built = view
    late_tar({ "D/z.txt" => "Z" })
    refute built.unchanged?
  end


  # a pax record "key=value", with its length in front
  def pax_record (key, value)
    body = " #{key}=#{value}\n"
    size = body.bytesize
    size += 1 while ( size.to_s + body ).bytesize > size
    return size.to_s + body
  end

  # owner names from a pax header, one longer than a header holds: written empty, and counted
  def test_owners_from_pax_and_names_too_long
    data = pax_record("uname", "u" * 40) + pax_record("uid", "4242")
    tar  = File.join(@root, "D.tar.repack")
    File.open(tar, "wb") { |file|
      file.write(TarStore::Header.build("PaxHeader", typeflag: "x", size: data.bytesize))
      file.write(data + TarStore::Header.padding(data.bytesize))
      file.write(TarStore::Header.build("D/p.txt", size: 1, mtime: TarBuilder::MTIME, mode: 0600,
                                        uid: 7, uname: "short", gname: "grp"))
      file.write("P" + TarStore::Header.padding(1))
      file.write("\0" * 10240)
    }
    index_tar(tar)
    built = view
    assert built.ok?, built.problem
    p_txt = built.members.find { |m| m.name == "D/p.txt" }
    assert_equal [4242, "".b, "grp".b, 0600], [p_txt.uid, p_txt.uname, p_txt.gname, p_txt.mode]
    assert_equal 1, built.counts.long_owners
    assert_same_as_the_store(built)
  end


  # a tar whose headers can not be walked is named once in the reason
  def test_a_broken_header_names_the_tar_once
    tar   = File.join(@root, "D.tar")
    stat  = File.stat(tar)
    bytes = File.binread(tar)
    # the name of the last header: its checksum no longer agrees
    last  = File.open(tar, "rb") { |file| TarStore::Scanner.scan(file).entries.map(&:offset).max } - 512
    bytes[last, 8] = "garbage!"
    File.chmod(0644, tar)
    File.binwrite(tar, bytes)
    File.utime(stat.atime, stat.mtime, tar)
    found = view
    refute found.ok?
    assert_match(/\Acan not read #{Regexp.escape(tar)}: [a-z]/, found.problem)
    assert_equal 1, found.problem.scan(tar).size, found.problem
  end

end
