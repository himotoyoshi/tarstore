require_relative "../helper"

#
# snapshot with a source that can not be read (a bad sector): the
# directory fails, and the run is not finished. Nothing is left out
# silently.
#
# A bad sector is made by letting the open of a path raise Errno::EIO.
#
class UnreadableSourceTest < TarStoreTest

  # paths whose open fails
  BAD = {}

  module BadOpen
    def open (path, *rest, **options, &block)
      if BAD.key?(path.to_s.b)
        raise Errno::EIO, path.to_s
      end
      return super
    end
  end

  File.singleton_class.prepend(BadOpen)

  def setup
    super
    BAD.clear
    @source = make_store
    @dest   = File.join(@dir, "dst")
    write_file(File.join(@source, "A/a1.txt"), "a1")
    write_file(File.join(@source, "A/bad.txt"), "bad")
    write_file(File.join(@source, "C/c.txt"), "c")
  end

  def teardown
    BAD.clear
    super
  end

  def test_a_file_that_can_not_be_read
    BAD[File.join(@source, "A/bad.txt").b] = true
    result = TarStore.snapshot(@source, @dest)
    assert_equal ["A"], result.events.select { |event| event.action == :fail }.map { |event| event.path }
    refute result.finished
    refute File.exist?(File.join(@dest, "A.tar"))
    # the other directory is still copied
    assert_equal "c", TarStore.open(File.join(@dest, "C.tar")) { |archive| archive.read("C/c.txt") }
  end

  # a directory whose only content can not be listed was "no files" in 1.0, and the copy was finished without it
  def test_a_directory_with_nothing_but_what_can_not_be_listed
    skip "root lists any directory" if Process.euid == 0
    write_file(File.join(@source, "E/sub/e.txt"), "e")
    File.chmod(0000, File.join(@source, "E/sub"))
    begin
      [true, false].each { |dry_run|
        result = TarStore.snapshot(@source, @dest, dry_run: dry_run)
        event  = result.events.find { |event| event.path == "E" }
        assert_equal :fail, event.action, dry_run
        assert_match(/can not list the directory/, event.detail)
        refute result.ok?
      }
      refute result_finished?
      refute File.exist?(File.join(@dest, "E.tar"))
      assert File.exist?(File.join(@dest, "C.tar"))
    ensure
      File.chmod(0755, File.join(@source, "E/sub"))
    end
    # once it can be read, the next run finishes the copy
    result = TarStore.snapshot(@source, @dest)
    assert result.ok?
    assert result.finished
    assert_equal "e", TarStore.open(File.join(@dest, "E.tar")) { |archive| archive.read("E/sub/e.txt") }
  end

  # the mark of a copy that is not finished is still there
  def result_finished?
    return ( not File.exist?(File.join(@dest, ".tarstore.snapshot")) )
  end

  # the options of 1.0 that left such files out are gone
  def test_the_options_to_leave_them_out_are_gone
    assert_raises(ArgumentError) { TarStore.snapshot(@source, @dest, skip_unreadable: true) }
    assert_equal 2, tarstore("snapshot", "--skip-unreadable", @source, @dest)[0]
  end

end
