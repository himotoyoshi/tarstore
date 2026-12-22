require_relative "../helper"

class TestScanner < TarStoreTest

  def entries_of (builder)
    result = scan(builder.write(tar_path))
    table  = {}
    result.entries.each { |entry| table[entry.name] = entry }
    return table, result.warnings
  end

  def test_plain_files
    builder = TarBuilder.new
    first   = builder.file("2021/a.txt", "hello")
    second  = builder.file("2021/b.txt", "x" * 600)
    table, warnings = entries_of(builder.finish)
    assert_equal ["2021/a.txt", "2021/b.txt"], table.keys.sort
    assert_equal [first, 5], [table["2021/a.txt"].offset, table["2021/a.txt"].size]
    assert_equal [second, 600], [table["2021/b.txt"].offset, table["2021/b.txt"].size]
    assert_equal TarBuilder::MTIME, table["2021/a.txt"].mtime
    assert_empty warnings
  end

  def test_empty_file_and_empty_archive
    builder = TarBuilder.new
    builder.file("empty", "")
    table, = entries_of(builder.finish)
    assert_equal 0, table["empty"].size

    File.binwrite(tar_path("zero.tar"), "")
    result = scan(tar_path("zero.tar"))
    assert_empty result.entries
    assert_empty result.warnings
  end

  def test_name_of_exactly_100_bytes
    name    = "d" * 94 + "/b.txt"
    builder = TarBuilder.new
    builder.file(name, "x")
    table, = entries_of(builder.finish)
    assert_equal 100, name.bytesize
    assert table.key?(name)
  end

  def test_gnu_long_name
    name    = "名前1番/フォルダー/" + "あ" * 60 + "/0900.jpg"
    builder = TarBuilder.new
    builder.long_name(name)
    offset = builder.file(name.b[0, 100], "jpeg")
    table, = entries_of(builder.finish)
    assert_equal [name], table.keys
    assert_equal offset, table[name].offset
    assert_equal Encoding::UTF_8, table[name].name.encoding
  end

  def test_pax_path_size_and_mtime
    builder = TarBuilder.new
    builder.pax("path" => "日本語/pax.txt", "size" => 7, "mtime" => "1700000000.75")
    offset = builder.member("short", "1234567", magic: :posix, size_field: "0" * 11 + "\0")
    builder.file("after", "z")
    table, = entries_of(builder.finish)
    assert_equal ["after", "日本語/pax.txt"], table.keys.sort
    entry = table["日本語/pax.txt"]
    assert_equal [offset, 7, 1700000000], [entry.offset, entry.size, entry.mtime]
  end

  def test_pax_wins_over_gnu_long_name
    builder = TarBuilder.new
    builder.long_name("from-gnu")
    builder.pax("path" => "from-pax")
    builder.file("from-header", "x")
    table, = entries_of(builder.finish)
    assert_equal ["from-pax"], table.keys
  end

  def test_posix_prefix_is_joined
    builder = TarBuilder.new
    builder.file("2021/0900.jpg", "x", magic: :posix, prefix: "camera/long")
    table, = entries_of(builder.finish)
    assert_equal ["camera/long/2021/0900.jpg"], table.keys
  end

  def test_gnu_prefix_area_is_not_a_name
    # old GNU headers keep atime and ctime where POSIX keeps the prefix
    builder = TarBuilder.new
    builder.file("2021/0900.jpg", "x", magic: :gnu, prefix: "14731321654\0" + "14731321654\0")
    table, = entries_of(builder.finish)
    assert_equal ["2021/0900.jpg"], table.keys
  end

  def test_base_256_size
    field = [0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5].pack("C*")
    assert_equal 5, TarStore::Header.parse_number(field, 0)
    huge = [0x80, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0].pack("C*")
    assert_equal 2 << 32, TarStore::Header.parse_number(huge, 0)

    builder = TarBuilder.new
    offset  = builder.member("big", "12345", size_field: field)
    table, = entries_of(builder.finish)
    assert_equal [offset, 5], [table["big"].offset, table["big"].size]
  end

  def test_size_beyond_the_file_is_truncation
    # an 8GB member whose content is not there
    huge    = [0x80, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0].pack("C*")
    builder = TarBuilder.new
    builder.raw(builder.header("big", size_field: huge))
    builder.write(tar_path)
    assert_raises(TarStore::TruncatedError) { scan(tar_path) }
  end

  def test_full_width_digits_are_distinct
    builder = TarBuilder.new
    builder.file("１.txt", "one")
    builder.file("２.txt", "two")
    table, = entries_of(builder.finish)
    assert_equal 2, table.size
    refute_equal table["１.txt"].offset, table["２.txt"].offset
  end

  def test_leading_dot_slash_is_dropped
    builder = TarBuilder.new
    builder.member("./", "", typeflag: "5")
    builder.file("./a/b.txt", "x")
    builder.file("././c.txt", "y")
    table, = entries_of(builder.finish)
    assert_equal ["a/b.txt", "c.txt"], table.keys.sort
  end

  def test_later_member_of_the_same_name_wins
    builder = TarBuilder.new
    builder.file("a.txt", "old")
    second = builder.file("a.txt", "newer")
    table, = entries_of(builder.finish)
    assert_equal [second, 5], [table["a.txt"].offset, table["a.txt"].size]
  end

  def test_hard_link_points_at_the_target
    builder = TarBuilder.new
    offset  = builder.file("a.jpg", "jpeg")
    builder.hard_link("b.jpg", "a.jpg", mtime: 1700000000)
    table, warnings = entries_of(builder.finish)
    assert_equal [offset, 4, 1700000000],
                 [table["b.jpg"].offset, table["b.jpg"].size, table["b.jpg"].mtime]
    assert_empty warnings
  end

  def test_hard_link_with_long_names
    target  = "t" * 150
    builder = TarBuilder.new
    builder.long_name(target)
    offset = builder.file(target[0, 100], "data")
    builder.long_link(target)
    builder.hard_link("link", target[0, 100])
    table, = entries_of(builder.finish)
    assert_equal offset, table["link"].offset
  end

  # tar -cPf keeps the leading "/" in the name and in the target: both lose it, as tar xf does
  def test_hard_link_to_an_absolute_name
    builder = TarBuilder.new
    offset  = builder.file("/abs/a.jpg", "jpeg")
    builder.hard_link("/abs/b.jpg", "/abs/a.jpg")
    table, warnings = entries_of(builder.finish)
    assert_equal offset, table["abs/b.jpg"].offset
    assert_equal 2, warnings.size
    assert(warnings.all? { |warning| warning.start_with?("leading / removed") }, warnings.inspect)
  end

  def test_dangling_hard_link_is_reported
    builder = TarBuilder.new
    builder.hard_link("b.jpg", "missing.jpg")
    table, warnings = entries_of(builder.finish)
    assert_empty table
    assert_equal 1, warnings.size
    assert_match(/hard link target/, warnings[0])
  end

  def test_links_directories_and_sparse_files_are_skipped
    builder = TarBuilder.new
    builder.member("dir/", "", typeflag: "5")
    builder.member("sym", "", typeflag: "2", linkname: "dir/a")
    builder.member("sparse", "abc", typeflag: "S")
    builder.member("dump", "abc", typeflag: "D")
    builder.file("dir/a", "x")
    table, warnings = entries_of(builder.finish)
    assert_equal ["dir/a"], table.keys
    assert_equal 3, warnings.size
    assert_equal "1 member that is not a file (a symbolic link, a device or a fifo) not shown: sym", warnings[-1]
  end

  def test_padding_after_the_end_marker_is_ignored
    builder = TarBuilder.new
    builder.file("a", "x")
    builder.finish
    builder.raw("\0" * 8192)
    table, warnings = entries_of(builder)
    assert_equal ["a"], table.keys
    assert_empty warnings
  end

  def test_missing_end_marker_is_reported
    builder = TarBuilder.new
    builder.file("a", "x")
    table, warnings = entries_of(builder)
    assert_equal ["a"], table.keys
    assert_equal [TarStore::Scanner::NO_END_MARKER], warnings
  end

  def test_truncated_in_content
    builder = TarBuilder.new
    builder.file("a", "x" * 2000)
    File.binwrite(tar_path, builder.bytes[0, 1000])
    error = assert_raises(TarStore::TruncatedError) { scan(tar_path) }
    assert_equal "#{tar_path}: member at offset 0 is cut short", error.message
  end

  def test_truncated_in_header
    builder = TarBuilder.new
    builder.file("a", "x")
    builder.file("b", "y")
    File.binwrite(tar_path, builder.bytes[0, 1024 + 100])
    assert_raises(TarStore::TruncatedError) { scan(tar_path) }
  end

  def test_broken_checksum
    builder = TarBuilder.new
    builder.file("a", "x")
    bytes = builder.finish.bytes.dup
    bytes[0] = "b"
    File.binwrite(tar_path, bytes)
    error = assert_raises(TarStore::FormatError) { scan(tar_path) }
    # the tar is named first: the error may reach a user far from the scan
    assert_equal "#{tar_path}: header checksum mismatch at offset 0", error.message
  end

  def test_not_a_tar_file
    File.binwrite(tar_path, "this is not a tar file\n" * 100)
    assert_raises(TarStore::FormatError) { scan(tar_path) }
  end

  def test_invalid_pax_header
    builder = TarBuilder.new
    builder.member("PaxHeader", "garbage without a length\n", typeflag: "x")
    builder.file("a", "x")
    builder.finish.write(tar_path)
    assert_raises(TarStore::FormatError) { scan(tar_path) }
  end

end
