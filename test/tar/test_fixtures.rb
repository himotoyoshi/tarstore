require_relative "../helper"

#
# Archives written by other tools, each with an index computed without
# tarstore (see fixtures/make_fixtures.py).
#
class TestFixtures < TarStoreTest

  ARCHIVES  = ["gtar-gnu.tar", "gtar-pax.tar", "gtar-oldgnu.tar",
               "bsdtar-pax.tar", "bsdtar-gnutar.tar", "bsdtar-ustar.tar",
               "python-gnu.tar", "python-gnu-bytes.tar"]
  VERY_LONG = "名前1番_フォルダー_" + "あ" * 30 + "/" + "い" * 40 + "/" + "う" * 40 + "/x.txt"

  # the index file without the line that depends on where the tar was copied
  def comparable (text)
    lines = text.split("\n", -1)
    lines.delete_at(2)
    return lines.join("\n")
  end

  # name => [size, sha256]
  def contents_of (name)
    table = {}
    TarStore.open(fixture_copy(name), scan: true) { |archive|
      archive.each { |entry, data| table[entry.name] = [entry.size, Digest::SHA256.hexdigest(data)] }
    }
    return table
  end

  ARCHIVES.each { |name|
    define_method("test_index_of_#{name.tr("-.", "__")}") {
      path     = fixture_copy(name)
      expected = File.binread(File.join(FIXTURES, name + ".idx.expected"))
      entries  = nil
      TarStore.open(path, scan: true) { |archive|
        # the fixtures but python-gnu-bytes have the symbolic link 2021/latest.jpg
        expected_warnings = ( name.include?("bytes") ) ? [] :
          ["1 member that is not a file (a symbolic link, a device or a fifo) not shown: 2021/latest.jpg"]
        assert_equal expected_warnings, archive.warnings
        entries = archive.entries
        entries.each { |entry| entry.sha256 = Digest::SHA256.hexdigest(archive.read(entry.name)) }
      }
      rebuilt = File.join(@dir, "rebuilt.idx")
      TarStore::Index.write(rebuilt, entries, File.size(path), 0)
      assert_equal comparable(expected), comparable(File.binread(rebuilt))
    }
  }

  def test_every_format_gives_the_same_contents
    pax = contents_of("bsdtar-pax.tar")
    assert_equal 10, pax.size
    assert pax.key?(VERY_LONG)
    assert_equal pax, contents_of("bsdtar-gnutar.tar")
    assert_equal pax, contents_of("python-gnu.tar")
    assert_equal pax, contents_of("gtar-gnu.tar")
    assert_equal pax, contents_of("gtar-pax.tar")
    assert_equal pax, contents_of("gtar-oldgnu.tar")
    short = pax.reject { |name, _| name == VERY_LONG }
    assert_equal short, contents_of("bsdtar-ustar.tar")
  end

  # the output of "tar tvf" of GNU tar, as kept beside the tars made so far
  def test_tar_list_of_gnu_tar
    path = fixture_copy("gtar-gnu.tar")
    FileUtils.cp(File.join(FIXTURES, "gtar-gnu.tar.list"), path + ".list")
    result = TarStore.verify(path)
    assert result.ok?, result.problems.inspect
    assert_empty result.notes.grep(/only the count/)

    # one file less in the list is noticed
    lines = File.binread(path + ".list").lines
    File.binwrite(path + ".list", lines.reject { |line| line.include?("obs.csv") }.join)
    refute TarStore.verify(path).ok?
  end

  # GNU tar writes the hard link the other way round: the copy comes first in name order
  def test_hard_link_written_by_gnu_tar
    ["gtar-gnu.tar", "gtar-pax.tar", "gtar-oldgnu.tar"].each { |name|
      TarStore.open(fixture_copy(name), scan: true) { |archive|
        one = archive.stat("2021/01/02/0900.jpg")
        two = archive.stat("2021/01/02/0900-copy.jpg")
        assert_equal [one.offset, one.size], [two.offset, two.size], name
        assert_equal "\xff\xd8 jpeg 0900\n".b, archive.read("2021/01/02/0900.jpg"), name
      }
      result = TarStore.unpack(fixture_copy(name), into: Dir.mktmpdir("unpack", @dir), scan: true)
      assert result.ok?, name
      assert_equal 1, result.links, name
    }
  end

  def test_hard_link_and_full_width_names
    TarStore.open(fixture_copy("bsdtar-pax.tar"), scan: true) { |archive|
      assert_equal archive.read("2021/01/02/0900.jpg"), archive.read("2021/01/02/0900-copy.jpg")
      assert_equal "full-width one\n", archive.read("2021/数字/１.txt")
      assert_equal "full-width two\n", archive.read("2021/数字/２.txt")
      refute archive.include?("2021/latest.jpg")
      assert_equal "", archive.read("2021/01/02/empty.dat")
      assert_equal ["2021/数字/１.txt", "2021/数字/２.txt"], archive.names(prefix: "2021/数字/")
    }
  end

end
