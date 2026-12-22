require_relative "../helper"
require "stringio"

#
# snapshot --skip-unreadable:
# what can not be read for a bad sector is left out, whole, and logged.
#
# Bad sectors are made by letting some paths, directories and members of
# tars raise Errno::EIO when they are read.
#
class SkipUnreadableTest < TarStoreTest

  # paths whose open (for reading) fails, directories whose listing fails, offsets of tar members that fail
  BAD = { :open => {}, :list => {}, :member => {} }

  module BadOpen
    def open (path, *rest, **options, &block)
      if BAD[:open].key?(path.to_s.b)
        raise BAD[:open][path.to_s.b], path.to_s
      end
      return super
    end
  end

  module BadList
    def children_of (directory)
      if BAD[:list].key?(directory.to_s.b)
        raise Errno::EIO, directory.to_s
      end
      return super
    end
  end

  module BadMember
    def read (length = nil)
      if BAD[:member].key?(@offset)
        raise Errno::EIO, "member at #{@offset}"
      end
      return super
    end
  end

  File.singleton_class.prepend(BadOpen)
  TarStore.singleton_class.prepend(BadList)
  TarStore::EntryIO.prepend(BadMember)

  def setup
    super
    BAD.each_value { |table| table.clear }
    @source = make_store
    @dest   = File.join(@dir, "dst")
    @log    = File.join(@dir, "unread.log")
    write_file(File.join(@source, "README"), "read me\n")
    write_file(File.join(@source, "A/a1.txt"), "a1")
    write_file(File.join(@source, "A/bad.txt"), "bad")
    write_file(File.join(@source, "A/sub/s.txt"), "s")
    write_file(File.join(@source, "C/c.txt"), "c")
  end

  def teardown
    BAD.each_value { |table| table.clear }
    super
  end

  def bad (path, error = Errno::EIO)
    BAD[:open][File.join(@source, path).b] = error
  end

  def snapshot (**options)
    return TarStore.snapshot(@source, @dest, skip_unreadable: true, **options)
  end

  def unread_of (result)
    return result.events.select { |event| event.action == :unread }.map { |event| event.path }.sort
  end

  def names_in (tar)
    return TarStore.open(File.join(@dest, tar)) { |archive| archive.entries.map { |entry| entry.name } }.sort
  end

  def test_files_and_directories_that_can_not_be_read_are_left_out
    bad("A/bad.txt")
    bad("README")
    BAD[:list][File.join(@source, "A/sub").b] = true
    result = snapshot(unreadable_log: @log)
    assert result.ok?, result.events.select { |event| event.action == :fail }.inspect
    assert result.finished
    assert_equal ["A/bad.txt", "A/sub", "README"], unread_of(result)
    assert_equal ["A/a1.txt"], names_in("A.tar")
    refute File.exist?(File.join(@dest, "README"))
    assert TarStore.verify(File.join(@dest, "A.tar")).ok?
    assert_equal ["A/bad.txt\tfile\tEIO", "A/sub\tdirectory\tEIO", "README\tfile\tEIO"],
                 File.read(@log).lines.map(&:chomp).sort
    refute File.exist?(File.join(@dest, ".tarstore.snapshot"))
  end

  # without the option, the directory fails as before
  # snapshot only reads the source: its log can not be there
  def test_a_log_inside_the_source_is_refused
    error = assert_raises(TarStore::RefusedError) { snapshot(unreadable_log: File.join(@source, "unread.log")) }
    assert_match(/can not be inside the source/, error.message)
    refute File.exist?(File.join(@source, "unread.log"))
  end

  def test_without_the_option
    bad("A/bad.txt")
    result = TarStore.snapshot(@source, @dest)
    assert_includes result.events.select { |event| event.action == :fail }.map { |event| event.path }, "A"
    refute result.finished
  end

  # not a bad sector: a right that is missing, an error of the destination
  def test_only_errors_of_lost_data_are_skipped
    bad("A/bad.txt", Errno::EACCES)
    result = snapshot
    assert_includes result.events.select { |event| event.action == :fail }.map { |event| event.path }, "A"
    assert_empty unread_of(result)
  end

  def test_a_directory_with_nothing_readable_makes_no_tar
    bad("C/c.txt")
    result = snapshot
    event = result.events.find { |event| event.path == "C" }
    assert_equal [:skip, "none of its files could be read"], [event.action, event.detail]
    refute File.exist?(File.join(@dest, "C.tar"))
    refute File.exist?(File.join(@dest, ".tarstore-part-C.tar"))
    assert_equal ["C/c.txt"], unread_of(result)
  end

  # a member of a late tar that can not be read is left out: the older one of the same name is not taken
  def test_a_member_of_a_tar_is_not_replaced_by_an_older_one
    write_file(File.join(@source, "B/x.txt"), "x old")
    write_file(File.join(@source, "B/y.txt"), "y")
    TarStore.pack(File.join(@source, "B"))
    FileUtils.rm_rf(File.join(@source, "B"))
    members = [TarStore::TarWriter::Member.new("B/x.txt", :file, 0644, Process.uid, Process.gid, "", "",
                                               TarBuilder::MTIME + 60, 5, nil, nil, "x new",
                                               proc { |&block| block.call(StringIO.new("x new")) })]
    TarStore::TarWriter.new(File.join(@source, "B.tar.repack")).write(members)
    entry = TarStore.open(File.join(@source, "B.tar.repack")) { |archive| archive.stat("B/x.txt") }
    BAD[:member][entry.offset] = true
    result = snapshot
    assert result.ok?, result.events.select { |event| event.action == :fail }.inspect
    assert_includes unread_of(result), "B/x.txt"
    assert_equal ["B/y.txt"], names_in("B.tar")
    event = result.events.find { |event| event.path == "B" }
    assert_match(/unread: 1/, event.detail)
  end

  # a large file is written a chunk at a time: what was written of it goes, its header too
  def test_a_large_file_that_fails_halfway
    calls = 0
    flaky = Object.new
    flaky.define_singleton_method(:read) { |length = nil|
      calls += 1
      raise Errno::EIO, "halfway" if calls > 1
      "x" * length.to_i
    }
    members = [
      TarStore::TarWriter::Member.new("big", :file, 0644, 0, 0, "", "", 0, 100, nil, nil, "big",
                                      proc { |&block| block.call(flaky) }),
      TarStore::TarWriter::Member.new("small", :file, 0644, 0, 0, "", "", 0, 2, nil, nil, "small",
                                      proc { |&block| block.call(StringIO.new("ok")) })
    ]
    path   = File.join(@dir, "t.tar")
    writer = TarStore::TarWriter.new(path, slurp_limit: 10, skip_unreadable: true)
    written = writer.write(members)
    assert_equal ["small"], written.entries.map(&:name)
    assert_equal ["big"], writer.skipped.map { |member, _| member.name }
    assert_equal ["small"], TarStore.open(path) { |archive| archive.entries.map(&:name) }
  end

  # another name of the same file is not read again (only bad.txt fails: zz.txt would be read)
  def test_hard_links_are_not_read_again
    File.link(File.join(@source, "A/bad.txt"), File.join(@source, "A/zz.txt"))
    bad("A/bad.txt")
    result = snapshot(order: :name)
    assert_equal ["A/bad.txt", "A/zz.txt"], unread_of(result)
    assert_equal ["A/a1.txt", "A/sub/s.txt"], names_in("A.tar")
  end

  def test_the_command
    bad("A/bad.txt")
    status, out, err = tarstore("snapshot", "--skip-unreadable", "-q", @source, @dest)
    assert_equal 3, status, err
    assert_match(%r{^unread A/bad.txt: EIO}, out)
    assert_match(/1 unread$/, out.lines[-1].chomp)
    assert_match(/1 could not be read and were not copied; no log of them was kept/, err)

    status, = tarstore("snapshot", "--unreadable-log", @log, @source, File.join(@dir, "d2"))
    assert_equal 2, status
    status, _, err = tarstore("snapshot", "--skip-unreadable", "--unreadable-log",
                              File.join(@dir, "d3", "log"), @source, File.join(@dir, "d3"))
    assert_equal 1, status
    assert_match(/inside the destination/, err)
  end

end
