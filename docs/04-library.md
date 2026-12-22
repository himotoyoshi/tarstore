# The Ruby API

```ruby
require "tarstore"
```

The API is what this page shows, and only that:

- `TarStore.open`, `TarStore.pack`, `TarStore.verify`, `TarStore.unpack`, `TarStore.seal`, `TarStore.prune`, `TarStore.repack`, `TarStore.snapshot`, `TarStore.remove_all_indexes`, `TarStore.take_lock_notes`, `TarStore::Index.rebuild` and `TarStore::Index.fill_hash`;
- `TarStore::Archive` (what `TarStore.open` gives): `count`, `names`, `entries`, `each`, `include?`, `stat`, `read`, `open`, `scanned?`, `retimed?`, `warnings` and `close`;
- `TarStore::Store`: `new`, `read`, `include?`, `source`, `stat`, `locate`, `open`, `directory?`, `children`, `names`, `each`, `each_location`, `latest`, `time_of`, `status` and `close`;
- `TarStore::Server.new` (see [05-server.md](05-server.md));
- the results these return, with their fields as named here, and the errors below.

Every other class and method in the library is for tarstore itself, and may change.

A name of a file or a member is a string of bytes. A name that is not valid UTF-8 also works with every method. The strings that the library returns are tagged as UTF-8. Their bytes are not changed.

## Reading a store: `TarStore::Store`

In a store, a directory `D` can exist as a directory, as a tar `D.tar` beside it, or as both. The paths of the files are the same in each case.

```ruby
store = TarStore::Store.new("images")              # the settings come from images/tarstore.yml
store = TarStore::Store.new("images", depth: 2)    # must agree with the file, if the file has a depth

store.read("2021/11/30/2350.png")       # the contents as a binary String
store.include?("2021/11/30/2350.png")
store.source("2021/11/30/2350.png")     # :file, :tar, or nil
store.stat("2021/11/30/2350.png")       # a Location, or nil
store.open("2021/11/30/2350.png") { |io| io.gets }

store.directory?("2021")                # true for a directory, in a tar or not; it does not list it
listing = store.children("2021")        # one level, or nil if there is no such directory
listing.dirs                            # ["10", "11", "12"]
listing.files                           # a FileInfo (name, size, mtime) for each file

store.names(prefix: "2021/1")           # every file whose path starts with the prefix
store.each("2021") { |path, io| ... }   # every file under a directory, with its contents
store.each(match: "2021/*/*.log") { |path, io| ... }   # only the paths that match
store.each_location("2021") { |location| ... }        # the same files, as Locations; nothing is read
store.close
```

- `read` and `open` raise `TarStore::NotFound` for a path that is not in the store.
- `open` gives a `File` for a file that is not in a tar, and an `EntryIO` for a member of a tar. With a block, it closes the IO at the end.
- A `Location` is a struct of `source`, `path` (the file or the tar that holds the contents), `offset`, `size`, `mtime` (in seconds since 1970), `member` (the name in the tar), `name` (the path in the store), `device`, `inode` and `nsec` (the part of the time under a second, for a file not in a tar).
- `names` collects all the names in memory before it sorts them. This is fine for a day or a month, but heavy for millions of files.
- A name can be a directory in one place and a file in another: for example, a directory `x` that is not in a tar, and a file `x` in a tar. Then the name is a directory everywhere. `children`, `names` and `each` do not give the file, `locate`, `stat`, `read` and `open` do not find it, and the server and the mount show the directory.

The options of `Store.new`:

| Option | Meaning |
|---|---|
| `depth` | the level under the root at which directories become tars (nil: every level is tried). A value that differs from `depth:` of `tarstore.yml` is an `ArgumentError`. |
| `time_pattern` | a `strptime` format, matched from the start of the path |
| `time_skip` | how many path components at the start the pattern skips |
| `time_zone` | the time zone of those times, for example `"+09:00"` (default: the local zone) |
| `index_dir` | another place to look for indexes (`DIR/<real path of the tar>.idx`). If `tarstore.yml` gives `index_dir:`, then a different value here, or in `TARSTORE_INDEX_DIR`, is an `ArgumentError`. |
| `cache_size` | how many open tars are kept (default 64) |
| `listing_ttl` | for how many seconds the list of the tars in a directory is kept (default 60) |
| `follow_links` | follow symbolic links to files and directories, except a link back to a directory on its own path from the root (default false). This is meant for reading; see [05-server.md](05-server.md). |

