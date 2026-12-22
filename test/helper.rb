require "minitest/autorun"
require "digest"
require "fileutils"
require "stringio"
require "tmpdir"

require_relative "../lib/tarstore"

FIXTURES = File.join(__dir__, "fixtures")

#
# Many tests put a method in the place of another one (a call that fails,
# or one that records what it was given) and then put the first one back.
# With -w, Ruby warns of each of these on purpose replacements. These two
# warnings are left out; every other warning is shown.
#
module QuietReplacedMethods

  REPLACED = /: warning: (method redefined; discarding old|previous definition of) /

  if RUBY_VERSION >= "3.0"
    def warn (message, **options)
      return nil if REPLACED.match?(message)
      super
    end
  else
    def warn (message)
      return nil if REPLACED.match?(message)
      super
    end
  end

end

Warning.singleton_class.prepend(QuietReplacedMethods)

#
# Writes small tar files by hand, so that the tests can produce the shapes
# that real tools rarely emit (broken checksums, base-256 sizes, ...).
#
class TarBuilder

  FORMAT = "a100 a8 a8 a8 a12 a12 a8 a1 a100 a6 a2 a32 a32 a8 a8 a155 a12"
  MTIME  = 1609426800

  def initialize
    @data = "".b
  end

  def header (name, size: 0, typeflag: "0", mtime: MTIME, linkname: "", magic: :gnu,
              prefix: "", size_field: nil)
    case magic
    when :gnu
      magic_field, version = "ustar ", " \0"
    when :posix
      magic_field, version = "ustar\0", "00"
    else
      magic_field, version = "", ""
    end
    block = [name, "0000644\0", "0000000\0", "0000000\0",
             size_field || ( "%011o\0" % size ), "%011o\0" % mtime, " " * 8,
             typeflag, linkname, magic_field, version, "root", "root",
             "0000000\0", "0000000\0", prefix, ""].pack(FORMAT)
    block[148, 8] = "%06o\0 " % block.sum(32)
    return block
  end

  # appends a member and returns the offset of its content
  def member (name, content = "", **options)
    @data << self.header(name, size: content.bytesize, **options)
    offset = @data.bytesize
    @data << content.b
    @data << "\0" * ( -content.bytesize % 512 )
    return offset
  end

  def file (name, content, **options)
    return self.member(name, content, **options)
  end

  def long_name (name)
    return self.member("././@LongLink", name.b + "\0", typeflag: "L")
  end

  def long_link (name)
    return self.member("././@LongLink", name.b + "\0", typeflag: "K")
  end

  def pax (records)
    data = "".b
    records.each { |key, value|
      body   = " #{key}=#{value}\n".b
      length = body.bytesize + 1
      length += 1 while length.to_s.bytesize + body.bytesize != length
      data << length.to_s << body
    }
    return self.member("PaxHeader", data, typeflag: "x", magic: :posix)
  end

  def hard_link (name, target, **options)
    return self.member(name, "", typeflag: "1", linkname: target, **options)
  end

  def raw (bytes)
    @data << bytes.b
    return self
  end

  def finish
    @data << "\0" * 1024
    return self
  end

  def bytes
    return @data
  end

  # writes the tar; with index: true, its index beside it too (as tarstore index would)
  def write (path, index: false)
    File.binwrite(path, @data)
    if index
      File.open(path, "rb") { |file|
        stat = file.stat
        scan = TarStore::Scanner.scan(file)
        TarStore::Index.write(path + ".idx", scan.entries, stat.size, stat.mtime.to_i)
      }
    end
    return path
  end

end

