require_relative "../helper"

class TestArchive < TarStoreTest

  # a sample tar, with its index beside it unless index: false
  def build_sample (path = tar_path, index: true)
    builder = TarBuilder.new
    builder.file("2021/01/02/0910.jpg", "jpeg 0910")
    builder.file("2021/01/02/0900.jpg", "jpeg 0900")
    builder.file("2021/01/03/0900.jpg", "jpeg 0103")
    builder.file("2021/01/02/obs.csv", "time,value\n0900,1.5\n0910,2.5")
    builder.file("2021/01/02/empty", "")
    builder.finish.write(path)
    index_tar(path) if index
    return path
  end

  def test_read_by_name
    TarStore.open(build_sample) { |archive|
      assert_equal 5, archive.count
      assert_equal "jpeg 0900", archive.read("2021/01/02/0900.jpg")
      assert_equal Encoding::BINARY, archive.read("2021/01/02/0900.jpg").encoding
      assert_equal "", archive.read("2021/01/02/empty")
      assert archive.include?("2021/01/03/0900.jpg")
      refute archive.include?("2021/01/03/")
      assert_equal 9, archive.stat("2021/01/02/0910.jpg").size
      assert_nil archive.stat("nothing")
      assert_raises(TarStore::NotFound) { archive.read("nothing") }
    }
  end

  def test_names_and_prefix
    TarStore.open(build_sample) { |archive|
      assert_equal ["2021/01/02/0900.jpg", "2021/01/02/0910.jpg", "2021/01/02/empty",
                    "2021/01/02/obs.csv", "2021/01/03/0900.jpg"], archive.names
      assert_equal ["2021/01/03/0900.jpg"], archive.names(prefix: "2021/01/03/")
      assert_empty archive.names(prefix: "2022/")
    }
  end

  def test_each_reads_in_tar_order
    TarStore.open(build_sample) { |archive|
      seen = []
      archive.each(prefix: "2021/01/02/09") { |entry, data| seen << [entry.name, data] }
      assert_equal [["2021/01/02/0910.jpg", "jpeg 0910"], ["2021/01/02/0900.jpg", "jpeg 0900"]], seen
      assert_equal 5, archive.each.to_a.size
    }
  end

  def test_open_as_io
    TarStore.open(build_sample) { |archive|
      lines = archive.open("2021/01/02/obs.csv") { |io| io.each_line.to_a }
      assert_equal ["time,value\n", "0900,1.5\n", "0910,2.5"], lines

      io = archive.open("2021/01/02/obs.csv")
      assert_equal 28, io.size
      assert_equal "time", io.read(4)
      assert_equal 4, io.pos
      assert_equal ",value\n", io.gets
      assert_equal "0900,1.5\n0910,2.5", io.read
      assert io.eof?
      assert_nil io.read(1)
      assert_equal "", io.read
      assert_nil io.gets
      io.rewind
      assert_equal "time,value\n", io.gets

      assert_nil archive.open("2021/01/02/empty") { |empty| empty.gets }
    }
  end

  def test_io_on_a_large_member
    content = (1..30000).map { |i| "line #{i}\n" }.join
    builder = TarBuilder.new
    builder.file("before", "x" * 700)
    builder.file("big.txt", content)
    builder.file("after", "y" * 700)
    builder.finish.write(tar_path)
    TarStore.open(tar_path, scan: true) { |archive|
      assert_operator content.bytesize, :>, 3 * TarStore::EntryIO::CHUNK_SIZE
      assert_equal content, archive.read("big.txt")
      assert_equal content.lines, archive.open("big.txt") { |io| io.each_line.to_a }
      archive.open("big.txt") { |io|
        pieces = []
        while piece = io.read(50000)
          pieces << piece
        end
        assert_equal content, pieces.join
      }
    }
  end

  def test_index_beside_the_tar_is_used
    path = build_sample
    # poison the index and see it used: the tar is not scanned
    text = File.binread(path + ".idx").sub("2021/01/03/0900.jpg", "2021/01/03/renamed.jpg")
    File.binwrite(path + ".idx", text)
    TarStore.open(path) { |archive|
      refute archive.scanned?
      assert archive.include?("2021/01/03/renamed.jpg")
      assert_equal "jpeg 0103", archive.read("2021/01/03/renamed.jpg")
    }
  end

  def test_no_index_is_an_error_and_nothing_is_written
    path = build_sample(index: false)
    error = assert_raises(TarStore::NoIndexError) { TarStore.open(path) }
    assert_match(/tarstore index/, error.message)
    refute File.exist?(path + ".idx")
  end

  def test_scan_reads_without_an_index_and_writes_nothing
    path = build_sample(index: false)
    cache = File.join(@dir, "cache")
    TarStore.open(path, index_dir: cache, scan: true) { |archive|
      assert archive.scanned?
      assert_equal 5, archive.count
      assert_equal "jpeg 0900", archive.read("2021/01/02/0900.jpg")
      assert_equal ["2021/01/03/0900.jpg"], archive.names(prefix: "2021/01/03/")
    }
    assert_equal [path], Dir.glob(File.join(@dir, "**", "*")).select { |name| File.file?(name) }
  end

  def test_stale_index_counts_as_none
    path = build_sample
    builder = TarBuilder.new
    builder.file("only.txt", "replaced")
    builder.finish.write(path)
    File.utime(Time.at(1800000000), Time.at(1800000000), path)
    old = File.binread(path + ".idx")

    assert_raises(TarStore::NoIndexError) { TarStore.open(path) }
    TarStore.open(path, scan: true) { |archive|
      assert_equal ["only.txt"], archive.names
      assert_equal "replaced", archive.read("only.txt")
    }
    assert_equal old, File.binread(path + ".idx")
  end

  def test_broken_index_counts_as_none
    path = build_sample
    File.binwrite(path + ".idx", "garbage\n")
    assert_raises(TarStore::NoIndexError) { TarStore.open(path) }
    TarStore.open(path, scan: true) { |archive| assert_equal 5, archive.count }
    assert_equal "garbage\n", File.binread(path + ".idx")
  end

  def test_index_in_the_index_directory
    skip "root writes in any directory" if Process.euid == 0
    data  = File.join(@dir, "data")
    cache = File.join(@dir, "cache")
    Dir.mkdir(data)
    path = build_sample(File.join(data, "2021.tar"), index: false)
    File.chmod(0555, data)
    index_tar(path, cache)
    begin
      refute File.exist?(path + ".idx")
      assert File.file?(File.join(cache, TarStore.real_place(path) + ".idx"))
      TarStore.open(path, index_dir: cache) { |archive|
        refute archive.scanned?
        assert_equal "jpeg 0900", archive.read("2021/01/02/0900.jpg")
      }
      assert_raises(TarStore::NoIndexError) { TarStore.open(path) }
    ensure
      File.chmod(0755, data)
    end
  end

  def test_warnings_are_available_after_reopening
    builder = TarBuilder.new
    builder.file("a", "x")
    builder.hard_link("b", "missing")
    builder.finish.write(tar_path)
    TarStore.open(tar_path, scan: true) { |archive| assert_equal 1, archive.warnings.size }
    index_tar(tar_path)
    TarStore.open(tar_path) { |archive| assert_equal 1, archive.warnings.size }
  end

  def test_empty_archive
    File.binwrite(tar_path, "")
    TarStore.open(tar_path, scan: true) { |archive|
      assert_equal 0, archive.count
      assert_empty archive.names
    }
  end

  def test_truncated_archive_leaves_no_index
    builder = TarBuilder.new
    builder.file("a", "x" * 2000)
    File.binwrite(tar_path, builder.bytes[0, 1000])
    assert_raises(TarStore::TruncatedError) { TarStore.open(tar_path, scan: true) }
    refute File.exist?(tar_path + ".idx")
  end

  def test_close
    archive = TarStore.open(build_sample)
    refute archive.closed?
    archive.close
    assert archive.closed?
    archive.close
  end


  # one level of the tree, read through the whole list of names
  def children_by_reading_all (archive, prefix)
    dirs  = []
    files = []
    archive.entries(prefix: prefix).each { |entry|
      rest  = entry.name.b[prefix.b.bytesize..-1]
      slash = rest.index("/")
      if slash.nil?
        files << entry.name
      else
        name = TarStore.name_text(rest[0, slash])
        dirs << name unless dirs.last == name
      end
    }
    return dirs.sort_by { |name| name.b }, files
  end

  # the table of directories gives the same names as reading all of them,
  # with an index in a file and with one in memory, names with escaped bytes included
  def test_children_by_the_table_of_directories
    builder = TarBuilder.new
    names   = []
    { "big" => 400, "big0" => 1, "big.txt" => 0, "one" => 1, "tab\tdir" => 300,
      "a\x01" => 2, "a" => 200, "zz" => 3 }.each { |dir, count|
      dir = dir.gsub("\\t", "\t").gsub("\\x01", "\x01")
      if count == 0
        names << dir
      else
        count.times { |i| names << format("%s/%05d\nx.dat", dir, i) }
        names << "#{dir}/sub/deeper.dat"
      end
    }
    names.each { |name| builder.file(name, "x") }
    path = builder.finish.write(tar_path)
    index_tar(path)
    [false, true].each { |memory|
      FileUtils.rm_f(path + ".idx") if memory
      TarStore.open(path, scan: memory) { |archive|
        assert_equal memory, archive.scanned?
        ["", "big/", "tab\tdir/", "a\x01/"].each { |prefix|
          dirs, files = archive.children(prefix)
          assert_equal children_by_reading_all(archive, prefix), [dirs, files.map(&:name)], prefix.inspect
        }
        dirs, files = archive.children("")
        assert_equal ["a", "a\x01", "big", "big0", "one", "tab\tdir", "zz"], dirs.sort
        assert_equal ["big.txt"], files.map(&:name)
        assert_equal 400, archive.children("big/")[1].size
      }
    }
  end

end