Several threads can use one store at the same time. A store does not follow symbolic links, unless it is made with `follow_links: true`. A store never writes anything.

A tar without an index that fits is not opened. At the tar level it is listed and read as one plain file, `NAME.tar`, and the names in it are not found. In `children`, its `FileInfo` has `unindexed` set to true. After an index is made, the tar is shown as a directory within `listing_ttl` seconds.

A file is looked for first as a file that is not in a tar, then in `D.tar.repack` (the new tar of `repack`, there only while it works or after a run that stopped), then in `D.tar`.

### Reading every file: `each`

`each` gives every file under a directory (`""` for the whole store), at every depth, with its contents. It is meant for work that reads all the contents, such as a search or a check: tarstore gives the files, and your program does the rest.

```ruby
store.each("2021") { |path, io|
  io.each_line { |line| puts "#{path}: #{line}" if line.include?("ERROR") }
}
```

- The files are the ones that `children` lists, in tars or not. An older version of a file, replaced by a file not in a tar (or by `D.tar.repack`), is not given.
- **The order is the one that reads fastest**, not the order of the names. The files of a tar come in the order they lie in it, so each tar is read once, from its start to its end, as one large file. This is much faster than reading the same files one by one from the disk. The files that are not in a tar come after the files of the tars.
- In a store with a `depth`, a directory at the tar level is taken as a whole: where its files are is first gathered in memory (about 200 bytes for each file). Above that level, and in a store without a `depth`, one directory is taken at a time.
- `io` is open only during the block. Read it there.
- A file that is gone by the time it is read is left out. A file that was moved into a tar since it was listed is read from the tar.
- Without a block, `each` returns an Enumerator. Its `io` too is open only inside the block given to the Enumerator: `store.each("2021").first(1)` gives an IO that is already closed.

With `match:`, only the files whose paths match a pattern are given, and only they are read:

```ruby
store.each(match: "2021/1?/*/*.log") { |path, io| ... }
store.each(match: "**/*.csv") { |path, io| ... }
```

- The pattern is matched against the whole path in the store, as a shell matches file names: `*` is any part of a name (not across `/`), `**/` is any number of directories (none too), `?` is one character, `[a-z]` is one character of the set, and `{a,b}` is one of the choices. `\*` is the character `*` itself.
- As in the shell, a name that starts with `.` is matched only by a pattern that starts with `.` there. Upper and lower case differ.
- Directories that can not hold a path that matches are not listed at all. So `2021/10/*.log` lists only `2021/10`, and `2021/1?/*/*.log` lists only `2021` and the directories in it whose names are `1` and one more character (`10`, `11`, `12`), with the directories right under them.
- With a directory and a pattern, the pattern is still matched against the whole path: `store.each("2021", match: "2021/**/*.log")`.

`each_location` takes the same arguments as `each`, but reads no contents: it gives the `Location` of each file (`source`, `size`, `mtime`, `name` and so on), as the indexes and the directories tell them. It is meant for making a list of the files, for example in a database. The files of one directory come together, in the order of their names.

### Times from the paths: `time_pattern`

With a `time_pattern`, the paths give their times:

```ruby
store = TarStore::Store.new("images", depth: 2, time_pattern: "%Y/%m/%d/%H%M")
store.time_of("2021/11/30/2350.png")     # 2021-11-30 23:50:00 +0900 (in the local time zone)
store.latest                             # the last path in byte order, for example "2021/12/08/1530.png"
store.latest("2021/11")                  # the last path under a directory
store.names(from: Time.new(2021, 11, 1), to: Time.new(2021, 12, 1))   # in order of time
```

`time_of` returns nil for a path that does not match the pattern. `names` with `from:` or `to:` raises `ArgumentError` if the store has no `time_pattern`.

