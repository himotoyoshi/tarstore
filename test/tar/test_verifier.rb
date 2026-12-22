require_relative "../helper"

class TestVerifier < TarStoreTest

  def build_sample (path = tar_path)
    builder  = TarBuilder.new
    @offsets = {}
    @offsets["a.jpg"] = builder.file("a.jpg", "jpeg a")
    @offsets["b.jpg"] = builder.file("b.jpg", "jpeg b, longer")
    builder.hard_link("c.jpg", "a.jpg")
    builder.finish.write(path)
    return path
  end

  def index_lines (path)
    return member_lines(path + ".idx").map { |line| line.split("\t") }
  end

  def test_tar_without_index_is_ok_and_stays_without_index
    path   = build_sample
    result = TarStore.verify(path)
    assert result.ok?, result.problems.inspect
    assert_equal [3, 20, 0, 3], [result.files, result.bytes, result.filled, result.unchecked]
    assert_includes result.notes, "no index: contents not checked " +
                                  "(if its index is in a directory of indexes, give it with --index-dir; " +
                                  "else tarstore index --fill-hash records what the tar holds now as right)"
    refute File.exist?(path + ".idx")
    status, out, err = tarstore("verify", path)
    assert_equal 0, status
    assert_match(/^ok +.*: 3 members, 20 bytes, contents of 3 not checked \(no hash\)$/, out)
    assert_match(/no index: contents not checked/, err)
  end

  def test_members_without_sha256_are_told_as_not_checked
    path = build_sample
    TarStore::Index.rebuild(path)
    result = TarStore.verify(path)
    assert result.ok?
    assert_equal 3, result.unchecked
    assert_includes result.notes, "3 members have no hash in the index: contents not checked " +
                                  "(tarstore index --fill-hash records what the tar holds now as right)"
    filled = TarStore::Index.fill_hash(path)
    assert_equal [3, 0], [filled.filled, filled.unchecked]
    assert_empty filled.notes
    status, out, err = tarstore("verify", path)
    assert_equal 0, status
    refute_match(/not checked/, out + err)
  end

  def test_fill_creates_the_index_with_sha256
    path   = build_sample
    result = TarStore::Index.fill_hash(path)
    assert result.ok?
    assert_equal 3, result.filled
    lines = index_lines(path)
    assert_equal ["a.jpg", "b.jpg", "c.jpg"], lines.map { |fields| fields[0] }
    assert_equal Digest::SHA256.hexdigest("jpeg a"), lines[0][4]
    assert_equal Digest::SHA256.hexdigest("jpeg b, longer"), lines[1][4]
    assert_equal lines[0][4], lines[2][4]

    again = TarStore::Index.fill_hash(path)
    assert again.ok?
    assert_equal 0, again.filled
    assert_empty again.notes
  end

  def test_fill_completes_an_index_made_by_open
    path = build_sample
    index_tar(path)
    assert_equal ["-", "-", "-"], index_lines(path).map { |fields| fields[4] }

    plain = TarStore.verify(path)
    assert plain.ok?
    assert_equal 1, plain.notes.grep(/no hash/).size
    assert_equal ["-", "-", "-"], index_lines(path).map { |fields| fields[4] }

    filled = TarStore::Index.fill_hash(path)
    assert_equal 3, filled.filled
    refute_includes index_lines(path).map { |fields| fields[4] }, "-"
  end

  def test_changed_content_is_found
    path = build_sample
    TarStore::Index.fill_hash(path)
    time  = File.mtime(path)
    bytes = File.binread(path)
    bytes[@offsets["b.jpg"]] = "J"
    File.binwrite(path, bytes)
    File.utime(time, time, path)

    result = TarStore.verify(path)
    refute result.ok?
    assert_equal 1, result.problems.size
    assert_match(/1 member whose content does not match the hash in the index: b\.jpg/, result.problems[0])
  end

  def test_changed_content_is_not_filled_over
    path = build_sample
    TarStore::Index.fill_hash(path)
    before = File.binread(path + ".idx")
    time   = File.mtime(path)
    bytes  = File.binread(path)
    bytes[@offsets["a.jpg"]] = "J"
    File.binwrite(path, bytes)
    File.utime(time, time, path)

    result = TarStore::Index.fill_hash(path)
    refute result.ok?
    assert_match(/2 members whose content does not match/, result.problems[0])
    assert_equal before, File.binread(path + ".idx")
  end

  # a bad member line is a problem of the index: the members of the other lines are still checked
  def test_a_bad_line_of_the_index_does_not_stop_the_check
    path = build_sample
    TarStore::Index.fill_hash(path)
    text = File.binread(path + ".idx")
    File.binwrite(path + ".idx", text.sub(/^b\.jpg\t(\d)/) { "b.jpg\tx" })
    stat  = File.stat(path)
    bytes = File.binread(path)
    bytes[@offsets["a.jpg"]] = "J"
    File.binwrite(path, bytes)
    File.utime(stat.atime, stat.mtime, path)
    result = TarStore.verify(path)
    refute result.ok?
    assert_includes result.problems, "index has 1 line that can not be read: #{path}.idx"
    assert_includes result.problems, "1 member not in the index: b.jpg"
    assert_equal 1, result.problems.grep(/does not match the hash in the index: (a|c)\.jpg/).size
    assert_equal 1, result.unchecked
    # nothing is advised that would take the wrong content as right
    assert_equal ["1 member has no hash in the index: contents not checked " +
                  "(see the members that do not match first)"], result.notes

    # making the index again keeps the sha256 of the lines that could be read:
    # the wrong content is still found, and --fill does not take it as right
    TarStore::Index.rebuild(path)
    result = TarStore::Index.fill_hash(path)
    refute result.ok?
    assert_equal 1, result.problems.grep(/does not match the hash in the index: (a|c)\.jpg/).size
    refute TarStore.verify(path).ok?
  end

  # a key of the head added later is passed over; an index of a later version is left alone
  def test_the_head_of_the_index_can_grow
    path = build_sample
    TarStore::Index.fill_hash(path)
    text = File.binread(path + ".idx")
    File.binwrite(path + ".idx", text.sub("#tar-size ", "#added-later 7\n#tar-size "))
    assert TarStore.verify(path).ok?
    assert_equal "jpeg a", TarStore.open(path) { |archive| archive.read("a.jpg") }

    later = text.sub("#tarstore-index 2\n", "#tarstore-index 3\n")
    File.binwrite(path + ".idx", later)
    result = TarStore::Index.fill_hash(path)
    refute result.ok?
    assert_equal ["the index was made by a later tarstore (version 3); it is left as it is: #{path}.idx"],
                 result.problems
    assert_match(/\(check it with the tarstore that made the index\)\z/, result.notes[0])
    assert_raises(TarStore::NewerIndexError) { TarStore::Index.rebuild(path) }
    assert_equal later, File.binread(path + ".idx")
  end

  # a tar whose size changed (zeros added at its end) keeps the sha256 when its index is made again
  def test_a_damage_is_still_found_after_the_size_of_the_tar_changed
    path = build_sample
    TarStore::Index.fill_hash(path)
    File.chmod(0644, path)
    bytes = File.binread(path)
    bytes[@offsets["b.jpg"]] = "J"
    File.binwrite(path, bytes + "\0" * 10240)
    refute TarStore.verify(path).ok?
    rebuilt = TarStore::Index.rebuild(path)
    assert_equal 3, rebuilt.filled
    result = TarStore::Index.fill_hash(path)
    refute result.ok?
    assert_equal 1, result.problems.grep(/does not match the hash in the index: b\.jpg/).size
    refute TarStore.verify(path).ok?
  end

  # a tar that lost members: the index that still lists them is not made again
  def test_an_index_is_not_made_again_for_a_tar_that_lost_members
    path = build_sample
    TarStore::Index.fill_hash(path)
    File.chmod(0644, path)
    bytes = File.binread(path)
    # the header of b.jpg and everything after it become zeros: a tar that ends early, of the same size
    start = @offsets["b.jpg"] - 512
    bytes[start..-1] = "\0" * ( bytes.bytesize - start )
    File.binwrite(path, bytes)
    before = File.binread(path + ".idx")
    rebuilt = TarStore::Index.rebuild(path)
    assert_nil rebuilt.index_path
    assert_match(/the index lists 2 members that the tar does not hold \(b\.jpg, c\.jpg\)/, rebuilt.refused)
    assert_equal before, File.binread(path + ".idx")
  end

  # an index that can not be read at all is not said to be missing
  def test_an_index_that_can_not_be_read_is_not_said_missing
    path = build_sample
    File.binwrite(path + ".idx", "garbage\n")
    result = TarStore.verify(path)
    refute result.ok?
    assert_equal ["the index can not be used: contents not checked " +
                  "(tarstore index does not write over an index it can not read; move it away first if it is to be made again without its hashes)"], result.notes
  end

  def test_index_that_disagrees_with_the_tar
    path = build_sample
    TarStore::Index.fill_hash(path)
    text = File.binread(path + ".idx")
    text = text.sub("#entries 3", "#entries 4")
    text = text.sub(/^b\.jpg\t\d+/, "b.jpg\t9999")
    text = text.sub(/^c\.jpg\t.*\n/, "")
    text += "z.jpg\t512\t1\t1\t-\n"
    File.binwrite(path + ".idx", text)

    result = TarStore.verify(path)
    refute result.ok?
    assert_equal 1, result.problems.grep(/1 member not in the index: c\.jpg/).size
    assert_equal 1, result.problems.grep(/1 member in the index but not in the tar: z\.jpg/).size
    assert_equal 1, result.problems.grep(/position, size or time differs from the index: b\.jpg/).size
  end

  def test_stale_and_broken_indexes_are_problems
    path = build_sample
    TarStore::Index.fill_hash(path)
    text = File.binread(path + ".idx")
    File.binwrite(path + ".idx", text.sub(/^#tar-size (\d+)/) { "#tar-size #{$1.to_i + 512}" })
    result = TarStore::Index.fill_hash(path)
    refute result.ok?
    assert_match(/does not belong to this tar \(size differs\)/, result.problems[0])

    File.binwrite(path + ".idx", "garbage\n")
    result = TarStore::Index.fill_hash(path)
    refute result.ok?
    assert_match(/index can not be read/, result.problems[0])
    assert_equal "garbage\n", File.binread(path + ".idx")
  end

  # the same index as the store opens: a stale one beside the tar does
  # not hide a fitting one in the index directory
  def test_fitting_index_in_the_index_directory_wins_over_a_stale_one_beside
    path   = build_sample
    cache  = File.join(@dir, "cache")
    cached = File.join(cache, TarStore.real_place(path) + ".idx")
    FileUtils.mkdir_p(File.dirname(cached))
    File.rename(index_tar(path), cached)
    stale = "#tarstore-index 2\n#tar-size 1\n#tar-mtime 1\n#directory-bytes 0\n#directories 0\n#entries 0\n"
    File.binwrite(path + ".idx", stale)

    assert TarStore.open(path, index_dir: cache) { |archive| archive.include?("a.jpg") }
    result = TarStore.verify(path, index_dir: cache)
    assert result.ok?, result.problems.inspect
    result = TarStore::Index.fill_hash(path, index_dir: cache)
    assert result.ok?, result.problems.inspect
    assert result.filled > 0
    refute_match(/\t-\n/, File.binread(cached))
    assert_equal stale, File.binread(path + ".idx")
    # without the index directory, the stale one is what there is
    refute TarStore.verify(path).ok?
  end

  def test_truncated_and_broken_tars
    builder = TarBuilder.new
    builder.file("a", "x" * 2000)
    File.binwrite(tar_path, builder.bytes[0, 1000])
    result = TarStore::Index.fill_hash(tar_path)
    refute result.ok?
    assert_match(/cut short/, result.problems[0])
    refute File.exist?(tar_path + ".idx")

    File.binwrite(tar_path, "not a tar file\n" * 100)
    result = TarStore.verify(tar_path)
    refute result.ok?
  end

  def test_tar_cut_between_members_is_a_problem
    builder = TarBuilder.new
    builder.file("a", "x")
    builder.file("b", "y")
    File.binwrite(tar_path, builder.bytes[0, 1024])
    # without the end marker, b may be missing: a scan refuses it, as tarstore index does
    error = assert_raises(TarStore::TruncatedError) { TarStore.open(tar_path, scan: true) }
    assert_match(/no end-of-archive marker/, error.message)
    index_tar(tar_path)
    result = TarStore::Index.fill_hash(tar_path)
    refute result.ok?
    assert_equal [TarStore::Scanner::NO_END_MARKER], result.problems
    assert_equal "-", member_lines(tar_path + ".idx")[0].split("\t")[4]
  end

  def test_warnings_become_notes
    builder = TarBuilder.new
    builder.file("a", "x")
    builder.hard_link("b", "missing")
    builder.finish.write(tar_path)
    result = TarStore.verify(tar_path)
    assert result.ok?
    assert_equal 1, result.notes.grep(/hard link target/).size
  end

  def gnu_list (extra = "")
    return "drwxr-xr-x root/root         0 2021-01-01 00:00 2021/\n" +
           "-rw-r--r-- root/root         6 2021-01-01 00:00 a.jpg\n" +
           "-rw-r--r-- root/root        14 2021-01-01 00:00 b.jpg\n" +
           "hrw-r--r-- root/root         0 2021-01-01 00:00 c.jpg link to a.jpg\n" + extra
  end

  def test_tar_list_that_agrees
    path = build_sample
    File.binwrite(path + ".list", gnu_list)
    result = TarStore.verify(path)
    assert result.ok?, result.problems.inspect
  end

  def test_tar_list_with_another_count_or_size
    path = build_sample
    File.binwrite(path + ".list", gnu_list("-rw-r--r-- root/root         1 2021-01-01 00:00 d.jpg\n"))
    result = TarStore.verify(path)
    refute result.ok?
    assert_match(/lists 3 files and 1 hard links, the tar has 2 and 1/, result.problems[0])

    File.binwrite(path + ".list", gnu_list.sub(" 14 ", " 15 "))
    result = TarStore.verify(path)
    refute result.ok?
    assert_match(/totals 21 bytes, the tar has 20/, result.problems[0])
  end

  def test_tar_list_in_a_form_whose_sizes_can_not_be_read
    path = build_sample
    list = "-rw-r--r--  0 root   root        6 Jan  1  2021 a.jpg\n" +
           "-rw-r--r--  0 root   root       14 Jan  1  2021 b.jpg\n" +
           "hrw-r--r--  0 root   root        0 Jan  1  2021 c.jpg link to a.jpg\n"
    File.binwrite(path + ".list", list)
    result = TarStore.verify(path)
    assert result.ok?, result.problems.inspect
    assert_equal 1, result.notes.grep(/only the count was compared/).size
  end

  def test_fixtures_verify
    ["bsdtar-pax.tar", "bsdtar-gnutar.tar", "bsdtar-ustar.tar", "python-gnu.tar"].each { |name|
      path   = fixture_copy(name)
      result = TarStore::Index.fill_hash(path)
      assert result.ok?, result.problems.inspect
      expected = File.binread(File.join(FIXTURES, name + ".idx.expected")).split("\n")
      actual   = File.binread(path + ".idx").split("\n")
      expected.delete_at(2)
      actual.delete_at(2)
      assert_equal expected, actual
    }
  end

end
