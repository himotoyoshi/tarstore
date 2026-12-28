require_relative "../helper"
require "stringio"

#
# repack: the tar and the late files of a directory merged into one new D.tar,
# in place, safely.
#
#   store/tarstore.yml       depth: 1
#   store/D.tar (+ .idx)     a.txt, b.txt, sub/c.txt, empty/ (packed, loose files pruned)
#   store/E.tar (+ .idx)     a directory that needs nothing
#
class RepackTest < TarStoreTest

  class Stopped < Exception
  end

  def setup
    super
    @root = make_store
    @d    = File.join(@root, "D")
    write_file(File.join(@d, "a.txt"), "A-base")
    write_file(File.join(@d, "b.txt"), "B-base")
    write_file(File.join(@d, "sub/c.txt"), "C-base")
    FileUtils.mkdir_p(File.join(@d, "empty"))
    TarStore.pack(@d)
    FileUtils.rm_rf(@d)
    write_file(File.join(@root, "E/e.txt"), "E")
    TarStore.pack(File.join(@root, "E"))
    FileUtils.rm_rf(File.join(@root, "E"))
  end

  def tar (name = "D.tar")
    return File.join(@root, name)
  end

  # files that came late into the directory: { "a.txt" => content }
  def late_files (files)
    files.each { |name, content| write_file(File.join(@d, name), content) }
  end

  # a D.tar.repack that repack did not leave: files only, no directory entries
  def foreign_tar (files, mtime = TarBuilder::MTIME + 60)
    members = files.map { |name, content|
      TarStore::TarWriter::Member.new(name, :file, 0644, Process.uid, Process.gid, "", "", mtime,
                                      content.bytesize, nil, nil, name,
                                      proc { |&block| block.call(StringIO.new(content.b)) })
    }
    TarStore::TarWriter.new(tar("D.tar.repack")).write(members)
    return tar("D.tar.repack")
  end

  # what the store shows under D: name => [size, mtime, content]
  def view
    store = TarStore::Store.new(@root)
    begin
      return store.names(prefix: "D/").map { |name|
        stat = store.locate(name)
        [name, [stat.size, stat.mtime, store.read(name)]]
      }.to_h
    ensure
      store.close
    end
  end

  # every tar of the directory has an index that fits it (a part left by a kill is no tar of the store)
  def assert_no_tar_without_index
    Dir.children(@root).each { |name|
      next unless name.end_with?(".tar") and not name.start_with?(".tarstore-")
      path = File.join(@root, name)
      assert TarStore::Index.exists_for?(path, File.stat(path)), "#{name} has no index"
    }
  end

  def tars
    return Dir.children(@root).select { |name| name.start_with?("D.") }.sort
  end

  def repack (*directories, stop_at: nil, **options)
    repacker = TarStore::Repacker.new(**options)
    unless stop_at.nil?
      repacker.define_singleton_method(:reached) { |stage| raise Stopped if stage == stop_at }
    end
    if directories.empty?
      return repacker.on_store(@root)
    end
    return repacker.on_directories(directories)
  end

  def action_of (result, label = "D")
    found = result.events.find { |directory| directory.path == label }
    return found && [found.action, found.detail]
  end

  # ----- which directories are touched (5.3) -----------------------------------

  def test_a_directory_with_its_tar_only_is_left_alone
    before = File.stat(tar)
    result = repack
    assert_equal :skip, action_of(result)[0]
    assert_equal :skip, action_of(result, "E")[0]
    assert_equal [before.ino, before.mtime], [File.stat(tar).ino, File.stat(tar).mtime]
    assert result.ok?
  end

  def test_loose_files_that_the_tar_holds_are_left_to_prune
    write_file(File.join(@d, "a.txt"), "A-base")
    assert_equal :skip, action_of(repack)[0]
    assert File.exist?(File.join(@d, "a.txt"))
  end

  def test_a_directory_of_loose_files_only_is_left_to_seal
    write_file(File.join(@root, "F/f.txt"), "F")
    assert_equal :skip, action_of(repack, "F")[0]
    refute File.exist?(tar("F.tar"))
  end

  # a D.tar.repack that holds less than D.tar is not one a run of repack left
  def test_a_d_tar_repack_that_repack_did_not_leave_is_not_touched
    foreign_tar({ "D/a.txt" => "A-other" })
    inode  = File.stat(tar).ino
    result = repack
    assert_equal :fail, action_of(result)[0], action_of(result).inspect
    assert_match(/D\.tar\.repack is there, but it is not a tar that repack left/, action_of(result)[1])
    assert_equal ["D.tar", "D.tar.idx", "D.tar.repack", "D.tar.repack.idx"], tars
    assert_equal inode, File.stat(tar).ino
  end

  def test_late_files_are_merged
    late_files("b.txt" => "B-loose, newer", "new/d.txt" => "D-late")
    before   = view
    untouched = File.stat(tar("E.tar"))
    result   = repack
    assert result.ok?, result.events.map(&:to_a).inspect
    assert_equal :repack, action_of(result)[0]
    assert_equal ["D.tar", "D.tar.idx"], tars
    assert_equal before, view
    assert TarStore.verify(tar).ok?
    # the loose file stays: prune removes it, now that the tar holds it
    assert File.exist?(File.join(@d, "b.txt"))
    assert TarStore.prune(@d).ok?
    refute File.exist?(File.join(@d, "b.txt"))
    assert_equal before, view
    e = File.stat(tar("E.tar"))
    assert_equal [untouched.ino, untouched.mtime], [e.ino, e.mtime]
    # the directory entries of D.tar are kept
    assert_includes `tar tf #{tar}`.lines.map(&:chomp), "D/empty/"
  end

  def test_directories_given_by_name
    late_files("a.txt" => "A-late")
    before = view
    result = repack(@d)
    assert_equal :repack, action_of(result, @d)[0]
    assert_equal before, view
  end

  def test_a_d_tar_repack_of_another_kind_without_d_tar_is_not_touched
    foreign_tar({ "D/a.txt" => "A-late" })
    File.unlink(tar, tar + ".idx")
    result = repack
    assert_equal :fail, action_of(result)[0]
    assert_equal ["D.tar.repack", "D.tar.repack.idx"], tars
  end

  # a D.tar.repack that looks like one repack made does not let a D.tar without an index go
  def test_a_tar_without_its_index_is_not_removed_when_going_on
    File.unlink(tar("D.tar.idx"))
    builder = TarBuilder.new
    builder.member("D/", typeflag: "5")
    ["D/a.txt", "D/b.txt", "D/sub/c.txt"].each { |name| builder.file(name, "newer") }
    builder.finish.write(tar("D.tar.repack"), index: true)
    result = repack
    refute result.ok?
    assert_match(/D\.tar has no index/, action_of(result)[1])
    assert File.exist?(tar("D.tar.repack"))
    assert File.exist?(tar("D.tar"))
  end

  def test_a_tar_without_its_index
    foreign_tar({ "D/a.txt" => "A-late" })
    File.unlink(tar("D.tar.repack.idx"))
    assert_match(/no index/, action_of(repack)[1])
    assert File.exist?(tar("D.tar.repack"))
  end

  def test_a_dry_run_writes_nothing
    late_files("a.txt" => "A-late")
    listing = tars
    result  = repack(dry_run: true)
    assert_equal :repack, action_of(result)[0]
    assert_equal listing, tars
  end

  def test_outside_a_store
    directory = packed_directory("2030")
    assert_raises(TarStore::Error) { repack(directory) }
  end

  # a D.tar only its owner can read gives a D.tar and an index only its owner can read
  def test_modes_follow_the_base_tar
    late_files("a.txt" => "A-late")
    File.chmod(0400, tar)
    assert repack.ok?
    assert_equal 0400, File.stat(tar).mode & 0777
    assert_equal 0600, File.stat(tar + ".idx").mode & 0777
  end

  # a wrong directory after a right one: nothing is repacked, not the first alone with its result lost
  def test_every_directory_is_checked_first
    late_files("a.txt" => "A-late")
    directory = packed_directory("2030")
    assert_raises(TarStore::Error) { repack(@d, directory) }
    assert_equal ["D.tar", "D.tar.idx"], tars
  end

  def test_the_lock_of_the_store
    late_files("a.txt" => "A-late")
    File.open(File.join(@root, ".tarstore.lock"), File::RDWR | File::CREAT) { |lock|
      assert lock.flock(File::LOCK_EX | File::LOCK_NB)
      assert_raises(TarStore::Error) { repack }
      assert_raises(TarStore::Error) { repack(@d) }
    }
    assert_equal ["D.tar", "D.tar.idx"], tars
  end

  # a name D.tar.repack that is taken, by a link, is not written over
  def test_a_link_at_the_name_of_the_new_tar
    late_files("a.txt" => "A-late")
    File.symlink("nowhere", tar("D.tar.repack"))
    before = view
    result = repack
    assert_equal :fail, action_of(result)[0]
    assert_match(/D\.tar\.repack is there/, action_of(result)[1])
    assert_equal before, view
    assert File.symlink?(tar("D.tar.repack"))
  end

  # ----- stopped anywhere (5.4, 5.5) ---------------------------------------

  STAGES = [:made, :checked, [:removed, 1], :index_written, :named, :index_named, :done].freeze

  def test_stopped_at_each_step_and_run_again
    STAGES.each { |stage|
      teardown
      setup
      late_files("a.txt" => "A-late", "new/d.txt" => "D-late", "b.txt" => "B-loose, newer")
      before = view
      assert_raises(Stopped, stage.inspect) { repack(stop_at: stage) }
      assert_equal before, view, stage.inspect
      # between the name of D.tar and that of its index, D.tar alone has none;
      # the new tar under its own name still has its own, and readers see the same
      assert_no_tar_without_index unless stage == :named
      result = repack
      assert result.ok?, "#{stage.inspect}: #{result.events.map(&:to_a).inspect}"
      assert_equal ["D.tar", "D.tar.idx"], tars, stage.inspect
      assert_equal before, view, stage.inspect
      assert TarStore.verify(tar).ok?, stage.inspect
    }
  end

  # after D.tar was removed, only D.tar.repack is left: status advises repack and tells no index without its tar
  [[:removed, 1], :index_named_first].each { |stage|
    define_method("test_status_advises_repack_when_stopped_at_#{Array(stage).join("_")}") {
      late_files("a.txt" => "A-late")
      assert_raises(Stopped) { repack(stop_at: stage) }
      refute File.exist?(tar)
      store = TarStore::Store.new(@root)
      begin
        found = store.status.find { |status| status.path == "D" }
        assert_equal ["repack"], found.next
        assert_equal [], store.orphan_indexes
      ensure
        store.close
      end
      status, out, err = tarstore("status", @root)
      assert_equal 0, status
      assert_match(/^D .* repack$/, out)
      refute_match(/an index without its tar/, err)
    }
  }

  # a D.tar made by pack beside the D.tar.repack of a run that stopped would keep repack from going on
  def test_pack_refuses_while_d_tar_repack_is_there
    late_files("a.txt" => "A-late")
    assert_raises(Stopped) { repack(stop_at: [:removed, 1]) }
    write_file(File.join(@d, "new.txt"), "new")
    before = view
    error  = assert_raises(TarStore::PackError) { TarStore.pack(@d) }
    assert_match(/D\.tar\.repack is there: a run of tarstore repack stopped; run tarstore repack/, error.message)
    refute File.exist?(tar)
    result = TarStore.seal(@root, seal_after: 0, include_last: true)
    assert_match(/has D\.tar\.repack but no D\.tar: .*run tarstore repack/, result.events.find { |event| event.path == "D" }.detail)
    assert_match(/only D\.tar\.repack: .*run tarstore repack/, TarStore.prune(@d).events[0].detail)
    assert repack.ok?
    assert_equal ["D.tar", "D.tar.idx"], tars
    assert_equal before, view
  end

  # files that come late while it is stopped: it goes on, and the directory is made again
  def test_late_files_while_it_is_stopped
    late_files("a.txt" => "A-late")
    assert_raises(Stopped) { repack(stop_at: [:removed, 1]) }
    write_file(File.join(@d, "c-late.txt"), "late")
    before = view
    result = repack
    assert result.ok?, result.events.map(&:to_a).inspect
    assert_equal ["D.tar", "D.tar.idx"], tars
    assert_equal before, view
    assert TarStore.open(tar) { |archive| archive.include?("D/c-late.txt") }
  end

  # each step on a tar is said with the tar it is about
  def test_the_lines_name_the_tars
    late_files("a.txt" => "A-late")
    log = StringIO.new
    assert repack(log: log).ok?
    assert_equal ["wrote #{tar("D.tar.repack")}",
                  "removed #{tar("D.tar")} (merged into D.tar.repack)",
                  "named #{tar("D.tar.repack")} as D.tar"], log.string.lines.map(&:chomp)
  end

  # where links can not be made, the tar is renamed: no index of the name D.tar.repack is left
  def test_without_hard_links
    late_files("a.txt" => "A-late")
    before   = view
    original = File.method(:link)
    File.define_singleton_method(:link) { |*_| raise Errno::EPERM, "no links here" }
    begin
      result = repack
    ensure
      File.define_singleton_method(:link, original)
    end
    assert result.ok?, result.events.map(&:to_a).inspect
    assert_equal ["D.tar", "D.tar.idx"], tars
    assert_equal before, view
  end

  # where links can not be made too, a stop on the way to D.tar never leaves it without its index
  [:index_named_first, :named].each { |stage|
    define_method("test_without_hard_links_stopped_at_#{stage}") {
      late_files("a.txt" => "A-late")
      before   = view
      original = File.method(:link)
      File.define_singleton_method(:link) { |*_| raise Errno::EPERM, "no links here" }
      begin
        assert_raises(Stopped) { repack(stop_at: stage) }
        assert_equal before, view
        result = repack
      ensure
        File.define_singleton_method(:link, original)
      end
      assert result.ok?, result.events.map(&:to_a).inspect
      assert_equal ["D.tar", "D.tar.idx"], tars
      assert_equal before, view
      assert_equal 0, TarStore.verify(tar).unchecked
    }
  }

  # the index of D.tar is named before D.tar: a stop between the two shows nothing new to a reader
  def test_index_named_before_d_tar
    late_files("a.txt" => "A-late")
    before = view
    assert_raises(Stopped) { repack(stop_at: :index_named_first) }
    assert File.exist?(tar + ".idx")
    refute File.exist?(tar)
    assert_equal before, view
    assert repack.ok?
    assert_equal ["D.tar", "D.tar.idx"], tars
    assert_equal before, view
  end

  # a reader that remembers D.tar.repack meets it gone, as repack removes that name: it looks again
  def test_a_reader_looks_again_when_d_tar_repack_is_gone
    late  = foreign_tar({ "D/a.txt" => "A-new" })
    store = TarStore::Store.new(@root)
    assert_equal "A-new", store.read("D/a.txt")
    File.unlink(late)
    assert_equal "A-base", store.read("D/a.txt")
    store.close
  end

  # indexes under the directory of indexes: those of D.tar.repack go from every place when its name goes
  def test_indexes_in_the_directory_of_indexes
    indexes = File.join(@dir, "indexes")
    File.binwrite(File.join(@root, "tarstore.yml"), "depth: 1\nindex_dir: #{indexes}\n")
    late_files("a.txt" => "A-late")
    assert_raises(Stopped) { repack(stop_at: :checked) }
    store_indexes = TarStore::Config.load(@root).index_dir_given(nil)
    places = TarStore::Index.candidates(tar("D.tar.repack"), index_dir: store_indexes)
    assert_equal File.join(indexes, "D.tar.repack.idx"), places[1]
    found = places.find { |place| File.exist?(place) }
    refute_nil found
    # an index in the other place too: it goes as well
    other = ( places - [found] )[0]
    FileUtils.mkdir_p(File.dirname(other))
    FileUtils.cp(found, other)
    before = view
    assert repack.ok?
    places.each { |place| refute File.exist?(place), place }
    assert_equal ["D.tar", "D.tar.idx"], tars.reject { |name| name == "D" }
    assert_equal before, view
  end


  def test_late_files_beside_the_tar_only
    write_file(File.join(@d, "a.txt"), "A-loose, newer")
    before = view
    assert_equal :repack, action_of(repack)[0]
    assert_equal ["D.tar", "D.tar.idx"], tars
    assert_equal before, view
    assert_equal "A-loose, newer", TarStore.open(tar) { |archive| archive.read("D/a.txt") }
  end

  # a D.tar.repack that holds every file but has no directory entry D/ is not taken for a run that stopped
  def test_a_d_tar_repack_without_the_directory_entry_is_not_taken_for_a_stopped_run
    foreign_tar({ "D/a.txt" => "A-late", "D/b.txt" => "B-late", "D/sub/c.txt" => "C-late" })
    result = repack(dry_run: true)
    assert_equal :fail, action_of(result)[0]
    assert_match(/not a tar that repack left/, action_of(result)[1])
  end

  # files not yet pruned hide the members of the same content: nothing is dropped
  def test_files_of_the_same_content_do_not_count_as_dropped
    write_file(File.join(@d, "a.txt"), "A-base")
    write_file(File.join(@d, "b.txt"), "B-base")
    write_file(File.join(@d, "sub/c.txt"), "C-base")
    write_file(File.join(@d, "d.txt"), "D-late")
    result = repack(dry_run: true)
    assert_equal [:repack, "would write 4 files, 1 of them late; hidden members left out: 0"], action_of(result)
  end

  # another content, even of the same size, is an older version: dropped
  def test_files_of_another_content_count_as_dropped
    write_file(File.join(@d, "a.txt"), "A-base")
    write_file(File.join(@d, "b.txt"), "B-newr")
    write_file(File.join(@d, "sub/c.txt"), "C-base, longer")
    result = repack(dry_run: true)
    assert_equal [:repack, "would write 3 files, 2 of them late; hidden members left out: 2"], action_of(result)
  end

  def test_the_command
    late_files("a.txt" => "A-late")
    status, out, = tarstore("repack", "--store", @root)
    assert_equal 0, status
    assert_match(/^repack #{Regexp.escape(@d)}|^repack D: /, out)
    assert_match(/1 repack, 1 skip, 0 NG/, out)
    status, out, = tarstore("repack", "-q", @d)
    assert_equal 0, status
    assert_equal "0 repack, 1 skip, 0 NG\n", out
    status, = tarstore("repack")
    assert_equal 2, status
  end


  # a pack that does not take the lock makes D.tar right before repack names its own: neither index is lost
  def test_a_d_tar_made_meanwhile_is_left_alone
    late_files("a.txt" => "A-late")
    other = File.join(@dir, "other.tar")
    FileUtils.cp(tar, other)
    FileUtils.cp(tar + ".idx", other + ".idx")
    d_tar    = tar
    repacker = TarStore::Repacker.new
    repacker.define_singleton_method(:reached) { |stage|
      if stage == [:removed, 1]
        # D.tar removed by repack; someone else's D.tar comes, with its index
        File.link(other + ".idx", d_tar + ".idx")
        File.link(other, d_tar)
      end
      stage
    }
    result = repacker.on_store(@root)
    assert_equal :fail, action_of(result)[0]
    assert_match(/made by someone else/, action_of(result)[1])
    assert_no_tar_without_index
    assert File.exist?(tar("D.tar.repack"))
    # the next run goes on: the new tar holds every name of the other one
    assert repack.ok?
    assert_equal ["D.tar", "D.tar.idx"], tars
  end


  # ----- fixes from the second review -----

  # a tar of the directory that can not be looked at is not taken as missing
  def test_a_tar_that_can_not_be_looked_at
    foreign_tar({ "D/a.txt" => "A-late" })
    bad = tar("D.tar.repack")
    original = File.method(:lstat)
    File.define_singleton_method(:lstat) { |path| path.to_s == bad ? raise(Errno::EIO, path.to_s) : original.call(path) }
    begin
      result = repack
    ensure
      File.define_singleton_method(:lstat, original)
    end
    assert_equal :fail, action_of(result)[0]
    assert_match(/can not look at .*D\.tar\.repack/, action_of(result)[1])
    assert_includes tars, "D.tar.repack"
  end

  # a member of a tar whose index has no sha256 is checked against what verify read
  def test_contents_are_checked_against_verify
    late_files("b.txt" => "B-late")
    old   = tar
    index = TarStore::Index.open(old + ".idx")
    entries = []
    index.each { |entry| entries << TarStore::Entry.new(entry.name, entry.offset, entry.size, entry.mtime, nil) }
    tar_size, tar_mtime = index.tar_size, index.tar_mtime
    index.close
    File.chmod(0644, old + ".idx")
    TarStore::Index.write(old + ".idx", entries, tar_size, tar_mtime)
    offset = entries.find { |entry| entry.name == "D/a.txt" }.offset
    repacker = TarStore::Repacker.new
    verify = repacker.method(:verify_tars)
    repacker.define_singleton_method(:verify_tars) { |tar_directory, **options|
      result = verify.call(tar_directory, **options)
      # the content changes in place after verify, keeping the size and the time
      stat = File.stat(old)
      File.chmod(0644, old)
      File.open(old, "r+b") { |file| file.seek(offset); file.write("X-base") }
      File.utime(stat.atime, stat.mtime, old)
      result
    }
    result = repacker.on_store(@root)
    assert_equal :fail, action_of(result)[0]
    assert_match(/differs/, action_of(result)[1])
    assert_equal ["D.tar", "D.tar.idx"], tars
  end

  # an index left in the directory of indexes given goes with its tar too
  def test_an_index_in_the_directory_of_indexes_given
    given = File.join(@dir, "given")
    late_files("a.txt" => "A-late")
    stale = TarStore::Index.candidates(tar("D.tar"), index_dir: given)[1]
    FileUtils.mkdir_p(File.dirname(stale))
    FileUtils.cp(tar("D.tar.idx"), stale)
    assert repack(index_dir: given).ok?
    refute File.exist?(stale)
  end

  # the environment variable of 1.0 is no longer read
  def test_the_environment_variable_is_not_read
    other = File.join(@dir, "other")
    before = ENV["TARSTORE_INDEX_DIR"]
    ENV["TARSTORE_INDEX_DIR"] = other
    begin
      assert_equal [tar("D.tar") + ".idx"], TarStore::Index.candidates(tar("D.tar"))
    ensure
      ENV["TARSTORE_INDEX_DIR"] = before
    end
  end

  # a header whose uid can not be read is not copied as root's
  def test_an_owner_field_that_can_not_be_read
    data = File.binread(tar)
    at   = data.index("D/a.txt".b)
    block = data[at, 512]
    block[108, 8] = "zzzzzzz\0"
    block[148, 8] = " " * 8
    block[148, 8] = format("%06o\0 ", block.sum(32))
    data[at, 512] = block
    File.chmod(0644, tar)
    File.binwrite(tar, data)
    TarStore::Index.rebuild(tar)
    late_files("b.txt" => "B-late")
    result = repack
    assert_equal :fail, action_of(result)[0]
    assert_match(/uid that can not be read/, action_of(result)[1])
  end


  # the sha256 of each member in the index of a tar ("-" for none)
  def digests_in (index)
    return File.readlines(index).reject { |line| line.start_with?("#") }
               .map { |line| fields = line.chomp.split("\t"); [fields[0], fields[4]] }.to_h
  end

  # a member the old index has no sha256 for was never checked: the new index does not say it was
  def test_a_member_never_checked_stays_unchecked
    File.unlink(tar + ".idx")
    TarStore::Index.rebuild(tar)
    late_files("a.txt" => "A-late")
    assert_equal :repack, repack(@d).events[0].action
    digests = digests_in(tar + ".idx")
    assert_equal "-", digests["D/b.txt"]
    assert_equal "-", digests["D/sub/c.txt"]
    assert_equal Digest::SHA256.hexdigest("A-late"), digests["D/a.txt"]
  end

end
