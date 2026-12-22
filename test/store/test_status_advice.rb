require_relative "../helper"
require "stringio"

#
# status advises the next steps of each directory:
# from names, sizes and times only, the one to run first first.
#
class StatusAdviceTest < TarStoreTest

  def setup
    super
    @root = make_store
    File.binwrite(File.join(@root, "tarstore.yml"), "depth: 1\nseal_after: 3600\n")
  end

  def directory (name, files)
    files.each { |path, content| write_file(File.join(@root, name, path), content) }
    return File.join(@root, name)
  end

  # a late tar of files only
  def late_tar (name, number, files)
    members = files.map { |path, content|
      TarStore::TarWriter::Member.new(path, :file, 0644, Process.uid, Process.gid, "", "",
                                      TarBuilder::MTIME + 60, content.bytesize, nil, nil, path,
                                      proc { |&block| block.call(StringIO.new(content.b)) })
    }
    TarStore::TarWriter.new(File.join(@root, "#{name}.tar.repack")).write(members)
  end

  def advice (now: Time.at(TarBuilder::MTIME + 86400 * 365 * 100))
    store = TarStore::Store.new(@root)
    begin
      return store.status(now: now).map { |status| [status.path, status.next] }.to_h
    ensure
      store.close
    end
  end

  def test_each_state
    directory("A", { "a.txt" => "a" })                               # loose only: seal
    TarStore.pack(directory("B", { "b.txt" => "b" }))                # tar and the same loose file: prune
    TarStore.pack(directory("C", { "c.txt" => "c" }))
    FileUtils.rm_rf(File.join(@root, "C"))                           # tar only: nothing
    TarStore.pack(directory("D", { "d.txt" => "d" }))
    FileUtils.rm_rf(File.join(@root, "D"))
    directory("D", { "new.txt" => "late" })                          # a late file: repack
    TarStore.pack(directory("E", { "e.txt" => "e" }))
    FileUtils.rm_rf(File.join(@root, "E"))
    late_tar("E", 1, { "E/e.txt" => "e2" })                          # a late tar: repack
    TarStore.pack(directory("F", { "f.txt" => "f" }))
    File.unlink(File.join(@root, "F.tar.idx"))                       # no index: index first
    directory("Z", { "z.txt" => "z" })                               # the last of the series: still written
    assert_equal({ "A" => ["seal"], "B" => ["prune"], "C" => [], "D" => ["repack"],
                   "E" => ["repack"], "F" => ["index"], "Z" => [] }, advice)
  end

  # a directory written a moment ago is not to be sealed yet
  # the tars of a parent are scanned once, not once for each directory in it
  def test_a_parent_is_scanned_once
    10.times { |i| TarStore.pack(directory(format("d%02d", i), "a" => "x")) }
    store = TarStore::Store.new(@root)
    scans = 0
    store.define_singleton_method(:scan_tars) { |parts| scans += 1; super(parts) }
    assert_equal 10, store.status.size
    assert_equal 1, scans
  end

  # an index whose tar was removed is told: the files of that tar are read by no one
  def test_an_index_without_its_tar
    TarStore.pack(directory("gone", "a" => "x"))
    TarStore.pack(directory("kept", "b" => "y"))
    TarStore.prune(File.join(@root, "gone"))
    File.unlink(File.join(@root, "gone.tar"))
    File.binwrite(File.join(@root, ".tarstore-idx.1.ab.kept.tar.idx"), "")   # a working name, not an orphan
    store = TarStore::Store.new(@root)
    assert_equal ["kept"], store.status.map(&:path)
    assert_equal ["gone.tar.idx"], store.orphan_indexes
    status, _, err = tarstore("status", @root)
    assert_equal 0, status
    assert_match(/^tarstore: gone\.tar\.idx: an index without its tar .*look for the tar in a backup$/, err)
  end

  def test_a_directory_written_lately
    directory("A", { "a.txt" => "a" })
    directory("Z", { "z.txt" => "z" })
    assert_equal [], advice(now: Time.at(TarBuilder::MTIME + 60))["A"]
  end

  # without seal_after, seal does not run: it is not advised, and late files go to repack
  def test_a_store_without_seal_after
    File.binwrite(File.join(@root, "tarstore.yml"), "depth: 1\n")
    directory("A", { "a.txt" => "a" })
    TarStore.pack(directory("D", { "d.txt" => "d" }))
    FileUtils.rm_rf(File.join(@root, "D"))
    directory("D", { "new.txt" => "late" })
    directory("Z", { "z.txt" => "z" })
    assert_equal({ "A" => [], "D" => ["repack"], "Z" => [] }, advice)
  end

  # what repack would free: the members a higher number hides
  def test_hidden_bytes
    TarStore.pack(directory("E", { "e.txt" => "12345", "f.txt" => "x" }))
    FileUtils.rm_rf(File.join(@root, "E"))
    late_tar("E", 1, { "E/e.txt" => "1" })
    store = TarStore::Store.new(@root)
    begin
      assert_equal 5, store.status[0].hidden
    ensure
      store.close
    end
  end

  # the files were written just now (their change time), as seal sees it: no quiet time here
  def test_the_command_counts_them
    File.binwrite(File.join(@root, "tarstore.yml"), "depth: 1\nseal_after: 0\n")
    directory("A", { "a.txt" => "a" })
    TarStore.pack(directory("B", { "b.txt" => "b" }))
    directory("Z", { "z.txt" => "z" })
    status, out, = tarstore("status", @root)
    assert_equal 0, status
    assert_match(/^A .* seal$/, out)
    assert_match(/^B .* prune$/, out)
    assert_equal "next: seal (1 directory), prune (1 directory)\n", out.lines[-1]
  end


  # 2021.01 is a directory like any other: its tar is 2021.01.tar
  def test_a_name_with_a_dot_and_a_number_can_have_a_tar
    File.binwrite(File.join(@root, "tarstore.yml"), "depth: 1\nseal_after: 0\n")
    directory("2021.01", { "a.txt" => "a" })
    directory("2021-02", { "b.txt" => "b" })
    directory("Z", { "z.txt" => "z" })
    store = TarStore::Store.new(@root)
    begin
      problems = store.status.map { |status| [status.path, status.name_problem] }.to_h
    ensure
      store.close
    end
    assert_nil problems["2021.01"]
    assert_nil problems["2021-02"]
    status, out, err = tarstore("status", @root)
    assert_equal 0, status
    assert_match(/^2021\.01 .* seal$/, out)
    assert_match(/^2021-02 .* seal$/, out)
    assert_equal "", err
  end

end
