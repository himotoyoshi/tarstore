require_relative "../helper"
require "stringio"

#
# A store of two cameras, a year per directory (depth 2, series_depth 1):
#
#   root/camA/2019/  2020/  2021/      root/camB/2020/  2021/
#
# Every file is old (TarBuilder::MTIME); NOW is 90 days from the present.
#
class SealTest < TarStoreTest

  # the files are made now with old times; their change times are the present
  NOW = Time.at(Time.now.to_i + 90 * 86400)

  def setup
    super
    @root = File.join(@dir, "root")
    { "camA" => ["2019", "2020", "2021"], "camB" => ["2020", "2021"] }.each { |camera, years|
      years.each { |year|
        ["01/0900.jpg", "01/0910.jpg", "02/0900.jpg"].each { |name|
          add("#{camera}/#{year}/#{name}", "#{camera} #{year} #{name}")
        }
      }
    }
    settle
  end

  def add (path, content, mtime = TarBuilder::MTIME)
    return write_file(File.join(@root, path), content, mtime)
  end

  # makes every directory look as old as its files
  def settle
    old = Time.at(TarBuilder::MTIME)
    Dir.glob("**/", base: @root).each { |name| File.utime(old, old, File.join(@root, name)) }
    return nil
  end

  def seal (**options)
    options = { :depth => 2, :series_depth => 1, :seal_after => 86400, :now => NOW }.merge(options)
    return TarStore.seal(@root, **options)
  end

  def tars
    return Dir.glob("**/*.tar", base: @root).sort
  end

  def loose_files
    return Dir.glob("**/*", base: @root).select { |name| File.file?(File.join(@root, name)) }
              .reject { |name| name =~ /\.tar(\.idx)?\z/ or name.start_with?(".") or name == "tarstore.yml" }.sort
  end

  def store_view
    store = TarStore::Store.new(@root, depth: 2)
    begin
      return store.names.map { |name| [name, store.read(name)] }
    ensure
      store.close
    end
  end

end

