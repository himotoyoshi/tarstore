require_relative "../helper"
require "stringio"

#
# snapshot: a tree of loose files copied into a store of
# tars in another place.
#
#   src/tarstore.yml                 depth: 2
#   src/README                       above the depth: copied loose
#   src/cam/notes.txt                at the level of the tars: copied loose
#   src/cam/2021/01/0900.jpg         a tar-level directory: cam/2021.tar
#   src/cam/2021/data/inner.tar      below the depth: a plain file in the tar
#   src/cam/2022/01/0900.jpg         a tar-level directory: cam/2022.tar
#   src/cam/old.tar (+ .idx)         a tar of the source, its directory gone: cam/old.tar
#   src/cam/link -> README           a symbolic link: left out
#   src/cam/empty/                   no files: no tar
#
class SnapshotTest < TarStoreTest

  def setup
    super
    @source = File.join(@dir, "src")
    @dest   = File.join(@dir, "dst")
    File.write(File.join(make_directory(@source), "tarstore.yml"), "depth: 2\nseal_after: 60 # quiet\n")
    write_file(File.join(@source, "README"), "read me\n")
    write_file(File.join(@source, "cam/notes.txt"), "notes\n")
    write_file(File.join(@source, "cam/2021/01/0900.jpg"), "2021 0900")
    write_file(File.join(@source, "cam/2021/data/inner.tar"), "not really a tar")
    write_file(File.join(@source, "cam/2022/01/0900.jpg"), "2022 0900")
    write_file(File.join(@source, "cam/old/a.txt"), "old a")
    TarStore.pack(File.join(@source, "cam/old"))
    FileUtils.rm_rf(File.join(@source, "cam/old"))
    File.symlink("../README", File.join(@source, "cam/link"))
    make_directory(File.join(@source, "cam/empty"))
  end

  def make_directory (path)
    FileUtils.mkdir_p(path)
    return path
  end

  def snapshot (**options, &block)
    return TarStore.snapshot(@source, @dest, **options, &block)
  end

  def cli (*argv)
    out = StringIO.new
    err = StringIO.new
    status = TarStore::CLI.run(argv, out: out, err: err)
    return status, out.string, err.string
  end

  # every path under a directory, with the size and the time of the files
  def listing (root)
    return Dir.glob("**/*", File::FNM_DOTMATCH, base: root).reject { |name| name.end_with?(".") }.sort.map { |name|
      stat = File.lstat(File.join(root, name))
      [name, stat.ftype, ( stat.file? ) ? [stat.size, stat.mtime.to_i] : nil]
    }
  end

  def view (root)
    store = TarStore::Store.new(root, depth: 2)
    begin
      return store.names.map { |name| [name, store.read(name)] }
    ensure
      store.close
    end
  end

  # what the source shows, without what snapshot leaves out
  def expected_view
    return view(@source).reject { |name, _| name == "cam/link" }
  end

  def put_mark_back
    File.write(File.join(@dest, ".tarstore.snapshot"), "version 2\ndepth 2\n" + File.realpath(@source) + "\n")
    return nil
  end

  def test_makes_a_store_that_reads_like_the_source
    result = snapshot
    assert result.ok?
    assert result.finished
    files = Dir.glob("**/*", File::FNM_DOTMATCH, base: @dest).select { |name| File.file?(File.join(@dest, name)) }
    assert_equal [".tarstore.lock", "README", "cam/2021.tar", "cam/2021.tar.idx", "cam/2022.tar",
                  "cam/2022.tar.idx", "cam/notes.txt", "cam/old.tar", "cam/old.tar.idx", "tarstore.yml"], files.sort
    assert_equal "depth: 2\nseal_after: 60 # quiet\n", File.read(File.join(@dest, "tarstore.yml"))
    assert_equal expected_view, view(@dest)
    assert_includes view(@dest).map { |name, _| name }, "cam/2021/data/inner.tar"
    index = TarStore::Index.open(File.join(@dest, "cam/2021.tar.idx"))
    begin
      index.each { |entry| refute_nil entry.sha256, entry.name }
    ensure
      index.close
    end
    copied = File.stat(File.join(@dest, "README"))
    assert_equal TarBuilder::MTIME, copied.mtime.to_i
    assert_equal File.stat(File.join(@source, "README")).mode, copied.mode
    left = result.events.select { |event| event.action == :leave }.map { |event| event.path }
    assert_equal ["cam/link"], left.sort
    assert_equal ["cam/empty"], result.events.select { |event| event.action == :skip }.map { |event| event.path }
  end

  def test_writes_nothing_in_the_source
    before = listing(@source)
    File.chmod(0555, @source, File.join(@source, "cam"))
    begin
      assert snapshot.ok?
    ensure
      File.chmod(0755, @source, File.join(@source, "cam"))
    end
    assert_equal before, listing(@source)
  end

  def test_the_copy_reads_after_it_is_copied_again
    snapshot
    kept = File.join(@dir, "kept")
    FileUtils.cp_r(@dest, kept, preserve: true)
    assert_equal expected_view, view(kept)
    moved = File.join(@dir, "moved")
    FileUtils.cp_r(@dest, moved)
    Dir.glob("**/*", base: moved).each { |name|
      File.utime(Time.now, Time.at(TarBuilder::MTIME + 12345), File.join(moved, name))
    }
    TarStore::Index.forget_fits
    assert_equal expected_view, view(moved)
  end

  def test_a_dry_run_writes_nothing
    result = snapshot(dry_run: true)
    refute File.exist?(@dest)
    assert_equal ["cam/2021", "cam/2022", "cam/old"],
                 result.events.select { |event| event.action == :tar }.map { |event| event.path }
    assert_equal ["README", "cam/notes.txt"],
                 result.events.select { |event| event.action == :copy }.map { |event| event.path }
  end

  def test_goes_on_where_it_stopped
    snapshot
    put_mark_back
    FileUtils.rm([File.join(@dest, "cam/2022.tar"), File.join(@dest, "cam/2022.tar.idx"),
                  File.join(@dest, "cam/notes.txt")], force: true)
    File.write(File.join(@dest, "cam/.tarstore-part-2022.tar"), "half a tar")
    kept = File.stat(File.join(@dest, "cam/2021.tar"))
    result = snapshot
    assert result.ok?
    assert result.finished
    refute File.exist?(File.join(@dest, ".tarstore.snapshot"))
    refute File.exist?(File.join(@dest, "cam/.tarstore-part-2022.tar"))
    assert_equal kept.ino, File.stat(File.join(@dest, "cam/2021.tar")).ino
    assert_equal ["cam/2021", "cam/old"], result.events.select { |event| event.action == :skip and event.path != "cam/empty" }
                                             .map { |event| event.path }
    assert_equal ["cam/2022"], result.events.select { |event| event.action == :tar }.map { |event| event.path }
    assert_equal ["cam/notes.txt"], result.events.select { |event| event.action == :copy }.map { |event| event.path }
    assert_equal expected_view, view(@dest)
  end

  def test_a_tar_left_without_its_index_gets_one
    snapshot
    put_mark_back
    tar = File.join(@dest, "cam/2021.tar")
    File.unlink(tar + ".idx")
    inode  = File.stat(tar).ino
    result = snapshot
    assert result.ok?
    assert_equal ["cam/2021"], result.events.select { |event| event.action == :index }.map { |event| event.path }
    assert_equal inode, File.stat(tar).ino
    index = TarStore::Index.open(tar + ".idx")
    begin
      assert_equal File.size(tar), index.tar_size
      index.each { |entry| refute_nil entry.sha256 }
    ensure
      index.close
    end
    assert_equal expected_view, view(@dest)
  end

  def test_an_index_left_without_its_tar_makes_the_tar_again
    snapshot
    put_mark_back
    File.unlink(File.join(@dest, "cam/2022.tar"))
    result = snapshot
    assert result.ok?
    assert_equal ["cam/2022"], result.events.select { |event| event.action == :tar }.map { |event| event.path }
    assert_equal expected_view, view(@dest)
  end

  def test_refuses_a_destination_that_is_not_its_own
    # a real store, a finished snapshot, another directory, a snapshot of another source
    other = make_directory(File.join(@dir, "other"))
    write_file(File.join(@dir, "store/tarstore.yml"), "depth: 2\n")
    write_file(File.join(@dir, "store/cam/2020/a.jpg"), "a")
    write_file(File.join(@dir, "busy/file"), "something")
    snapshot
    write_file(File.join(@dir, "foreign/.tarstore.snapshot"), other + "\n")
    write_file(File.join(@dir, "foreign/tarstore.yml"), "depth: 2\n")
    ["store", "dst", "busy", "foreign"].each { |name|
      place  = File.join(@dir, name)
      before = listing(place)
      assert_raises(TarStore::RefusedError, name) { TarStore.snapshot(@source, place) }
      assert_equal before, listing(place), name
    }
    status, _, err = cli("snapshot", @source, File.join(@dir, "store"))
    assert_equal 1, status
    assert_match(/not a snapshot being made/, err)
  end

  def test_refuses_a_destination_inside_the_source
    assert_raises(TarStore::RefusedError) { TarStore.snapshot(@source, File.join(@source, "copy")) }
    refute File.exist?(File.join(@source, "copy"))
  end

  def test_does_not_follow_links_left_in_the_destination
    outside = make_directory(File.join(@dir, "outside"))
    victim  = write_file(File.join(@dir, "victim"), "keep me")
    snapshot
    put_mark_back
    FileUtils.rm_rf(File.join(@dest, "cam"))
    File.symlink(outside, File.join(@dest, "cam"))
    result = snapshot
    refute result.ok?
    refute result.finished
    assert_empty Dir.children(outside)
    assert File.exist?(File.join(@dest, ".tarstore.snapshot"))
    # a link under the name of a part is removed, not written through
    File.unlink(File.join(@dest, "cam"))
    Dir.mkdir(File.join(@dest, "cam"))
    File.symlink(victim, File.join(@dest, "cam/.tarstore-part-2021.tar"))
    File.symlink(victim, File.join(@dest, "cam/notes.txt"))
    result = snapshot
    assert result.ok?
    assert_equal "keep me", File.read(victim)
    refute File.symlink?(File.join(@dest, "cam/notes.txt"))
    assert_equal expected_view, view(@dest)
  end

  def test_a_tar_directory_that_fails_does_not_stop_the_others
    skip "root reads every directory" if Process.euid == 0
    locked = File.join(@source, "cam/2021/01")
    File.chmod(0000, locked)
    begin
      result = snapshot
    ensure
      File.chmod(0755, locked)
    end
    refute result.ok?
    refute result.finished
    assert_equal ["cam/2021"], result.events.select { |event| event.action == :fail }.map { |event| event.path }
    assert File.exist?(File.join(@dest, "cam/2022.tar"))
    assert File.exist?(File.join(@dest, ".tarstore.snapshot"))
    result = snapshot
    assert result.ok?
    assert_equal expected_view, view(@dest)
  end

  # 2021.1 is a directory like any other: its tar is 2021.1.tar
  def test_a_tar_directory_with_a_dot_and_a_number_in_its_name
    write_file(File.join(@source, "cam/2021.1/a.jpg"), "a")
    result = snapshot
    assert result.ok?, result.events.map(&:to_a).inspect
    assert File.exist?(File.join(@dest, "cam/2021.1.tar"))
  end

  def test_the_depth_comes_from_the_command_or_the_source
    File.unlink(File.join(@source, "tarstore.yml"))
    assert_raises(ArgumentError) { snapshot }
    refute File.exist?(@dest)
    status, out, = cli("snapshot", "--depth", "2", "-q", @source, @dest)
    assert_equal 0, status
    assert_match(/3 tar, 0 index, 2 copy/, out)
    refute_match(/^copy/, out)
    assert_equal "depth: 2\n", File.read(File.join(@dest, "tarstore.yml"))
  end

  def test_a_directory_that_can_be_listed_but_not_entered_fails
    skip "root enters every directory" if Process.euid == 0
    write_file(File.join(@source, "cam/sub/note.txt"), "note")
    # the inner one first: once cam can not be entered, nothing in it can be changed
    shut = [File.join(@source, "cam/2021/01"), File.join(@source, "cam")]
    shut.each { |path| File.chmod(0444, path) }
    begin
      result = snapshot
    ensure
      shut.reverse_each { |path| File.chmod(0755, path) }
    end
    refute result.ok?
    refute result.finished
    failed = result.events.select { |event| event.action == :fail }.map { |event| event.path }
    assert_includes failed, "cam/2022"
    assert_includes failed, "cam/notes.txt"
    assert File.exist?(File.join(@dest, ".tarstore.snapshot"))
    # a tar-level directory whose inner directory can not be entered is not taken for one without files
    File.chmod(0444, shut[0])
    begin
      result = snapshot
    ensure
      File.chmod(0755, shut[0])
    end
    assert_equal ["cam/2021"], result.events.select { |event| event.action == :fail }.map { |event| event.path }
    assert File.exist?(File.join(@dest, ".tarstore.snapshot"))
    result = snapshot
    assert result.ok?
    assert_equal expected_view, view(@dest)
  end

  def test_does_not_look_through_a_link_left_as_a_directory
    snapshot
    outside = make_directory(File.join(@dir, "outside"))
    FileUtils.cp(File.join(@dest, "cam/2021.tar"), outside, preserve: true)
    FileUtils.cp(File.join(@dest, "cam/2021.tar.idx"), outside, preserve: true)
    FileUtils.cp(File.join(@dest, "cam/notes.txt"), outside, preserve: true)
    File.write(File.join(outside, ".tarstore-part-2021.tar"), "keep this part")
    File.write(File.join(outside, "2022.tar"), "not a tar")
    put_mark_back
    FileUtils.rm_rf(File.join(@dest, "cam"))
    File.symlink(outside, File.join(@dest, "cam"))
    before = listing(outside)
    result = snapshot
    refute result.ok?
    failed = result.events.select { |event| event.action == :fail }.map { |event| event.path }
    # cam/empty too: the directory its tar would go in is not one
    assert_equal ["cam/2021", "cam/2022", "cam/empty", "cam/notes.txt", "cam/old"], failed.sort
    assert_empty result.events.select { |event| event.path.start_with?("cam/") and
                                                [:skip, :same, :index].include?(event.action) }
    assert_equal before, listing(outside)
  end

  def test_looks_again_under_the_lock
    other = make_directory(File.join(@dir, "other"))
    write_file(File.join(other, "cam/2020/a.jpg"), "a")
    write_file(File.join(other, "README"), "other\n")
    late = TarStore::Snapshotter.new(@source, @dest)
    # it found the destination empty, then another snapshot was made there before it locked
    late.define_singleton_method(:state_of_dest) {
      if @seen
        super()
      else
        @seen = true
        :new
      end
    }
    TarStore.snapshot(other, @dest, depth: 2)
    before = listing(@dest)
    assert_raises(TarStore::RefusedError) { late.run }
    assert_equal before, listing(@dest)
  end

  def test_a_run_stopped_before_its_mark_can_be_started_again
    make_directory(@dest)
    File.write(File.join(@dest, ".tarstore.lock"), "")
    File.write(File.join(@dest, ".tarstore-snapshot.1.0123456789abcdef"), "/half/a/mark")
    result = snapshot
    assert result.ok?
    assert result.finished
    refute File.exist?(File.join(@dest, ".tarstore-snapshot.1.0123456789abcdef"))
    assert_equal expected_view, view(@dest)
  end

  # whether the directory of the tests does not tell "A" from "a" (the default on a mac)
  def case_folding?
    probe = write_file(File.join(@dir, "Probe"), "")
    begin
      return File.exist?(File.join(@dir, "probe"))
    ensure
      File.unlink(probe)
    end
  end

  def test_names_that_differ_only_in_case_fail_in_any_run
    skip "the file system tells the case of letters apart" unless case_folding?
    snapshot
    put_mark_back
    # as if other names of the source had been copied there by the run that stopped
    File.rename(File.join(@dest, "README"), File.join(@dest, "ReadMe"))
    File.rename(File.join(@dest, "cam/2021.tar"), File.join(@dest, "cam/2021.TAR"))
    result = snapshot
    failed = result.events.select { |event| event.action == :fail }.map { |event| event.path }
    assert_equal ["README", "cam/2021"], failed
    refute result.finished
    assert_equal ["ReadMe"], Dir.children(@dest).grep(/\Aread/i)
    File.rename(File.join(@dest, "cam"), File.join(@dest, "Cam"))
    result = snapshot
    failed = result.events.select { |event| event.action == :fail }.map { |event| event.path }
    assert_equal ["cam/2021", "cam/2022", "cam/empty", "cam/notes.txt", "cam/old"], failed - ["README"]
  end

  def test_gives_no_more_than_the_source_gives
    write_file(File.join(@source, "cam/2022/secret.txt"), "secret")
    File.chmod(0600, File.join(@source, "README"))
    modes = { "" => 0700, "cam" => 0750, "cam/2021" => 0750, "cam/2022" => 0700 }
    modes.each { |name, mode| File.chmod(mode, File.join(@source, name)) }
    begin
      assert snapshot.ok?
    ensure
      modes.each_key { |name| File.chmod(0755, File.join(@source, name)) }
    end
    mode_of = lambda { |name| File.stat(File.join(@dest, name)).mode & 07777 }
    assert_equal 0700, mode_of.call("")
    assert_equal 0750, mode_of.call("cam")
    assert_equal 0600, mode_of.call("README")
    assert_equal 0440, mode_of.call("cam/2021.tar")
    assert_equal 0640, mode_of.call("cam/2021.tar.idx")
    assert_equal 0400, mode_of.call("cam/2022.tar")
    assert_equal 0600, mode_of.call("cam/2022.tar.idx")
  end

  def test_the_mark_holds_the_source_byte_for_byte
    other = File.join(@dir, "src\r")
    FileUtils.cp_r(@source, other, preserve: true)
    TarStore.snapshot(other, @dest)
    File.write(File.join(@dest, ".tarstore.snapshot"), "version 2\ndepth 2\n" + File.realpath(other) + "\n")
    assert_raises(TarStore::RefusedError) { snapshot }
    result = TarStore.snapshot(other, @dest)
    assert result.ok?
    assert result.finished
  end

  def test_the_mark_holds_the_depth
    snapshot
    put_mark_back
    File.unlink(File.join(@dest, "tarstore.yml"))
    File.unlink(File.join(@source, "tarstore.yml"))
    error = assert_raises(TarStore::RefusedError) { snapshot(depth: 3) }
    assert_match(/has depth 2, not 3/, error.message)
  end

  def test_refuses_a_settings_file_that_is_a_link
    snapshot
    put_mark_back
    elsewhere = write_file(File.join(@dir, "elsewhere.yml"), "depth: 2\n")
    File.unlink(File.join(@dest, "tarstore.yml"))
    File.symlink(elsewhere, File.join(@dest, "tarstore.yml"))
    assert_raises(TarStore::RefusedError) { snapshot }
  end

  def test_a_working_directory_is_not_taken_for_an_empty_destination
    write_file(File.join(@dest, ".tarstore-keep/data.part"), "keep")
    assert_raises(TarStore::RefusedError) { snapshot }
    assert File.exist?(File.join(@dest, ".tarstore-keep/data.part"))
  end

  def test_a_tar_directory_without_files_still_tells_what_it_left_out
    make_directory(File.join(@source, "cam/2023"))
    File.symlink("../../README", File.join(@source, "cam/2023/link"))
    File.write(File.join(@source, "cam/2023/.tarstore-part-x.tar"), "work")
    result = snapshot
    left = result.events.select { |event| event.action == :leave }.map { |event| event.path }
    assert_includes left, "cam/2023/link"
    assert_includes left, "cam/2023/.tarstore-part-x.tar"
    assert_includes result.events.map { |event| [event.path, event.action] }, ["cam/2023", :skip]
  end

  def test_a_directory_named_like_a_tar_is_not_a_tar_of_the_source
    make_directory(File.join(@source, "cam/x.tar"))
    result = snapshot
    assert_includes result.events.map { |event| [event.path, event.action] }, ["cam/x.tar", :leave]
  end

  def test_an_error_of_the_block_stops_the_run_as_it_is
    calls = 0
    error = assert_raises(IOError) {
      snapshot { |event|
        calls += 1
        raise IOError, "closed" if event.action == :tar
      }
    }
    assert_equal "closed", error.message
    assert File.exist?(File.join(@dest, "cam/2021.tar.idx"))
    assert File.exist?(File.join(@dest, ".tarstore.snapshot"))
    out = Object.new
    out.define_singleton_method(:puts) { |_| raise Errno::EPIPE }
    FileUtils.rm_rf(@dest)
    assert_equal 1, TarStore::CLI.run(["snapshot", @source, @dest], out: out, err: StringIO.new)
  end

  def test_sweeps_what_a_run_that_stopped_left
    snapshot
    put_mark_back
    leftovers = ["cam/.tarstore-part-2023.tar", "cam/.tarstore-snapshot.1.0123456789abcdef",
                 "cam/.tarstore-idx.1.0123456789abcdef", ".tarstore-snapshot.2.0123456789abcdef"]
    leftovers.each { |name| File.write(File.join(@dest, name), "left") }
    result = snapshot
    assert result.ok?
    assert result.finished
    leftovers.each { |name| refute File.exist?(File.join(@dest, name)), name }
    assert File.exist?(File.join(@dest, ".tarstore.lock"))
  end

  def test_a_tar_directory_with_a_line_break_in_its_name_fails_plainly
    write_file(File.join(@source, "cam/20\n25/a.jpg"), "a")
    result = snapshot
    failed = result.events.select { |event| event.action == :fail }
    assert_equal ["cam/20\n25"], failed.map { |event| event.path }
    assert_match(/no tar of the store can have its name/, failed[0].detail)
  end

  def test_tells_each_event_as_it_happens
    seen   = []
    result = snapshot { |event| seen << event.dup }
    assert_equal result.events, seen
    # a run stopped from outside has printed what it did so far
    FileUtils.rm_rf(@dest)
    printed = []
    out     = Object.new
    out.define_singleton_method(:puts) { |line|
      printed << line
      raise Interrupt if line.start_with?("tar ")
    }
    assert_raises(Interrupt) { TarStore::CLI.run(["snapshot", @source, @dest], out: out, err: StringIO.new) }
    assert_equal ["copy   README: 8 bytes", "tar    cam/2021: 2 files, 25 bytes"], printed
  end

  def test_the_part_is_made_anew
    victim = write_file(File.join(@dir, "victim"), "keep me")
    make_directory(File.join(@dir, "out"))
    into = File.join(@dir, "out/2021.tar")
    File.symlink(victim, TarStore::TarWriter.part_of(into))
    assert_raises(TarStore::PackError) {
      TarStore::Packer.pack(File.join(@source, "cam/2021"), into: into, new_part: true)
    }
    assert_equal "keep me", File.read(victim)
    File.unlink(TarStore::TarWriter.part_of(into))
    File.write(TarStore::TarWriter.part_of(into), "another run")
    assert_raises(TarStore::PackError) {
      TarStore::Packer.pack(File.join(@source, "cam/2021"), into: into, new_part: true)
    }
    assert_equal "another run", File.read(TarStore::TarWriter.part_of(into))
    refute File.exist?(into)
  end


  # ----- a store as the source: its tars are merged with what is loose -----

  # a late tar of files only
  def late_tar (path, files)
    members = files.map { |name, content|
      TarStore::TarWriter::Member.new(name, :file, 0644, Process.uid, Process.gid, "", "",
                                      TarBuilder::MTIME + 60, content.bytesize, nil, nil, name,
                                      proc { |&block| block.call(StringIO.new(content.b)) })
    }
    TarStore::TarWriter.new(path).write(members)
    return path
  end

  def test_the_tars_of_the_source_are_merged_with_its_loose_files
    write_file(File.join(@source, "cam/old/b.txt"), "loose b")
    late_tar(File.join(@source, "cam/old.tar.repack"), { "old/a.txt" => "late a", "old/c.txt" => "late c" })
    result = snapshot
    assert result.ok?, result.events.select { |event| event.action == :fail }.inspect
    event = result.events.find { |event| event.path == "cam/old" }
    assert_equal [:tar, "3 files (2 from tars), 19 bytes; hidden members left out: 1"], [event.action, event.detail]
    assert_equal expected_view, view(@dest)
    assert_equal "late a", TarStore.open(File.join(@dest, "cam/old.tar")) { |archive| archive.read("old/a.txt") }
    refute File.exist?(File.join(@dest, "cam/old.tar.repack"))
    assert TarStore.verify(File.join(@dest, "cam/old.tar")).ok?
  end

  # with no loose directory, the tar takes its mode from the tar of the source
  def test_a_directory_left_only_as_its_tar
    File.chmod(0440, File.join(@source, "cam/old.tar"))
    snapshot
    assert_equal 0440, File.stat(File.join(@dest, "cam/old.tar")).mode & 0777
    assert_equal 0640, File.stat(File.join(@dest, "cam/old.tar.idx")).mode & 0777
  end

  def test_a_tar_of_the_source_without_its_index
    File.unlink(File.join(@source, "cam/old.tar.idx"))
    result = snapshot
    refute result.ok?
    event = result.events.find { |event| event.path == "cam/old" }
    assert_equal :fail, event.action
    assert_match(/has no index: make one with tarstore index/, event.detail)
    refute result.finished
  end

  def test_the_indexes_of_the_source_elsewhere
    indexes = File.join(@dir, "indexes")
    tar     = File.join(@source, "cam/old.tar")
    FileUtils.mkdir_p(File.dirname(File.join(indexes, TarStore.real_place(tar))))
    File.rename(tar + ".idx", File.join(indexes, TarStore.real_place(tar) + ".idx"))
    refute snapshot.ok?
    FileUtils.rm_rf(@dest)
    result = snapshot(index_dir: indexes)
    assert result.ok?
    assert File.exist?(File.join(@dest, "cam/old.tar.idx"))
    status, = cli("--index-dir", indexes, "snapshot", @source, File.join(@dir, "dst2"))
    assert_equal 0, status
  end

  # the copy has its indexes beside its tars: an index_dir of the source is not copied
  def test_the_copy_does_not_take_the_index_dir_of_the_source
    File.write(File.join(@source, "tarstore.yml"), "depth: 2\nindex_dir: #{File.join(@dir, "indexes")}\n")
    assert snapshot.ok?
    refute_match(/index_dir/, File.read(File.join(@dest, "tarstore.yml")))
  end

  # a copy begun by a version that left the tars out is not gone on with
  def test_a_mark_of_an_older_version_is_refused
    snapshot
    File.write(File.join(@dest, ".tarstore.snapshot"), "depth 2\n" + File.realpath(@source) + "\n")
    error = assert_raises(TarStore::RefusedError) { snapshot }
    assert_match(/older version of tarstore/, error.message)
    status, _, err = cli("snapshot", @source, @dest)
    assert_equal 1, status
    assert_match(/older version/, err)
  end

  # the tar written is read again: a member without the mode it should have stops it
  def test_the_tar_written_is_compared_with_what_was_meant
    original = TarStore::DirectoryView.instance_method(:add_directory)
    TarStore::DirectoryView.send(:define_method, :add_directory) { |*args|
      result = original.bind(self).call(*args)
      @members.each { |member| member.mode = 0600 if member.kind == :dir }
      result
    }
    begin
      checker = TarStore::DirectoryView.instance_method(:check_tar)
      TarStore::DirectoryView.send(:define_method, :check_tar) { |part, **options|
        @members.find { |member| member.kind == :file }.mode = 0777
        checker.bind(self).call(part, **options)
      }
      result = snapshot
    ensure
      TarStore::DirectoryView.send(:define_method, :add_directory, original)
      TarStore::DirectoryView.send(:define_method, :check_tar, checker)
    end
    event = result.events.find { |event| event.path == "cam/old" }
    assert_equal :fail, event.action
    assert_match(/mode or the owner/, event.detail)
    refute File.exist?(File.join(@dest, "cam/old.tar"))
  end


  # a link named like a tar is never read by the store: left out, not merged
  def test_a_link_named_like_a_tar_is_left_out
    File.symlink("old.tar", File.join(@source, "cam/other.tar"))
    result = snapshot
    assert result.ok?
    assert_includes result.events.map { |event| [event.path, event.action, event.detail] },
                    ["cam/other.tar", :leave, TarStore::LooseTree::LINK]
    refute File.exist?(File.join(@dest, "cam/other.tar"))
  end


  # ----- the source changing under a run (review) -----

  # a late tar made after the parent was listed is not left out: NG, and the next run has it
  def test_a_late_tar_made_meanwhile
    made = false
    result = snapshot { |event|
      if event.path == "cam/2021" and not made
        made = true
        late_tar(File.join(@source, "cam/old.tar.repack"), { "old/late.txt" => "late" })
      end
    }
    event = result.events.find { |event| event.path == "cam/old" }
    assert_equal :fail, event.action
    assert_match(/its tars changed/, event.detail)
    refute result.finished
    result = snapshot
    assert result.finished, result.events.select { |event| event.action == :fail }.inspect
    assert_equal "late", TarStore.open(File.join(@dest, "cam/old.tar")) { |archive| archive.read("old/late.txt") }
  end

  # a directory packed and pruned after the parent was listed does not go missing silently
  def test_a_directory_packed_and_pruned_meanwhile
    done = false
    result = snapshot { |event|
      if event.path == "cam/2021" and not done
        done = true
        TarStore.pack(File.join(@source, "cam/2022"))
        TarStore.prune(File.join(@source, "cam/2022"))
      end
    }
    event = result.events.find { |event| event.path == "cam/2022" }
    assert_equal :fail, event.action
    assert_match(/gone while/, event.detail)
    refute result.finished
    result = snapshot
    assert result.finished
    assert_equal "2022 0900", TarStore.open(File.join(@dest, "cam/2022.tar")) { |archive| archive.read("2022/01/0900.jpg") }
  end


  # a tar of the source that can not be looked at is told, not taken as missing
  def test_a_tar_that_can_not_be_looked_at
    bad = File.join(@source, "cam/old.tar")
    original = File.method(:lstat)
    File.define_singleton_method(:lstat) { |path| path.to_s == bad ? raise(Errno::EIO, path.to_s) : original.call(path) }
    begin
      plain   = snapshot
      FileUtils.rm_rf(@dest)
      skipped = snapshot(skip_unreadable: true)
    ensure
      File.define_singleton_method(:lstat, original)
    end
    assert_includes plain.events.map { |event| [event.path, event.action] }, ["cam/old.tar", :fail]
    assert_includes skipped.events.map { |event| [event.path, event.action] }, ["cam/old.tar", :unread]
    assert skipped.ok?, skipped.events.select { |event| event.action == :fail }.inspect
  end


  # the sha256 of each member in the index of a tar ("-" for none)
  def digests_in (index)
    return member_lines(index).map { |line| fields = line.split("\t"); [fields[0], fields[4]] }.to_h
  end

  # a member the source index has no sha256 for was never checked: the copy does not say it was
  def test_a_member_never_checked_stays_unchecked
    old = File.join(@source, "cam/old.tar")
    File.unlink(old + ".idx")
    TarStore::Index.rebuild(old)
    assert_equal({ "old/a.txt" => "-" }, digests_in(old + ".idx"))
    assert snapshot.ok?
    assert_equal({ "old/a.txt" => "-" }, digests_in(File.join(@dest, "cam/old.tar.idx")))
    refute_includes digests_in(File.join(@dest, "cam/2021.tar.idx")).values, "-"
    assert_equal expected_view, view(@dest)
  end


  # a stopped copy that makes the index of its tar again does not say a member was checked either
  def test_a_member_never_checked_stays_unchecked_in_an_index_made_again
    old = File.join(@source, "cam/old.tar")
    File.unlink(old + ".idx")
    TarStore::Index.rebuild(old)
    snapshot
    put_mark_back
    File.unlink(File.join(@dest, "cam/old.tar.idx"))
    result = snapshot
    assert result.ok?
    assert_equal ["cam/old"], result.events.select { |event| event.action == :index }.map { |event| event.path }
    assert_equal({ "old/a.txt" => "-" }, digests_in(File.join(@dest, "cam/old.tar.idx")))
  end


  # a tar left without its index is compared with the source, then gets its index
  def test_a_tar_left_without_its_index_gets_one_after_the_source_is_compared
    snapshot
    put_mark_back
    index = File.join(@dest, "cam/2021.tar.idx")
    File.unlink(index)
    result = snapshot
    assert result.ok?, result.events.inspect
    assert_equal ["cam/2021"], result.events.select { |event| event.action == :index }.map { |event| event.path }
    assert File.file?(index)
    assert_equal expected_view, view(@dest)
  end

  # a tar left by a stop that no longer holds what the source holds gets no index
  def test_a_tar_left_that_differs_from_the_source_gets_no_index
    snapshot
    put_mark_back
    tar = File.join(@dest, "cam/2021.tar")
    File.unlink(tar + ".idx")
    data   = File.binread(tar)
    entry  = File.open(tar, "rb") { |file| TarStore::Scanner.scan(file).entries.first }
    data[entry.offset] = ( data[entry.offset] == "x" ) ? "y" : "x"
    mtime = File.mtime(tar)
    mode  = File.stat(tar).mode
    File.chmod(0600, tar)
    File.binwrite(tar, data)
    File.chmod(mode & 07777, tar)
    File.utime(mtime, mtime, tar)
    result = snapshot
    refute result.ok?
    assert_match(/the tar left by the last run does not hold what the source holds now/,
                 result.events.map(&:detail).compact.join("\n"))
    refute File.exist?(tar + ".idx")
  end

end
