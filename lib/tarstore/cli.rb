require "optparse"

module TarStore

  #
  # The tarstore command.
  #
  # What every command prints:
  #
  #   - on the standard output, one line for each directory or tar it worked
  #     on, "LABEL  PATH: what was done" (LABEL is "ok", "NG" for a
  #     failure, or what was done: "seal", "skip", ...); with -q, not the
  #     lines of what was left alone (skip) nor those of single files.
  #     A command that takes several ends with a line of counts.
  #   - on the error output, "tarstore: ..." for what goes wrong or is
  #     left out, and for advice.
  #
  #   exit status: 0 success, 1 something failed, 2 wrong usage,
  #                3 snapshot --skip-unreadable left something out
  #
  class CLI

    USAGE = <<~TEXT
      usage: tarstore COMMAND [options] ...

        tarstore pack   DIR... [-o TAR]         pack a directory into DIR.tar
        tarstore unpack TAR [PREFIX]            write the members of a tar back as files
        tarstore unpack --store ROOT            the same, for every tar of a store
        tarstore list   [-l] [-0] PATH          list the files under PATH, in tars or not
        tarstore list   [-l] [-0] TAR [PREFIX]  list the members of one tar
        tarstore cat    TAR NAME                write one member to standard output
        tarstore cat    PATH                    write one file to standard output, in a tar or not
        tarstore index  [--fill-hash] TAR...    rebuild the index
        tarstore verify TAR...                  check the tar, its index and its contents (writes nothing)
        tarstore status ROOT                    show each directory of a store: files in tars or not, or both
        tarstore seal   ROOT                    pack the directories of a store that are no longer written
        tarstore prune  DIR...                  remove the files under DIR that DIR.tar also holds
        tarstore prune  --store ROOT            the same, for every packed directory of a store
        tarstore repack DIR...                  merge D.tar and the files that came late into one D.tar
        tarstore repack --store ROOT            the same, for every directory of a store that needs it
        tarstore snapshot SOURCE DEST           copy a store (or a tree of files) into a new store elsewhere
        tarstore mount  ROOT DIR                show a store at DIR, read-only (Linux, FUSE)

      to stop using tarstore (unpack --store writes the files back instead):

        tarstore remove-all-indexes ROOT        remove every index of a store, after asking: the tars stay,
                                                but the hashes in the indexes are lost

      exit status: 0 success, 1 something failed, 2 wrong usage,
                   3 snapshot --skip-unreadable left something out

      options:
    TEXT

    # wrong usage of the command line: exit status 2, with the help
    class UsageError < ArgumentError
    end

    # the options each command takes (--index-dir, --help and --version go with every one)
    OPTIONS = {
      "pack"     => [:output, :order, :skip_existing, :quiet],
      "unpack"   => [:store, :depth, :directory, :dry_run, :quiet],
      "list"     => [:long, :null, :depth],
      "cat"      => [:depth],
      "index"    => [:fill_hash],
      "verify"   => [],
      "status"   => [:depth],
      "seal"     => [:depth, :order, :dry_run, :include_last, :quiet],
      "prune"    => [:store, :depth, :dry_run, :quiet],
      "repack"   => [:store, :depth, :dry_run, :quiet],
      "snapshot" => [:depth, :order, :dry_run, :quiet, :skip_unreadable, :unreadable_log],
      "mount"    => [:depth, :cache, :umask, :allow_other, :user, :threads],
      "remove-all-indexes" => [:depth, :dry_run, :yes, :quiet],
    }.freeze

    #
    # The options of the commands, in the order the help shows them:
    # [key, the switches (with the type of the value) as OptionParser takes
    # them, the help, the default, how the value is taken]. A switch
    # without a value sets its key to true. :name takes the value as a
    # path (TarStore.name_text); a proc checks and converts it.
    #
    UMASK = proc { |mask|
      unless mask.match?(/\A0?[0-7]{1,3}\z/)
        raise UsageError, "--umask takes an octal number, such as 027"
      end
      mask.to_i(8)
    }

    OPTION_LIST = [
      [:output, ["-o", "--output TAR"], "pack: the tar to make", nil, :name],
      [:order, ["--order ORDER", [:inode, :name]],
       "pack, seal, snapshot: the order of the files in the tar (inode or name)", :inode],
      [:skip_existing, ["--skip-existing"], "pack: a directory whose tar is already there is skipped, not an error"],
      [:directory, ["-C", "--directory DIR"], "unpack: where to write (default: the directory the tar is in)",
       nil, :name],
      [:dry_run, ["-n", "--dry-run"], "unpack, seal, prune, repack, snapshot, remove-all-indexes: only tell what would be done"],
      [:include_last, ["--include-last"], "seal: also pack the last directory of each series"],
      [:store, ["--store ROOT"], "unpack, prune, repack: every tar, or directory, of this store", nil, :name],
      [:quiet, ["-q", "--quiet"],
       "pack, unpack, seal, prune, repack, snapshot, remove-all-indexes: no lines for single files, " +
       "nor for what was left alone"],
      [:long, ["-l", "--long"], "list: show the size and the time"],
      [:null, ["-0", "--null"], "list: end each name with a NUL byte, and write the name as it is"],
      [:fill_hash, ["--fill-hash"], "index: read the contents, and record the hash of each member that has none " +
       "(what the tar holds now is taken as right)"],
      [:depth, ["--depth N", Integer],
       "status, seal, list PATH, cat PATH, unpack --store, prune --store, repack --store, snapshot, mount, " +
       "remove-all-indexes: " +
       "the level of the directories (default: from tarstore.yml)"],
      [:skip_unreadable, ["--skip-unreadable"],
       "snapshot: leave out what can not be read for a bad sector or corrupt data"],
      [:unreadable_log, ["--unreadable-log FILE"], "snapshot: add a line to FILE for each of them", nil, :name],
      [:cache, ["--cache SECONDS", Float],
       "mount: for how long a listing is remembered (default: 60; 0 for not at all)"],
      [:umask, ["--umask MASK"], "mount: what is taken from the modes 444 and 555 (default: 022)", 0o022, UMASK],
      [:allow_other, ["--allow-other"], "mount: let other users read it, as Samba does (always on with --user)"],
      [:threads, ["--threads N", Integer], "mount: how many threads read large files (default: 4; 0 for none)"],
      [:user, ["--user NAME"], "mount, run as root (and then needed): read the store as this user"],
      [:yes, ["--yes"], "remove-all-indexes: remove without asking"],
    ].freeze

    # how a flag is written, for the message that it does not go with a command
    FLAGS = OPTION_LIST.to_h { |key, switches| [key, switches[0].split(" ")[0]] }.freeze

    # the long options by their whole names (see check_whole_options)
    LONG_NAMES = ( OPTION_LIST.flat_map { |_, switches| switches.grep(/\A--/) }
                              .map { |switch| switch.split(" ")[0].delete_prefix("--") } +
                   ["index-dir", "version", "help"] ).to_h { |name| [name, true] }.freeze

    LABELS = {
      :ok => "ok", :fail => "NG", :skip => "skip", :seal => "seal", :prune => "prune",
      :repack => "repack", :tar => "tar", :index => "index", :copy => "copy",
      :same => "same", :leave => "leave", :unread => "unread", :remove => "remove",
    }.freeze

    LABEL_WIDTH = LABELS.values.map { |label| label.size }.max

    # input is where remove-all-indexes reads the answer to its question
    def self.run (argv, out: $stdout, err: $stderr, input: $stdin)
      return new(argv, out: out, err: err, input: input).run
    end

    def initialize (argv, out: $stdout, err: $stderr, input: $stdin)
      @argv      = argv.dup
      @out       = out
      @err       = err
      @input     = input
      @given     = []
      @index_dir = nil
      @parser    = OptionParser.new { |parser|
        parser.banner = USAGE
        OPTION_LIST.each { |key, switches, help, default, take|
          takes_value = switches.any? { |switch| switch.is_a?(String) and switch.include?(" ") }
          instance_variable_set("@#{key}", ( takes_value ) ? default : false)
          parser.on(*switches, help) { |value|
            @given << key
            value = TarStore.name_text(value) if take == :name
            value = take.call(value) if take.is_a?(Proc)
            instance_variable_set("@#{key}", value)
          }
        }
        parser.on("--index-dir DIR", "where indexes go when they can not be beside the tar") { |dir|
          @index_dir = TarStore.name_text(dir)
        }
        parser.on("--version", "show the version") {
          @out.puts VERSION
          throw :done, 0
        }
        parser.on("-h", "--help", "show this help") {
          @out.puts parser.help
          throw :done, 0
        }
      }
    end

    def run
      TarStore.take_lock_notes
      begin
        return run_command
      ensure
        TarStore.take_lock_notes.each { |path, why|
          notice("#{path}: can not be locked (#{why}); this run was not kept apart from other tarstore runs")
        }
      end
    end

    #
    # The command, with its exit status:
    #
    #   0  done, and nothing failed (for list and cat, also when the output was closed early)
    #   1  something failed: an Error of this library or of the system, or
    #      a directory or tar that a command reports as NG
    #   2  wrong usage: UsageError (with the usage printed), or an
    #      ArgumentError for a value that does not go (without it)
    #
    def run_command
      return catch(:done) {
        begin
          dispatch
        rescue UsageError, OptionParser::ParseError => error
          notice(TarStore.message_of(error))
          @err.puts @parser.help
          2
        rescue ArgumentError => error
          # the library names its argument index_dir; here it was given as --index-dir
          notice(TarStore.message_of(error).sub(/\Aindex_dir gives /, "--index-dir gives "))
          2
        rescue Errno::EPIPE
          # list and cat are read by head and the like, which close the output early; for
          # the others, a closed output means the report was not read whole
          ( @command == "list" or @command == "cat" ) ? 0 : 1
        rescue Error, SystemCallError, EncodingError, IOError => error
          notice(TarStore.message_of(error))
          1
        end
      }
    end

    private

    def dispatch
      check_whole_options
      # tagged like every name here, whatever the locale says (see TarStore.full_path)
      arguments = @parser.parse(@argv).map { |argument| TarStore.name_text(argument) }
      command   = arguments.shift
      @command  = command
      if command.nil?
        raise UsageError, "no command given"
      end
      unless OPTIONS.key?(command)
        raise UsageError, "unknown command: #{command}"
      end
      wrong = @given.uniq - OPTIONS[command]
      unless wrong.empty?
        raise UsageError, "#{wrong.map { |option| FLAGS[option] }.join(", ")} does not go with #{command}"
      end
      return send("run_#{command.tr("-", "_")}", arguments)
    end

    #
    # A long option is given by its whole name: OptionParser would take
    # --dry for --dry-run, and a later option starting the same way would
    # change what a script that used it does.
    #
    def check_whole_options
      @argv.each { |argument|
        break if argument == "--"
        next unless argument.start_with?("--") and argument.size > 2
        name = argument[2..-1].split("=", 2)[0]
        unless LONG_NAMES.key?(name)
          raise UsageError, "unknown option: --#{name} (give the whole name of an option)"
        end
      }
      return true
    end

    # one line of what was done to a directory or a tar
    def item (action, path, detail = nil)
      label = LABELS.fetch(action)
      text  = ( detail.nil? ) ? path.to_s : "#{path}: #{detail}"
      @out.puts CLI.listed_name("#{label.ljust(LABEL_WIDTH)} #{text}")
      return nil
    end

    # a line under the one of item
    def more (text)
      @out.puts CLI.listed_name("#{" " * LABEL_WIDTH} #{text}")
      return nil
    end

    # what goes wrong, is left out, or is advised
    def notice (text)
      @err.puts CLI.listed_name("tarstore: #{text}")
      return nil
    end

    # the line of counts at the end: "dry run: 2 seal, 1 NG"
    def summary (counts, extra = nil)
      text = counts.map { |action, count| "#{count} #{LABELS.fetch(action)}" }.join(", ")
      text = "dry run: #{text}" if @dry_run
      text += "; #{extra}" unless extra.nil?
      @out.puts text
      return nil
    end

    # the counts of the actions, in that order, of a Report
    def counts_of (result, actions)
      return actions.map { |action| [action, result.count(action)] }
    end

    # the events of a Report, as lines; with -q, not those of what was left alone
    def print_events (result, quiet_actions = [:skip])
      result.events.each { |event|
        next if @quiet and quiet_actions.include?(event.action)
        item(event.action, event.path, event.detail)
      }
      return nil
    end

    # an IO for the lines of single files, nil with -q
    def file_log
      return ( @quiet ) ? nil : LineOut.new(@out)
    end

    #
    # The lines of a command, each one line whatever names it holds: the
    # control characters in it are written as list writes them
    # (CLI.listed_name).
    #
    class LineOut
      def initialize (io)
        @io = io
      end

      def puts (text)
        @io.puts(CLI.listed_name(text.to_s))
        return nil
      end
    end

    #
    # One line per directory: "ok" for a tar made, "skip" for a tar that was
    # already there (with --skip-existing), "NG" for a failure, which does
    # not stop the directories that follow.
    #
    def run_pack (arguments)
      if arguments.empty?
        raise UsageError, "pack takes one or more directories"
      end
      if @output and arguments.size > 1
        raise UsageError, "-o goes with one directory"
      end
      return each_argument(arguments, [:ok, :skip, :fail]) { |directory|
        begin
          result = TarStore.pack(directory, into: @output, order: @order, index_dir: @index_dir)
        rescue ExistsError => error
          action = ( @skip_existing ) ? :skip : :fail
          item(action, directory, TarStore.message_of(error)) unless @quiet and action == :skip
          next action
        end
        text  = "#{TarStore.count_of(result.files, "file")}, #{TarStore.count_of(result.bytes, "byte")}"
        text += ", #{result.links} of them hard links" if result.links > 0
        result.left.each { |left| notice("#{left.path}: left out of #{result.path} (#{left.why})") }
        item(:ok, result.path, text)
        :ok
      }
    end

    # 0 only when every member is now a loose file with the content the tar holds
    def run_unpack (arguments)
      unless @store.nil?
        return run_unpack_store(arguments)
      end
      unless @depth.nil?
        raise UsageError, "--depth goes with --store"
      end
      unless arguments.size == 1 or arguments.size == 2
        raise UsageError, "unpack takes a tar and an optional prefix, or --store ROOT"
      end
      path, prefix = arguments
      note_missing_index(path)
      result = TarStore.unpack(path, prefix: prefix, into: @directory, dry_run: @dry_run,
                               index_dir: @index_dir, scan: true, log: file_log)
      print_unpacked(path, result)
      return ( result.ok? ) ? 0 : 1
    end

    # one line per tar, in the order they were unpacked
    def run_unpack_store (arguments)
      unless arguments.empty?
        raise UsageError, "unpack takes a tar or --store ROOT, not both"
      end
      require_depth(@store)
      result = TarStore.unpack(store: @store, depth: @depth, into: @directory, dry_run: @dry_run,
                               index_dir: @index_dir, log: file_log)
      result.events.each { |event|
        if event.result.nil?
          item(event.action, event.path, event.detail)
        else
          print_unpacked(event.path, event.result)
        end
      }
      summary(counts_of(result, [:ok, :fail]))
      return ( result.ok? ) ? 0 : 1
    end

    #
    # The line of one tar unpacked. What differs or failed is said once:
    # in the line of its file, or with -q (no line for each file) on the
    # error output.
    #
    def print_unpacked (path, result)
      if @quiet
        result.differing.each { |name| notice("#{path}: differs from the file that is there: #{name}") }
        result.problems.each { |name, why| notice("#{path}: #{name}: #{why}") }
      end
      # members that are not files are not written: said with or without -q
      result.notes.each { |note| notice("#{path}: #{note}") }
      verb  = ( @dry_run ) ? "would write" : "wrote"
      text  = "#{verb} #{TarStore.count_of(result.written, "file")}"
      text += " (#{result.links} as hard links)" if result.links > 0
      text += ", #{result.same} already there"
      text += ", #{result.newer} newer in D.tar.repack" if result.newer > 0
      text += ", #{result.differing.size} differ" unless result.differing.empty?
      text += ", #{result.problems.size} failed" unless result.problems.empty?
      item(( result.ok? ) ? :ok : :fail, path, text)
      return nil
    end

    def run_seal (arguments)
      unless arguments.size == 1
        raise UsageError, "seal takes the root directory of a store"
      end
      require_depth(arguments[0])
      # the command line has no option for it (the library would say "give it")
      if File.directory?(arguments[0]) and Config.load(arguments[0]).seal_after.nil?
        raise ArgumentError, "the store has no seal_after: write it in #{Config::FILE_NAME}"
      end
      result = TarStore.seal(arguments[0], depth: @depth, include_last: @include_last,
                             order: @order, dry_run: @dry_run, index_dir: @index_dir, log: file_log)
      print_events(result)
      summary(counts_of(result, [:seal, :prune, :skip, :fail]))
      return ( result.ok? ) ? 0 : 1
    end

    def run_prune (arguments)
      check_directories_or_store("prune", arguments)
      require_depth(@store) unless @store.nil?
      result = TarStore.prune(*arguments, store: @store, depth: @depth, dry_run: @dry_run,
                              index_dir: @index_dir, log: file_log)
      print_events(result)
      print_left_over(result)
      verb = ( @dry_run ) ? "would remove" : "removed"
      summary(counts_of(result, [:prune, :skip, :fail]), "#{verb} #{TarStore.count_of(result.removed, "file")}, kept #{result.kept}")
      return ( result.ok? ) ? 0 : 1
    end

    # one line per directory: what was done to it, or why not
    def run_repack (arguments)
      check_directories_or_store("repack", arguments)
      require_depth(@store) unless @store.nil?
      result = TarStore.repack(*arguments, store: @store, depth: @depth, dry_run: @dry_run,
                               index_dir: @index_dir, log: file_log)
      print_events(result)
      summary(counts_of(result, [:repack, :skip, :fail]))
      return ( result.ok? ) ? 0 : 1
    end

    # the working files of tarstore that a prune kept, on the error output even with -q
    def print_left_over (result)
      result.events.each { |pruned|
        next if pruned.kept.nil?
        pruned.kept.each { |path, why|
          notice("#{path}: #{why}") if why == LooseTree::LEFT_OVER
        }
      }
      return nil
    end

    # directories, or --store ROOT (and --depth only with it)
    def check_directories_or_store (command, arguments)
      if @store.nil? and arguments.empty?
        raise UsageError, "#{command} takes directories, or --store ROOT"
      end
      unless @store.nil? or arguments.empty?
        raise UsageError, "#{command} takes directories or --store ROOT, not both"
      end
      if @store.nil? and not @depth.nil?
        raise UsageError, "--depth goes with --store"
      end
      return true
    end

    #
    # One line for each tar made, and for each loose file copied (not with
    # -q), as it happens: a run stopped with Ctrl-C has told what it did.
    # What is left out goes to the error output.
    #
    def run_snapshot (arguments)
      unless arguments.size == 2
        raise UsageError, "snapshot takes a source directory and a destination directory"
      end
      if @unreadable_log and not @skip_unreadable
        raise UsageError, "--unreadable-log goes with --skip-unreadable"
      end
      source, dest = arguments
      require_depth(source, "the source")
      begin
        snapshotter = Snapshotter.new(source, dest, depth: @depth, order: @order, dry_run: @dry_run,
                                      index_dir: @index_dir, skip_unreadable: @skip_unreadable,
                                      unreadable_log: @unreadable_log)
        result      = snapshotter.run { |event|
          if event.action == :leave
            notice("#{event.path}: left out (#{event.detail})")
          elsif not ( @quiet and [:copy, :same, :skip].include?(event.action) )
            item(event.action, event.path, event.detail)
          end
          @out.flush if @out.respond_to?(:flush)
        }
      rescue Errno::EPIPE
        # the reader went away; the copy is not finished, whatever was printed
        return 1
      end
      actions = [:tar, :index, :copy, :same, :skip, :leave, :fail]
      actions << :unread if @skip_unreadable
      summary(counts_of(result, actions))
      if not @dry_run and not result.finished
        notice("#{dest}: not finished; run it again to go on")
      end
      if result.unread > 0 and @unreadable_log.nil?
        notice("#{result.unread} could not be read and were not copied; no log of them was kept")
      end
      unless result.ok?
        return 1
      end
      # 3, not 1: running it again would not read them either
      return ( result.unread > 0 ) ? 3 : 0
    end

    #
    # list PATH lists the files under PATH as the store shows them, in tars
    # or not, each by the path that cat PATH takes. list TAR [PREFIX] lists
    # the members of one tar.
    #
    def run_list (arguments)
      unless arguments.size == 1 or arguments.size == 2
        raise UsageError, "list takes one path, or a tar and an optional prefix"
      end
      path, prefix = arguments
      if not tar_file?(path)
        if arguments.size == 2
          raise UsageError, "list takes a prefix only with a tar: #{path} is not a tar"
        end
        return run_list_path(path)
      end
      unless @depth.nil?
        raise UsageError, "--depth goes with a path, not with a tar"
      end
      note_missing_index(path)
      TarStore.open(path, index_dir: @index_dir, scan: true) { |archive|
        archive.entries(prefix: prefix).each { |entry|
          print_listed(entry.name, entry.size, entry.mtime)
        }
      }
      return 0
    end

    def run_list_path (path)
      unlisted = []
      with_store_place(path) { |store, name|
        if not name.empty? and not store.directory?(name)
          location = store.stat(name)
          if location.nil?
            raise Error, "no such file or directory: #{path}"
          end
          print_listed(path, location.size, location.mtime)
          next
        end
        lead = ( name.empty? ) ? "" : name + "/"
        store.names(prefix: ( name.empty? ) ? nil : lead).each { |found|
          shown = File.join(path, found[lead.size..-1])
          if @long
            location = store.stat(found)
            next if location.nil?   # removed since it was listed
            print_listed(shown, location.size, location.mtime)
          else
            print_listed(shown, nil, nil)
          end
        }
        unlisted = store.unlisted
      }
      # what is under a directory that can not be listed is not shown: said, and a failure
      unlisted.each { |place, why| notice("#{place}: #{why}") }
      return ( unlisted.empty? ) ? 0 : 1
    end

    #
    # One line for each name; with -0, the name as it is (it may hold any
    # byte but NUL), ended by a NUL byte, for a program that reads the
    # names back.
    #
    def print_listed (name, size, mtime)
      shown = ( @null ) ? name : CLI.listed_name(name)
      if @long
        time = Time.at(mtime).strftime("%Y-%m-%d %H:%M:%S")
        line = format("%12d %s ", size, time).b + shown.b
      else
        line = shown
      end
      if @null
        @out.write(line.b + "\0")
      else
        @out.puts line
      end
      return nil
    end

    LISTED_ESCAPES = { "\n" => "\\n", "\t" => "\\t", "\r" => "\\r" }.freeze

    #
    # A name as list prints it: one line for each name, whatever bytes it
    # holds. The control characters (a newline, a tab, ...) are written as
    # \n, \t, \r, or \xNN; every other byte is written as it is. A backslash
    # is not doubled: in Shift_JIS it is the second byte of many letters.
    #
    def self.listed_name (name)
      return name.b.gsub(/[\x00-\x1f\x7f]/n) { |byte|
        LISTED_ESCAPES[byte] || format("\\x%02x", byte.ord)
      }.force_encoding(name.encoding)
    end

    # a path that list reads as one tar: one named *.tar (or *.tar.repack) that is not a directory
    def tar_file? (path)
      return ( path.end_with?(".tar", ".tar" + Names::REPACK_SUFFIX) and not File.directory?(path) )
    end

    #
    # Opens the store a path is in, and yields it with the name of the path
    # in it ("" for the root). The store is the one of the nearest
    # tarstore.yml above, or at, the path. Without one, a store of depth 1
    # is taken, as pack and prune work without a store: rooted at the
    # parent of the nearest directory D at or above the path that has a
    # D.tar beside it; else at the path itself if it is a directory that
    # holds tars; else at the parent of the path.
    #
    def with_store_place (path)
      full = TarStore.full_path(path)
      if Config.file_in?(full)
        root, depth = full, @depth
      elsif ( found = Config.store_above(full) )
        root, depth = found[0], @depth
      else
        root  = nil
        depth = @depth || 1
        upper = full
        until root or File.dirname(upper) == upper
          root  = File.dirname(upper) if File.file?(upper + ".tar")
          upper = File.dirname(upper)
        end
        if root.nil? and File.directory?(full) and
           TarStore.children_of(full).any? { |child| child.end_with?(".tar") and File.file?(File.join(full, child)) }
          root = full
        end
        root ||= File.dirname(full)
      end
      name  = ( full == root ) ? "" : full[( root.size + ( root.end_with?("/") ? 0 : 1 ) )..-1]
      store = Store.new(root, depth: depth, index_dir: @index_dir)
      begin
        return yield(store, name)
      ensure
        store.close
      end
    end

    #
    # list, cat and unpack read a tar without an index too, by walking the
    # whole of it (the index is kept in memory, not written). That may take
    # a while for a large tar, so it is said.
    #
    def note_missing_index (path)
      begin
        index_dir = Config.index_dir_for(path, @index_dir)
        indexed   = File.open(path, "rb") { |file|
          Index.exists_for?(path, file.stat, index_dir: index_dir, file: file)
        }
      rescue SystemCallError
        return false
      end
      if indexed
        return false
      end
      notice("#{Index.no_index_text(path, index_dir: index_dir)}; reading the whole tar")
      return true
    end

    #
    # cat TAR NAME writes one member of a tar. cat PATH writes one file as
    # the store shows it, from a tar or not.
    #
    def run_cat (arguments)
      unless arguments.size == 1 or arguments.size == 2
        raise UsageError, "cat takes a tar and a member name, or one path"
      end
      path, name = arguments
      @out.binmode if @out.respond_to?(:binmode)
      if arguments.size == 1
        with_store_place(path) { |store, in_store|
          if in_store.empty? or store.directory?(in_store)
            raise Error, "is a directory: #{path}"
          end
          begin
            store.open(in_store) { |io| copy_out(io) }
          rescue NotFound
            # said with the path as it was given, as list says it
            raise Error, "no such file: #{path}"
          end
        }
        return 0
      end
      unless @depth.nil?
        raise UsageError, "--depth goes with a path, not with a tar"
      end
      note_missing_index(path)
      TarStore.open(path, index_dir: @index_dir, scan: true) { |archive|
        archive.open(name) { |io| copy_out(io) }
      }
      return 0
    end

    def copy_out (io)
      while data = io.read(EntryIO::CHUNK_SIZE)
        @out.write(data)
      end
      return nil
    end

    #
    # Rebuilds the index from the tar (Index.rebuild): one line per tar,
    # and one that fails does not stop the others.
    #
    def run_index (arguments)
      if arguments.empty?
        raise UsageError, "index takes one or more tars"
      end
      if @fill_hash
        return each_argument(arguments, [:ok, :fail]) { |path| report_checked(path, Index.fill_hash(path, index_dir: @index_dir)) }
      end
      return each_argument(arguments, [:ok, :fail]) { |path| index_one(path) }
    end

    # writes the index of one tar; :ok, or :fail if it was not written
    def index_one (path)
      rebuilt = Index.rebuild(path, index_dir: @index_dir)
      rebuilt.warnings.each { |warning| notice("#{path}: #{warning}") }
      unless rebuilt.refused.nil?
        item(:fail, path, "no index written: #{rebuilt.refused}")
        return :fail
      end
      if rebuilt.index_path.nil?
        item(:fail, path, Index.no_place_text)
        return :fail
      end
      item(:ok, path, "#{TarStore.count_of(rebuilt.entries.size, "member")}, #{rebuilt.filled} with a hash, in #{rebuilt.index_path}")
      return :ok
    end

    def run_mount (arguments)
      unless arguments.size == 2
        raise UsageError, "mount takes the root directory of a store and the directory to mount it at"
      end
      if @cache and @cache < 0
        raise UsageError, "--cache takes 0 or more seconds"
      end
      unless @threads.nil? or @threads.between?(0, 64)
        raise UsageError, "--threads takes a number from 0 to 64"
      end
      root, mountpoint = arguments
      TarStore.check_directory(root)
      require_relative "fuse"
      options = { umask: @umask, allow_other: @allow_other, user: @user, threads: @threads || FUSE::THREADS,
                  out: @out, err: @err, depth: @depth, index_dir: @index_dir }
      options[:cache] = @cache unless @cache.nil?
      ended = FUSE.serve(root, mountpoint, **options)
      return ( ended ) ? 0 : 1
    end

    #
    # A store with no depth, said in the words of the command line, the same
    # for every command (the library would say "give it"). A wrong usage is
    # not the mistake, so the usage is not printed. A root that is not a
    # directory is left to the command, which says so.
    #
    def require_depth (root, what = "the store")
      if @depth.nil? and File.directory?(root) and Config.load(root).depth.nil?
        raise ArgumentError, "#{what} has no depth: give --depth or write it in #{Config::FILE_NAME}"
      end
      return true
    end

    def run_status (arguments)
      unless arguments.size == 1
        raise UsageError, "status takes the root directory of a store"
      end
      TarStore.check_directory(arguments[0])
      # status advises the commands that write: a setting they would stop on is said first
      Config.load(arguments[0]).check_for_writing
      require_depth(arguments[0])
      store = Store.new(arguments[0], depth: @depth, index_dir: @index_dir)
      begin
        statuses = store.status
      ensure
        store.close
      end
      width = ( statuses.map { |status| CLI.listed_name(status.path).size } + ["directory".size] ).max
      @out.puts format("%-#{width}s %9s %9s %9s %9s %5s %14s %8s %14s  %s",
                       "directory", "loose", "packed", "both", "late", "tars", "tar bytes", "no index",
                       "hidden bytes", "next")
      statuses.each { |status|
        @out.puts format("%-#{width}s %9d %9d %9d %9d %5d %14d %8d %14d  %s",
                         CLI.listed_name(status.path), status.loose, status.packed, status.both,
                         status.late, status.tars, status.tar_bytes, status.unindexed,
                         status.hidden, status.next.join(", ")).rstrip
      }
      advised = Hash.new(0)
      statuses.each { |status| status.next.each { |step| advised[step] += 1 } }
      unless advised.empty?
        order = ["index", "seal", "repack", "prune"]
        @out.puts "next: " + order.select { |step| advised.key?(step) }
                                  .map { |step| "#{step} (#{advised[step]} #{( advised[step] == 1 ) ? "directory" : "directories"})" }.join(", ")
      end
      unreadable = statuses.flat_map { |status| status.unreadable }
      unindexed  = statuses.map { |status| status.unindexed }.sum - unreadable.size
      unreadable.each { |path, why|
        notice("#{path}: index can not be read (#{why}): the tar is not read; see tarstore verify")
      }
      if unindexed > 0
        what = ( unindexed == 1 ) ? "1 tar has no index and is not read" :
                                    "#{unindexed} tars have no index and are not read"
        notice("#{what}: tarstore index makes the index of a tar")
      end
      retimed = statuses.map { |status| status.retimed }.sum
      if retimed > 0
        what = ( retimed == 1 ) ? "1 tar has" : "#{retimed} tars have"
        notice("#{what} an index made for another time of the tar " +
               "(copied without its time?): tarstore index gives the index the new time")
      end
      statuses.each { |status|
        status.left_over.each { |path| notice("#{path}: #{LooseTree::LEFT_OVER}") }
      }
      statuses.each { |status|
        if status.name_problem
          notice("#{CLI.listed_name(status.path)}: can not be packed: #{status.name_problem}; " +
                 "give the directory another name")
        end
      }
      store.orphan_indexes.each { |path|
        notice("#{path}: an index without its tar (the tar was removed or renamed?): " +
               "the files of that tar are not read; look for the tar in a backup")
      }
      # what could not be listed is not counted above: the status is not complete
      store.unlisted.each { |path, why| notice("#{path}: #{why}") }
      return ( store.unlisted.empty? ) ? 0 : 1
    end

    #
    # Removes every index of a store (TarStore.remove_all_indexes), for
    # one who stops using tarstore there. What would be removed is shown
    # first. On a terminal the question is asked; elsewhere --yes is
    # needed, and standard input is not read. Answered with anything but
    # "yes", nothing is removed (exit status 1).
    #
    def run_remove_all_indexes (arguments)
      unless arguments.size == 1
        raise UsageError, "remove-all-indexes takes the root directory of a store"
      end
      if @dry_run and @yes
        raise UsageError, "-n and --yes do not go together"
      end
      root = arguments[0]
      require_depth(root)
      @shown_root = [TarStore.full_path(root), root]
      plan = TarStore.remove_all_indexes(root, depth: @depth, index_dir: @index_dir, dry_run: true)
      print_removal(plan)
      if plan.files.empty?
        @out.puts CLI.listed_name("no index under #{root}")
        return ( plan.ok? ) ? 0 : 1
      end
      if @dry_run
        @out.puts "dry run: would remove #{removal_counts(plan)}"
        return ( plan.ok? ) ? 0 : 1
      end
      unless @yes or asked_to_remove?(root, plan)
        return 1
      end
      result = TarStore.remove_all_indexes(root, depth: @depth, index_dir: @index_dir, expect: plan.files)
      result.directories.each { |path| item(:remove, shown(path), "left empty") } unless @quiet
      result.problems.each { |path, why| item(:fail, shown(path), "not removed: #{why}") }
      @out.puts "removed #{removal_counts(result)}" +
                ( ( result.problems.empty? ) ? "" : "; #{result.problems.size} could not be removed" )
      notes_after_removal(root, result)
      return ( result.ok? ) ? 0 : 1
    end

    # the lines of what would be removed, and what to know before
    def print_removal (plan)
      unless @quiet
        plan.indexes.each { |path|
          item(:remove, shown(path), ( plan.orphans.include?(path) ) ? "its tar is not there" : nil)
        }
        plan.work_files.each { |path| item(:remove, shown(path), "left by a run that stopped") }
        item(:remove, shown(plan.owner_file), "names the store that uses this index_dir") unless plan.owner_file.nil?
      end
      plan.uncounted.each { |path| notice("#{shown(path)}: can not be read: its hashes are not counted") }
      if plan.repacking > 0
        what = ( plan.repacking == 1 ) ? "1 directory has" : "#{plan.repacking} directories have"
        notice("#{what} a D.tar.repack (a run of tarstore repack stopped): to get its files with tar alone, " +
               "extract D.tar.repack first, then D.tar, both with --skip-old-files; " +
               "tarstore repack, run before this, leaves one D.tar")
      end
      plan.unlisted.each { |path, why| notice("#{path}: #{why}: the indexes there are not found") }
      return nil
    end

    # a path under the root, as the root was given
    def shown (path)
      full, given = @shown_root
      return ( path.b.start_with?(full.b + "/") ) ? File.join(given, path[( full.size + 1 )..-1]) : path
    end

    # "3 indexes (with the hashes of 120 files), 1 working file"
    def removal_counts (result)
      count = result.indexes.size
      text  = "#{count} #{( count == 1 ) ? "index" : "indexes"} " +
              ( ( result.hashes == 0 ) ? "(with no hash in them)" :
                                         "(with the hashes of #{TarStore.count_of(result.hashes, "file")})" )
      text += ", #{TarStore.count_of(result.work_files.size, "working file")}" unless result.work_files.empty?
      return text
    end

    #
    # The question, on the error output; true if "yes" was typed. Not on
    # a terminal, it is not asked: standard input may hold anything.
    #
    def asked_to_remove? (root, plan)
      unless @input.respond_to?(:tty?) and @input.tty?
        notice("nothing was removed: give --yes to remove them without asking " +
               "(the question is asked only on a terminal)")
        return false
      end
      count = plan.indexes.size
      what  = ( count == 1 ) ? "the index" : "all #{count} indexes"
      @err.puts CLI.listed_name("Remove #{what} under #{root}?")
      @err.puts "The tars stay, and tarstore index can make the indexes again."
      @err.puts "But the hashes recorded when the files were packed are lost: hashes made again are taken " +
                "from the tars as they are then, so damage that happened before is no longer found."
      @err.print "Type yes to continue: "
      @err.flush
      answer = @input.gets
      unless answer and answer.strip == "yes"
        notice("nothing was removed")
        return false
      end
      return true
    end

    # what is left for the user: the files tarstore did not make
    def notes_after_removal (root, result)
      config = File.join(root, Config::FILE_NAME)
      lock   = File.join(root, LOCK_NAME)
      left   = [config, lock].select { |path| TarStore.link_stat(path) }
      unless left.empty?
        notice("#{left.join(" and ")}: kept; remove #{( left.size == 1 ) ? "it" : "them"} yourself " +
               "if you no longer use tarstore here")
      end
      index_dir = Config.load(root).index_dir
      unless index_dir.nil? or not File.directory?(index_dir)
        notice("index_dir #{index_dir}: kept; remove it yourself when it is no longer named in #{Config::FILE_NAME}")
      end
      notice("tarstore index makes the index of a tar again (its hashes are then taken from the tar as it is)")
      return nil
    end

    # one line per tar, and under an NG one what is wrong with it
    def run_verify (arguments)
      if arguments.empty?
        raise UsageError, "verify takes one or more tars"
      end
      return each_argument(arguments, [:ok, :fail]) { |path|
        report_checked(path, TarStore.verify(path, index_dir: @index_dir))
      }
    end

    # the lines of verify, or of index --fill-hash, for one tar; :ok or :fail
    def report_checked (path, result)
      if result.ok?
        text  = "#{TarStore.count_of(result.files, "member")}, #{TarStore.count_of(result.bytes, "byte")}"
        text += ", hash recorded for #{result.filled}" if result.filled > 0
        text += ", contents of #{result.unchecked} not checked (no hash)" if result.unchecked > 0
        item(:ok, path, text)
      else
        item(:fail, path)
        result.problems.each { |problem| more(problem) }
      end
      result.notes.each { |note| notice("#{path}: #{note}") }
      return ( result.ok? ) ? :ok : :fail
    end

    #
    # Runs the block for each argument; it gives one of the actions. An
    # Error or a SystemCallError fails that argument only, and the others
    # still run. Then the summary; the exit status.
    #
    def each_argument (arguments, actions)
      counts = actions.to_h { |action| [action, 0] }
      arguments.each { |argument|
        begin
          action = yield(argument)
        rescue Error, SystemCallError => error
          # the line names the argument: it is not said again
          text = TarStore.message_of(error).delete_prefix("#{argument}: ").delete_suffix(": #{argument}")
          item(:fail, argument, text)
          action = :fail
        end
        counts[action] += 1
      }
      summary(counts)
      return ( counts[:fail] > 0 ) ? 1 : 0
    end

  end

end