class TestSeal < SealTest

  # a tree copied in keeps its old times, but its change times are new: skipped, and said why
  def test_a_tree_just_copied_in_is_skipped_with_why
    result = seal(now: Time.now)
    detail = result.events.find { |event| event.path == "camA/2019" }.detail
    assert_match(/changed \d+ seconds ago, though the times of its files are older \(copied in.*tarstore pack takes it now/, detail)
  end

  # a directory on the way that can not be listed makes the run a failure in every command
  def test_a_directory_that_can_not_be_listed_is_a_failure
    skip "root lists any directory" if Process.euid == 0
    seal
    File.write(File.join(@root, "tarstore.yml"), "depth: 2\nseal_after: 86400\n")
    closed = File.join(@root, "camB")
    File.chmod(0000, closed)
    begin
      result = seal
      refute result.ok?
      assert_equal [["camB", :fail]], result.events.select { |event| event.action == :fail }.map { |event| [event.path, event.action] }
      assert_match(/can not be listed: permission denied/, result.events.find { |event| event.path == "camB" }.detail)
      refute TarStore.prune(store: @root).ok?
      refute TarStore.repack(store: @root).ok?
      out = StringIO.new
      err = StringIO.new
      assert_equal 1, TarStore::CLI.run(["status", @root], out: out, err: err)
      assert_match(/camB: can not be listed/, err.string)
      into = File.join(@dir, "out")
      Dir.mkdir(into)
      refute TarStore.unpack(store: @root, into: into).ok?
    ensure
      File.chmod(0755, closed)
    end
  end

  def test_closed_directories_are_packed_and_the_last_of_each_series_is_left
    before = store_view
    result = seal
    assert result.ok?
    assert_equal ["camA/2019", "camA/2020", "camB/2020"], paths(result, :seal)
    assert_equal ["camA/2021", "camB/2021"], paths(result, :skip)
    assert_equal ["camA/2019.tar", "camA/2020.tar", "camB/2020.tar"], tars
    tars.each { |tar| assert TarStore.verify(File.join(@root, tar)).ok?, tar }
    assert_equal 15, loose_files.size     # nothing is removed
    assert_equal before, store_view
    assert File.file?(File.join(@root, ".tarstore.lock"))
    assert_empty store_view.map { |name, _| name }.grep(/lock/)

    # a second run has nothing to do, and says nothing about sealed directories
    again = seal
    assert_empty paths(again, :seal)
    assert_equal ["camA/2021", "camB/2021"], again.events.map { |event| event.path }
  end

  def test_one_series_for_the_whole_store
    result = seal(depth: 2, series_depth: 0)
    # only camB/2021 is the last; camA/2021 is packed like any other
    assert_equal ["camA/2019", "camA/2020", "camA/2021", "camB/2020"], paths(result, :seal)
    assert_equal ["camB/2021"], paths(result, :skip)
  end

  def test_include_last
    result = seal(include_last: true)
    assert_equal 5, paths(result, :seal).size
    assert_empty paths(result, :skip)
  end

  # a sealed tar without its index is said, also when seal does nothing else with it
  def test_a_sealed_tar_without_its_index_is_said
    seal(include_last: true)
    File.unlink(File.join(@root, "camA/2019.tar.idx"))
    result = seal(include_last: true)
    refute result.ok?
    failed = result.events.find { |event| event.action == :fail }
    assert_equal "camA/2019", failed.path
    assert_match(/2019\.tar has no index: make one with tarstore index/, failed.detail)
  end

  # a tar the store does not read is a failure to be seen,
  # and its loose files stay
  def test_a_tar_left_without_an_index_is_a_failure
    Dir.mkdir(File.join(@root, "camA/2019.tar.idx"))       # the index can not be put there
    result = seal(remove_sealed: true, remove_after: 0)
    refute result.ok?
    failed = result.events.find { |event| event.action == :fail }
    assert_equal "camA/2019", failed.path
    assert_match(/no place to write the index \(is a directory: .*\): no tar is made/, failed.detail)
    refute File.exist?(File.join(@root, "camA/2019.tar"))
    assert File.file?(File.join(@root, "camA/2019/01/0900.jpg"))
    assert_equal ["camA/2020", "camB/2020"], paths(result, :seal)
  end

  def test_directory_written_lately_waits
    add("camA/2019/03/late.jpg", "just arrived", NOW.to_i - 100)
    settle
    result = seal
    refute_includes paths(result, :seal), "camA/2019"
    event = result.events.find { |found| found.path == "camA/2019" }
    assert_equal :skip, event.action
    assert_match(/written 100 seconds ago/, event.detail)
    refute File.exist?(File.join(@root, "camA/2019.tar"))
  end

  def test_file_copied_in_with_an_old_time_makes_the_directory_wait
    # the file itself looks old, but its directory was just written
    add("camA/2019/01/0920.jpg", "copied with cp -p")
    result = seal(now: Time.now)
    assert_equal :skip, result.events.find { |found| found.path == "camA/2019" }.action
  end

  def test_dry_run_writes_nothing
    result = seal(dry_run: true)
    assert_equal ["camA/2019", "camA/2020", "camB/2020"], paths(result, :seal)
    assert_match(/would pack 3 files/, result.events[0].detail)
    assert_empty tars
    refute File.exist?(File.join(@root, ".tarstore.lock"))
  end

  def test_settings_come_from_the_file
    File.write(File.join(@root, "tarstore.yml"), "depth: 2\nseries_depth: 1\nseal_after: 86400\n")
    result = TarStore.seal(@root, now: NOW)
    assert_equal 3, paths(result, :seal).size
    assert_raises(ArgumentError) { TarStore.seal(File.join(@root, "camA")) }
    File.write(File.join(@root, "tarstore.yml"), "depth: 2\n")
    assert_raises(ArgumentError) { TarStore.seal(@root) }
  end

  def test_two_runs_at_once
    File.open(File.join(@root, ".tarstore.lock"), File::RDWR | File::CREAT) { |lock|
      assert lock.flock(File::LOCK_EX | File::LOCK_NB)
      error = assert_raises(TarStore::Error) { seal }
      assert_match(/is writing in/, error.message)
    }
    assert_empty tars
    assert seal.ok?
  end

  def test_one_bad_directory_does_not_stop_the_others
    skip "running as root" if Process.uid == 0
    path = File.join(@root, "camA/2019/01/0900.jpg")
    File.chmod(0000, path)
    begin
      result = seal
      refute result.ok?
      assert_equal ["camA/2019"], paths(result, :fail)
      assert_equal ["camA/2020", "camB/2020"], paths(result, :seal)
      refute File.exist?(File.join(@root, "camA/2019.tar"))
    ensure
      File.chmod(0644, path)
    end
    # the next run picks it up
    assert_equal ["camA/2019"], paths(seal, :seal)
  end

  def test_leftover_part_is_made_again
    File.binwrite(File.join(@root, "camA/.tarstore-part-2019.tar"), "left by a run that was killed")
    result = seal
    assert_includes paths(result, :seal), "camA/2019"
    refute File.exist?(File.join(@root, "camA/.tarstore-part-2019.tar"))
  end

  # 2019.1 is a directory like any other: its tar is 2019.1.tar
  def test_directory_with_a_dot_and_a_number_in_its_name
    add("camA/2019.1/01/0900.jpg", "odd name")
    settle
    result = seal
    event  = result.events.find { |found| found.path == "camA/2019.1" }
    assert_equal :seal, event.action
    assert File.exist?(File.join(@root, "camA/2019.1.tar"))
  end

  def test_links_and_empty_directories_are_left
    Dir.mkdir(File.join(@root, "camA/2018"))
    File.symlink(File.join(@root, "camB/2020"), File.join(@root, "camA/2017"))
    settle
    result = seal
    assert_equal :skip, result.events.find { |found| found.path == "camA/2018" }.action
    refute_includes result.events.map { |event| event.path }, "camA/2017"
  end

  def test_late_files_are_left_to_repack
    seal
    add("camA/2019/01/0920.jpg", "arrived late")
    add("camA/2019/01/0900.jpg", "rewritten after the seal")
    result = seal(now: Time.now + 30 * 86400)
    assert result.ok?
    refute_includes result.events.map { |event| event.path }, "camA/2019"
    refute File.exist?(File.join(@root, "camA/2019.tar.repack"))
    assert_equal "arrived late", File.read(File.join(@root, "camA/2019/01/0920.jpg"))
    # the tar is as it was
    TarStore.open(File.join(@root, "camA/2019.tar")) { |archive|
      assert_equal "camA 2019 01/0900.jpg", archive.read("2019/01/0900.jpg")
      assert_equal 3, archive.count
    }
    assert_raises(ArgumentError) { seal(late: true) }
  end

  def test_remove_sealed_waits_for_remove_after
    before = store_view
    first  = seal(remove_sealed: true, remove_after: 30 * 86400, now: Time.now, seal_after: 0)
    assert_equal 3, paths(first, :seal).size
    assert_empty paths(first, :prune)
    assert_equal 15, loose_files.size

    # the tars were made just now; a month later the originals go
    later  = seal(remove_sealed: true, remove_after: 30 * 86400, now: Time.now + 31 * 86400,
                  seal_after: 400 * 86400)
    assert_equal ["camA/2019", "camA/2020", "camB/2020"], paths(later, :prune)
    assert_match(/removed 3 files \(\d+ bytes\), kept 0/, later.events.find { |found| found.action == :prune }.detail)
    # the totals, as prune gives them
    assert_equal later.events.select { |found| found.action == :prune }.map(&:removed).sum, later.removed
    assert_operator later.removed, :>, 0
    assert_equal 0, later.kept
    assert_equal 0, first.removed
    assert_equal 6, loose_files.size
    refute File.exist?(File.join(@root, "camA/2019"))
    assert_equal before, store_view
    assert_raises(ArgumentError) { seal(remove_sealed: true) }
  end

  def test_command
    File.write(File.join(@root, "tarstore.yml"), "depth: 2\nseries_depth: 1\nseal_after: 0\n")
    out    = StringIO.new
    status = TarStore::CLI.run(["seal", "--dry-run", @root], out: out, err: StringIO.new)
    assert_equal 0, status
    assert_match(/^seal   camA\/2019: would pack 3 files$/, out.string)
    assert_match(/^dry run: 3 seal, 0 prune, 2 skip, 0 NG$/, out.string)
    assert_empty tars

    out    = StringIO.new
    status = TarStore::CLI.run(["seal", "--include-last", @root], out: out, err: StringIO.new)
    assert_equal 0, status
    assert_equal 5, tars.size
    assert_match(/^5 seal, 0 prune, 0 skip, 0 NG$/, out.string)

    assert_equal 2, TarStore::CLI.run(["seal"], out: StringIO.new, err: StringIO.new)
    File.delete(File.join(@root, "tarstore.yml"))
    err = StringIO.new
    # no depth given anywhere: wrong usage, as for status
    assert_equal 2, TarStore::CLI.run(["seal", @root], out: StringIO.new, err: err)
    assert_equal "tarstore: the store has no depth: give --depth or write it in tarstore.yml\n", err.string
    # every command says it in the same words, without the usage
    [["prune", "--store", @root], ["repack", "--store", @root], ["unpack", "--store", @root],
     ["status", @root]].each { |argv|
      err = StringIO.new
      assert_equal 2, TarStore::CLI.run(argv, out: StringIO.new, err: err), argv.join(" ")
      assert_equal "tarstore: the store has no depth: give --depth or write it in tarstore.yml\n", err.string, argv.join(" ")
    }

    # repack DIR takes the depth from the file only; also a wrong use
    File.write(File.join(@root, "tarstore.yml"), "seal_after: 0\n")
    err = StringIO.new
    assert_equal 2, TarStore::CLI.run(["repack", File.join(@root, "camA/2019")], out: StringIO.new, err: err)
    assert_equal "tarstore: the store #{@root} has no depth: write it in tarstore.yml\n", err.string

    # seal_after has no option: the file is the one place to give it
    File.write(File.join(@root, "tarstore.yml"), "depth: 2\n")
    err = StringIO.new
    assert_equal 2, TarStore::CLI.run(["seal", @root], out: StringIO.new, err: err)
    assert_equal "tarstore: the store has no seal_after: write it in tarstore.yml\n", err.string

    # a series_depth of the file that does not go with --depth is a mistake in the file, as Config says it
    File.write(File.join(@root, "tarstore.yml"), "series_depth: 1\nseal_after: 0\n")
    err = StringIO.new
    assert_equal 1, TarStore::CLI.run(["seal", "--depth", "1", @root], out: StringIO.new, err: err)
    assert_equal "tarstore: #{File.join(@root, "tarstore.yml")}: series_depth should be less than depth (1)\n", err.string
    error = assert_raises(ArgumentError) { TarStore.seal(@root, depth: 1, series_depth: 1) }
    assert_equal "series_depth should be 0 or more, and less than depth (1)", error.message
  end

end

class TestPrune < SealTest

  def setup
    super
    @directory = File.join(@root, "camA/2019")
    @tar       = @directory + ".tar"
    TarStore.pack(@directory)
  end

  def test_files_that_the_tar_holds_are_removed
    before = store_view
    log    = StringIO.new
    result = TarStore.prune(@directory, log: log)
    assert result.ok?
    assert_equal 3, result.removed
    assert_equal 0, result.kept
    refute File.exist?(@directory)
    assert_equal 3, log.string.lines.grep(/\Aremoved .*camA\/2019\/0[12]\/09[01]0\.jpg\n\z/).size
    assert_equal before, store_view
    assert TarStore.verify(@tar).ok?
    # the other directories were not touched
    assert_equal 12, loose_files.size
  end

  # rewritten in place after it was compared, with its time set back: only the change time tells
  def test_a_file_rewritten_after_it_was_compared_stays
    target = File.join(@directory, "01/0910.jpg")
    old    = File.binread(target)
    stat   = File.stat(target)
    hook   = Module.new {
      define_method(:remove_loose) { |loose|
        if loose.path == target
          sleep 0.01
          File.binwrite(target, "X" * old.bytesize)
          File.utime(stat.atime, stat.mtime, target)
        end
        super(loose)
      }
    }
    pruner = TarStore::Pruner.new
    pruner.singleton_class.prepend(hook)
    result = pruner.run([@directory])
    event  = result.events[0]
    assert_equal 2, event.removed
    assert_equal [[target, "changed while it was being checked"]], event.kept
    assert_equal "X" * old.bytesize, File.binread(target)
  end

  # a directory reached through a symbolic link into the store: refused, as the lock would be passed by
  def test_a_path_through_a_link_into_the_store_is_refused
    File.write(File.join(@root, "tarstore.yml"), "depth: 2\n")
    links = File.join(@dir, "links")
    Dir.mkdir(links)
    File.symlink(File.join(@root, "camA"), File.join(links, "camA"))
    error = assert_raises(TarStore::ConfigError) { TarStore.prune(File.join(links, "camA/2019")) }
    assert_match(/is in the store .* through a symbolic link: give its path in the store/, error.message)
    assert File.exist?(File.join(@directory, "01/0910.jpg"))
    assert_equal 1, TarStore::CLI.run(["pack", File.join(links, "camA/2020")], out: StringIO.new, err: StringIO.new)
  end

  # a late tar that comes in while the files are compared: nothing is removed
  def test_a_late_tar_that_comes_meanwhile_stops_the_removal
    late = @directory + ".tar.repack"
    hook = Module.new {
      define_method(:difference) { |loose, archives|
        unless File.exist?(late)
          builder = TarBuilder.new
          builder.file("2019/01/0910.jpg", "newer")
          builder.finish.write(late, index: true)
        end
        super(loose, archives)
      }
    }
    pruner = TarStore::Pruner.new
    pruner.singleton_class.prepend(hook)
    result = pruner.run([@directory])
    refute result.ok?
    assert_match(/its tars changed while it was being pruned/, result.events[0].detail)
    assert_equal 0, result.removed
    assert File.exist?(File.join(@directory, "01/0910.jpg"))
  end

  # a later tar with a file under the name makes it a directory: a reader does not get the loose file
  def test_a_file_that_a_reader_sees_as_a_directory_stays
    builder = TarBuilder.new
    builder.file("2019/01/0910.jpg/inner", "inner")
    builder.finish.write(@directory + ".tar.repack", index: true)
    log    = StringIO.new
    result = TarStore.prune(@directory, log: log)
    assert_equal 2, result.removed
    assert_equal 1, result.kept
    assert File.exist?(File.join(@directory, "01/0910.jpg"))
    assert_match(/0910\.jpg.*a directory in the tars/, log.string)
  end

  # a file moved aside before it is removed keeps its old name at the end of the new one
  def test_the_name_a_file_is_moved_aside_to_tells_its_old_name
    hidden = File.basename(TarStore.temporary_beside(File.join(@directory, "01/0910.jpg"), "prune"))
    assert_match(/\A\.tarstore-prune\.\d+\.[0-9a-f]+\.0910\.jpg\z/, hidden)
    long   = "x" * 250
    hidden = File.basename(TarStore.temporary_beside(File.join(@directory, long), "prune"))
    assert_match(/\A\.tarstore-prune\.\d+\.[0-9a-f]+\z/, hidden)
  end

  # hard links: removing one name sets the change time of the other, which still goes
  def test_hard_linked_files_are_both_removed
    first  = File.join(@directory, "01/0910.jpg")
    second = File.join(@directory, "01/0910-copy.jpg")
    File.unlink(@tar)
    Dir.glob(@tar + ".idx").each { |path| File.unlink(path) }
    File.link(first, second)
    TarStore.pack(@directory)
    result = TarStore.prune(@directory)
    assert result.ok?, result.events.inspect
    assert_equal 0, result.kept
    refute File.exist?(first)
    refute File.exist?(second)
  end

  # a hard-linked file rewritten in place, with its time put back, after the other name went: it stays
  def test_a_hard_linked_file_rewritten_after_the_other_name_went_stays
    first  = File.join(@directory, "01/0910.jpg")
    second = File.join(@directory, "01/0910-copy.jpg")
    File.unlink(@tar)
    Dir.glob(@tar + ".idx").each { |path| File.unlink(path) }
    File.link(first, second)
    TarStore.pack(@directory)
    rewritten = nil
    hook = Module.new {
      define_method(:remove_loose) { |loose|
        result = super(loose)
        if rewritten.nil? and [first, second].include?(loose.path)
          rewritten = ( loose.path == first ) ? second : first
          stat = File.stat(rewritten)
          File.open(rewritten, "r+b") { |file| file.write("X" * stat.size) }
          File.utime(stat.atime, stat.mtime, rewritten)
        end
        result
      }
    }
    pruner = TarStore::Pruner.new
    pruner.singleton_class.prepend(hook)
    result = pruner.run([@directory])
    assert File.exist?(rewritten)
    assert_match(/\AX+\z/, File.binread(rewritten))
    refute_equal 0, result.kept
  end

  # a file the system does not let go stays, and the directory is a failure
  def test_a_file_that_can_not_be_removed_fails_the_directory
    skip "root removes anything" if Process.euid == 0
    month = File.join(@directory, "01")
    File.chmod(0555, month)
    begin
      result = TarStore.prune(@directory)
      refute result.ok?
      event = result.events[0]
      assert_equal :fail, event.action
      assert_match(/\Aremoved 1 file \(\d+ bytes\), kept 2; 2 could not be removed\z/, event.detail)
      assert(event.kept.all? { |_, why| why.start_with?("can not be removed: permission denied: ") }, event.kept.inspect)
      assert(event.kept.none? { |_, why| why.include?("(") }, event.kept.inspect)
      assert_equal 1, TarStore::CLI.run(["prune", "-q", @directory], out: StringIO.new, err: StringIO.new)
    ensure
      File.chmod(0755, month)
    end
  end

  def test_what_differs_is_kept
    add("camA/2019/01/0920.jpg", "arrived late")
    add("camA/2019/01/0900.jpg", "rewritten, another size")
    add("camA/2019/01/0910.jpg", "CAMa 2019 01/0910.jpg")          # same size, other content
    File.symlink("01/0900.jpg", File.join(@directory, "latest.jpg"))
    result = TarStore.prune(@directory)
    pruned = result.events[0]
    assert_equal 1, pruned.removed
    reasons = pruned.kept.map { |path, why| [path.sub(@directory + "/", ""), why] }.sort
    assert_equal [["01/0900.jpg", "size differs from the tar"],
                  ["01/0910.jpg", "content differs from the tar"],
                  ["01/0920.jpg", "not in the tar"],
                  ["latest.jpg", "a symbolic link"]], reasons
    assert_equal "arrived late", File.read(File.join(@directory, "01/0920.jpg"))
    refute File.exist?(File.join(@directory, "02"))      # emptied, so removed
    assert File.directory?(File.join(@directory, "01"))
  end

  def test_dry_run_removes_nothing
    log    = StringIO.new
    result = TarStore.prune(@directory, dry_run: true, log: log)
    assert_equal 3, result.removed
    assert_equal 3, log.string.lines.grep(/\Awould remove /).size
    assert_equal 15, loose_files.size
  end

  def test_tar_that_does_not_verify_removes_nothing
    File.chmod(0644, @tar)
    offset = TarStore.open(@tar) { |archive| archive.stat("2019/02/0900.jpg").offset }
    stat   = File.stat(@tar)
    File.open(@tar, "r+b") { |file| file.pwrite("X", offset) }
    File.utime(stat.atime, stat.mtime, @tar)
    result = TarStore.prune(@directory)
    refute result.ok?
    assert_match(/does not verify: .*hash/, result.events[0].detail)
    assert_equal 0, result.removed
    assert_equal 15, loose_files.size
  end

  def test_tar_without_sha256_in_its_index
    File.delete(@tar + ".idx")
    index_tar(@tar)                                        # an index with "-" for every sha256
    assert_match(/\t-\n/, File.binread(@tar + ".idx"))
    add("camA/2019/01/0910.jpg", "CAMa 2019 01/0910.jpg")
    result = TarStore.prune(@directory)
    assert_equal 2, result.removed
    assert_equal [[File.join(@directory, "01/0910.jpg"), "content differs from the tar"]], result.events[0].kept
  end

  def test_the_late_tar_is_what_counts
    add("camA/2019/01/0900.jpg", "rewritten after the seal")
    add("camA/2019/01/0920.jpg", "arrived late")
    pack_late(@directory, ["01/0900.jpg", "01/0920.jpg"])
    assert File.file?(@directory + ".tar.repack")
    before = store_view
    result = TarStore.prune(@directory)
    assert_equal 4, result.removed
    assert_equal 0, result.kept
    assert_equal before, store_view

    # a loose copy of what the base tar holds, shadowed by the late tar, is not what readers get
    add("camA/2019/01/0900.jpg", "camA 2019 01/0900.jpg")
    kept = TarStore.prune(@directory).events[0].kept
    assert_equal 1, kept.size
    assert_match(/differs from the tar/, kept[0][1])
  end

  def test_directory_without_a_tar
    result = TarStore.prune(File.join(@root, "camA/2020"))
    refute result.ok?
    assert_match(/there is no 2020\.tar beside it/, result.events[0].detail)
    assert_equal 15, loose_files.size
    assert_raises(TarStore::Error) { TarStore.prune(File.join(@root, "camA/1999")) }
    assert_raises(ArgumentError) { TarStore.prune }
    assert_raises(ArgumentError) { TarStore.prune(@directory, store: @root) }
  end

  def test_whole_store
    TarStore.pack(File.join(@root, "camB/2020"))
    before = store_view
    result = TarStore.prune(store: @root, depth: 2)
    assert_equal ["camA/2019", "camB/2020"], result.events.map { |pruned| pruned.path }
    assert_equal 6, result.removed
    assert_equal 9, loose_files.size
    assert_equal before, store_view
    assert_empty TarStore.prune(store: @root, depth: 2).events
    assert_raises(ArgumentError) { TarStore.prune(store: @root) }
  end

  def test_two_runs_on_the_same_directory
    File.open(@tar, "rb") { |lock|
      assert lock.flock(File::LOCK_EX | File::LOCK_NB)
      result = TarStore.prune(@directory)
      assert_match(/another prune is working on it/, result.events[0].detail)
    }
    assert_equal 15, loose_files.size
  end

  def test_command
    out    = StringIO.new
    status = TarStore::CLI.run(["prune", "--dry-run", @directory], out: out, err: StringIO.new)
    assert_equal 0, status
    assert_equal 3, out.string.lines.grep(/\Awould remove \//).size
    assert_match(/^prune  .*camA\/2019: would remove 3 files \(\d+ bytes\), kept 0$/, out.string)
    assert_match(/^dry run: 1 prune, 0 skip, 0 NG; would remove 3 files, kept 0$/, out.string)
    assert_equal 15, loose_files.size

    out    = StringIO.new
    status = TarStore::CLI.run(["prune", "-q", @directory, File.join(@root, "camA/2020")], out: out, err: StringIO.new)
    assert_equal 1, status
    assert_match(/^NG     .*camA\/2020: nothing removed: there is no 2020\.tar/, out.string)
    assert_match(/^1 prune, 0 skip, 1 NG; removed 3 files, kept 0$/, out.string)
    assert_empty out.string.lines.grep(/\Aremoved \//)
    assert_equal 12, loose_files.size

    assert_equal 2, TarStore::CLI.run(["prune"], out: StringIO.new, err: StringIO.new)
    assert_equal 2, TarStore::CLI.run(["prune", "--store", @root, @directory], out: StringIO.new, err: StringIO.new)
    assert_equal 0, TarStore::CLI.run(["prune", "--store", @root, "--depth", "2"], out: StringIO.new, err: StringIO.new)
    # what does not go with a command is wrong usage, not left unused
    assert_equal 2, TarStore::CLI.run(["prune", "--depth", "2", @directory], out: StringIO.new, err: StringIO.new)
    assert_equal 2, TarStore::CLI.run(["pack", "-n", @directory], out: StringIO.new, err: StringIO.new)
    assert_equal 2, TarStore::CLI.run(["repack", "--order", "name", @directory], out: StringIO.new, err: StringIO.new)
    assert_raises(ArgumentError) { TarStore.prune(@directory, depth: 2) }
    assert_raises(ArgumentError) { TarStore.repack(@directory, order: :name) }
    # a wrong order is refused before anything, as pack and snapshot refuse it
    assert_raises(ArgumentError) { TarStore.seal(@root, depth: 2, seal_after: 0, order: :bad, dry_run: true) }
    assert_equal 15 - 3, loose_files.size
  end

  def test_pack_command_skips_existing
    out    = StringIO.new
    err    = StringIO.new
    other  = File.join(@root, "camA/2020")
    status = TarStore::CLI.run(["pack", "--skip-existing", @directory, other], out: out, err: err)
    assert_equal 0, status
    assert_match(/^skip   .*camA\/2019: already exists/, out.string)
    assert_match(/^ok     .*camA\/2020\.tar: 3 files/, out.string)
    assert_match(/^1 ok, 1 skip, 0 NG$/, out.string)
    assert_empty err.string

    out    = StringIO.new
    err    = StringIO.new
    status = TarStore::CLI.run(["pack", @directory, File.join(@root, "camB/2020")], out: out, err: err)
    assert_equal 1, status
    assert_match(/^NG     .*camA\/2019: already exists/, out.string)
    assert_match(/^ok     .*camB\/2020\.tar/, out.string)      # the failure did not stop the next one
    assert_raises(TarStore::ExistsError) { TarStore.pack(@directory) }
  end

end

# what prune trusts and removes, and what seal reports
class TestSealAndPruneReports < TarStoreTest

  def test_prune_trusts_what_verify_read_not_another_index
    root  = make_store
    index = File.join(@dir, "index")
    write_file(File.join(root, "D/x"), "BBBB")
    TarStore.pack(File.join(root, "D"))
    # the right index in the index directory, a stale one (another sha256) beside the tar
    tar = File.join(root, "D.tar")
    FileUtils.mkdir_p(File.dirname(File.join(index, tar)))
    FileUtils.mv(tar + ".idx", File.join(index, tar + ".idx"))
    # the stale one was made for a tar of another time (made before, then removed),
    # so verify takes the right one; a reader takes the first that fits by its headers
    text  = File.binread(File.join(index, tar + ".idx"))
    stale = text.sub(Digest::SHA256.hexdigest("BBBB"), Digest::SHA256.hexdigest("AAAA"))
                .sub(/^#tar-mtime (\d+)$/) { "#tar-mtime #{$1.to_i - 100}" }
    File.binwrite(tar + ".idx", stale)
    write_file(File.join(root, "D/x"), "AAAA")
    result = TarStore.prune(File.join(root, "D"), index_dir: index)
    assert_equal 0, result.removed
    assert_equal "AAAA", File.read(File.join(root, "D/x"))
  end

  def test_prune_removes_every_name_of_a_hard_linked_file
    directory = File.join(@dir, "D")
    write_file(File.join(directory, "a"), "same content")
    File.link(File.join(directory, "a"), File.join(directory, "b"))
    File.link(File.join(directory, "a"), File.join(directory, "c"))
    write_file(File.join(directory, "z"), "other")
    TarStore.pack(directory)
    result = TarStore.prune(directory)
    assert_equal 4, result.removed
    refute File.exist?(directory)
  end

  def test_seal_says_what_it_left_out
    root = make_store
    File.binwrite(File.join(root, "tarstore.yml"), "depth: 1\nseal_after: 0\n")
    write_file(File.join(root, "2020/a.txt"), "a", Time.now.to_i - 1000)
    File.symlink("a.txt", File.join(root, "2020/link"))
    write_file(File.join(root, "2021/b.txt"), "b", Time.now.to_i - 1000)
    result = TarStore.seal(root, now: Time.now + 100)
    sealed = result.events.find { |event| event.action == :seal }
    assert_match(/1 left out: 2020\/link \(a symbolic link\)/, sealed.detail)
  end

end

#
# In a store without a depth, a reader looks into the tar of a deeper
# directory first: prune does not remove a file such a tar may give.
#
class TestPruneWithoutDepth < TarStoreTest

  def test_a_file_a_deeper_tar_gives_stays
    root = File.join(@dir, "hub")
    FileUtils.mkdir_p(root)
    File.binwrite(File.join(root, "tarstore.yml"), "")
    file = File.join(root, "D/sub/x")
    write_file(file, "v1")
    TarStore.pack(File.join(root, "D/sub"))
    write_file(file, "v2")
    TarStore.pack(File.join(root, "D"))
    log    = StringIO.new
    result = TarStore.prune(File.join(root, "D"), log: log)
    assert_equal 0, result.removed
    assert File.exist?(file)
    assert_match(/a reader may get it from sub\.tar/, log.string)
  end


  # a named directory already pruned and removed, its tar still there: nothing is left, not an error
  def test_prune_of_a_directory_already_gone
    directory = File.join(@dir, "gone")
    write_file(File.join(directory, "a.txt"), "A")
    TarStore.pack(directory)
    assert TarStore.prune(directory).ok?
    refute File.exist?(directory)
    result = TarStore.prune(directory)
    assert result.ok?
    assert_equal [:skip, "nothing loose is left"], [result.events[0].action, result.events[0].detail]
    # without a tar, it is still an error
    assert_raises(TarStore::Error) { TarStore.prune(File.join(@dir, "never")) }
  end

end