## Reading one tar: `TarStore.open`

```ruby
archive = TarStore.open("images/2021/10.tar")
archive.count                          # the number of members
archive.names(prefix: "10/01/")        # the names, read from the index only
archive.entries(prefix: "10/01/")      # the Entry of each name, read from the index only
archive.include?("10/01/0000.png")
archive.stat("10/01/0000.png")         # an Entry, or nil
archive.read("10/01/0000.png")         # the contents as a binary String
archive.open("10/01/0000.png") { |io| io.each_line { |line| print line } }
archive.each(prefix: "10/") { |entry, data| puts entry.name }   # in the order of the tar
archive.warnings
archive.close
```

- With a block, `TarStore.open` closes the archive when the block ends, and returns the value of the block.
- `TarStore.open` takes `index_dir:` and `scan:`.
- The index is looked for in two places: first beside the tar (`NAME.tar.idx`), then under the index directory. The index directory is `index_dir:` of the `tarstore.yml` of the store, else the `index_dir:` argument, else the environment variable `TARSTORE_INDEX_DIR`.
- An index fits the tar when it records the size and the time of the tar. An index with another size is not used. An index with the same size but another time is used only if some of its members agree with their headers in the tar. This happens when the tar was copied without its time. `archive.retimed?` is then true, and the header of every member is checked before the member is read.
- Without an index that fits, `TarStore.open` raises `TarStore::NoIndexError`. With `scan: true`, it reads the whole tar instead and keeps the index in memory only. `archive.scanned?` is then true. A tar without its end marker raises `TarStore::TruncatedError`, because members after the last one read may be missing. A tar with data after its end marker raises `TarStore::FormatError`.
- Reading never writes an index. To write one, use `tarstore index`, `TarStore::Index.rebuild`, `TarStore::Index.fill_hash` or `TarStore.pack`.
- `read` and `open` raise `TarStore::NotFound` for a name that is not in the tar.
- `Entry` is a struct of `name`, `offset`, `size`, `mtime` (in seconds since 1970) and `sha256`, the hash of the contents (nil if the index has none).
- `open` gives a `TarStore::EntryIO`. It has `read`, `gets`, `each_line`, `eof?`, `rewind`, `pos`, `size` and `close`. It reads the contents one piece at a time. Without a block, `open` returns the EntryIO.
- `warnings` tells what the tar holds that the index does not have, for example sparse files. If the index was read from a file, `warnings` reads the whole tar to find them, the first time it is called: for a large tar, this takes time.
- The contents are read with `File#pread`. Because of this, several threads can use one archive at the same time.

## Making, checking and unpacking a tar

### Making a tar: `TarStore.pack`

```ruby
result = TarStore.pack("images/2021/10")            # makes images/2021/10.tar
result.path          # the tar
result.files         # the number of files in it
result.links         # how many of these files are hard links to another one
result.bytes         # the total size of the contents
result.index_path    # the index
result.left          # what was not packed, each with name, path and why
result.skipped       # the names of result.left

TarStore.pack("images/2021/10", into: "/backup/10.tar", order: :name)
```

- `into:` is the tar to make. The default is the directory with `.tar` added.
- `order:` is `:inode` (the default, fast to read from a disk) or `:name`.
- `index_dir:` is where the index goes if it can not be written beside the tar.

`result.left` holds what `pack` does not put in a tar: symbolic links, special files, names that the store keeps for itself, files left by a tarstore run that stopped, and directories that can not be listed. Each one has `name`, `path` and `why` (the reason, as text).

When `pack` returns, the tar and its index both have their final names, and both are written to the disk (synced). A program that waits for new tars should wait for the tar, not for the index: the index gets its name first, and the tar right after it. See "How to know that a new tar is ready to use" in [02-store.md](02-store.md).

`pack` raises `TarStore::ExistsError` if the tar is already there. It raises `TarStore::PackError` (the parent class of `ExistsError`) for anything else that stops it. For example: the directory changed while it was being packed, a file could not be read, or the tar did not read back the same as the files. In all these cases, no `.tar` is made, and the directory is not changed. A wrong `order:`, or a tar inside the directory it packs, is an `ArgumentError`.

