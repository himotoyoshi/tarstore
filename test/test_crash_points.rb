require_relative "helper"
require "stringio"

#
# Every command that writes, killed at every crash point (TarStore.reached,
# right after each step that leaves something on the disk), and then run
# again.
#
# Each command is first run once in a child process, which records the
# points it reaches in their order. Then, for each point in turn, the same
# work is made again from the start, and a child process doing the command
# is killed there with SIGKILL: no ensure and no rescue runs. Then:
#
#   1. nothing a reader saw is lost: the store shows the same files, with
#      the same contents, as before the run (for remove-all-indexes, the
#      tars keep their bytes)
#   2. no tar is read without an index that fits it
#   3. every working file left behind (.tarstore-*) is told by status
#   4. the same command, run again, finishes the work, and what it made
#      is right (the contents compared, the tars verified)
#
# Some runs are also killed a second time, while they are run again.
#
class CrashPointsTest < TarStoreTest

  # a command, how to make the work for it, and what it must have done in the end
  Scenario = Struct.new(:name, :prepare, :command, :after_kill, :rerun, :finished)

  def setup
    super
    @saved_env = ENV["TARSTORE_INDEX_DIR"]
    ENV.delete("TARSTORE_INDEX_DIR")
  end

  def teardown
    if @saved_env.nil?
      ENV.delete("TARSTORE_INDEX_DIR")
    else
      ENV["TARSTORE_INDEX_DIR"] = @saved_env
    end
    super
  end

  # ----- running in a child, killed at a point ------------------------------

  #
  # Runs the block in a child process. Every point it reaches is written to
  # a pipe; with kill_at n, the child kills itself (SIGKILL) at its n-th
  # point. Returns [the points reached, whether it was killed there].
  #
  def in_child (kill_at = nil)
    reader, writer = IO.pipe
    pid = fork {
      reader.close
      $stdout.reopen(File::NULL)
      $stderr.reopen(File::NULL)
      count = 0
      TarStore.singleton_class.send(:define_method, :reached) { |point, _path = nil|
        count += 1
        writer.puts(point)
        writer.flush
        Process.kill(:KILL, Process.pid) if count == kill_at
        nil
      }
      begin
        yield
      rescue Exception => error
        writer.puts("! #{error.class}: #{error.message}")
      end
      writer.close
      exit!(0)
    }
    writer.close
    trace = reader.read.lines.map { |line| line.chomp }
    reader.close
    Process.wait(pid)
    killed = ( $?.signaled? and $?.termsig == Signal.list["KILL"] )
    return trace, killed
  end

  # ----- what is checked ----------------------------------------------------

  # what the store shows: name => content
  def view (root = @root)
    store = TarStore::Store.new(root)
    begin
      return store.names.map { |name| [name, store.read(name)] }.to_h
    ensure
      store.close
    end
  end

  # every tar of the store (not a working file) has an index that fits it
  def assert_no_tar_without_index (what, root = @root)
    Dir.glob("*.tar", base: root).each { |name|
      path = File.join(root, name)
      assert TarStore::Index.exists_for?(path, File.stat(path)), "#{what}: #{name} has no index"
    }
  end

  # every working file left (.tarstore-*, but the lock and the mark of a snapshot) is told by status
  def assert_left_overs_told (what, root = @root)
    found = Dir.glob("**/.tarstore-*", File::FNM_DOTMATCH, base: root)
               .reject { |name| [".tarstore.lock", ".tarstore.snapshot"].include?(File.basename(name)) }
               .reject { |name| File.directory?(File.join(root, name)) }.sort
    store = TarStore::Store.new(root)
    begin
      told = store.status.flat_map { |status| status.left_over }.sort
    ensure
      store.close
    end
    assert_equal found, told, "#{what}: working files left but not told"
  end

  # name => bytes of the tars at the level of the tars
  def tar_bytes (root = @root)
    return Dir.glob("*.tar", base: root).sort.to_h { |name| [name, File.binread(File.join(root, name))] }
  end

  def verify_all (what, root = @root)
    Dir.glob("*.tar", base: root).each { |name|
      result = TarStore.verify(File.join(root, name))
      assert result.ok?, "#{what}: #{name}: #{result.problems.inspect}"
    }
  end

  # ----- the work -----------------------------------------------------------

  # store/D with files, and store/E; depth 1
  def make_files
    @root = make_store
    write_file(File.join(@root, "tarstore.yml"), "depth: 1\nseal_after: 0\n")
    write_file(File.join(@root, "D/a.txt"), "A" * 1000)
    write_file(File.join(@root, "D/b.txt"), "B" * 2000)
    write_file(File.join(@root, "D/sub/c.txt"), "C" * 3000)
    # a second name of a.txt: pack keeps it as a hard link, and unpack makes it one again
    File.link(File.join(@root, "D/a.txt"), File.join(@root, "D/sub/h.txt"))
    write_file(File.join(@root, "E/e.txt"), "E" * 500)
  end

  def packed_and_pruned
    make_files
    TarStore.pack(File.join(@root, "D"))
    TarStore.pack(File.join(@root, "E"))
    assert TarStore.prune(store: @root).ok?
  end

  # D.tar with an index that has no hashes, as tarstore index makes for a tar of another tool
  def packed_without_hashes
    make_files
    TarStore.pack(File.join(@root, "D"))
    tar = File.join(@root, "D.tar")
    File.unlink(tar + ".idx")
    TarStore::Index.rebuild(tar)
  end

  # files that came late into a packed directory
  def with_late_files
    packed_and_pruned
    { "a.txt" => "A-2", "x.txt" => "X-3", "y.txt" => "Y-2" }.each { |name, content|
      write_file(File.join(@root, "D", name), content, TarBuilder::MTIME + 60)
    }
    write_file(File.join(@root, "D/b.txt"), "B-loose, newer", TarBuilder::MTIME + 120)
  end

  def loose_files (directory)
    return Dir.glob("**/*", File::FNM_DOTMATCH, base: directory)
              .reject { |name| File.directory?(File.join(directory, name)) }
  end

  def scenarios
    same_view = proc { |what, before| assert_equal before, view, what }
    return [
      Scenario.new("pack", proc { make_files }, proc { TarStore.pack(File.join(@root, "D")) },
        proc { |what, before| same_view.call(what, before) },
        proc {
          begin
            TarStore.pack(File.join(@root, "D"))
          rescue TarStore::ExistsError
            # the kill came after the tar got its name
          end
        },
        proc { |what, before|
          same_view.call(what, before)
          verify_all(what)
        }),
      Scenario.new("seal (remove_sealed)", proc {
          make_files
          write_file(File.join(@root, "tarstore.yml"), "depth: 1\nseal_after: 0\nremove_sealed: true\nremove_after: 0\n")
        },
        proc { TarStore.seal(@root, include_last: true) },
        proc { |what, before| same_view.call(what, before) },
        proc { TarStore.seal(@root, include_last: true) },
        proc { |what, before|
          same_view.call(what, before)
          verify_all(what)
          ["D", "E"].each { |name|
            left = loose_files(File.join(@root, name)).reject { |path| File.basename(path).start_with?(".tarstore-prune.") }
            assert_equal [], left, "#{what}: #{name}"
          }
        }),
      Scenario.new("prune", proc { packed_without_hashes }, proc { TarStore.prune(File.join(@root, "D")) },
        proc { |what, before| same_view.call(what, before) },
        proc { TarStore.prune(File.join(@root, "D")) },
        proc { |what, before|
          same_view.call(what, before)
          verify_all(what)
          left = loose_files(File.join(@root, "D"))
          # a file killed right after it was moved aside is kept: it holds what the tar holds
          left.each { |path|
            assert_match(/\A\.tarstore-prune\./, File.basename(path), what)
            name = File.join(File.dirname(path), File.basename(path).sub(/\A\.tarstore-prune\.\d+\.\h+\./, ""))
            assert_equal before[File.join("D", name).delete_prefix("./").sub("D/./", "D/")],
                         File.binread(File.join(@root, "D", path)), what
          }
          refute_match(/\t-\n/, File.binread(File.join(@root, "D.tar.idx")), what)
        }),
      Scenario.new("repack", proc { with_late_files }, proc { TarStore.repack(store: @root) },
        proc { |what, before| same_view.call(what, before) },
        proc { TarStore.repack(store: @root) },
        proc { |what, before|
          same_view.call(what, before)
          verify_all(what)
          assert_equal ["D.tar", "E.tar"], Dir.glob("*.tar", base: @root).sort, what
        }),
      Scenario.new("unpack --store", proc { packed_and_pruned }, proc { TarStore.unpack(store: @root) },
        proc { |what, before| same_view.call(what, before) },
        proc { TarStore.unpack(store: @root) },
        proc { |what, before|
          same_view.call(what, before)
          before.each { |name, content| assert_equal content, File.binread(File.join(@root, name)), what }
        }),
      Scenario.new("index", proc { packed_and_pruned }, proc { TarStore::Index.rebuild(File.join(@root, "D.tar")) },
        proc { |what, before| same_view.call(what, before) },
        proc { TarStore::Index.rebuild(File.join(@root, "D.tar")) },
        proc { |what, before|
          same_view.call(what, before)
          verify_all(what)
        }),
      Scenario.new("index --fill-hash", proc { packed_without_hashes },
        proc { TarStore::Index.fill_hash(File.join(@root, "D.tar")) },
        proc { |what, before| same_view.call(what, before) },
        proc { TarStore::Index.fill_hash(File.join(@root, "D.tar")) },
        proc { |what, before|
          same_view.call(what, before)
          refute_match(/\t-\n/, File.binread(File.join(@root, "D.tar.idx")), what)
        }),
      Scenario.new("remove-all-indexes", proc { packed_and_pruned; @tars = tar_bytes },
        proc { TarStore.remove_all_indexes(@root) },
        proc { |what, _before| assert_equal @tars, tar_bytes, what },
        proc { TarStore.remove_all_indexes(@root) },
        proc { |what, _before|
          assert_equal @tars, tar_bytes, what
          assert_equal [], Dir.glob("**/*.idx", File::FNM_DOTMATCH, base: @root), what
        }),
      Scenario.new("snapshot", proc {
          packed_and_pruned
          write_file(File.join(@root, "F/f.txt"), "F" * 700)
          @dest = File.join(@dir, "copy")
        },
        proc { TarStore.snapshot(@root, @dest) },
        proc { |what, before| same_view.call(what, before) },
        proc {
          begin
            TarStore.snapshot(@root, @dest)
          rescue TarStore::RefusedError
            # killed after the mark went: the copy was finished, and is not made again
            raise if File.exist?(File.join(@dest, ".tarstore.snapshot"))
          end
        },
        proc { |what, before|
          same_view.call(what, before)
          assert_equal before, view(@dest), what
          refute File.exist?(File.join(@dest, ".tarstore.snapshot")), what
          verify_all(what, @dest)
        }),
    ]
  end

  # the work made again from the start
  def fresh (scenario)
    teardown
    setup
    instance_exec(&scenario.prepare)
    return view
  end

  # remove-all-indexes leaves tars without an index: that is what it is for
  def indexes_kept? (scenario)
    return scenario.name != "remove-all-indexes"
  end

  def check_left (scenario, what, before)
    instance_exec(what, before, &scenario.after_kill)
    assert_no_tar_without_index(what) if indexes_kept?(scenario)
    assert_left_overs_told(what)
  end

  def check_finished (scenario, what, before)
    instance_exec(what, before, &scenario.finished)
    assert_no_tar_without_index(what) if indexes_kept?(scenario)
    assert_left_overs_told(what)
  end

  # the points a command reaches, from the start to the end
  def points_of (scenario)
    fresh(scenario)
    trace, = in_child { instance_exec(&scenario.command) }
    refute trace.any? { |point| point.start_with?("! ") }, "#{scenario.name}: #{trace.grep(/\A! /).inspect}"
    return trace
  end

  def test_every_command_killed_at_every_point
    skip "no fork here" unless Process.respond_to?(:fork)
    scenarios.each { |scenario|
      points = points_of(scenario)
      refute_empty points, scenario.name
      points.each_with_index { |point, i|
        what   = "#{scenario.name}, killed at #{i + 1} (#{point})"
        before = fresh(scenario)
        _, killed = in_child(i + 1) { instance_exec(&scenario.command) }
        assert killed, what
        check_left(scenario, what, before)
        assert_rerun_ok(scenario, what)
        check_finished(scenario, what, before)
      }
    }
  end

  # the command run again says that all went well (a Report, or a Verifier result)
  def assert_rerun_ok (scenario, what)
    result = instance_exec(&scenario.rerun)
    if result.respond_to?(:ok?)
      assert result.ok?, "#{what}: run again: #{result.respond_to?(:events) ? result.events.map(&:to_a).inspect : result.inspect}"
    end
    return result
  end

  # killed, then killed again while it is run again (at its first, middle and last point), then run again
  def test_killed_again_while_run_again
    skip "no fork here" unless Process.respond_to?(:fork)
    scenarios.select { |scenario| ["pack", "seal (remove_sealed)", "prune", "repack"].include?(scenario.name) }
             .each { |scenario|
      points = points_of(scenario)
      points.each_index { |i|
        fresh(scenario)
        in_child(i + 1) { instance_exec(&scenario.command) }
        again, = in_child { instance_exec(&scenario.rerun) }
        # after a kill at its last point, the work is done: running it again reaches no point
        [1, ( again.size + 1 ) / 2, again.size].uniq.each { |j|
          next unless j.between?(1, again.size)
          what   = "#{scenario.name}, killed at #{i + 1} (#{points[i]}), then at #{j} (#{again[j - 1]})"
          before = fresh(scenario)
          in_child(i + 1) { instance_exec(&scenario.command) }
          _, killed = in_child(j) { instance_exec(&scenario.rerun) }
          assert killed, what
          check_left(scenario, what, before)
          assert_rerun_ok(scenario, what)
          check_finished(scenario, what, before)
        }
      }
    }
  end

  #
  # The points in the code that no command above reaches: each is on a
  # path that only a failure or a race takes, and they are not tested.
  # A point added to the code must be reached
  # by a command here, or added to this list.
  #
  NOT_REACHED = [
    "file put back",                     # prune: a file written again while it was moved aside
    "working name removed",              # the same, after the file got its name back
    "named without replacing (rename)",  # a file system without hard links
    "part removed",                      # a failed write, or a part left by a run that was killed
  ].freeze

  def test_every_point_is_reached_or_listed
    skip "no fork here" unless Process.respond_to?(:fork)
    in_code = Dir.glob(File.join(__dir__, "../lib/**/*.rb")).flat_map { |file|
      File.read(file).scan(/TarStore\.reached\("([^"]+)"|^\s*reached\("([^"]+)"/).flatten.compact
    }.uniq.sort
    reached = scenarios.flat_map { |scenario| points_of(scenario) }.uniq
    assert_equal NOT_REACHED.sort, ( in_code - reached ).sort
  end

  #
  # Prints the points of each command (TARSTORE_CRASH_POINTS=1).
  #
  def test_print_the_points
    skip "set TARSTORE_CRASH_POINTS=1 to print them" unless ENV["TARSTORE_CRASH_POINTS"]
    scenarios.each { |scenario|
      puts "#{scenario.name}:"
      points_of(scenario).each_with_index { |point, i| puts format("  %2d  %s", i + 1, point) }
    }
  end

end
