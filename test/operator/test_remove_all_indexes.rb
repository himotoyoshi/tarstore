require_relative "../helper"
require "stringio"

#
# remove-all-indexes: every index of a store goes, and nothing else that
# the user made (the tars, the files, tarstore.yml, the index_dir itself).
#
class TestRemoveAllIndexes < TarStoreTest

  # an input that says it is a terminal, with the answer typed in it
  class Terminal < StringIO
    def tty?
      return true
    end
  end

  def setup
    super
    @saved_env = ENV["TARSTORE_INDEX_DIR"]
    ENV.delete("TARSTORE_INDEX_DIR")
    @root = make_store(1)
    write_file(File.join(@root, "2021/a.txt"), "AAAA")
    write_file(File.join(@root, "2021/b.txt"), "BBBB")
    write_file(File.join(@root, "2022/c.txt"), "CCCC")
    TarStore.pack(File.join(@root, "2021"))
    TarStore.pack(File.join(@root, "2022"))
  end

  def teardown
    if @saved_env.nil?
      ENV.delete("TARSTORE_INDEX_DIR")
    else
      ENV["TARSTORE_INDEX_DIR"] = @saved_env
    end
    super
  end

  def run_cli (*argv, input: StringIO.new)
    out    = StringIO.new("".b)
    err    = StringIO.new
    status = TarStore::CLI.run(argv, out: out, err: err, input: input)
    return status, out.string, err.string
  end

  def indexes_in (directory)
    return Dir.glob("**/*.idx", File::FNM_DOTMATCH, base: directory).sort
  end

  def test_a_dry_run_removes_nothing
    plan = TarStore.remove_all_indexes(@root, dry_run: true)
    assert plan.dry_run
    assert_equal [File.join(@root, "2021.tar.idx"), File.join(@root, "2022.tar.idx")], plan.indexes
    assert_equal 3, plan.hashes
    assert_equal 0, plan.repacking
    assert plan.ok?
    assert_equal ["2021.tar.idx", "2022.tar.idx"], indexes_in(@root)
  end

  def test_only_the_indexes_go
    result = TarStore.remove_all_indexes(@root)
    refute result.dry_run
    assert_equal 2, result.indexes.size
    assert_equal [], indexes_in(@root)
    assert File.file?(File.join(@root, "2021.tar"))
    assert File.file?(File.join(@root, "2022.tar"))
    assert_equal "AAAA", File.binread(File.join(@root, "2021/a.txt"))
    assert File.file?(File.join(@root, "tarstore.yml"))
    # the tars are plain tars now; tarstore index makes the store read them again
    statuses = TarStore::Store.new(@root).status
    assert_equal [1, 1], statuses.map { |status| status.unindexed }
    TarStore::Index.rebuild(File.join(@root, "2021.tar"))
    assert TarStore.verify(File.join(@root, "2021.tar")).ok?
  end

  def test_working_files_and_indexes_without_their_tar_go
    work = File.join(@root, ".tarstore-idx.123.abc.2021.tar.idx")
    File.binwrite(work, "left")
    FileUtils.cp(File.join(@root, "2022.tar.idx"), File.join(@root, "2023.tar.idx"))
    other = File.join(@root, "notes.idx")
    File.binwrite(other, "the user's")
    plan = TarStore.remove_all_indexes(@root, dry_run: true)
    assert_equal [work], plan.work_files
    assert_equal [File.join(@root, "2023.tar.idx")], plan.orphans
    TarStore.remove_all_indexes(@root)
    refute File.exist?(work)
    refute File.exist?(File.join(@root, "2023.tar.idx"))
    assert File.file?(other)
  end

  def test_a_tar_of_repack_is_counted
    write_file(File.join(@root, "2021/d.txt"), "DDDD")
    pack_late(File.join(@root, "2021"), ["d.txt"])
    assert File.file?(File.join(@root, "2021.tar.repack"))
    plan = TarStore.remove_all_indexes(@root, dry_run: true)
    assert_equal 1, plan.repacking
    assert_includes plan.indexes, File.join(@root, "2021.tar.repack.idx")
  end

  def test_the_index_dir_of_the_store
    index_dir = File.join(@dir, "indexes")
    File.binwrite(File.join(@root, "tarstore.yml"), "depth: 2\nindex_dir: #{index_dir}\n")
    root = @root
    write_file(File.join(root, "cam/2024/a.txt"), "AAAA")
    TarStore.pack(File.join(root, "cam/2024"))
    tar = File.join(root, "cam/2024.tar")
    # the index only in the index_dir, as when the tar's directory can not be written
    File.rename(tar + ".idx", File.join(@dir, "moved.idx"))
    place = TarStore::Index.candidates(tar, index_dir: TarStore::Config.load(root).index_dir_given(nil))[1]
    FileUtils.mkdir_p(File.dirname(place))
    File.rename(File.join(@dir, "moved.idx"), place)
    TarStore::Config.load(root).index_dir_given(nil).claim
    gone = File.join(index_dir, "cam/2019.tar.idx")
    FileUtils.cp(place, gone)
    kept = File.join(index_dir, "README")
    File.binwrite(kept, "the user's")
    # the tars made at depth 1 are plain files at depth 2: not looked at
    FileUtils.rm_f(Dir.glob(File.join(root, "*.tar*")))

    plan = TarStore.remove_all_indexes(root, dry_run: true)
    assert_equal [place, gone].sort, plan.indexes.sort
    assert_equal [gone], plan.orphans
    assert_equal File.join(index_dir, ".tarstore-store"), plan.owner_file

    result = TarStore.remove_all_indexes(root)
    assert result.ok?
    refute File.exist?(place)
    refute File.exist?(gone)
    refute File.exist?(File.join(index_dir, ".tarstore-store"))
    refute File.exist?(File.join(index_dir, "cam"))
    assert_equal [File.join(index_dir, "cam")], result.directories
    assert File.file?(kept)
    assert File.directory?(index_dir)
    assert File.file?(tar)
  end

  # an index_dir without .tarstore-store may be a wrong path: only the places of the store's tars are used
  def test_an_index_dir_that_is_not_marked_is_not_walked
    index_dir = File.join(@dir, "shared")
    File.binwrite(File.join(@root, "tarstore.yml"), "depth: 1\nindex_dir: #{index_dir}\n")
    other = File.join(index_dir, "elsewhere/2020.tar.idx")
    write_file(other, "an index of another tree")
    empty = File.join(index_dir, "empty")
    FileUtils.mkdir_p(empty)
    place = TarStore::Index.candidates(File.join(@root, "2021.tar"),
                                       index_dir: TarStore::Config.load(@root).index_dir_given(nil))[1]
    FileUtils.mkdir_p(File.dirname(place))
    FileUtils.cp(File.join(@root, "2021.tar.idx"), place)

    plan = TarStore.remove_all_indexes(@root, dry_run: true)
    assert_nil plan.owner_file
    assert_includes plan.indexes, place
    refute_includes plan.indexes, other
    TarStore.remove_all_indexes(@root)
    refute File.exist?(place)
    assert File.file?(other)
    assert File.directory?(empty)
  end

  def test_nothing_goes_when_the_indexes_changed_since_the_plan
    plan = TarStore.remove_all_indexes(@root, dry_run: true)
    File.unlink(File.join(@root, "2022.tar.idx"))
    error = assert_raises(TarStore::Error) { TarStore.remove_all_indexes(@root, expect: plan.files) }
    assert_match(/changed after they were listed.*nothing was removed/, error.message)
    assert File.file?(File.join(@root, "2021.tar.idx"))
  end

  def test_a_directory_inside_a_store_is_refused
    error = assert_raises(ArgumentError) { TarStore.remove_all_indexes(File.join(@root, "2021"), depth: 1) }
    assert_match(/inside the store/, error.message)
  end

  def test_not_while_another_command_writes
    TarStore.with_directory_lock(@root, "busy") {
      Thread.new {
        error = assert_raises(TarStore::Error) { TarStore.remove_all_indexes(@root) }
        assert_match(/another tarstore command is writing/, error.message)
      }.join
    }
    assert_equal ["2021.tar.idx", "2022.tar.idx"], indexes_in(@root)
  end

  # ----- the command --------------------------------------------------------

  def test_without_a_terminal_it_needs_yes
    status, out, err = run_cli("remove-all-indexes", @root, input: StringIO.new("yes\n"))
    assert_equal 1, status
    assert_match(/remove +#{Regexp.escape(File.join(@root, "2021.tar.idx"))}/, out)
    assert_match(/nothing was removed: give --yes/, err)
    assert_equal ["2021.tar.idx", "2022.tar.idx"], indexes_in(@root)

    status, out, err = run_cli("remove-all-indexes", "--yes", @root)
    assert_equal 0, status
    assert_match(/^removed 2 indexes \(with the hashes of 3 files\)$/, out)
    assert_match(/tarstore\.yml.*kept; remove .* yourself/, err)
    assert_equal [], indexes_in(@root)
  end

  def test_on_a_terminal_it_asks
    status, out, err = run_cli("remove-all-indexes", @root, input: Terminal.new("y\n"))
    assert_equal 1, status
    assert_includes err, "Remove all 2 indexes under #{@root}?"
    assert_includes err, "Type yes to continue: "
    assert_match(/nothing was removed$/, err)
    assert_equal ["2021.tar.idx", "2022.tar.idx"], indexes_in(@root)

    status, out, err = run_cli("remove-all-indexes", "-q", @root, input: Terminal.new("yes\n"))
    assert_equal 0, status
    refute_match(/^remove /, out)
    assert_match(/^removed 2 indexes/, out)
    assert_equal [], indexes_in(@root)
  end

  def test_dry_run
    status, out, = run_cli("remove-all-indexes", "-n", @root)
    assert_equal 0, status
    assert_match(/^dry run: would remove 2 indexes \(with the hashes of 3 files\)$/, out)
    assert_equal ["2021.tar.idx", "2022.tar.idx"], indexes_in(@root)

    status, _, err = run_cli("remove-all-indexes", "-n", "--yes", @root)
    assert_equal 2, status
    assert_match(/-n and --yes do not go together/, err)
  end

  def test_no_index
    TarStore.remove_all_indexes(@root)
    status, out, = run_cli("remove-all-indexes", @root)
    assert_equal [0, "no index under #{@root}\n"], [status, out]
  end

  def test_yes_goes_with_this_command_only
    status, _, err = run_cli("prune", "--yes", File.join(@root, "2021"))
    assert_equal 2, status
    assert_match(/--yes does not go with prune/, err)
  end

end