### Checking a tar: `TarStore.verify`

```ruby
result = TarStore.verify("images/2021/10.tar")
result.ok?               # true if there are no problems
result.problems          # the problems found, as text
result.notes             # things that are worth knowing but are not problems, as text
result.files             # the number of members
result.bytes             # their total size
result.unchecked         # the number of members that have no hash to compare with:
                         # their contents were not checked
result.filled            # 0 (see Index.fill_hash below)
```

`verify` writes nothing. It takes `index_dir:` too.

`TarStore::Index.fill_hash(tar)` does what `tarstore index --fill-hash` does: it verifies the tar, then records the hash of each member that has none, from what the tar holds now. It returns the same kind of result as `verify`, and `result.filled` is the number of hashes recorded. Nothing is written if the result is not `ok?`. It takes `index_dir:` too. See `index --fill-hash` in [01-commands.md](01-commands.md) for when to use it.

### Writing the members back as files: `TarStore.unpack`

```ruby
result = TarStore.unpack("images/2021/10.tar", into: "/tmp/out", prefix: "10/01/", dry_run: false)
result.ok?               # true if every member is now a file with the contents of the tar
result.path              # the tar
result.into              # the directory written into
result.written           # the number of files written (hard links included)
result.links             # how many of them were made as hard links
result.bytes             # their total size
result.same              # the number of files that were already there with the same contents
result.newer             # back in its own place: the number of files that were already there
                         # with the newer contents of D.tar.repack, which wins over this tar
result.differing         # the names of files that were already there with other contents
result.problems          # [name, why] of the members that were not written (also a sparse file,
                         # a name with a NUL byte, a hard link whose target is not in the tar)
result.notes             # what was passed over that is not a file (symbolic links, devices, fifos)
```

- `into:` is the directory to write into. It must already be there: make it first. The default is the directory that the tar is in, so that the files go back to the place they were packed from.
- `prefix:` writes only the members whose names start with it.
- A file that is already there is never written over.
- `newer` is counted only when the tar is unpacked back into its own place, that is, without `into:`. Only then does `unpack` look at a `D.tar.repack` beside it. With `into:`, even the directory that the tar is in, a file that already has the contents of `D.tar.repack` is counted in `differing`. With `store:` (below), each tar keeps its place in the store, so `newer` is counted there too.
- It also takes `index_dir:`, `scan:` (as `TarStore.open`) and `log:` (an IO that gets one line for each file).

To unpack every tar of a store, give `store:` instead of a tar:

```ruby
result = TarStore.unpack(store: "images", into: "/restore/images", dry_run: false)
result.ok?
result.events.each { |event|          # one event for each tar
  puts "#{event.action} #{event.path}" # action is :ok or :fail
  event.result                         # the result of that tar, as above, or nil
}
```

- `into:` is optional, and must already be there. Without it, the files go back into the store itself.
- `depth:` must agree with `tarstore.yml`. `prefix:` and `scan:` can not be given with `store:`. A tar without an index is not unpacked: its event is `:fail`.
- A tar and `store:` together, or `depth:` without `store:`, is an `ArgumentError`.

### Making an index again: `TarStore::Index.rebuild`

```ruby
rebuilt = TarStore::Index.rebuild("images/2021/10.tar", index_dir: nil)   # as tarstore index does
rebuilt.path             # the tar
rebuilt.index_path       # the index written, or nil
rebuilt.entries          # the members found in the tar
rebuilt.filled           # how many hashes were taken from the old index
rebuilt.warnings
rebuilt.refused          # why no index was written, or nil: the tar does not end as a tar
                         # should, or the old index lists members the tar does not hold
```

`rebuild` keeps the hash of each member whose name, place, size and time are the same in the old index. It does not write over an old index that it can not read, or one of a later version: it raises `TarStore::Error`, as the hashes in it would be lost. Move such an index away to make the index again. It works on one tar: to make the indexes of many tars, call it for each one, and rescue `TarStore::Error` if the others should still be made. `tarstore index` does this: it reports the tar as `NG` and goes on with the next one.