class TarStoreTest < Minitest::Test

  # the path of GNU tar ("gtar", or "tar" where that is GNU tar), or nil
  def self.gnu_tar
    unless defined?(@gnu_tar)
      @gnu_tar = ["gtar", "tar"].find { |name|
        begin
          IO.popen([name, "--version"], :err => File::NULL) { |io| io.read }.include?("GNU tar")
        rescue SystemCallError
          false
        end
      }
    end
    return @gnu_tar
  end

  def setup
    @dir = Dir.mktmpdir("tarstore-test-")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  # a store under @dir with tarstore.yml giving its depth
  # the paths of the events of a Report with that action
  # D.tar.repack of the named files of a directory, files only (no directory entries):
  # not a tar that repack left, but one that readers look in first
  def pack_late (directory, names)
    base    = File.basename(directory)
    builder = TarBuilder.new
    names.each { |name|
      path = File.join(directory, name)
      builder.file("#{base}/#{name}", File.binread(path), mtime: File.mtime(path).to_i)
    }
    tar = "#{directory}.tar.repack"
    builder.finish.write(tar, index: true)
    return tar
  end

  # a directory packed as the tar of the given path, which pack refuses in a store (D.tar.repack):
  # packed outside the store, then moved in with its index. It has the directory entry D/, as a tar of repack has.
  def pack_as (directory, tar, **options)
    work = Dir.mktmpdir("pack-as-", @dir)
    into = File.join(work, File.basename(directory) + ".tar")
    result = TarStore.pack(directory, into: into, **options)
    File.rename(into, tar)
    File.rename(into + ".idx", tar + ".idx")
    FileUtils.remove_entry(work)
    return result
  end

  def paths (result, action)
    return result.events.select { |event| event.action == action }.map { |event| event.path }
  end

  def make_store (depth = 1)
    root = File.join(@dir, "store")
    FileUtils.mkdir_p(root)
    File.binwrite(File.join(root, "tarstore.yml"), "depth: #{depth}\n")
    return root
  end

  # runs the command line: [exit status, standard output, standard error]
  def tarstore (*argv)
    out    = StringIO.new("".b)
    err    = StringIO.new
    status = TarStore::CLI.run(argv, out: out, err: err)
    return status, out.string, err.string
  end

  # a directory under @dir with files in it, packed into its tar
  def packed_directory (name = "2021", files = { "01/a.jpg" => "jpeg a", "01/b.jpg" => "jpeg b" })
    directory = File.join(@dir, name)
    files.each { |path, content| write_file(File.join(directory, path), content) }
    TarStore.pack(directory)
    return directory
  end

  # makes the "random" part of temporary names known, as an attacker would wish it were
  def with_known_suffix (text)
    meta = TarStore.singleton_class
    meta.send(:alias_method, :random_suffix_before_test, :random_suffix)
    meta.send(:remove_method, :random_suffix)
    meta.send(:define_method, :random_suffix) { text }
    begin
      return yield
    ensure
      meta.send(:remove_method, :random_suffix)
      meta.send(:alias_method, :random_suffix, :random_suffix_before_test)
      meta.send(:remove_method, :random_suffix_before_test)
    end
  end

  #
  # [the lines up to the "#entries" line (with it), the member lines] of
  # the text of an index. The "#entries" line is found as the library
  # finds it: #directory-bytes after the five header lines.
  #
  def index_parts (text)
    text  = text.b
    head  = text.lines.first(5)
    at    = head.sum(&:bytesize) + head[3][/\A#directory-bytes (\d+)\n\z/, 1].to_i
    after = text.index("\n", at) + 1
    return text[0...after].lines, text[after..-1].lines
  end

  # the member lines of the index file at path, without newlines
  def member_lines (path)
    return index_parts(File.binread(path))[1].map { |line| line.chomp }
  end

  def tar_path (name = "test.tar")
    return File.join(@dir, name)
  end

  def scan (path)
    return File.open(path, "rb") { |file| TarStore::Scanner.scan(file) }
  end

  def fixture_copy (name)
    path = tar_path(name)
    FileUtils.cp(File.join(FIXTURES, name), path)
    return path
  end

  #
  # Writes the index of a tar, as tarstore index does (readers no longer
  # make one). Returns the path of the index.
  #
  def index_tar (path, index_dir = nil)
    File.open(path, "rb") { |file|
      stat = file.stat
      scan = TarStore::Scanner.scan(file)
      return TarStore::Index.write_somewhere(path, scan.entries, stat.size, stat.mtime.to_i, index_dir: index_dir)
    }
  end

  def write_file (path, content, mtime = TarBuilder::MTIME)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, content)
    File.utime(Time.at(mtime), Time.at(mtime), path)
    return path
  end

  #
  # A small store: one camera with a year in a tar, late files in a second
  # tar, the same file also left loose, and a newer year still loose.
  #
  #   root/cam/2021.tar       2021/01/02/0900.jpg  2021/01/02/0910.jpg
  #                           2021/01/03/0900.jpg  2021/数字/１.txt
  #   root/cam/2021.tar.repack     2021/01/02/0910.jpg  2021/01/02/0920.jpg
  #   root/cam/2021/01/02/0900.jpg          (loose, also in the tar)
  #   root/cam/2022/01/01/0900.jpg          (loose only)
  #   root/other/readme.txt                 (loose only)
  #
  def build_store
    root = File.join(@dir, "root")
    FileUtils.mkdir_p(File.join(root, "cam"))

    builder = TarBuilder.new
    builder.file("2021/01/02/0900.jpg", "tar-- 0900")
    builder.file("2021/01/02/0910.jpg", "tar-- 0910")
    builder.file("2021/01/03/0900.jpg", "tar-- 0103")
    builder.file("2021/数字/１.txt", "one\n")
    builder.finish.write(File.join(root, "cam", "2021.tar"))

    builder = TarBuilder.new
    builder.file("2021/01/02/0910.jpg", "late- 0910")
    builder.file("2021/01/02/0920.jpg", "late- 0920")
    builder.finish.write(File.join(root, "cam", "2021.tar.repack"))
    index_tar(File.join(root, "cam", "2021.tar"))
    index_tar(File.join(root, "cam", "2021.tar.repack"))

    write_file(File.join(root, "cam/2021/01/02/0900.jpg"), "LOOSE 0900")
    write_file(File.join(root, "cam/2022/01/01/0900.jpg"), "loose 2022")
    write_file(File.join(root, "other/readme.txt"), "read me\n")
    return root
  end

end
