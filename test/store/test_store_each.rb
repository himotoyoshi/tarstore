require_relative "../helper"

# Store#each: every file of a store with its content, in the order that reads fastest
class TestStoreEach < TarStoreTest

  def setup
    super
    @root = build_store
  end

  def contents (store, path = "")
    found = []
    store.each(path) { |name, io| found << [name, io.read] }
    return found
  end

  def test_every_file_with_what_read_gives
    [nil, 2].each { |depth|
      store = TarStore::Store.new(@root, depth: depth)
      begin
        found = contents(store)
        assert_equal store.names.sort, found.map(&:first).sort, depth.inspect
        assert_equal found.size, found.map(&:first).uniq.size
        found.each { |name, data| assert_equal store.read(name), data, name }
        assert_equal "LOOSE 0900", found.assoc("cam/2021/01/02/0900.jpg")[1]
        assert_equal "late- 0910", found.assoc("cam/2021/01/02/0910.jpg")[1]
        assert_equal "one\n", found.assoc("cam/2021/数字/１.txt")[1]
        assert_equal Encoding::UTF_8, found.assoc("cam/2021/数字/１.txt")[0].encoding
      ensure
        store.close
      end
    }
  end

def test_each_location_reads_nothing
  [nil, 2].each { |depth|
    store = TarStore::Store.new(@root, depth: depth)
    begin
      locations = store.each_location.to_a
      assert_equal store.names.sort, locations.map(&:name).sort, depth.inspect
      assert_equal :file, locations.find { |found| found.name == "cam/2021/01/02/0900.jpg" }.source
      assert_equal :tar, locations.find { |found| found.name == "cam/2021/01/02/0910.jpg" }.source
      assert_equal ["cam/2021/01/02/0910.jpg"], store.each_location(match: "cam/*/01/02/0910.*").map(&:name)
      assert_empty store.each_location("nothing").to_a
    ensure
      store.close
    end
  }
