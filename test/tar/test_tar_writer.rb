require_relative "../helper"

#
# TarWriter on its own: members that do not come from a directory.
#
class TestTarWriter < TarStoreTest

  def member (name, content, group: nil, sha256: nil, kind: :file, opener: nil)
    opener ||= proc { |&block| block.call(StringIO.new(content.b)) }
    return TarStore::TarWriter::Member.new(name, kind, 0640, 1000, 1000, "someone", "staff",
                                           TarBuilder::MTIME, content.bytesize, group, sha256,
                                           "source of #{name}", ( kind == :file ) ? opener : nil)
  end

  def directory (name)
    return member(name, "", kind: :dir)
  end

  def test_members_from_anywhere
    tar     = tar_path("x.tar")
    members = [directory("x"), member("x/a.txt", "AAAA"), directory("x/sub"), member("x/sub/b.txt", "BB")]
    written = TarStore::TarWriter.new(tar).write(members)
    assert_equal tar, written.path
    assert_equal ["x/a.txt", "x/sub/b.txt"], written.entries.map(&:name)
    assert_equal tar + ".idx", written.index_path
    assert_equal 0444, File.stat(tar).mode & 0777
    TarStore.open(tar) { |archive|
      assert_equal "AAAA", archive.read("x/a.txt")
      assert_equal "BB", archive.read("x/sub/b.txt")
      assert archive.directory?("x/sub/")
    }
    assert TarStore.verify(tar).ok?
    # the directory entries come out as written
    assert_equal ["x/", "x/a.txt", "x/sub/", "x/sub/b.txt"], `tar tf #{tar}`.lines.map(&:chomp)
  end

  # of the names in one group, the first written carries the content, the others link to it
  def test_a_group_shares_one_content
    tar     = tar_path("x.tar")
    members = [member("x/b.txt", "SAME", group: :one), member("x/a.txt", "SAME", group: :one),
               member("x/c.txt", "OTHER")]
    written = TarStore::TarWriter.new(tar).write(members)
    b, a, c = written.entries
    assert_equal [b.offset, b.size], [a.offset, a.size]
    refute_equal b.offset, c.offset
    listing = `tar tvf #{tar}`
    assert_match(%r{x/a\.txt link to x/b\.txt}, listing)
    TarStore.open(tar) { |archive| assert_equal "SAME", archive.read("x/a.txt") }
  end

  def test_a_content_that_is_not_the_one_listed
    tar   = tar_path("x.tar")
    wrong = "0" * 64
    error = assert_raises(TarStore::PackError) {
      TarStore::TarWriter.new(tar).write([member("x/a.txt", "AAAA", sha256: wrong)])
    }
    assert_match(/differs from what was listed: source of x\/a\.txt/, error.message)
    refute File.exist?(tar)
    good = Digest::SHA256.hexdigest("AAAA")
    TarStore::TarWriter.new(tar).write([member("x/a.txt", "AAAA", sha256: good)])
    assert File.exist?(tar)
  end

  # an error in reading a content is told apart from one in writing the tar
  def test_a_content_that_can_not_be_read
    tar       = tar_path("x.tar")
    unopened  = proc { |&block| raise Errno::EIO, "opening" }
    unread    = proc { |&block| block.call(Object.new.tap { |io| def io.read (*) raise Errno::EIO, "reading" end }) }
    [unopened, unread].each { |opener|
      error = assert_raises(TarStore::TarWriter::ReadError) {
        TarStore::TarWriter.new(tar).write([member("x/a.txt", "AAAA", opener: opener)])
      }
      assert_kind_of TarStore::PackError, error
      assert_equal "source of x/a.txt", error.source
      assert_kind_of Errno::EIO, error.error
      assert_match(/can not read source of x\/a\.txt/, error.message)
      refute File.exist?(tar)
    }
  end

  def test_the_name_is_checked_first
    tar = tar_path("x.tar")
    File.binwrite(tar, "there")
    assert_raises(TarStore::ExistsError) { TarStore::TarWriter.new(tar).write([member("x/a.txt", "A")]) }
    assert_equal "there", File.binread(tar)
  end

  # an index, and a directory made for it, are kept only once the directory above is written out
  def test_index_directories_are_written_out
    synced   = []
    original = TarStore.method(:sync_directory)
    TarStore.define_singleton_method(:sync_directory) { |directory|
      synced << directory
      original.call(directory)
    }
    index_dir = File.join(@dir, "indexes")
    tar       = tar_path("x.tar")
    begin
      TarStore::TarWriter.new(tar).write([member("x/a.txt", "A")])
      assert_includes synced, @dir
      synced.clear
      File.unlink(tar + ".idx")
      # a place under a plain file: not even root can make it, so the index goes to index_dir
      blocked = File.join(@dir, "blocked")
      File.binwrite(blocked, "")
      target  = File.join(blocked, "at/all/y.tar")
      path = TarStore::Index.write_somewhere(target, [], 10240, 0, index_dir: index_dir)
    ensure
      TarStore.define_singleton_method(:sync_directory, original)
    end
    assert_equal File.join(index_dir, File.expand_path(target) + ".idx"), path
    directory = File.dirname(path)
    while directory.start_with?(index_dir)
      assert_includes synced, directory
      directory = File.dirname(directory)
    end
    assert_includes synced, @dir
  end

  # runs the block in place of naming the part (TarStore.name_without_replacing)
  def while_naming (block)
    original = TarStore.method(:name_without_replacing)
    TarStore.define_singleton_method(:name_without_replacing) { |from, to|
      block.call(from, to)
      original.call(from, to)
    }
    begin
      return yield
    ensure
      TarStore.define_singleton_method(:name_without_replacing, original)
    end
  end

  class Stopped < Exception
  end

  # the index is given its name right after the tar is, and was written out before either
  def while_naming_the_index (block)
    original = TarStore.method(:rename_temporary)
    TarStore.define_singleton_method(:rename_temporary) { |from, to, **options|
      block.call(from, to)
      original.call(from, to, **options)
    }
    begin
      return yield
    ensure
      TarStore.define_singleton_method(:rename_temporary, original)
    end
  end

  # the index gets its name first, the tar right after it: a tar is never there without its index
  def test_the_index_comes_before_the_tar
    tar  = tar_path("x.tar")
    seen = []
    while_naming(proc { |_from, _to|
      seen << [:tar, File.exist?(tar), File.exist?(tar + ".idx"),
               Dir.children(@dir).count { |name| name.start_with?(TarStore::Names::RESERVED_START) }]
    }) {
      while_naming_the_index(proc { |from, to|
        seen << [:index, File.exist?(tar), File.exist?(to), File.size(from) > 0]
      }) {
        TarStore::TarWriter.new(tar).write([member("x/a.txt", "AAAA")])
      }
    }
    # when the index is named, there is no tar yet; when the tar is named, only the part is left
    assert_equal [[:index, false, false, true], [:tar, false, true, 1]], seen
    assert TarStore::Index.exists_for?(tar, File.stat(tar))
  end

  # stopped before the name: nothing is left but the part, and no index
  def test_stopped_before_the_name
    tar = tar_path("x.tar")
    assert_raises(Stopped) {
      while_naming(proc { |_from, _to| raise Stopped }) {
        TarStore::TarWriter.new(tar).write([member("x/a.txt", "OLD")])
      }
    }
    refute File.exist?(tar)
    refute File.exist?(tar + ".idx")
    assert_equal [".tarstore-part-x.tar"], Dir.children(@dir).select { |name| name.start_with?(TarStore::Names::RESERVED_START) }
    TarStore::TarWriter.new(tar).write([member("x/a.txt", "NEW CONTENT")])
    TarStore.open(tar) { |archive| assert_equal "NEW CONTENT", archive.read("x/a.txt") }
    assert TarStore.verify(tar).ok?
  end

  # stopped before the index is named: nothing is named, and the next write makes the tar
  def test_stopped_before_the_index_is_named
    tar = tar_path("x.tar")
    assert_raises(Stopped) {
      while_naming_the_index(proc { |_from, _to| raise Stopped }) {
        TarStore::TarWriter.new(tar).write([member("x/a.txt", "OLD")])
      }
    }
    refute File.exist?(tar)
    refute File.exist?(tar + ".idx")
    TarStore::TarWriter.new(tar).write([member("x/a.txt", "NEW CONTENT")])
    TarStore.open(tar) { |archive| assert_equal "NEW CONTENT", archive.read("x/a.txt") }
  end

  # killed with the index named and the tar not: the index of no tar goes with the next write
  def test_an_index_left_without_its_tar_goes
    tar = tar_path("x.tar")
    File.binwrite(tar + ".idx", "an index left by a run that was killed")
    TarStore::TarWriter.new(tar).write([member("x/a.txt", "NEW CONTENT")])
    TarStore.open(tar) { |archive| assert_equal "NEW CONTENT", archive.read("x/a.txt") }
  end

  # indexes left for the name, beside and under the index directory, go before the new one is written
  def test_old_indexes_of_the_name_are_removed
    index_dir = File.join(@dir, "indexes")
    tar       = tar_path("x.tar")
    TarStore::TarWriter.new(tar).write([member("x/a.txt", "OLD")])
    mirror = TarStore::Index.candidates(tar, index_dir: index_dir)[1]
    FileUtils.mkdir_p(File.dirname(mirror))
    FileUtils.cp(tar + ".idx", mirror)
    File.unlink(tar)
    TarStore::TarWriter.new(tar, index_dir: index_dir).write([member("x/a.txt", "NEW CONTENT")])
    refute File.exist?(mirror)
    TarStore.open(tar, index_dir: index_dir) { |archive| assert_equal "NEW CONTENT", archive.read("x/a.txt") }
  end

  # another run named its tar between the last look and the name: our index goes, not theirs
  def test_name_taken_after_the_index_was_written
    tar = tar_path("x.tar")
    while_naming(proc { |_from, to| File.binwrite(to, "another tar") }) {
      assert_raises(TarStore::ExistsError) {
        TarStore::TarWriter.new(tar).write([member("x/a.txt", "AAAA")])
      }
    }
    assert_equal "another tar", File.binread(tar)
    refute File.exist?(tar + ".idx")
    refute File.exist?(TarStore::TarWriter.part_of(tar))

    File.unlink(tar)
    while_naming(proc { |_from, to|
      File.binwrite(to, "another tar")
      # the other run names its own index (a new file) over the one named for us
      File.binwrite(to + ".other", "the index of the other run")
      File.rename(to + ".other", to + ".idx")
    }) {
      assert_raises(TarStore::ExistsError) {
        TarStore::TarWriter.new(tar).write([member("x/a.txt", "AAAA")])
      }
    }
    assert_equal "the index of the other run", File.binread(tar + ".idx")
  end

end
