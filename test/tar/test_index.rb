require_relative "../helper"

class TestIndex < TarStoreTest

  def entry (name, offset = 512, size = 1)
    return TarStore::Entry.new(name, offset, size, TarBuilder::MTIME, nil)
  end

  def write_index (entries, path = File.join(@dir, "x.tar.idx"))
    TarStore::Index.write(path, entries, 10240, 1700000000)
    return path
  end

  def test_round_trip
    digest  = "ab" * 32
    entries = [entry("b", 2048, 7), entry("a", 512, 3)]
    entries[1].sha256 = digest
    index = TarStore::Index.open(write_index(entries))
    assert_equal [2, 10240, 1700000000, 2],
                 [TarStore::Index::VERSION, index.tar_size, index.tar_mtime, index.count]
    assert_equal ["a", "b"], index.each.map { |found| found.name }
    assert_equal [512, 3, TarBuilder::MTIME, digest], index.find("a").to_a[1..-1]
    assert_nil index.find("b").sha256
    assert_nil index.find("c")
    assert_nil index.find("")
    index.close
  end

  def test_file_is_plain_sorted_text
    path  = write_index([entry("b"), entry("a")])
    lines = File.binread(path).split("\n")
    assert_equal ["#tarstore-index 2", "#tar-size 10240", "#tar-mtime 1700000000",
                  "#directory-bytes 0", "#directories 0", "#entries 2"], lines[0, 6]
    assert_equal "a\t512\t1\t#{TarBuilder::MTIME}\t-", lines[6]
    assert_empty Dir.glob(File.join(@dir, "*.tmp*"))
  end

  def test_names_are_ordered_by_bytes
    names = ["２.txt", "１.txt", "a/b", "a.b", "a", "Z", "あ"]
    index = TarStore::Index.open(write_index(names.map { |name| entry(name) }))
    assert_equal names.sort_by { |name| name.b }, index.each.map { |found| found.name }
    names.each { |name| assert_equal name, index.find(name).name }
    index.close
  end

  # a tar whose time is before 1970 has an index that can be read
  def test_negative_time_of_the_tar
    path = File.join(@dir, "old.idx")
    TarStore::Index.write(path, [entry("a/b")], 10240, -86400)
    TarStore::Index.open(path) { |index|
      assert_equal( -86400, index.tar_mtime )
      assert_equal [["a"], []], index.children("")
    }
  end

  # line_size gives the size of the line format_line makes, escapes included
  def test_line_size
    ["plain", "tab\there", "line\nbreak", "back\\slash", "\\\\t\t\n", "日本語/名前", "\xff\xfe".b].each { |name|
      [nil, "ab" * 32].each { |sha256|
        found = TarStore::Entry.new(name, 1536, 0, -1, sha256)
        assert_equal TarStore::Index.format_line(found).bytesize, TarStore::Index.line_size(found), name.inspect
      }
    }
  end

  def test_names_with_tab_newline_and_backslash
    names = ["tab\there", "line\nbreak", "back\\slash", "\\t", "#comment"]
    index = TarStore::Index.open(write_index(names.map { |name| entry(name) }))
    assert_equal names.sort, index.each.map { |found| found.name }
    names.each { |name| assert_equal name, index.find(name).name }
    index.close
  end

  def test_name_in_another_encoding_is_compared_by_bytes
    index = TarStore::Index.open(write_index([entry("日本語.txt")]))
    refute_nil index.find("日本語.txt".b)
    refute_nil index.find("日本語.txt".dup.force_encoding(Encoding::Shift_JIS))
    index.close
  end

  def test_empty_index
    index = TarStore::Index.open(write_index([]))
    assert_equal 0, index.count
    assert_nil index.find("a")
    assert_empty index.each.to_a
    assert_empty index.each("a").to_a
    index.close
  end

  # large enough that the bisection really runs (well over CHUNK_SIZE)
  def test_bisection_on_a_large_index
    names = []
    (1..12).each { |month|
      (1..28).each { |day|
        (0...24).each { |hour|
          names << format("2021/%02d/%02d/%02d00_名前1番_フォルダー.jpg", month, day, hour)
        }
      }
    }
    entries = names.each_with_index.map { |name, i| entry(name, 512 * ( i + 1 ), i) }
    path    = write_index(entries.shuffle(random: Random.new(1)))
    assert_operator File.size(path), :>, 4 * TarStore::Index::CHUNK_SIZE
    index = TarStore::Index.open(path)

    names.each_with_index { |name, i|
      found = index.find(name)
      assert_equal [name, 512 * ( i + 1 ), i], [found.name, found.offset, found.size]
    }
    assert_nil index.find("2021/00/00/0000.jpg")
    assert_nil index.find("2021/06/15/1200")
    assert_nil index.find("2021/06/15/1200_名前1番_フォルダー.jpg ")
    assert_nil index.find("9999")

    assert_equal names, index.each.map { |found| found.name }
    assert_equal names.select { |name| name.start_with?("2021/06/15/") },
                 index.each("2021/06/15/").map { |found| found.name }
    assert_equal names.select { |name| name.start_with?("2021/12/") },
                 index.each("2021/12/").map { |found| found.name }
    assert_equal names.select { |name| name.start_with?("2021/01/01/00") },
                 index.each("2021/01/01/00").map { |found| found.name }
    assert_empty index.each("2021/13/").to_a
    assert_empty index.each("0").to_a
    assert_empty index.each("3").to_a
    index.close
  end

  def test_memory_index_behaves_the_same
    names  = ["２.txt", "１.txt", "a/b", "a.b", "a/c", "b"]
    memory = TarStore::MemoryIndex.new(names.map { |name| entry(name) })
    index  = TarStore::Index.open(write_index(names.map { |name| entry(name) }))
    assert_equal index.count, memory.count
    assert_equal index.each.map { |found| found.name }, memory.each.map { |found| found.name }
    [nil, "a", "a/", "b", "c", "１"].each { |prefix|
      assert_equal index.each(prefix).map { |found| found.name },
                   memory.each(prefix).map { |found| found.name }
    }
    assert_equal index.find("a/b"), memory.find("a/b")
    assert_nil memory.find("zzz")
    index.close
  end

  def test_broken_header_is_a_format_error
    path = File.join(@dir, "broken.idx")
    File.binwrite(path, "#tarstore-index 1\n#tar-size x\n")
    assert_raises(TarStore::FormatError) { TarStore::Index.open(path) }
    File.binwrite(path, "#tarstore-index 3\n#tar-size 1\n#tar-mtime 1\n#entries 0\n")
    assert_raises(TarStore::FormatError) { TarStore::Index.open(path) }
  end

  # the example of docs/02-store.md: a line per directory at any depth, sorted by parent and name
  def test_table_of_directories
    names = ["a.txt", "img/2014/01.grib2", "img/2014/02.grib2", "img/2015/01.grib2", "img/readme.txt", "x/y/z.txt"]
    path  = write_index(names.each_with_index.map { |name, i| entry(name, 512 + 1536 * i, 1000) })
    head, members = index_parts(File.binread(path))
    assert_equal ["#tarstore-index 2\n", "#tar-size 10240\n", "#tar-mtime 1700000000\n",
                  "#directory-bytes 67\n", "#directories 5\n",
                  "\timg\t28\t161\n", "\tx\t189\t33\n", "img/\t2014\t28\t82\n",
                  "img/\t2015\t110\t41\n", "x/\ty\t189\t33\n", "#entries 6\n"], head
    assert_equal "img/readme.txt\t6656\t1000\t#{TarBuilder::MTIME}\t-\n", members[4]
    TarStore::Index.open(path) { |index|
      assert_equal 5, index.directory_count
      assert_equal [["img", "x"], ["a.txt"]], index.children("").then { |d, f| [d, f.map(&:name)] }
      assert_equal [["2014", "2015"], ["img/readme.txt"]], index.children("img/").then { |d, f| [d, f.map(&:name)] }
      assert_equal [[], ["img/2014/01.grib2", "img/2014/02.grib2"]],
                   index.children("img/2014/").then { |d, f| [d, f.map(&:name)] }
      assert_equal [["y"], []], index.children("x/").then { |d, f| [d, f.map(&:name)] }
      assert_equal [[], []], index.children("nothing/")
      assert_equal [[], []], index.children("img/2014/01.grib2/")
      assert index.directory?("")
      assert index.directory?("x/y/")
      refute index.directory?("x/y/z.txt/")
      refute index.directory?("im/")
    }
  end

  # files and subdirectories mixed in name order, escaped names, odd names; the memory index agrees
  def test_children_where_files_and_subdirectories_mix
    names = ["p/a.txt", "p/a/x", "p/a.b/y", "p/b", "p/a0", "p/tab\tdir/z", "p/new\nline", "p//empty",
             "p/c/d/e/f", "q", "/root", "back\\slash/w"]
    entries = names.map { |name| entry(name) }
    memory  = TarStore::MemoryIndex.new(entries)
    TarStore::Index.open(write_index(entries)) { |index|
      ["", "p/", "p/c/", "p/c/d/", "p//", "/", "back\\slash/", "p/tab\tdir/", "zz/"].each { |prefix|
        found    = index.children(prefix)
        expected = memory.children(prefix)
        assert_equal [expected[0], expected[1].map(&:name)], [found[0], found[1].map(&:name)], prefix.inspect
        assert_equal memory.directory?(prefix), index.directory?(prefix), prefix.inspect
      }
      assert_equal [["", "a", "a.b", "c", "tab\tdir"], ["p/a.txt", "p/a0", "p/b", "p/new\nline"]],
                   index.children("p/").then { |d, f| [d, f.map(&:name)] }
    }
  end

  # an index of the old version is refused, as any other that is not understood
  def test_version_1_is_refused
    path = File.join(@dir, "old.idx")
    File.binwrite(path, "#tarstore-index 1\n#tar-size 10240\n#tar-mtime 1\n#entries 1\na\t512\t1\t1\t-\n")
    error = assert_raises(TarStore::FormatError) { TarStore::Index.open(path) }
    assert_match(/unsupported index version 1/, error.message)
  end

  # the version is looked at first: an old index with fewer header lines says what it is
  def test_version_1_without_members_is_refused_as_version_1
    path = File.join(@dir, "old.idx")
    File.binwrite(path, "#tarstore-index 1\n#tar-size 10240\n#tar-mtime 1\n#entries 0\n")
    error = assert_raises(TarStore::FormatError) { TarStore::Index.open(path) }
    assert_match(/unsupported index version 1/, error.message)
  end

  # ranges of subdirectories that overlap, or go past their directory, are a format error
  def test_table_with_overlapping_ranges
    path = write_index([entry("d/a/1"), entry("d/b/2"), entry("d/c"), entry("e")])
    text = File.binread(path)
    line = text[/^d\/\ta\t\d+\t\d+\n/]
    start, bytes = line.split("\t")[2, 2].map(&:to_i)
    [bytes * 2, bytes * 4].each { |wrong|
      broken = text.sub(line, "d/\ta\t#{start}\t#{wrong}\n")
      broken = broken.sub(/^#directory-bytes (\d+)/) { "#directory-bytes #{$1.to_i + wrong.to_s.bytesize - bytes.to_s.bytesize}" }
      File.binwrite(path, broken)
      TarStore::Index.open(path) { |index|
        assert_raises(TarStore::FormatError) { index.children("d/") }
      }
    }
  end

  # the table is checked against the lines as they are in the file, not as tarstore would write them
  def test_table_of_lines_written_another_way
    path   = write_index([entry("d/a"), entry("d/b")])
    head, members = index_parts(File.binread(path))
    members = members.map { |line| line.sub("\t512\t", "\t0512\t") }
    sizes   = members.map { |line| [line.split("\t")[0].b, line.bytesize] }
    table   = TarStore::Index.directory_table_of(sizes)
    File.binwrite(path, ( head[0, 3] + ["#directory-bytes #{table.join.bytesize}\n", "#directories #{table.size}\n"] +
                          table + [head[-1]] + members ).join)
    TarStore::Index.open(path) { |index|
      assert_equal [[], ["d/a", "d/b"]], index.children("d/").then { |d, f| [d, f.map(&:name)] }
      assert_equal table, index.directory_lines
      assert_equal table, TarStore::Index.directory_table_of(index.each_line_size)
    }
  end

  # a table that points outside the member lines, or into the middle of a line, is a format error
  def test_broken_table_of_directories
    path = write_index([entry("d/a"), entry("d/b"), entry("e")])
    text = File.binread(path)
    { "\td\t0\t999\n" => "invalid directory line", "\td\t3\t5\n" => nil }.each { |line, message|
      broken = text.sub(/^\td\t\d+\t\d+\n/, line)
      broken = broken.sub(/^#directory-bytes \d+/, "#directory-bytes #{line.bytesize}")
      File.binwrite(path, broken)
      TarStore::Index.open(path) { |index|
        error = assert_raises(TarStore::FormatError) { index.children("d/") }
        assert_match(/#{message}/, error.message) if message
      }
    }
    File.binwrite(path, text.sub(/^#directory-bytes \d+/, "#directory-bytes 3"))
    assert_raises(TarStore::FormatError) { TarStore::Index.open(path) }
  end

  def test_candidates
    assert_equal ["/data/a.tar.idx"], TarStore::Index.candidates("/data/a.tar", index_dir: "")
    assert_equal ["/data/a.tar.idx", "/cache/data/a.tar.idx"],
                 TarStore::Index.candidates("/data/a.tar", index_dir: "/cache")
  end

  # what a later tarstore may add: a head key with any value, and fields after the known ones
  def test_later_keys_and_fields_are_passed_over
    directory = File.join(@dir, "D")
    write_file(File.join(directory, "a.txt"), "hello")
    TarStore.pack(directory)
    index  = directory + ".tar.idx"
    stat   = File.stat(directory + ".tar")
    digest = Digest::SHA256.hexdigest("hello")
    member = "D/a.txt\t1024\t5\t#{File.open(index) { |file| file.read[/^D\/a\.txt\t\d+\t\d+\t(\d+)/, 1] }}\t#{digest}\tlater\n"
    table  = "\tD\t0\t#{member.bytesize}\tlater\n"
    File.binwrite(index, "#tarstore-index 2\n#made-by tarstore 9 (a later one)\n#tar-size #{stat.size}\n" +
                         "#tar-mtime #{stat.mtime.to_i}\n#directory-bytes #{table.bytesize}\n#directories 1\n" +
                         table + "#entries 1\n" + member)
    TarStore.open(directory + ".tar") { |archive|
      refute archive.scanned?
      assert_equal "hello", archive.read("D/a.txt")
      assert_equal [["D"], []], archive.children("")
    }
    result = TarStore.verify(directory + ".tar")
    assert result.ok?, result.problems.inspect
  end

  # a sha256 field is 64 lower-case hex digits, or "-"
  def test_a_wrong_sha256_field_is_refused
    ["", "abc", "A" * 64, "g" * 64].each { |field|
      assert_raises(TarStore::FormatError) { TarStore::Index.parse_line("a\t0\t1\t2\t#{field}") }
    }
    assert_nil TarStore::Index.parse_line("a\t0\t1\t2\t-").sha256
  end

  # the message for a tar without an index names --index-dir only when no index directory was given
  def test_the_text_for_a_tar_without_an_index
    tar  = File.join(@dir, "x.tar")
    hint = /\(or give --index-dir, if the indexes are in an index directory\)\z/
    [nil, ""].each { |none|
      text = TarStore::Index.no_index_text(tar, index_dir: none)
      assert text.start_with?("#{tar} has no index: make one with tarstore index ("), text
      assert_match(hint, text)
    }
    assert_match(hint, TarStore::Index.no_index_text(tar))
    cache = File.join(@dir, "indexes")
    Dir.mkdir(cache)
    assert_equal "#{tar} has no index: make one with tarstore index", TarStore::Index.no_index_text(tar, index_dir: cache)
  end

end
