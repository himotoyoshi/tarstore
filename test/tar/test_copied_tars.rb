require_relative "../helper"
require "stringio"

#
# A tar copied without its time keeps its index: the index
# still fits when the headers in the tar agree with it, and the commands
# that write indexes keep its sha256 values.
#
class TestCopiedTars < TarStoreTest

  COPIED = Time.at(1800000000)

  def setup
    super
    TarStore::Index.forget_fits
  end

  # the tar takes another time, as a copy that does not keep it would
  def copy_without_time (path)
    File.utime(COPIED, COPIED, path)
    return path
  end

  # a tar of count files with names of one length, indexed beside it
  def build_days (path, count, mtime: TarBuilder::MTIME, fill: "x")
    builder = TarBuilder.new
    count.times { |i| builder.file(format("2021/01/%02d/0900.jpg", i + 1), fill * ( 100 + i ), mtime: mtime) }
    builder.finish.write(path)
    index_tar(path)
    return path
  end

  def test_every_fixture_agrees_with_its_headers
    Dir.glob(File.join(FIXTURES, "*.tar")).sort.each { |fixture|
      File.open(fixture, "rb") { |file|
        entries = TarStore::Scanner.scan(file).entries
        written = File.join(@dir, File.basename(fixture) + ".idx")
        TarStore::Index.write(written, entries.sort_by { |entry| entry.name.b }, file.size, 0)
        TarStore::Index.open(written) { |index|
          entries.each { |entry|
            assert TarStore::Index.header_agrees?(file, entry, index: index), "#{File.basename(fixture)}: #{entry.name}"
          }
        }
      }
    }
  end

  # a tar of the same shape and times, but other names: the names tell
  def test_another_tar_with_other_names_does_not_fit
    path  = build_days(tar_path, 20)
    index = File.binread(path + ".idx")
    builder = TarBuilder.new
    20.times { |i| builder.file(format("2021/02/%02d/0900.jpg", i + 1), "x" * ( 100 + i )) }
    builder.finish.write(path)
    File.binwrite(path + ".idx", index)
    copy_without_time(path)
    assert_raises(TarStore::NoIndexError) { TarStore.open(path) }
  end

  def test_a_copied_tar_is_read_through_its_index
    path     = build_days(tar_path, 20)
    original = File.mtime(path)
    copy_without_time(path)
    TarStore.open(path) { |archive|
      assert archive.retimed?
      refute archive.scanned?
      assert_equal "x" * 105, archive.read("2021/01/06/0900.jpg")
    }
    File.utime(original, original, path)
    TarStore.open(path) { |archive| refute archive.retimed? }
  end

  # the time in the header is rounded (as Python writes it); the index
  # has the pax time cut down to the second
  def test_pax_times_and_sizes_are_read_before_the_header
    builder = TarBuilder.new
    builder.pax("mtime" => "1609426800.7")
    builder.file("a.jpg", "rounded up", mtime: 1609426801)
    builder.pax("mtime" => "-100.5")
    builder.file("b.jpg", "before 1970", mtime: 0)
    builder.pax("size" => "9")
    builder.file("c.jpg", "pax sized", size_field: "00000000000\0")
    builder.pax("path" => "d/" + "long" * 60, "mtime" => "1609426800.25")
    builder.file("d/short", "long name", mtime: 1609426800)
    path = builder.finish.write(tar_path)
    File.open(path, "rb") { |file|
      entries = TarStore::Scanner.scan(file).entries
      assert_equal [1609426800, -101, TarBuilder::MTIME, 1609426800], entries.map { |entry| entry.mtime }
      entries.each { |entry| assert TarStore::Index.header_agrees?(file, entry), entry.name }
    }
    index_tar(path)
    copy_without_time(path)
    TarStore.open(path) { |archive|
      assert archive.retimed?
      assert_equal "pax sized", archive.read("c.jpg")
    }
  end

  # a tar of the same shape made on another day: the times tell
  def test_another_tar_of_the_same_size_does_not_fit
    path = build_days(tar_path, 20)
    index = File.binread(path + ".idx")
    build_days(path, 20, mtime: TarBuilder::MTIME + 86400)
    File.binwrite(path + ".idx", index)
    copy_without_time(path)
    assert_raises(TarStore::NoIndexError) { TarStore.open(path) }
    root = File.join(@dir, "root")
    FileUtils.mkdir_p(File.join(root, "cam"))
    FileUtils.mv(path, File.join(root, "cam", "2021.tar"))
    FileUtils.mv(path + ".idx", File.join(root, "cam", "2021.tar.idx"))
    store = TarStore::Store.new(root)
    assert_equal [true], store.children("cam").files.map { |file| file.unindexed }
    store.close
  end

  # an index without a line says nothing about the tar
  def test_an_empty_index_fits_only_by_its_time
    builder = TarBuilder.new
    builder.member("2021/", "", typeflag: "5")
    path = builder.finish.write(tar_path)
    index_tar(path)
    TarStore.open(path) { |archive| assert_equal 0, archive.count }
    copy_without_time(path)
    assert_raises(TarStore::NoIndexError) { TarStore.open(path) }
  end

  # a member the sample did not look at is checked when it is read
  def test_a_member_read_through_a_copied_index_is_checked
    path  = build_days(tar_path, 30)
    index = TarStore::Index.open(path + ".idx")
    seen  = index.sample(TarStore::Index::SAMPLES).map { |entry| entry.name }
    index.close
    name  = format("2021/01/%02d/0900.jpg", ( 1..30 ).find { |i| not seen.include?(format("2021/01/%02d/0900.jpg", i)) })
    text  = File.binread(path + ".idx")
    line  = text[/^#{Regexp.escape(name)}\t.*\n/]
    fields = line.split("\t")
    fields[2] = ( fields[2].to_i + 1 ).to_s
    File.binwrite(path + ".idx", text.sub(line, fields.join("\t")))
    copy_without_time(path)
    TarStore.open(path) { |archive|
      assert archive.retimed?
      assert_raises(TarStore::IndexMismatchError) { archive.read(name) }
      assert_raises(TarStore::IndexMismatchError) { archive.stat(name) }
      assert_equal "x" * 100, archive.read("2021/01/01/0900.jpg")
    }
  end

  def test_a_verdict_is_remembered_until_a_file_changes
    path = copy_without_time(build_days(tar_path, 5))
    TarStore.open(path) { |archive| assert archive.retimed? }
    # a remembered verdict needs no reading of the tar
    File.chmod(0, path)
    begin
      index = TarStore::Index.open(path + ".idx")
      assert index.fits_tar_at?(path, File.stat(path))
      index.close
    ensure
      File.chmod(0644, path)
    end
    # a new index is looked at anew
    File.binwrite(path + ".idx", File.binread(path + ".idx").sub(/^2021\/01\/03\/0900\.jpg\t\d+/) { |head| head.sub(/\d+\z/) { |offset| ( offset.to_i + 512 ).to_s } })
    assert_raises(TarStore::NoIndexError) { TarStore.open(path) }
  end

  def test_index_keeps_sha256_of_a_copied_tar_and_takes_its_time
    path = build_days(tar_path, 3)
    assert TarStore::Index.fill_hash(path).ok?
    copy_without_time(path)
    status, out, err = tarstore("index", path)
    assert_equal [0, ""], [status, err]
    assert_equal "ok     #{path}: 3 members, 3 with a hash, in #{path}.idx\n1 ok, 0 NG\n", out
    assert_includes File.binread(path + ".idx"), "#tar-mtime #{COPIED.to_i}\n"
    TarStore.open(path) { |archive| refute archive.retimed? }
  end

  def test_verify_notes_a_copied_tar_and_fill_gives_the_index_its_time
    path = build_days(tar_path, 3)
    TarStore::Index.fill_hash(path)
    copy_without_time(path)
    result = TarStore.verify(path)
    assert result.ok?
    assert_equal 1, result.notes.grep(/another time for the tar/).size
    result = TarStore::Index.fill_hash(path)
    assert result.ok?
    # done, so not advised: said as done instead
    assert_equal ["index given the time of the tar: #{path}.idx"], result.notes
    assert_includes File.binread(path + ".idx"), "#tar-mtime #{COPIED.to_i}\n"
    assert_empty TarStore.verify(path).notes
  end

  def test_status_tells_of_copied_tars
    root = build_store
    copy_without_time(File.join(root, "cam", "2021.tar.repack"))
    status, out, err = tarstore("status", "--depth", "2", root)
    assert_equal 0, status
    assert_match(/^cam\/2021 +1 +5 /, out)
    assert_equal "tarstore: 1 tar has an index made for another time of the tar " +
                 "(copied without its time?): tarstore index gives the index the new time\n", err

    # one tar is one tar; the index is what is to be made, not the tar
    File.delete(File.join(root, "cam", "2021.tar.repack.idx"))
    status, _, err = tarstore("status", "--depth", "2", root)
    assert_equal 0, status
    assert_equal "tarstore: 1 tar has no index and is not read: " +
                 "tarstore index makes the index of a tar\n", err
  end

  # list follows a link to a tar as it reads it, and so does the note on the index
  def test_a_link_to_a_copied_tar_is_read_without_a_note
    path = copy_without_time(build_days(tar_path, 3))
    link = tar_path("link.tar")
    File.symlink(path, link)
    FileUtils.cp(path + ".idx", link + ".idx")
    status, out, err = tarstore("list", link)
    assert_equal [0, ""], [status, err]
    assert_equal 3, out.lines.size
  end

  # verify checks and fills the index that reads use (Index.open_for): the
  # first that fits, here the one beside the tar with the old time, not the
  # one in the index directory that records the time of the tar
  def test_verify_takes_the_index_that_reads_use
    path = build_days(tar_path, 3)
    old  = File.binread(path + ".idx")
    copy_without_time(path)
    TarStore::Index.rebuild(path)
    cache  = File.join(@dir, "cache")
    cached = TarStore::Index.candidates(path, index_dir: cache)[1]
    FileUtils.mkdir_p(File.dirname(cached))
    File.rename(path + ".idx", cached)
    File.binwrite(path + ".idx", old)
    TarStore::Index.forget_fits
    TarStore.open(path, index_dir: cache) { |archive| assert archive.retimed? }

    result = TarStore::Index.fill_hash(path, index_dir: cache)
    assert result.ok?, result.problems.inspect
    TarStore::Index.open(path + ".idx") { |index| assert_equal COPIED.to_i, index.tar_mtime }
  end

  # index and index --fill-hash open the tar through the link, and then know it is the same file
  def test_index_and_fill_take_a_link_to_a_tar
    path = build_days(tar_path, 3)
    link = tar_path("link.tar")
    File.symlink(path, link)
    status, out, err = tarstore("index", link)
    assert_equal [0, ""], [status, err], out
    assert File.file?(link + ".idx")
    status, out, err = tarstore("index", "--fill-hash", link)
    assert_equal [0, ""], [status, err], out
    refute_match(/not saved/, out)
    TarStore::Index.open(link + ".idx") { |index|
      assert(index.each.all? { |entry| entry.sha256 }, "every member has its sha256")
    }
  end

end
