require "digest"
require "securerandom"

module TarStore

  #
  # What every part of tarstore does with files in the same way: reading
  # exactly, telling one state of a file from another, writing under a
  # name of its own before giving the real name, locking.
  #

  #
  # Checks that a path given is a directory, and returns its stat. One
  # that can not be looked at is said so (message_of names the directory
  # on the way that this user may not enter), not as "not a directory".
  # given is the path as typed. Without follow_links, a symbolic link is
  # returned too, for the caller to say what it does with one.
  #
  def self.check_directory (path, given = path, error: Error, follow_links: true)
    begin
      stat = ( follow_links ) ? File.stat(path) : File.lstat(path)
    rescue Errno::EACCES, Errno::EPERM => denied
      raise error, "can not look at #{given}: #{message_of(denied).delete_suffix(": #{path}")}"
    rescue SystemCallError
      raise error, "not a directory: #{given}"
    end
    unless stat.directory? or stat.symlink?
      raise error, "not a directory: #{given}"
    end
    return stat
  end

  #
  # The first directory on the way to a path (from /) that this user may
  # not enter, or nil: why the system refused to look at the path.
  #
  def self.closed_above (path)
    begin
      upper = File.dirname(File.expand_path(path))
    rescue SystemCallError, ArgumentError
      return nil
    end
    above = []
    until File.dirname(upper) == upper
      above.unshift(upper)
      upper = File.dirname(upper)
    end
    # the first one that is not there is not a reason: the system said no such file then
    above.each { |directory|
      return nil unless File.directory?(directory)
      return directory unless File.executable?(directory)
    }
    return nil
  end

  #
  # The lstat of a path (a symbolic link is not followed), or nil if
  # nothing is there. Any other failure (no permission to look, an I/O
  # error) is raised: what can not be looked at is not taken for missing,
  # where a new file could then be put, or an old one taken for gone.
  #
  def self.link_stat (path)
    begin
      return File.lstat(path)
    rescue Errno::ENOENT, Errno::ENOTDIR, Errno::ENAMETOOLONG
      return nil
    end
  end

  #
  # Opens a file as it was listed (its path and lstat) and yields it:
  # never through a link, never waiting on a fifo put in its place
  # (NONBLOCK), and still the file listed (state_of; ctime: false leaves
  # the change time out). One that is not raises changed. Returns what
  # the block returns.
  #
  def self.open_listed (path, stat, changed:, ctime: true)
    File.open(path, File::RDONLY | File::NONBLOCK | File::NOFOLLOW) { |input|
      input.binmode
      now = input.stat
      unless now.file? and state_of(now, ctime: ctime) == state_of(stat, ctime: ctime)
        raise changed
      end
      return yield(input)
    }
  end

  #
  # Tells one state of a file from another. The change time is in it
  # because the modification time can be set back (cp -p, rsync -t,
  # touch -r) after a rewrite, and the change time can not. Without
  # ctime, it is left out: removing or renaming one name of a file sets
  # the change time, and the content is then compared by other means.
  #
  def self.state_of (stat, ctime: true)
    state = [stat.dev, stat.ino, stat.size, stat.mtime.to_i, stat.mtime.nsec]
    if ctime
      state += [stat.ctime.to_i, stat.ctime.nsec]
    end
    return state
  end

  #
  # Exactly length bytes of an open file from position. A file that ends
  # before that (pread gives less, or EOFError) raises TruncatedError, in
  # whose message the file is called what.
  #
  def self.read_exactly (file, length, position, what = "file")
    if length == 0
      return "".b
    end
    begin
      data = file.pread(length, position)
    rescue EOFError
      data = "".b
    end
    unless data.bytesize == length
      raise TruncatedError, "#{what} is cut short at offset #{position + data.bytesize}"
    end
    return data
  end

  # how much is read at a time to copy a file or to compute its sha256
  COPY_CHUNK = 1 << 20

  # the sha256 (hex) of a range of an open file, read a chunk at a time
  def self.sha256_of (file, offset, size)
    digest   = Digest::SHA256.new
    position = offset
    left     = size
    while left > 0
      length = [left, COPY_CHUNK].min
      digest.update(read_exactly(file, length, position))
      position += length
      left     -= length
    end
    return digest.hexdigest
  end

  #
  # When running as root, gives a file made by tarstore the owner and the
  # group of a reference file, as "chown --reference" does. Otherwise a
  # tar packed by root would belong to root, and so would its index.
  # Does nothing for other users, who can not give files away.
  #
  # The file is given as an open File wherever there is one: the owner of
  # a path could be changed on whatever a symbolic link put there leads
  # to. A path is changed without following a link.
  #
  def self.adopt_owner (target, reference)
    unless Process.euid == 0
      return false
    end
    begin
      stat = File.stat(reference)
      if target.is_a?(File)
        target.chown(stat.uid, stat.gid)
      else
        File.lchown(stat.uid, stat.gid, target)
      end
    rescue SystemCallError, NotImplementedError
      return false
    end
    return true
  end

  # ----- names of their own -----------------------------------------------

  # a short random text for the names of temporary files, which must not be guessable
  def self.random_suffix
    return SecureRandom.hex(8)
  end

  #
  # A name of its own beside path, for what is written there before it
  # gets its name. Short, whatever the length of the name (NAME_MAX), and
  # hidden from the store; what tells who made it.
  #
  def self.temporary_beside (path, what)
    hidden = "#{Names::RESERVED_START}#{what}.#{Process.pid}.#{random_suffix}"
    # the name it is for at the end, so that one left by a run that stopped tells what it was
    named  = hidden + "." + File.basename(path)
    hidden = named if named.bytesize <= 255
    return File.join(File.dirname(path), hidden)
  end

  #
  # Makes a new file under a name of its own beside path and yields it,
  # open. The file is made anew without following a link: a symbolic link
  # planted under the name would otherwise get its target written over.
  # Returns the name; if the block fails, the file is removed. The caller
  # gives the file its name, and removes the temporary name in any case
  # (remove_quietly does nothing if it is gone).
  #
  def self.make_temporary (path, what, mode: 0644, read: false)
    temporary = temporary_beside(path, what)
    flags     = ( read ) ? File::RDWR : File::WRONLY
    created   = false
    begin
      File.open(temporary, flags | File::CREAT | File::EXCL | File::NOFOLLOW, mode) { |file|
        created = true
        file.binmode
        yield file
      }
    rescue Exception
      # only a file made here is removed: the open fails on a name that is taken
      remove_quietly(temporary) if created
      raise
    end
    reached("written under a working name", temporary)
    return temporary
  end

  #
  # Gives a file made by make_temporary its name, by rename (which takes
  # the place of what has the name). The temporary name is gone after
  # it, whatever happens. With sync, the directory is written out too: the
  # new name is kept only then. A caller that writes out the whole tree
  # at its end (snapshot) leaves it.
  #
  def self.rename_temporary (temporary, path, sync: true)
    begin
      File.rename(temporary, path)
      reached("given its name by a rename", path)
    ensure
      remove_quietly(temporary)
    end
    sync_directory(File.dirname(path)) if sync
    return path
  end

  #
  # Writes a file under a name of its own (make_temporary), written out
  # (fsync) once the block has written it, then given its name
  # (rename_temporary). Returns the path.
  #
  def self.write_by_rename (path, what, mode: 0644, sync: true)
    temporary = make_temporary(path, what, mode: mode) { |file|
      yield file
      file.fsync
    }
    return rename_temporary(temporary, path, sync: sync)
  end

  # removes a name; nothing if it is gone already, or can not be removed
  def self.remove_quietly (path)
    begin
      File.unlink(path)
    rescue SystemCallError
      return false
    end
    reached("removed", path)
    return true
  end

  #
  # Gives a file a new name without ever replacing a file: a hard link,
  # which fails if the name is taken. Where links are not possible, the
  # name is checked and the file renamed. false if the name is taken.
  # After a link, the file still has its old name too.
  #
  def self.name_without_replacing (from, to)
    begin
      File.link(from, to)
    rescue Errno::EEXIST
      return false
    rescue SystemCallError, NotImplementedError
      unless link_stat(to).nil?
        return false
      end
      File.rename(from, to)
      reached("named without replacing (rename)", to)
      return :renamed
    end
    reached("named without replacing (link)", to)
    return :linked
  end

  #
  # The errors of reading a source that a later run would meet again: a
  # bad sector (EIO), and a file system that found its data corrupt (XFS
  # EFSCORRUPTED is EUCLEAN, ext4 EFSBADCRC is EBADMSG). Not EACCES: that
  # one is mended by rights, not lost.
  #
  UNREADABLE_ERRORS = ( [:EIO, :EBADMSG, :EUCLEAN].select { |name| Errno.const_defined?(name) }
                                                  .map { |name| Errno.const_get(name) } ).freeze

  def self.unreadable? (error)
    return UNREADABLE_ERRORS.any? { |klass| error.is_a?(klass) }
  end

  # the name of an errno, as written in the log of what could not be read (EIO)
  def self.errno_name (error)
    return error.class.name.split("::").last
  end

  # what was written in a directory (a new name in it) must last
  def self.sync_directory (directory)
    begin
      File.open(directory) { |dir| dir.fsync }
    rescue SystemCallError, NotImplementedError
      # some file systems can not sync a directory
    end
    return nil
  end

  # ----- crash points -------------------------------------------------------

  #
  # Called right after each step that leaves something on the disk: a
  # file written under its working name, a name given, a name removed. A
  # run killed there leaves what that step left. Nothing happens here:
  # the tests end a child process at each point in turn and look at what
  # is left (test/test_crash_points.rb).
  #
  def self.reached (point, path = nil)
    return nil
  end

  # ----- locks --------------------------------------------------------------

  LOCK_NAME = ".tarstore.lock"

  #
  # false if another run holds the lock; true also where the file system
  # has no locks (some NFS mounts): the run goes on unlocked, and that is
  # noted (TarStore.take_lock_notes), not raised.
  #
  def self.lock_exclusive (file)
    begin
      return ( file.flock(File::LOCK_EX | File::LOCK_NB) != false )
    rescue SystemCallError, NotImplementedError => error
      note_no_lock(file.path, error)
      return true
    end
  end

  @lock_notes = {}
  @lock_notes_guard = Mutex.new

  def self.note_no_lock (path, error)
    @lock_notes_guard.synchronize { @lock_notes[path] ||= TarStore.message_of(error) }
    return nil
  end

  #
  # [path, why] of the files that could not be locked since the last call
  # (once each), and forgets them: the runs that used them were not kept
  # apart from other runs. The command prints them on standard error.
  #
  def self.take_lock_notes
    return @lock_notes_guard.synchronize {
      notes = @lock_notes.to_a
      @lock_notes = {}
      notes
    }
  end

  #
  # One run at a time on a directory (a store, a destination): the lock file
  # in it is locked while the block runs. Error with busy as its message
  # if another run holds it.
  #
  # A thread that holds the lock of a directory already takes it again
  # without locking (flock on a second handle would fail even in the same
  # process): seal and prune --store hold the lock of the store while they
  # pack and index --fill-hash, which take it too.
  #
  def self.with_directory_lock (directory, busy)
    held = ( Thread.current[:tarstore_directory_locks] ||= {} )
    key  = lock_key(directory)
    if held[key]
      return yield
    end
    path = File.join(directory, LOCK_NAME)
    begin
      lock = File.open(path, File::RDWR | File::CREAT | File::NOFOLLOW, 0644)
    rescue Errno::EACCES, Errno::EPERM, Errno::EROFS => error
      # a lock file this user may not write is locked as well when it can be read
      begin
        lock = File.open(path, File::RDONLY | File::NOFOLLOW)
      rescue Errno::ENOENT
        raise Error, "can not lock #{directory}: #{TarStore.message_of(error)}; " +
                     "a user who may write there can make #{LOCK_NAME} in it once (an empty file " +
                     "that every user of the store may read), and then it is locked"
      rescue SystemCallError => error
        raise Error, "can not lock #{directory}: #{TarStore.message_of(error)}"
      end
    rescue SystemCallError => error
      raise Error, "can not lock #{directory}: #{TarStore.message_of(error)}"
    end
    begin
      adopt_owner(lock, directory)
      unless lock_exclusive(lock)
        raise Error, busy
      end
      held[key] = true
      begin
        return yield
      ensure
        held.delete(key)
      end
    ensure
      lock.close
    end
  end

  # the directory of a lock, the same however it was named (through a link, with ".." ...)
  def self.lock_key (directory)
    begin
      return File.realpath(directory)
    rescue SystemCallError
      return full_path(directory)
    end
  end

  #
  # The lock of the store a path is in (Config.store_above), around the
  # block: every command that writes a tar or an index in a store takes
  # it. Nothing is locked for a path outside a store.
  #
  def self.with_store_lock_above (path)
    store = Config.store_above(path)
    if store.nil?
      return yield
    end
    return with_directory_lock(store[0], store_busy(store[0])) { yield }
  end

  def self.store_busy (root)
    return "another tarstore command is writing in #{root} (seal, prune, repack, pack or index)"
  end

  #
  # true if path still names the file that was opened (stat of the open
  # file). With follow_links, a link to that file names it too: give it
  # where the file was opened through its links.
  #
  #
  # The real path of a path that need not be there yet: that of the nearest
  # directory above it that is there, with the rest of the path; nil if none.
  #
  def self.real_path_of (path)
    full = full_path(path)
    rest = []
    loop {
      begin
        return File.join(File.realpath(full), *rest)
      rescue SystemCallError
        upper = File.dirname(full)
        return nil if upper == full
        rest.unshift(File.basename(full))
        full = upper
      end
    }
  end

  def self.same_file? (path, stat, follow_links: false)
    if follow_links
      begin
        named = File.stat(path)
      rescue SystemCallError
        named = nil
      end
    else
      named = link_stat(path)
    end
    return ( not named.nil? and named.dev == stat.dev and named.ino == stat.ino )
  end

end