## Managing a store: seal, prune, repack, snapshot, status

See [02-store.md](02-store.md) for what these commands do, and [01-commands.md](01-commands.md) for `snapshot` and `remove-all-indexes`.

`seal`, `prune`, `repack` and `snapshot` return a result of the same shape:

- `events`: one event for each directory (or file), in the order the work was done. Each event has `path`, `action` and `detail`.
- `ok?`: true when no action is `:fail`.
- `count(action)`: the number of events with that action.
- `dry_run`: true if it was a dry run.

All four take `dry_run:` and `index_dir:`. A dry run writes nothing and only tells what would be done. `seal`, `prune` and `repack` also take `log:`, an IO that gets one line for each file removed or kept, and for each tar removed. `snapshot` tells each event to its block instead.

### Packing the directories that are no longer written: `TarStore.seal`

```ruby
result = TarStore.seal("images", dry_run: true, include_last: false, log: $stdout)
result.ok?
result.events.each { |event| puts "#{event.action} #{event.path}: #{event.detail}" }
# action: :seal, :prune (with remove_sealed), :skip, :fail
```

- A directory that already has its tar is left as it is: files that arrived late stay as files, and `repack` merges them.
- `include_last: true` also packs the last directory of each series (the last name in byte order; see "Packing closed directories" in [02-store.md](02-store.md) for series and `series_depth`).
- `order:` is the order of the files in each tar, as in `pack`: `:inode` (the default) or `:name`.
- `depth`, `series_depth`, `seal_after`, `remove_sealed` and `remove_after` are the same as in `tarstore.yml`. Given here, they are used instead of the file, except `depth`, which must agree with the file.
- Without `seal_after` (here or in the file), `seal` raises `ArgumentError`.
- With `remove_sealed`, the `:prune` events are those of `prune`, and the result has `removed` and `kept`, as the result of `prune` has.

### Removing the files that a tar holds: `TarStore.prune`

```ruby
result = TarStore.prune("images/2021/10", dry_run: true, log: $stdout)
result = TarStore.prune(store: "images", depth: 2, dry_run: true)   # depth: only with store:
result.ok?
result.removed           # the number of files removed (or that would be removed), in all
result.kept              # the number of files kept, in all
result.events.each { |event|
  event.removed          # for this directory
  event.bytes            # the total size of the files removed
  event.kept             # [path, why] of each file that was kept
}
# action: :prune, :skip (no file is left in the directory), :fail (detail says why;
#         also when some files could not be removed, which stay in kept)
```

`prune` first verifies the tars of each directory. A file is removed only if it has the same size and the same hash as the member that a reader would get instead. Some members may have no hash in the index. If such a member is found the same as its file, `prune` records its hash in the index before it removes any file. `prune` does not record any other hashes.

### Merging the tar and the late files of a directory: `TarStore.repack`

```ruby
result = TarStore.repack("images/2020/12", dry_run: true)
result = TarStore.repack(store: "images")
result.ok?
result.count(:repack)
# action: :repack, :skip, :fail
```

`repack` takes no `order:`. The new tar keeps the order of the old one: in each directory, the files from `D.tar` in their order there come first, then the files that were not in a tar, in the order of their inodes.

### Arguments of prune and repack

All the directories given to `prune` and `repack` are checked before work on any of them starts. These are an `ArgumentError`: no directory given, directories and `store:` both given, `depth:` without `store:`. These are a `TarStore::Error`:

- `prune`: a directory that is not there, or that is not at the tar level of its store.
- `repack`: a directory that is not in a store (no `tarstore.yml` above it), or that is not at the tar level of its store. A directory that has no tar is not an error: its event is `:skip`.

### Copying a store as tars: `TarStore.snapshot`

```ruby
result = TarStore.snapshot("images", "/mnt/usb/images", dry_run: true,
                           index_dir: nil) { |event|         # where the indexes of the source are
  puts "#{event.action} #{event.path}: #{event.detail}"      # each event, as it happens
}
result.ok?
result.finished          # true if the copy was finished
result.unread            # the number of :unread events
# action: :tar, :index, :copy, :same, :skip, :leave, :fail, :unread
```

