require_relative "../helper"
require_relative "../../lib/tarstore/fuse"
require "rbconfig"

# what tarstore mount decides before and after it mounts
class TestFUSEServe < TarStoreTest

  F = TarStore::FUSE

  MOUNTINFO = <<~TEXT
    22 1 8:1 / / rw,relatime shared:1 - ext4 /dev/sda1 rw
    40 22 0:35 / /srv/images rw,relatime shared:20 - tmpfs tmpfs rw
    41 40 0:36 / /srv/images ro,nosuid,nodev,relatime shared:21 - fuse.tarstore tarstore ro,user_id=0,group_id=0,allow_other
    42 22 0:37 / /srv/with\\040space ro,nosuid,nodev,relatime - fuse.tarstore tarstore ro
    43 22 0:38 / /srv/other rw,relatime - fuse.sshfs host: rw
  TEXT

  # the settings are checked before anything is mounted, as the other commands check them
  def test_settings_are_checked_before_mounting
    root = File.join(@dir, "root")
    Dir.mkdir(root)
    File.write(File.join(root, "tarstore.yml"), "depth: 2\nindex_dir: #{File.join(@dir, "indexes")}\n")
    assert F.check_settings(root, {})
    assert F.check_settings(root, depth: 2)
    error = assert_raises(ArgumentError) { F.check_settings(root, depth: 3) }
    assert_match(/\Adepth 3 was given/, error.message)
    error = assert_raises(ArgumentError) { F.check_settings(root, index_dir: File.join(@dir, "other")) }
    assert_match(/\Aindex_dir gives /, error.message)
    File.write(File.join(root, "tarstore.yml"), "depth: two\n")
    assert_raises(TarStore::ConfigError) { F.check_settings(root, {}) }
  end

  # a fusermount that this user may not run is told apart from none at all
  def test_fusermount_that_may_not_be_run
    skip "root may run anything" if Process.euid == 0
    path = ENV["PATH"]
    ENV["PATH"] = @dir
    begin
      # the name looked for first: a fusermount3 of the system must not be found before it
      program = File.join(@dir, F::FUSERMOUNT[0])
      if F::FUSERMOUNT.none? { |name| ["/bin", "/usr/bin", "/sbin", "/usr/sbin"].any? { |d| File.file?(File.join(d, name)) } }
        error = assert_raises(TarStore::Error) { F.fusermount }
        assert_match(/was not found/, error.message)
      end
      File.write(program, "#!/bin/sh\n")
      File.chmod(0o640, program)
      if F::FUSERMOUNT.none? { |name| ["/bin", "/usr/bin", "/sbin", "/usr/sbin"].any? { |d| File.executable?(File.join(d, name)) } }
        error = assert_raises(TarStore::Error) { F.fusermount }
        assert_match(/may not run .*fusermount3? .*group fuse/, error.message)
      end
      File.chmod(0o750, program)
      assert_equal program, F.fusermount
    ensure
      ENV["PATH"] = path
    end
  end

  def test_the_mount_on_top
    assert_equal ["41", "0:36"], F.topmost("/srv/images", MOUNTINFO)
    assert_equal ["42", "0:37"], F.topmost("/srv/with space", MOUNTINFO)
    # not one of tarstore, or nothing there
    assert_nil F.topmost("/srv/other", MOUNTINFO)
    assert_nil F.topmost("/srv/none", MOUNTINFO)
    # once ours is gone, what was under it is not taken for it
    under = MOUNTINFO.lines.reject { |line| line.start_with?("41 ") }.join
    assert_nil F.topmost("/srv/images", under)
  end

  def test_only_our_own_mount_is_unmounted
    called = []
    F.singleton_class.send(:alias_method, :real_unmount, :unmount)
    F.define_singleton_method(:unmount) { |point, **| called << point; true }
    begin
      assert_equal false, F.unmount_ours("/nowhere-mounted", ["41", "0:36"])
      assert_equal false, F.unmount_ours("/nowhere-mounted", nil)
      assert_equal [], called
    ensure
      F.singleton_class.send(:alias_method, :unmount, :real_unmount)
    end
  end

  def test_who_reads_the_store
    # root must say as whom; then others may read the mount
    error = assert_raises(ArgumentError) { F.account_for(nil, false, 0) }
    assert_match(/--user/, error.message)
    account, others = F.account_for("root", false, 0)
    assert_equal [0, true], [account.uid, others]
    assert_raises(ArgumentError) { F.account_for("no-such-user-here", false, 0) }
    # anyone else reads it as themself
    assert_equal [nil, false], F.account_for(nil, false, 1000)
    assert_equal [nil, true], F.account_for(nil, true, 1000)
    assert_raises(ArgumentError) { F.account_for("root", false, 1000) }
  end

  # a process that answers and is stopped by a signal can not say why: the one that waits says it
  def test_what_is_said_when_the_answering_process_was_stopped
    status = lambda { |code|
      pid = Process.spawn(RbConfig.ruby, "-e", code)
      Process.wait2(pid)[1]
    }
    assert_nil F.stopped_message(status.call("exit 0"), "/srv/images")
    # it failed by itself: it said why
    assert_nil F.stopped_message(status.call("exit 1"), "/srv/images")
    text = F.stopped_message(status.call("Process.kill('KILL', Process.pid); sleep"), "/srv/images")
    assert_match(/stopped by the signal KILL/, text)
    assert_match(%r{unmounting /srv/images\z}, text)
  end

end
