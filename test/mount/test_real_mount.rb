require_relative "../helper"
require "open3"
require "rbconfig"
require "timeout"
require "etc"

#
# tarstore mount through the kernel: Linux with /dev/fuse and fusermount
# only (skipped elsewhere). The command runs as a child, as it would by hand.
#
class TestRealMount < TarStoreTest

  BIN = File.expand_path("../../bin/tarstore", __dir__)

  def setup
    super
    unless RUBY_PLATFORM.include?("linux") and File.exist?("/dev/fuse") and
           ( ENV["PATH"].to_s.split(":") + ["/bin", "/usr/bin"] ).any? { |dir|
             File.executable?(File.join(dir, "fusermount")) or File.executable?(File.join(dir, "fusermount3"))
           }
      skip "needs Linux with FUSE (/dev/fuse and fusermount)"
    end
    @root  = build_store
    @point = File.join(@dir, "mnt")
    Dir.mkdir(@point)
  end

  def teardown
    if @pid
      begin
        Process.kill("TERM", @pid)
        Timeout.timeout(20) { Process.wait(@pid) }
      rescue Errno::ESRCH, Errno::ECHILD, Timeout::Error
      end
    end
    super
  end

  # starts tarstore mount and waits until it says the store is mounted (as root: read as root)
  def mount (*options)
    if Process.euid == 0 and not options.include?("--user")
      options += ["--user", "root"]
    end
    @out, @err = IO.pipe, IO.pipe
    @pid = Process.spawn(RbConfig.ruby, BIN, "mount", *options, @root, @point,
                         out: @out[1], err: @err[1])
    @out[1].close
    @err[1].close
    line = Timeout.timeout(20) { @out[0].gets }
    unless line.to_s.include?("is mounted")
      flunk "not mounted: #{line.inspect} #{@err[0].read}"
    end
  end

  def unmount
    Process.kill("TERM", @pid)
    _, status = Timeout.timeout(20) { Process.wait2(@pid) }
    @pid = nil
    return status
  end

  def test_the_store_through_the_kernel
    mount
    assert_equal ["cam", "other"], Dir.children(@point).sort
    assert_equal ["0900.jpg", "0910.jpg", "0920.jpg"], Dir.children(File.join(@point, "cam/2021/01/02")).sort
    assert_equal "LOOSE 0900", File.binread(File.join(@point, "cam/2021/01/02/0900.jpg"))
    assert_equal "late- 0910", File.binread(File.join(@point, "cam/2021/01/02/0910.jpg"))
    assert_equal "0910", File.open(File.join(@point, "cam/2021/01/02/0910.jpg"), "rb") { |file| file.pread(4, 6) }
    assert_equal "one\n", File.binread(File.join(@point, "cam/2021/数字/１.txt"))
    stat = File.stat(File.join(@point, "cam/2021/01/02/0910.jpg"))
    assert_equal [10, 0o444], [stat.size, stat.mode & 0o777]
    assert File.directory?(File.join(@point, "cam/2021"))
    # the file system has a size (Samba takes 0 for broken), and nothing is free
    df = `stat -f -c "%b %f %a %c" #{@point}`.split.map(&:to_i)
    assert_operator df[0], :>, 0
    assert_equal [0, 0], df[1, 2]
    # the inodes as on the disk of the store
    assert_equal `stat -f -c "%c" #{@root}`.to_i, df[3]
    # with the part under one second, as on disk
    assert_equal File.mtime(File.join(@root, "cam/2022")), File.mtime(File.join(@point, "cam/2022"))
    refute File.exist?(File.join(@point, "cam/2021.tar"))
    refute File.exist?(File.join(@point, "cam/2021/01/02/desktop.ini"))
    # nothing can be written
    assert_raises(Errno::EROFS, Errno::EACCES) { File.write(File.join(@point, "new.txt"), "x") }
    assert_raises(Errno::EROFS, Errno::EACCES) { File.open(File.join(@point, "other/readme.txt"), "a") }
    assert_raises(Errno::EROFS, Errno::EACCES) { Dir.mkdir(File.join(@point, "d")) }
    assert_raises(Errno::EROFS, Errno::EACCES) { File.delete(File.join(@point, "other/readme.txt")) }
    assert_equal 0, unmount.exitstatus
    assert_equal [], Dir.children(@point)
  end

  def test_a_large_directory
    builder = TarBuilder.new
    5000.times { |i| builder.file(format("2024/%05d.jpg", i), "file #{i}") }
    builder.finish.write(File.join(@root, "cam/2024.tar"))
    index_tar(File.join(@root, "cam/2024.tar"))
    mount("--cache", "5")
    names = Dir.children(File.join(@point, "cam/2024"))
    assert_equal 5000, names.size
    assert_equal "file 4321", File.binread(File.join(@point, "cam/2024/04321.jpg"))
    sizes = names.sort.first(100).map { |name| File.size(File.join(@point, "cam/2024", name)) }
    assert_equal [6] * 10 + [7] * 90, sizes
    assert_equal 0, unmount.exitstatus
  end

  #
  # The kernel takes back what it remembers (FORGET), and looks the files
  # up again: they are the same files. Only root can tell the kernel to
  # drop what it remembers.
  #
  def test_the_kernel_forgets_and_looks_up_again
    skip "needs root (to write /proc/sys/vm/drop_caches)" unless Process.euid == 0 and File.writable?("/proc/sys/vm/drop_caches")
    builder = TarBuilder.new
    3000.times { |i| builder.file(format("2026/%02d/%05d.jpg", i % 30, i), "file #{i}") }
    builder.finish.write(File.join(@root, "cam/2026.tar"))
    index_tar(File.join(@root, "cam/2026.tar"))
    mount("--cache", "60")
    paths  = Array.new(3000) { |i| File.join(@point, format("cam/2026/%02d/%05d.jpg", i % 30, i)) }
    inodes = paths.map { |path| File.stat(path).ino }
    assert_equal 3000, inodes.uniq.size
    3.times { |round|
      # some files stay open over the drop: the kernel keeps those, and forgets the others
      held = paths.each_slice(500).map { |slice| File.open(slice[round], "rb") }
      File.write("/proc/sys/vm/drop_caches", "2")
      assert_equal inodes, paths.map { |path| File.stat(path).ino }, "round #{round}"
      assert_equal "file 2999", File.binread(paths[2999])
      assert_equal 100, Dir.children(File.join(@point, "cam/2026/07")).size
      held.each_with_index { |file, n|
        assert_equal "file #{n * 500 + round}", file.read
        file.close
      }
    }
    assert_equal 0, unmount.exitstatus
    assert_equal "", @err[0].read
  end

  # several readers at the same time, as with Samba: each gets its own files right
  def test_readers_at_the_same_time
    builder = TarBuilder.new
    200.times { |i| builder.file(format("2025/%03d.jpg", i), "file #{i} " * ( 1000 + i )) }
    builder.finish.write(File.join(@root, "cam/2025.tar"))
    index_tar(File.join(@root, "cam/2025.tar"))
    [["--threads", "0"], []].each { |options|
      mount(*options)
      readers = Array.new(8) { |reader|
        Thread.new {
          (0...200).select { |i| i % 8 == reader }.map { |i|
            File.binread(File.join(@point, format("cam/2025/%03d.jpg", i))) == "file #{i} " * ( 1000 + i ) and
              Dir.children(File.join(@point, "cam/2025")).size == 200
          }
        }
      }
      assert readers.map(&:value).flatten.all?, options.inspect
      assert_equal 0, unmount.exitstatus
    }
  end

  # the kernel lists a mount by its real path: a link in the path given must not keep it from being unmounted
  def test_a_mount_point_given_through_a_link
    real   = File.realpath(@point)
    @point = File.join(@dir, "link")
    File.symlink(real, @point)
    mount
    assert_equal ["cam", "other"], Dir.children(@point).sort
    assert_includes File.read("/proc/self/mountinfo"), " #{real} "
    status = unmount
    assert status.success?, @err[0].read
    refute_includes File.read("/proc/self/mountinfo"), " #{real} "
    assert_empty Dir.children(real)
  end

  # a signal soon after the start, at any moment, leaves nothing mounted
  def test_a_signal_at_the_start
    options = ( Process.euid == 0 ) ? ["--user", "root"] : []
    [0, 0.02, 0.05, 0.08, 0.1, 0.12, 0.15, 0.2, 0.3].each { |delay|
      pid = Process.spawn(RbConfig.ruby, BIN, "mount", *options, @root, @point, out: File::NULL, err: File::NULL)
      sleep delay
      Process.kill("TERM", pid)
      Timeout.timeout(20) { Process.wait(pid) }
      mounted = File.read("/proc/self/mountinfo").lines.any? { |line| line.split(" ")[4] == @point }
      refute mounted, "left mounted after #{delay} s"
      assert_equal [], Dir.children(@point)
    }
  end

  # the first signal unmounts; while the mount is still in use, a second one stops it at once
  def test_a_second_signal_stops_a_mount_in_use
    mount
    busy = Process.spawn("sleep 60", chdir: File.join(@point, "cam"))
    begin
      Process.kill("TERM", @pid)
      sleep 1
      assert_nil Process.wait(@pid, Process::WNOHANG)
      Process.kill("TERM", @pid)
      _, status = Timeout.timeout(20) { Process.wait2(@pid) }
      @pid = nil
      refute status.success?
      refute File.read("/proc/self/mountinfo").include?(" #{@point} ")
      # the command stopped the answering itself: it does not say that a signal did
      refute_match(/stopped by the signal/, @err[0].read)
    ensure
      Process.kill("KILL", busy)
      Process.wait(busy)
    end
  end

  # as root, the mount is taken away, never a file system that was under it
  def test_what_was_under_the_mount_stays
    skip "needs root (to mount tmpfs)" unless Process.euid == 0
    # left empty: fusermount of FUSE 2 does not mount on a directory that is not empty
    assert system("mount", "-t", "tmpfs", "tarstore-test-below", @point)
    begin
      mount
      assert_equal ["cam", "other"], Dir.children(@point).sort
      assert_equal 0, unmount.exitstatus
      # the tmpfs is on top again, and it is the one written to
      on_top = File.read("/proc/self/mountinfo").lines.select { |line| line.split(" ")[4] == @point }.last
      assert_match(/ - tmpfs tarstore-test-below /, on_top.to_s)
      File.write(File.join(@point, "below.txt"), "below")
      assert_equal "below", File.read(File.join(@point, "below.txt"))
    ensure
      system("umount", @point)
    end
  end

  # as root, --user reads the store with that user's rights, and other users can read the mount
  def test_reading_as_another_user
    skip "needs root" unless Process.euid == 0
    nobody = Etc.getpwnam("nobody")
    File.chmod(0o755, @dir)
    FileUtils.chmod_R("a+rX", @root)
    write_file(File.join(@root, "other/secret.txt"), "secret")
    File.chmod(0o600, File.join(@root, "other/secret.txt"))
    mount("--user", "nobody")
    reader = lambda { |path|
      read, write = IO.pipe
      child = fork {
        read.close
        Process::GID.change_privilege(nobody.gid)
        Process::UID.change_privilege(nobody.uid)
        begin
          write.write(File.binread(File.join(@point, path)))
        rescue SystemCallError => error
          write.write(error.class.name)
        end
        exit!(0)
      }
      write.close
      Process.wait(child)
      read.read
    }
    assert_equal "read me\n", reader.call("other/readme.txt")
    # what nobody can not read in the store can not be read through the mount either
    assert_equal "Errno::EACCES", reader.call("other/secret.txt")
    assert_equal 0, unmount.exitstatus
  end

  # as root, a store that the user of --user can not read is refused, not shown empty
  def test_a_store_the_user_can_not_read_is_refused
    skip "needs root" unless Process.euid == 0
    File.chmod(0o700, @dir)
    out, status = Open3.capture2e(RbConfig.ruby, BIN, "mount", "--user", "nobody", @root, @point)
    assert_equal 1, status.exitstatus, out
    assert_match(/the user nobody can not read the store/, out)
    refute_match(/is mounted/, out)
    refute File.read("/proc/self/mountinfo").include?(" #{@point} ")
  end

  def test_a_file_larger_than_one_read
    data = Random.new(1).bytes(3 * 1024 * 1024 + 17)
    builder = TarBuilder.new
    builder.file("2025/big.bin", data)
    builder.finish.write(File.join(@root, "cam/2025.tar"))
    index_tar(File.join(@root, "cam/2025.tar"))
    mount
    assert_equal data, File.binread(File.join(@point, "cam/2025/big.bin"))
    assert_equal 0, unmount.exitstatus
  end

  # the process that answers is stopped from outside: the command says so, unmounts and fails
  def test_the_answering_process_is_stopped
    mount
    child = Dir.glob("/proc/[0-9]*/stat").map { |path|
      begin
        # "PID (NAME) STATE PPID ...": the name may hold spaces and brackets
        fields = File.read(path).rpartition(")")[2].split(" ")
        ( fields[1].to_i == @pid ) ? File.basename(File.dirname(path)).to_i : nil
      rescue SystemCallError
        nil
      end
    }.compact.first
    refute_nil child
    Process.kill("KILL", child)
    _, status = Timeout.timeout(20) { Process.wait2(@pid) }
    @pid = nil
    assert_equal 1, status.exitstatus
    assert_match(/stopped by the signal KILL: unmounting #{Regexp.escape(@point)}/, @err[0].read)
    refute File.read("/proc/self/mountinfo").include?(" #{@point} ")
    assert_equal [], Dir.children(@point)
  end

end