`snapshot` also takes `depth:`, `order:`, `skip_unreadable:` and `unreadable_log:`. It raises `TarStore::RefusedError` for a destination it will not work on.

### The state of each directory: `Store#status`

```ruby
store.status.each { |status|   # a Store::DirectoryStatus for each directory at the tar level
  status.path
  status.loose        # the number of files that are not in a tar
  status.packed       # the number of members in its tars
  status.both         # files that are also in a tar, with the same size and time
  status.late         # files that are not in a tar, or have another size or time than the member
  status.tars         # the number of its tars that have an index
  status.unindexed    # the number of its tars without an index that fits
  status.hidden       # bytes that no reader gets: members of D.tar hidden by a D.tar.repack,
                      # and files under a name that is also a directory
  status.next         # the commands advised, for example ["repack", "prune"]
  status.left_over    # .tarstore-… files in the directory D, and beside its tars (left by a run that stopped)
  status.unreadable   # [index path, why] of its tars whose index is there but can not be read
  status.name_problem # why it can not get a tar (a name that is too long), when it has files and no tar; or nil
}
```

A `DirectoryStatus` also has `tar_bytes`, `retimed`, `repacking` (true if a `D.tar.repack` is there), `based` (true if `D.tar` is there) and `newest`. `status` raises `ArgumentError` if the store has no depth.

### Removing every index of a store: `TarStore.remove_all_indexes`

For one who stops using tarstore. **It removes at once: it does not ask.** The command `tarstore remove-all-indexes` asks first.

```ruby
plan = TarStore.remove_all_indexes("images", dry_run: true)   # removes nothing
plan.indexes        # the index files, beside the tars and in the index directory
plan.orphans        # those of them whose tar is not there
plan.work_files     # .tarstore-idx.… files left by a run that stopped
plan.owner_file     # .tarstore-store of the index_dir of tarstore.yml, or nil
plan.hashes         # the number of hashes in the indexes, which are lost with them
plan.repacking      # the number of directories with a D.tar.repack (a run of repack stopped)
plan.unlisted       # [path, why] of what could not be looked at

result = TarStore.remove_all_indexes("images", expect: plan.files)
result.directories  # directories of the index_dir left empty and removed
result.problems     # [path, why] of the files that could not be removed
result.ok?
```

It also takes `depth:` and `index_dir:`. It takes the lock of the store. With `expect:`, the files are found again under the lock; if they are not the same, nothing is removed (`TarStore::Error`). The tars, the files, `tarstore.yml`, `.tarstore.lock` and the `index_dir` itself stay.

## File locks

Some file systems have no file locks (for example, some NFS mounts). There, a run goes on without a lock. The library remembers each file that could not be locked, until you ask for the list:

```ruby
TarStore.take_lock_notes   # [[path, why], ...] since the last call; the list is then emptied
```

## Errors that the library raises

Wrong arguments raise `ArgumentError`. For example: an argument is missing or has the wrong type, or a `depth` or `index_dir` does not agree with `tarstore.yml`. Every problem with the files raises a `TarStore::Error` or a `SystemCallError`. A path that can not be looked at (for example, no permission, or an I/O error) is never treated as a path that is not there.

```
TarStore::Error
  FormatError         the file is not a tar that this library can read
    NewerIndexError   the index was made by a later tarstore; it is left as it is
  TruncatedError      the tar is cut short
  NotFound            there is no such name
  NoIndexError        the tar has no index that fits it (TarStore.open without scan: true)
  IndexMismatchError  the tar was copied without its time, and a member read through
                      its index does not have the header that the index records
  PackError           pack was stopped
    ExistsError       the tar is already there
    NothingReadError  with skip_unreadable, no file of the directory could be read
  RefusedError        snapshot will not work on that destination (nothing was written)
  ConfigError         tarstore.yml can not be understood; a setting that this version
                      does not know, for a command that writes; an index_dir of another store
```
