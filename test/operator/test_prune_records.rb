require_relative "../helper"
require "digest"

#
# prune does not take what a tar holds now as right by itself: only the
# members found the same as their loose files get a sha256 in the index.
#
class PruneRecordsWhatItComparedTest < TarStoreTest

  def setup
    super
    @root = make_store
    { "a.txt" => "a", "b.txt" => "b", "c.txt" => "c" }.each { |name, content|
      write_file(File.join(@root, "2020", name), content)
    }
    @tar = File.join(@root, "2020.tar")
    TarStore.pack(File.join(@root, "2020"))
    # indexed again without sha256, as tarstore index leaves a tar made by another tool
    File.delete(@tar + ".idx")
    TarStore::Index.rebuild(@tar)
    File.delete(File.join(@root, "2020/c.txt"))                 # no file to compare with
    write_file(File.join(@root, "2020/b.txt"), "B")             # differs from the tar
  end

  def digests
    return member_lines(@tar + ".idx").map { |line| fields = line.split("\t"); [fields[0], fields[4]] }.to_h
  end

  def test_only_members_found_the_same_get_a_sha256
    assert_equal({ "2020/a.txt" => "-", "2020/b.txt" => "-", "2020/c.txt" => "-" }, digests)
    result = TarStore.prune(File.join(@root, "2020"))
    assert result.ok?
    found = digests
    assert_equal Digest::SHA256.hexdigest("a"), found["2020/a.txt"]
    assert_equal "-", found["2020/b.txt"]
    assert_equal "-", found["2020/c.txt"]
    refute File.exist?(File.join(@root, "2020/a.txt"))
    assert_equal "B", File.read(File.join(@root, "2020/b.txt"))
    assert TarStore.verify(@tar).ok?
  end

  def test_a_dry_run_writes_no_index
    before = File.binread(@tar + ".idx")
    assert TarStore.prune(File.join(@root, "2020"), dry_run: true).ok?
    assert_equal before, File.binread(@tar + ".idx")
  end

end
