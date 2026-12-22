require_relative "../helper"
require "rbconfig"

#
# The commands as cron runs them: in the C locale, where paths and the
# names in directories come in as plain bytes. Non-ASCII bytes both in the
# path given and in the names under it used to stop seal and prune.
#
class TestLocale < TarStoreTest

  COMMAND = File.expand_path("../../bin/tarstore", __dir__)

  def setup
    super
    @root = File.join(@dir, "根")
    ["2019", "2020"].each { |year|
      write_file(File.join(@root, "名前1番", year, "画像/0900.jpg"), "jpeg #{year}")
      write_file(File.join(@root, "名前1番", year, "plain.txt"), "text #{year}")
    }
    old = Time.at(TarBuilder::MTIME)
    Dir.glob("**/", base: @root).each { |name| File.utime(old, old, File.join(@root, name)) }
    File.write(File.join(@root, "tarstore.yml"), "depth: 2\nseal_after: 0\n")
  end

  # [exit status, standard output, standard error] of the command in the C locale
  def run_command (*arguments)
    env    = { "LC_ALL" => "C", "LANG" => "C", "PATH" => ENV["PATH"] }
    reader, writer = IO.pipe
    errors = File.join(@dir, "stderr")
    pid    = Process.spawn(env, RbConfig.ruby, COMMAND, *arguments,
                           :out => writer, :err => errors, :unsetenv_others => true)
    writer.close
    output = reader.read
    reader.close
    Process.wait(pid)
    return $?.exitstatus, output, File.binread(errors)
  end

  def assert_runs (*arguments)
    status, output, errors = run_command(*arguments)
    assert_equal 0, status, "#{arguments.inspect}\n#{output}\n#{errors}"
    assert_empty errors, arguments.inspect
    return output.b
  end

  def test_every_command_with_names_that_are_not_ascii
    year = File.join(@root, "名前1番/2019")
    tar  = year + ".tar"

    output = assert_runs("seal", "--include-last", @root)
    assert_match(/2 seal, 0 prune, 0 skip, 0 NG/n, output)
    assert File.file?(tar)

    assert_match(/ok /n, assert_runs("verify", tar))
    assert_includes assert_runs("list", tar).lines.map { |line| line.chomp }, "2019/画像/0900.jpg".b
    assert_equal "jpeg 2019".b, assert_runs("cat", tar, "2019/画像/0900.jpg")
    assert_match(/2019 +2 +2 +2 +0 +1 /n, assert_runs("status", @root))

    assert_match(/removed 2 files, kept 0/n, assert_runs("prune", "-q", year))
    refute File.exist?(year)
    assert_match(/removed 2 files, kept 0/n, assert_runs("prune", "-q", "--store", @root))

    assert_match(/wrote 2 files, 0 already there/n, assert_runs("unpack", "-q", tar))
    assert_equal "jpeg 2019", File.read(File.join(year, "画像/0900.jpg"))

    other = File.join(@dir, "別の場所")
    Dir.mkdir(other)
    assert_match(/wrote 1 file/n, assert_runs("unpack", "-q", "-C", other, tar, "2019/画像/"))
    assert_runs("index", "--index-dir", other, tar)

    File.delete(tar, tar + ".idx")
    assert_match(/ok /n, assert_runs("pack", year))
    assert_match(/skip /n, assert_runs("pack", "--skip-existing", year))
  end

end