end

  def test_the_order_of_the_tars
    store = TarStore::Store.new(@root, depth: 2)
    begin
      names = []
      store.each("cam/2021") { |name, _io| names << name }
      # each tar by its path (2021.tar, then 2021.tar.repack), in the order of its members; then the loose file
      assert_equal ["cam/2021/01/03/0900.jpg", "cam/2021/数字/１.txt",
                    "cam/2021/01/02/0910.jpg", "cam/2021/01/02/0920.jpg",
                    "cam/2021/01/02/0900.jpg"], names
      offsets = names[0, 2].map { |name| store.locate(name).offset }
      assert_equal offsets.sort, offsets
    ensure
      store.close
    end
  end

  def test_a_part_of_the_store
    store = TarStore::Store.new(@root)
    begin
      assert_equal [["cam/2022/01/01/0900.jpg", "loose 2022"]], contents(store, "cam/2022")
      assert_equal ["cam/2021/01/02/0900.jpg", "cam/2021/01/02/0910.jpg", "cam/2021/01/02/0920.jpg"],
                   contents(store, "cam/2021/01/02").map(&:first).sort
      assert_empty contents(store, "nothing")
      assert_empty contents(store, "cam/2021.tar")
      assert_empty contents(store, "../cam")
      enumerator = store.each("other")
      assert_kind_of Enumerator, enumerator
      assert_equal [["other/readme.txt", "read me\n"]], enumerator.map { |name, io| [name, io.read] }
    ensure
      store.close
    end
  end

  def test_files_gone_while_the_store_is_read
    store = TarStore::Store.new(@root)
    begin
      found = []
      store.each { |name, io|
        if found.empty?
          File.delete(File.join(@root, "cam/2022/01/01/0900.jpg"))
          File.delete(File.join(@root, "cam/2021/01/02/0900.jpg"))
        end
        found << [name, io.read]
      }
      names = found.map(&:first)
      # gone: left out
      refute_includes names, "cam/2022/01/01/0900.jpg"
      # removed after it was listed, with the same name in a tar: what is there now
      # (the files of the tars come first, so it is read after the removal)
      assert_equal "tar-- 0900", found.assoc("cam/2021/01/02/0900.jpg")[1]
      assert_equal store.names.sort, names.sort
    ensure
      store.close
    end
  end

  def test_a_tar_made_again_while_the_store_is_read
    store = TarStore::Store.new(@root, depth: 2)
    begin
      tar   = File.join(@root, "cam/2021.tar")
      found = []
      store.each("cam/2021") { |name, io|
        if found.empty?
          # the same tar under the same name, as a new file: it is opened anew
          stat = File.stat(tar)
          File.binwrite(tar + ".new", File.binread(tar))
          File.utime(stat.atime, stat.mtime, tar + ".new")
          File.rename(tar + ".new", tar)
        end
        found << [name, io.read]
      }
      assert_equal "tar-- 0103", found.assoc("cam/2021/01/03/0900.jpg")[1]
      assert_equal "one\n", found.assoc("cam/2021/数字/１.txt")[1]
      assert_equal 5, found.size
    ensure
      store.close
    end
  end

  def names_matching (store, match, path = "")
    found = []
    store.each(path, match: match) { |name, io| found << name; io.read }
    return found.sort
  end

  def test_paths_that_match_a_pattern
    [nil, 2].each { |depth|
      store = TarStore::Store.new(@root, depth: depth)
      begin
        assert_equal ["cam/2021/01/02/0900.jpg", "cam/2021/01/02/0910.jpg", "cam/2021/01/02/0920.jpg"],
                     names_matching(store, "cam/2021/01/02/*.jpg")
        assert_equal ["cam/2021/01/02/0900.jpg", "cam/2021/01/03/0900.jpg", "cam/2022/01/01/0900.jpg"],
                     names_matching(store, "**/0900.jpg")
        assert_equal ["cam/2021/01/02/0900.jpg", "cam/2021/01/02/0910.jpg", "cam/2021/01/03/0900.jpg",
                      "cam/2022/01/01/0900.jpg"],
                     names_matching(store, "cam/*/01/0?/09[01]0.jpg")
        assert_equal ["cam/2021/01/03/0900.jpg", "cam/2022/01/01/0900.jpg"],
                     names_matching(store, "cam/{2021/01/03,2022/01/01}/0900.jpg")
        assert_equal ["cam/2021/数字/１.txt"], names_matching(store, "cam/2021/数字/?.txt")
        assert_equal ["other/readme.txt"], names_matching(store, "*/*.txt")
        # a file at the top: none here; * does not go across "/"
        assert_empty names_matching(store, "*.txt")
        assert_empty names_matching(store, "cam/*.jpg")
        # with a directory too, the pattern is still of the whole path
        assert_equal ["cam/2022/01/01/0900.jpg"], names_matching(store, "cam/2022/**/*.jpg", "cam")
        assert_empty names_matching(store, "other/*", "cam")
        assert_equal 3, store.each(match: "cam/2021/01/02/*").count
      ensure
        store.close
      end
    }
  end

  # the directories that can not hold a path that matches are not listed
  def test_a_pattern_lists_only_what_it_needs
    store = TarStore::Store.new(@root, depth: 2)
    listed = []
    store.singleton_class.prepend(Module.new {
      define_method(:merged) { |parts, locations| listed << parts.join("/"); super(parts, locations) }
    })
    begin
      assert_equal ["cam/2022/01/01/0900.jpg"], names_matching(store, "cam/2022/*/*/*.jpg")
      assert_equal ["cam/2022", "cam/2022/01", "cam/2022/01/01"], listed
      listed.clear
      assert_equal ["other/readme.txt"], names_matching(store, "o*/*")
      assert_equal ["", "other"], listed
    ensure
      store.close
    end
  end

  def test_glob
    glob = TarStore::Glob.new("2021/1?/*/x.log")
    assert_equal ["2021"], glob.start
    assert glob.may_hold?([])
    assert glob.may_hold?(["2021", "10"])
    refute glob.may_hold?(["2021", "1"])
    refute glob.may_hold?(["2020"])
    # the last part is a file
    refute glob.may_hold?(["2021", "10", "a", "x.log"])
    assert glob.match?("2021/10/a/x.log")
    refute glob.match?("2021/10/a/b/x.log")
    assert_equal ["a", "b"], TarStore::Glob.new("a/b/*").start
    assert_equal [], TarStore::Glob.new("*/b/c").start
    assert_equal [], TarStore::Glob.new("{a,b/c}/d").start
    assert TarStore::Glob.new("{a,b/c}/d").may_hold?(["b", "c"])
    assert TarStore::Glob.new("**/*.log").may_hold?(["a", "b", "c"])
    # as in the shell, a name that starts with "." only by a pattern that says so
    refute TarStore::Glob.new("*/x").may_hold?([".git"])
    refute TarStore::Glob.new("*").match?(".hidden")
    assert TarStore::Glob.new(".*").match?(".hidden")
    # a path that is not UTF-8, byte for byte
    assert TarStore::Glob.new("a/b*").match?("a/b\xFF".b)
    assert_raises(ArgumentError) { TarStore::Glob.new("") }
  end

end
