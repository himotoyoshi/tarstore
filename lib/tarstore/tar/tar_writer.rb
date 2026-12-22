require "digest"
require "etc"

module TarStore

  #
  # Writes a tar from a list of members, and proves that it is right
  # before giving it its name. It does not know where the members come
  # from: pack takes them from a directory (Packer), and other sources can
  # give theirs the same way.
  #
  #   1. write .tarstore-part-NAME.tar, member by member, in the order given
  #   2. read the part back, by the same code that reads any tar, and
  #      compare names, positions, sizes and the sha256 of every content
  #   3. the check of the caller (pack lists its directory again)
  #   4. write the index of NAME.tar under a name of its own, then name
  #      the part NAME.tar, read-only, and right after it the index
  #      (publish)
  #
  # Each file is written whole and synced under a name of its own, and
  # appears by one rename or link: the tar first, its index right after
  # it. Between the two there are only the two calls; a run stopped just
  # there leaves a tar without its index (tarstore index makes it), never
  # an index without its tar.
  #
  # If a step fails, the part is left behind and PackError is raised; a
  # file named NAME.tar is always a tar that passed.
  #
  # The part is locked while it is written, and it is checked to be the
  # very file that was written before it gets its name: two runs for the
  # same tar can not publish each other's unfinished work. A part that is
  # a symbolic link, or that has a second name, is never written to.
  #
  class TarWriter

    SLURP_LIMIT = 64 << 20
    CHUNK_SIZE  = TarStore::COPY_CHUNK
    RECORD_SIZE = 10240
    # the tar being written, beside where it goes: .tarstore-part-NAME.tar
    PART_PREFIX = Names::RESERVED_START + "part-"

    # the name a tar is written under before it gets its own
    def self.part_of (tar_path)
      return File.join(File.dirname(tar_path), PART_PREFIX + File.basename(tar_path))
    end

    #
    # One member to write.
    #
    #   name         : its name in the tar (a directory without the "/")
    #   kind         : :dir or :file
    #   mode         : its mode (only the permission bits are written)
    #   uid, gid     : its owner
    #   uname, gname : the names of the owner ("" for none)
    #   mtime        : its time, in seconds
    #   size         : the size of its content, as known before reading
    #   group        : the key of a set of names that share one content
    #                  (hard links); nil for a content of its own. Of a
    #                  set, the first name written carries the content and
    #                  the others are written as links to it
    #   sha256       : the sha256 the content must have, or nil
    #   source       : how messages name where the content is read from
    #   opener       : a Proc that opens the content and yields an IO to
    #                  its block, which reads it from the start; it raises
    #                  PackError if the content is no longer the one listed
    #   unchecked    : true for a content taken from a tar whose index has
    #                  no sha256 for it: it was never compared with the file
    #                  it was made of, and the new index says so ("-") too.
    #                  The tar written is still read back and compared.
    #
    Member = Struct.new(:name, :kind, :mode, :uid, :gid, :uname, :gname, :mtime, :size,
                        :group, :sha256, :source, :opener, :unchecked) do
      def dir?
        return kind == :dir
      end

      def open (&block)
        return opener.call(&block)
      end
    end

    #
    # The opener of a member read from a loose file as it was listed
    # (LooseTree::Item), as pack, repack and snapshot read one: a file
    # that is no longer the one listed stops the tar (PackError).
    #
    def self.loose_opener (item)
      return proc { |&block|
        TarStore.open_listed(item.path, item.stat,
                             changed: PackError.new("the directory changed while it was being packed: #{item.path}")) { |input|
          block.call(input)
        }
      }
    end

    #
    # A listed file or directory (LooseTree::Item) as a Member, with the
    # owner names from owners (OwnerNames). The names of one inode share
    # their content.
    #
    def self.loose_member (item, owners)
      stat  = item.stat
      file  = ( not stat.directory? )
      group = ( file and stat.nlink > 1 ) ? [stat.dev, stat.ino] : nil
      return Member.new(item.name, ( file ) ? :file : :dir, stat.mode & 07777, stat.uid, stat.gid,
                        owners.of(:user, stat.uid), owners.of(:group, stat.gid),
                        stat.mtime.to_i, ( file ) ? stat.size : 0, group, nil, item.path,
                        ( file ) ? loose_opener(item) : nil)
    end

    #
    # [the mode of a tar, of its index] made for a directory, or to stand
    # for a tar (repack, snapshot): read only, and no more readable than
    # it (a directory only its owner can enter gives a tar only its owner can
    # read, and so does a tar only its owner can read).
    #
    def self.modes_like (path)
      mode = File.lstat(path).mode & 0777
      return 0444 & mode, 0644 & ( mode | 0200 )
    end

    #
    # The owner names of the members, as every writer gives them: looked
    # up once for each id, and a name the header can not hold (more than
    # FIELD bytes) written empty, with only the number kept, never cut to
    # a name that is another one's. Each name written empty is counted.
    #
    class OwnerNames

      FIELD = 32

      attr_reader :too_long

      def initialize
        @names    = {}
        @too_long = 0
      end

      # the name of the user (kind :user) or group (:group) of an id as it goes into a header
      def of (kind, id)
        return fit(name_of(kind, id))
      end

      # a name as it goes into a header
      def fit (name)
        name = name.to_s.b
        if name.bytesize > FIELD
          @too_long += 1
          return "".b
        end
        return name
      end

      private

      def name_of (kind, id)
        key = [kind, id]
        unless @names.key?(key)
          begin
            found       = ( kind == :user ) ? Etc.getpwuid(id) : Etc.getgrgid(id)
            @names[key] = ( found.nil? ) ? "" : found.name
          rescue ArgumentError, SystemCallError
            @names[key] = ""
          end
        end
        return @names[key]
      end

    end

    #
    # A content could not be read (as opposed to the tar not being
    # written). source names where; error is the SystemCallError.
    #
    class ReadError < PackError
      attr_reader :source, :error
      def initialize (source, error)
        # the system names the file too: said once
        super("can not read #{source}: #{TarStore.message_of(error).delete_suffix(": #{source}")}")
        @source = source
        @error  = error
      end
    end

    #
    #   path       : the tar file
    #   entries    : the Entry of every file member, as in its index
    #   index_path : the index file (a tar is not made without one)
    #
    Written = Struct.new(:path, :entries, :index_path)

    #
    #   into         : the tar to make
    #   owner_from   : a path whose owner the tar gets, when run as root
    #   index_dir    : where the index goes when it can not be beside the tar
    #   index_beside : the index goes beside the tar or nowhere
    #   new_part     : the part is made anew (O_EXCL); a part already there
    #                  is an error instead of being written over
    #   tar_mode     : the mode of the tar made (read-only)
    #   index_mode   : the mode of its index (default: 0644 less the umask)
    #   slurp_limit  : contents up to this size are read whole before their
    #                  header is written
    #   skip_unreadable : a content that can not be read for a lost sector
    #                  or corrupt data (TarStore.unreadable?) is left out,
    #                  whole, instead of stopping the tar; skipped lists them
    #   lost         : { group => error } of contents met before that could
    #                  not be read (shared between writers of one run): their
    #                  names are left out without being read again
    #
    def initialize (into, owner_from: nil, index_dir: nil, index_beside: false, new_part: false,
                    tar_mode: 0444, index_mode: nil, slurp_limit: SLURP_LIMIT,
                    skip_unreadable: false, lost: nil)
      @into        = TarStore.full_path(into)
      @part        = TarWriter.part_of(@into)
      @owner_from  = owner_from
      @index_dir   = index_dir
      @beside      = index_beside
      @new_part    = new_part
      @tar_mode    = tar_mode
      @index_mode  = index_mode
      @slurp_limit = slurp_limit
      @skip        = skip_unreadable
      @lost        = lost || {}
      @skipped     = []
    end

    # [Member, error] of what was left out because it could not be read
    attr_reader :into, :part, :skipped

    # the walk through the part that verify_part made (Scanner::Result): before_naming may look at it
    attr_reader :part_scan

    #
    # ExistsError if the tar is there already (a directory that was packed and
    # then removed is "already done" too), PackError if something that is
    # not a file has its name. A part left as a second name of that very
    # tar, by a run that stopped right after naming it, is dropped.
    #
    def check_name_free
      taken = TarStore.link_stat(@into)
      if taken.nil?
        @name_was_free = true
        return true
      end
      unless taken.file?
        raise PackError, "something that is not a file has the name of the tar: #{@into}"
      end
      remove_second_name(taken)
      raise ExistsError, "already exists: #{@into}"
    end

    #
    # Writes the members, in the order given, checks the tar and names it.
    # before_naming is called after the check and before the name is
    # given; it raises to stop. Returns Written.
    #
    def write (members, before_naming: nil)
      # asked once (Packer asks first); the name is taken at the end without replacing anything
      check_name_free unless @name_was_free
      check_space(members)
      return open_part {
        entries = write_part(members)
        verify_part(entries)
        TarStore.reached("part read back and checked", @part)
        before_naming.call unless before_naming.nil?
        Written.new(@into, entries, publish(entries))
      }
    end

    private

    # ----- the part -------------------------------------------------------

    #
    # A run that stopped right after naming the tar leaves the part behind
    # as a second name of the very same file. That name is dropped here;
    # the tar keeps its content. A part that is another file (the work of
    # another run) is not touched.
    #
    def remove_second_name (tar_stat)
      part = TarStore.link_stat(@part)
      unless part and part.file? and part.dev == tar_stat.dev and part.ino == tar_stat.ino
        return false
      end
      begin
        File.unlink(@part)
      rescue SystemCallError
        return false
      end
      TarStore.reached("part removed", @part)
      return true
    end

    #
    # Opens the part for writing and keeps it open, and locked, until the
    # block is done. A part left by an interrupted run is written over.
    #
    def open_part
      flags  = File::RDWR | File::CREAT | File::NOFOLLOW
      flags |= File::EXCL if @new_part
      begin
        begin
          out = File.open(@part, flags, 0644)
        rescue Errno::EACCES
          # a run stopped right before naming leaves its part read-only: written over too
          raise unless writable_again?
          out = File.open(@part, flags, 0644)
        end
      rescue Errno::EEXIST
        raise PackError, "a part is already there: #{@part}"
      rescue Errno::ELOOP, Errno::EMLINK
        raise PackError, "the part is a symbolic link, remove it: #{@part}"
      rescue SystemCallError => error
        raise PackError, "can not write the part: #{TarStore.message_of(error)}"
      end
      begin
        out.binmode
        # where the file system has no locks, the checks of check_part still hold
        unless TarStore.lock_exclusive(out)
          raise PackError, "another pack is writing #{@part}"
        end
        check_part(out)
        out.truncate(0)
        TarStore.reached("part opened", @part)
        @out = out
        begin
          return yield
        rescue StandardError
          drop_own_part(out)
          raise
        end
      ensure
        @out = nil
        out.close
      end
    end

    #
    # A write that failed (a full disk, a file that could not be read, a
    # check that did not pass) removes its part at once, so that a full
    # disk gets its space back now, not at the next run. Only the file
    # this run wrote goes: a part already named as the tar keeps that
    # name, and one that is no longer ours (renamed, or replaced) is left.
    # A run that is killed can not do this: the next run writes over it.
    #
    def drop_own_part (out)
      begin
        if TarStore.same_file?(@part, out.stat)
          File.unlink(@part)
          TarStore.reached("part removed", @part)
        end
      rescue SystemCallError
        # left for the next run
      end
      return nil
    end

    #
    # A part made read-only by a run that stopped right before naming it:
    # a file of this user, with no other name, is made writable again.
    # True if it was.
    #
    def writable_again?
      stat = TarStore.link_stat(@part)
      unless stat and stat.file? and stat.nlink == 1 and stat.uid == Process.euid
        return false
      end
      begin
        File.chmod(0644, @part)
      rescue SystemCallError
        return false
      end
      return true
    end

    #
    # The name of the part must still lead to the file that is open here,
    # and to nothing else: no other run has put its own part there, and
    # the file is not also known under another name (a published tar).
    #
    def check_part (out)
      mine = out.stat
      begin
        there = File.lstat(@part)
      rescue SystemCallError
        there = nil
      end
      unless there and there.file? and there.dev == mine.dev and there.ino == mine.ino
        raise PackError, "the part was replaced by something else: #{@part}"
      end
      unless mine.nlink == 1
        raise PackError, "the part has a second name, remove it: #{@part}"
      end
      return true
    end

    #
    # Stops before writing if the disk can not hold the tar. The free
    # space is asked from df(1); if that can not be read, the check is
    # skipped and a full disk shows up as a write error instead.
    #
    def check_space (members)
      needed = RECORD_SIZE
      members.each { |member|
        needed += 3 * Header::BLOCK_SIZE
        needed += member.size unless member.dir?
      }
      free = free_space(File.dirname(@into))
      if free and free < needed
        raise PackError, "not enough space for #{@into}: #{needed} bytes needed, #{free} free"
      end
      return true
    end

    def free_space (directory)
      begin
        output = IO.popen(["df", "-Pk", directory], :err => File::NULL) { |io| io.read }
      rescue SystemCallError
        return nil
      end
      unless $?.success?
        return nil
      end
      fields = output.lines.last.to_s.split
      unless fields.size >= 4 and fields[3].match?(/\A\d+\z/)
        return nil
      end
      return fields[3].to_i * 1024
    end

    # ----- writing --------------------------------------------------------

    def write_part (members)
      @entries   = []
      @first     = {}
      @skipped   = []
      @unchecked = {}
      out        = @out
      begin
        members.each { |member|
          if member.dir?
            write_header(out, member.name + "/", member, "5", 0)
          else
            write_member(out, member)
          end
          TarStore.reached("member written to the part", @part)
        }
        out.write("\0" * ( 2 * Header::BLOCK_SIZE ))
        out.write("\0" * ( -out.pos % RECORD_SIZE ))
        out.fsync
        TarStore.reached("part written out", @part)
      rescue SystemCallError => error
        raise PackError, "can not write the part: #{TarStore.message_of(error)}"
      end
      return @entries
    end

    #
    # A file, or a hard link to one written before: of the names of one
    # content, the first that is written carries it.
    #
    def write_member (out, member)
      target = ( member.group.nil? ) ? nil : @first[member.group]
      unless target.nil?
        write_header(out, member.name, member, "1", 0, target.name)
        @entries << Entry.new(member.name, target.offset, target.size, member.mtime, target.sha256)
        return true
      end
      if @skip and member.group and @lost.key?(member.group)
        # another name of a content that could not be read: not read again
        @skipped << [member, @lost[member.group]]
        return false
      end
      start = out.pos
      begin
        entry = write_file(out, member)
      rescue ReadError => error
        raise unless @skip and TarStore.unreadable?(error.error)
        # all or nothing: what was written of it goes, its header too
        out.truncate(start)
        out.seek(start)
        @lost[member.group] = error.error unless member.group.nil?
        @skipped << [member, error.error]
        return false
      end
      @first[member.group] = entry unless member.group.nil?
      @unchecked[[entry.offset, entry.size]] = true if member.unchecked
      @entries << entry
      return true
    end

    def write_header (out, name, member, typeflag, size, linkname = "")
      if name.bytesize > Header::NAME_SIZE
        out.write(Header.long_name(name, "L"))
      end
      if linkname.bytesize > Header::NAME_SIZE
        out.write(Header.long_name(linkname, "K"))
      end
      out.write(Header.build(name, typeflag: typeflag, size: size, mtime: member.mtime,
                             mode: member.mode, uid: member.uid, gid: member.gid,
                             uname: member.uname, gname: member.gname, linkname: linkname))
      return true
    end

    #
    # A content is read whole first, and its header says the length that
    # was really read: the tar stays right even if the file grows or
    # shrinks meanwhile (the check of the caller then refuses the tar
    # anyway). A content too large for that is copied a chunk at a time,
    # and must turn out exactly as long as its header said.
    #
    # An error in reading the content is a ReadError; one in writing the
    # part, a PackError of its own (write_part).
    #
    def write_file (out, member)
      entry = nil
      opened = false
      begin
        member.open { |input|
          opened = true
          entry  = copy_content(out, member, input)
        }
      rescue SystemCallError => error
        raise ReadError.new(member.source, error) unless opened
        raise
      end
      unless member.sha256.nil? or member.sha256 == entry.sha256
        raise PackError, "content differs from what was listed: #{member.source}"
      end
      return entry
    end

    def copy_content (out, member, input)
      if member.size <= @slurp_limit
        data = read_content(member, input) { input.read }
        write_header(out, member.name, member, "0", data.bytesize)
        offset = out.pos
        out.write(data)
        out.write(Header.padding(data.bytesize))
        return Entry.new(member.name, offset, data.bytesize, member.mtime, Digest::SHA256.hexdigest(data))
      end
      size = member.size
      write_header(out, member.name, member, "0", size)
      offset = out.pos
      digest = Digest::SHA256.new
      left   = size
      while left > 0
        data = read_content(member, input) { input.read([left, CHUNK_SIZE].min) }
        break if data.nil?
        out.write(data)
        digest.update(data)
        left -= data.bytesize
      end
      unless left == 0 and read_content(member, input) { input.read(1) }.nil?
        raise PackError, "file changed while it was being read: #{member.source}"
      end
      out.write(Header.padding(size))
      return Entry.new(member.name, offset, size, member.mtime, digest.hexdigest)
    end

    # a read from the content: its errors are ReadError, not errors of the part
    def read_content (member, input)
      begin
        return yield
      rescue SystemCallError => error
        raise ReadError.new(member.source, error)
      end
    end

    # ----- checking -------------------------------------------------------

    #
    # Reads the part back with the Scanner, which shares nothing with the
    # code that wrote it, and compares it with what was meant to be written.
    # It is read through the handle it was written with, so what is checked
    # is the file that will be named, whatever its name leads to by now.
    #
    def verify_part (entries)
      file = @out
      file.flush
      begin
        scan = Scanner.scan(file)
      rescue Error => error
        raise PackError, "the tar written can not be read back: #{TarStore.message_of(error)}"
      end
      unless scan.warnings.empty?
        raise PackError, "the tar written can not be read back: #{scan.warnings.first}"
      end
      written = entries.map { |entry| [entry.name.b, entry.offset, entry.size, entry.mtime] }.sort
      found   = scan.entries.map { |entry| [entry.name.b, entry.offset, entry.size, entry.mtime] }.sort
      unless written == found
        raise PackError, "the tar written does not hold what was packed: #{@part}"
      end
      @part_scan = scan
      checked = {}
      entries.each { |entry|
        place = [entry.offset, entry.size]
        begin
          checked[place] ||= TarStore.sha256_of(file, entry.offset, entry.size)
        rescue Error => error
          raise PackError, "the tar written can not be read back: #{TarStore.message_of(error)}"
        end
        unless checked[place] == entry.sha256
          raise PackError, "content differs from what was read: #{entry.name}"
        end
      }
      return true
    end

    # ----- finishing ------------------------------------------------------

    #
    # Gives the index its name, then the part its final name. All of it is
    # done while the part is locked:
    #
    #   1. the owner, through the open handle (set by path afterwards, it
    #      could land on whatever someone put under the name meanwhile);
    #      the mode too, right before step 5
    #   2. the name must still be free: a run that got there first names
    #      its tar before it lets go of its part, so it is seen here
    #   3. the index, for the tar under its final name (the index holds no
    #      name; a link or a rename keeps the size and the time), after
    #      the indexes left for that name are removed: written and synced
    #      under a name of its own
    #   4. the name of the index (a rename): an index without its tar is
    #      not read by anyone, and is removed by the next pack or repack
    #   5. the name of the tar, without ever replacing a file: a hard link
    #      fails if the name is taken; where links are not possible, the
    #      name is checked and the part renamed; then the directories synced
    #
    # So a tar is never seen without its index. If there is no place for
    # the index, or the tar could not be named, nothing is named: PackError
    # (ExistsError if the name was taken). Returns the path of the index.
    #
    def publish (entries)
      check_part(@out)
      TarStore.adopt_owner(@out, @owner_from) unless @owner_from.nil?
      unless TarStore.link_stat(@into).nil?
        TarStore.remove_quietly(@part)
        raise ExistsError, "already exists: #{@into}"
      end
      prepared = prepare_index(entries)
      if prepared.nil?
        TarStore.remove_quietly(@part)
        raise PackError, "#{Index.no_place_text}: no tar is made: #{@into}"
      end
      index = nil
      named = false
      begin
        index = prepared.commit(sync: true)
        if index.nil?
          raise PackError, "#{Index.no_place_text}: no tar is made: #{@into}"
        end
        indexed = TarStore.link_stat(index)
        # read-only only now: a part left by a run stopped before this is written over by the next
        @out.chmod(@tar_mode)
        begin
          named = TarStore.name_without_replacing(@part, @into)
        rescue SystemCallError => error
          @out.chmod(0644)
          raise PackError, "can not name the tar: #{TarStore.message_of(error)}"
        end
      ensure
        # not committed (or stopped): the index goes
        prepared.discard
        # committed, but the tar was not named: the index named for it goes, if it is still ours
        unless named or index.nil? or indexed.nil?
          found = TarStore.link_stat(index)
          if found and found.dev == indexed.dev and found.ino == indexed.ino
            TarStore.remove_quietly(index)
          end
        end
      end
      # the part is ours (check_part said so): after a link, or when the name is
      # taken by another tar, there is nothing to keep under it. After a rename
      # the name is no longer ours: another pack may have made its part there.
      unless named == :renamed
        TarStore.remove_quietly(@part)
      end
      unless named
        raise ExistsError, "already exists: #{@into}"
      end
      TarStore.sync_directory(File.dirname(@into))
      return index
    end

    # the entries as the index tells them: no sha256 for a content that was never checked
    def indexed (entries)
      if @unchecked.empty?
        return entries
      end
      return entries.map { |entry|
        next entry unless @unchecked[[entry.offset, entry.size]]
        hidden = entry.dup
        hidden.sha256 = nil
        hidden
      }
    end

    # the index of the tar, written under a name of its own (Index::Prepared), or nil
    def prepare_index (entries)
      entries = indexed(entries)
      stat    = @out.stat
      remove_old_indexes
      # why an index of an earlier write found no place is not this one's
      Index.forget_why_not_written
      unless @beside
        return Index.prepare_somewhere(@into, entries, stat.size, stat.mtime.to_i, index_dir: @index_dir,
                                       owner_from: @part, mode: @index_mode)
      end
      path = @into + Index::SUFFIX
      begin
        return Index::Prepared.new(Index.prepare(path, entries, stat.size, stat.mtime.to_i, owner_from: @part,
                                                 mode: @index_mode), path)
      rescue SystemCallError => error
        return Index.not_written_at(path, error)
      end
    end

    #
    # The name of the tar is free (publish saw to it): an index found for
    # it is one of a tar that is gone, and could be taken for the new one's
    # (where the new one gets none, or gets it in another place).
    #
    def remove_old_indexes
      places = ( @beside ) ? [@into + Index::SUFFIX] : Index.candidates(@into, index_dir: @index_dir)
      return Index.remove_at(places, quiet: true)
    end

  end

end
