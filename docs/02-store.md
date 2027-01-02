# Stores: one directory tree, partly kept in tars

A store is a directory tree. New data is written there as plain files. A directory that is no longer written to is packed into a tar. Readers see one tree, whether a file is in a tar or not.

The first sections of this page tell how a store works and how to keep one. The last two ("The index file of a tar" and "How to know that a new tar is ready to use") are for programs that read a store or wait for new tars.

## The rule that names the tar of a directory

> **The tar of directory `D` is `D.tar`, beside `D`. The names in it are paths seen from the parent of `D`.**

```
images/                         the root of the store (packed at depth 2)
  tarstore.yml
  2021/12/08/1530.png           new data: files not in a tar, written by the collector
  2021/11.tar                   a closed month; holds 11/30/2350.png
  2021/11.tar.idx
  2021/10.tar
  2021/10/05/1200.png           a file that arrived after 10.tar was made: it is read before the tar
```

The program that collects the data (the collector) writes files into directories in the same way as before. Readers do not need a table from paths to times. Readers also do not need to know which directories became tars. The path `2021/11/30/2350.png` is the same whether the file is in a tar or not. `tarstore list PATH` and `tarstore cat PATH` read a file by this path.

A file is looked up in this order:

1. the file in the directory (not in a tar),
2. `D.tar`.

While `repack` works, there is also the tar `D.tar.repack`: the new tar, before it gets the name `D.tar`. It is looked up before `D.tar`. A `D.tar.repack` is left only when a run of `repack` stopped.

**A directory at the tar level** (the level given by `depth`) is a directory that is `depth` levels under the root (`2021/11` in the example). It is the unit that becomes one tar. Its tar and the files in it that are not in a tar are handled together. `seal` decides for each such directory whether it is closed, and packs it. `prune` checks each such directory, and removes nothing from it if anything is wrong. In a store without a `depth`, a directory at any level can be at the tar level. A reader of such a store looks for a file first among the files that are not in a tar, and then in the tars, from the tar of the deepest directory up: for `D/sub/x`, it looks in `D/sub.tar` before `D.tar`.

**A directory whose name is longer than 229 bytes** can not have a tar at the tar level: the working names of its tars would not fit in a file name. `pack` and `seal` refuse such a directory.

In a tree ordered by time (year/month, or place/year), such a directory is a month or a year. But tarstore never reads its name as a time. Times come only from the file system, when `seal` decides that a directory is closed, and from the optional setting `time_pattern`.

## A tar is read only through its index

Only a tar with an index that fits it is read. An index fits its tar when the size of the tar is the size that the index records (`#tar-size`). If the time of the tar (`#tar-mtime`) differs too, as after a copy that does not keep times, some tar headers are compared with the index first, and each file read is checked against its tar header (see "A tar was copied without its time" in [07-troubleshooting.md](07-troubleshooting.md)).

A tar without an index is shown as a plain file `D.tar`, not as a directory. For example, a tar copied in from another place has no index until `tarstore index` runs on it. So a listing shows which indexes are missing. `tarstore status` counts them. A reader that is already running (for example, the server) sees a new index within `listing_ttl` seconds (60 by default).

## A first way to set up a store

1. Write `tarstore.yml` with `remove_sealed: false`. Add a `#` comment at its top for a person who finds the store years later and does not know tarstore, for example:

   ```yaml
   # This directory is a store of tarstore, a Ruby gem (gem install tarstore).
   # The *.tar files are plain tar files. To get the files of a directory D back
   # without tarstore, go to the directory that holds D.tar and run:
   # tar xf D.tar --skip-old-files (bsdtar: -k). If there is a D.tar.repack too,
   # extract it first, in the same way: it is the new tar of a run of
   # "tarstore repack" that stopped, and holds newer files. Do not remove it.
   # Before you change anything, read docs/07-troubleshooting.md, "Before you try anything".
   depth: 2
   seal_after: 259200
   remove_sealed: false
   ```
2. For directories that already exist, run `tarstore pack` on them (`seal` skips files that were just copied in until `seal_after` seconds have passed). For the directories that come later, run `tarstore seal --dry-run ROOT`, then `tarstore seal ROOT`.
3. Run `tarstore status ROOT`. It shows, for each directory, how many files are not in a tar, in the tars, or both.
4. After the tars are backed up, run `tarstore prune --dry-run --store ROOT`. Read the output. Then run the same command without `--dry-run`.
5. Once a year, run `tarstore verify` on every tar.

## Settings of a store: `tarstore.yml`

Put `tarstore.yml` in the root directory of the store.

```yaml
depth: 2                  # which level of directories under the root becomes tars
series_depth: 0           # how many leading levels name a series (a camera, a product)
seal_after: 259200        # seconds without writes before a directory is packed
remove_sealed: false      # remove the files from the directory after packing
remove_after: 2592000     # ... this many seconds after the newest tar was made
time_pattern: "%Y/%m/%d/%H%M"   # optional: how a path gives its time (strptime)
time_skip: 0                    # optional: leading path components the pattern skips
time_zone: "+09:00"             # optional: the time zone of those times (default: local)
index_dir: /var/tarstore-index  # optional: where indexes go when they can not be beside the tar
```

- The file holds only `key: value` lines and `#` comments. It has no nesting, no lists and no values over several lines. tarstore reads it without a YAML library. Any language can read it by splitting each line at the first `:`.
- A value is the text after the `:`, without spaces at its ends. A `#` after a space starts a comment. A value may be put in `"` or `'`; then it ends at the next quote of the same kind, and a `#` inside it is part of the value. A quote can not be written inside a value of the same quotes. Put a value that holds `#` or `%` in quotes, as in the example.
- A key given twice, a value of the wrong form, or an indented line is an error. `series_depth` must be less than `depth`.
- A key that this version does not know (a misspelled key, or a setting of a later version) is ignored when the store is read: by `list`, `cat`, `unpack`, the server, the mount and the library. The commands that write (`pack` and `index` in the store, `seal`, `prune`, `repack`) and `status` stop with an error that names it.
- `index_dir` must be an absolute path. Every command, and the server, use it for the tars of this store. If `--index-dir` names a different directory, the command is refused. This keeps the indexes of one store in one place.
- An index in `index_dir` is named by the path of its tar under the root of the store. So it is still found when the store is reached through another path.
- An `index_dir` belongs to one store. The first command that writes there puts the real path of the root of the store in the file `DIR/.tarstore-store`. A command that would write or remove indexes there for a store at another place is refused, so a copy of a store with the same `tarstore.yml` does not write over the indexes of the first. Give the copy its own `index_dir`. If you moved the store, write its new real path in `DIR/.tarstore-store`. Reading is not refused.
- Reading works without the file. `seal` needs `depth` and `seal_after`. With `remove_sealed: true`, `seal` also needs `remove_after`. `status`, `prune --store`, `repack --store` and `unpack --store` need `depth`, in the file or given with `--depth`. `repack DIR` needs `depth` in the file.

## Packing closed directories: `tarstore seal ROOT`

`seal` packs the directories at the tar level that are no longer written to. It is meant to run once a day from cron.

`seal` packs a directory `D` when all of these are true:

- There is no `D.tar` yet. (If there is a `D.tar.repack` but no `D.tar`, `seal` reports a failure for `D`, and `pack` refuses it: run `repack`.)
- `D` is not the last directory of its series, in byte order of the names. For example, `2021/12` comes after `2021/11`. The last directory is taken as still being written, however old it is. `--include-last` packs it too. Use it for trees that no longer grow.
  - Name the directories so that byte order is the order of time: years with four digits, months and days with two (`01` to `12`). With `1` to `12`, the last name in byte order is `9`, so `10`, `11` and `12` are packed as soon as nothing was written to them for `seal_after` seconds, even while they are still in use.
  - When a series ends (for example, a camera is taken away), its last directory is never packed by `seal`. Pack it with `tarstore pack`, or run `seal --include-last` once.
- `D` holds at least one file.
- Nothing in `D` was written for `seal_after` seconds. tarstore takes the newest of these times: the mtime and the ctime of each file, and the mtime of each directory.
  - The change time (ctime) is counted because a copy sets it even when it keeps the old modification time (`cp -p`, `rsync -t`). So a tree that was just copied in is skipped for `seal_after` seconds. To pack such a tree at once, use `tarstore pack`.

`series_depth` says how many leading levels name a series. For example, the cameras are at the first level: `camera-a/2020`, `camera-a/2021`, `camera-b/2021`. With `series_depth: 1` and `depth: 2`, the last year of each camera stays open.

More points:

- `seal` packs a directory in the same way as `tarstore pack`. It only reads the files. The tar gets its name only after it was read back and compared with the files.
- If one directory fails, `seal` still works on the others. The exit status is 1 if any directory failed.
- `seal` takes the lock of the store (see "Only one command writes at a time: the lock" below).
- `--dry-run` shows what would be done, and writes nothing.

### Files that arrive after the directory was packed

A file written into `D` after `D.tar` was made is not in a tar. It is called a late file. Readers still read it, because files that are not in a tar are looked up first. A file also counts as late when the tar holds the same name with different contents: so a file of a packed directory is replaced by writing the new file into `D`.

`seal` leaves late files as they are. `tarstore status` counts them in its `late` column. tarstore never rewrites an existing tar and never appends to it: `tarstore repack` merges `D.tar` and the late files into a new `D.tar` when you run it (see "Merging late files into the tar" below).

**Do not remove a `D.tar.repack`.** `repack` writes its new tar under this name while it works. When a run of `repack` stopped, that tar may be the only one that holds the files. Do not remove it as a working file: run `tarstore repack` again.

**If you remove a file by hand, readers see the version in the tar**, if the tar holds that name. This is because a file that is not in a tar is only looked up first. To remove contents completely, make the directory again (see "Removing data from a packed directory" below).

### Removing the original files automatically after sealing

With `remove_sealed: true`, each run of `seal` prunes the directories whose tar is at least `remove_after` seconds old. This time is for a backup to copy the tar. The checks are the same as for `tarstore prune`. Without `remove_sealed: true`, nothing is removed until you run `tarstore prune`.

With this setting, a `seal` that cron runs removes files, and nobody looks at the result first. Before you turn it on:

1. Run `seal` for some time with `remove_sealed: false`, and `tarstore prune --dry-run --store ROOT` by hand, to see what would be removed.
2. Make sure that your backup copies the tars, and that it runs more often than `remove_after`. tarstore does not check this. Give `remove_after` several times the time between two backups, so that a backup that fails once is not a loss.
3. Look at the output of `seal` (mail from cron, or a log). An `NG` line, or a `prune` line of a directory that ends with "kept N" (without `-q`, a line for each file kept tells why, such as "content differs from the tar"), needs a person.

## Removing files that a tar holds: `tarstore prune`

```bash
tarstore prune --dry-run --store images
```

```bash
tarstore prune --dry-run images/2021/10
```

`prune` removes the files in a directory that a tar of that directory holds. It is the only command that removes your files. After it, the files are read from the tar, by the same paths.

In short: `prune` first verifies all tars of the directory, and removes nothing from it if one of them is damaged or has no index. Then it removes a file only if its size and hash are equal to those of the file that a reader would get from the tars. A file that differs, or that no tar holds, stays. Directories that become empty are removed.

The full rules and the options are in "prune" in [01-commands.md](01-commands.md#prune-remove-the-files-that-a-tar-already-holds). What `prune` protects against, and what it does not (for example, a program that is still writing to a file), is in [03-safety.md](03-safety.md).

## Merging late files into the tar: `tarstore repack`

When files came into a directory after it was packed, merge them into its tar, so that the directory is one `D.tar` again:

```bash
tarstore repack images/2020/12
```

The new tar holds what readers see. Older contents that a late file replaced are not kept, and can not be restored: make a backup of the tars first. `tarstore status` advises `repack` for directories that have late files. `repack` never runs by itself, and it does not remove files from the directory. How it works, step by step, is in "repack" in [01-commands.md](01-commands.md#repack-merge-the-tar-and-the-late-files-of-a-directory-into-one-new-dtar). After it:

1. Back up the new tar. If a backup was made while `repack` worked, it may hold a `12.tar.repack` that is now gone from the store: back up with `rsync --delete`, or that tar hides the contents of the new `12.tar` in the backup.
2. Run `tarstore prune images/2020/12`. It removes the files that the new tar holds.

`tarstore repack --store images` works on every directory that needs it.

## Only one command writes at a time: the lock

Only one command at a time writes in a store. The commands that write take a lock at the root of the store:

| Takes the lock | Takes no lock |
|---|---|
| `seal`, `prune`, `repack`, `pack` (when the tar goes into a store), `index`, `index --fill-hash`, `remove-all-indexes` (when there is a `tarstore.yml`); `snapshot` takes the lock of the place it writes to | reading (`list`, `cat`, the server, the mount), `status`, `verify`, every command with `--dry-run`, and `unpack`: it only adds files and never writes over one, as a program that adds files does |

If the lock is taken, the command stops at once with the message "another tarstore command is writing in ...". It does not wait. Nothing is lost: a `seal` run by cron that stops on the lock leaves the work for its next run. Reading, `--dry-run`, and `verify` take no lock.

The lock is the empty file `.tarstore.lock` at the root, made by the first command that takes it. It stays there after the command ends, and that is normal: the store is locked only while a command holds the lock on this file, not because the file is there. Leave the file in place. If the users who write in the store may not write in its root, make the file once, as a user who may, and let every user read it: a command then locks it without writing it.

## Reading while seal, prune and repack run

**You do not need to stop the server, the mount or other readers** while `seal`, `prune`, `repack` or `tarstore index` run. A reader gets the same files with the same contents at every moment:

- A tar is used only after its index and the tar itself have their names. `repack` writes the new tar first as `D.tar.repack`, which is looked up before `D.tar`, so a reader finds every file in it before `D.tar` is removed.
- When a file or a tar is gone while a reader reads it (moved into a tar by `prune`, or merged by `repack`), the reader looks for the same content (the same size and time) again in the tars, and reads it from there. It gives no error. The server's `ETag` and `Last-Modified` come from the same size and time, so they do not change either.
- A tar or an index that is already open stays readable until the reader closes it, also after its name was removed.

This is tested: each command is killed right after every step that writes, names or removes a file, and a reader then sees the same files and contents (see [03-safety.md](03-safety.md)).

Two things to know:

- A reader sees new tars and new files after some time: within `listing_ttl` seconds (60 by default) for the server and the Ruby API, and within twice `--cache` seconds for the mount (see [06-mount.md](06-mount.md)). Until then it reads the same contents from the old places.
- **The disk space of a tar that `repack` removed comes back only when every reader has closed it.** The server and the mount keep up to `cache_size` tars open. They close a removed tar when they next look for a tar of that name, or when they need room for other tars. So for some time after `repack`, the disk holds both the new tar and the old one. To get the space back at once, restart the server or the mount after `repack`, or stop them while it runs.

## Getting the files back out of the tars

`tarstore unpack D.tar` writes the files back where they were. Plain `tar xf`, run in the directory that holds `D.tar`, does the same. If a run of `repack` that stopped left a `D.tar.repack`, unpack it first, then `D.tar`. `unpack` refuses to write older contents from `D.tar` under a name that `D.tar.repack` holds. With `tar xf`, use `--skip-old-files` (see the README).

Files written back in their place are again files that the tar also holds. A later `prune`, or a `seal` with `remove_sealed: true` run by cron, removes them again. If you write them back to stop using tarstore, stop such runs first, and remove the tars only after you checked the files.

## Removing data from a packed directory

tarstore does not change a packed directory in normal work. To remove data:

- **A whole directory** (for example, a month that is older than you keep data): remove `D.tar`, its index (also in the index directory, if you use one), its par2 files, if any, and the directory `D/`. If a `D.tar.repack` is there, run `repack` first. Do this at a time when `seal` does not run.
- **One file in a tar**: there is no command for this yet. Unpack the tar. Remove the file. Remove the tar and its index as above. Then pack the directory again.

Removing a file that is not in a tar is not enough when a tar holds the same name (see "Files that arrive after the directory was packed"). Backups and snapshots made in other places still keep what you removed, unless rsync runs with `--delete`.

## Names that are not part of a store

The store keeps some names for itself. tarstore never lists, reads or serves these names through a store, in a tar or not. The same is true for everything under a directory with such a name. Upper and lower case letters (A to Z) count as the same: `TARSTORE.YML` and `D.TAR` are kept too.

- **At every level:** names that start with `.tarstore-` (the files tarstore works with, such as a tar being written), `tarstore.yml`, `.tarstore.lock` and `.tarstore.snapshot`.
- A directory in the store that has a `tarstore.yml` of its own is a store of its own. Readers show its files as they show any directory, but `status`, `seal`, `prune`, `repack` and `unpack --store` of the outer store do not go into it: they name it, and the exit status is 1. Run them on the inner store itself.
- **The tar files** `*.tar`, `*.tar.idx` and `*.tar.list`, the tar that `repack` writes while it works (`*.tar.repack`, with its `*.tar.repack.idx`), and the recovery files of par2 (`*.tar.par2`, `*.tar.volN+N.par2`; see [08-par2.md](08-par2.md)), in a store with a `depth`, only at the tar level. (The tar of a directory `D` at that level is `D.tar`.) At any other level they are plain files with no meaning to the store. They are listed, read, served and packed like any other file. So a store can hold data that is itself made of tar files. In a store without a `depth`, every level is the tar level, so these names are kept at every level.

A tar without an index at the tar level is shown as one file (see "A tar is read only through its index"). Symbolic links are not followed, unless the store is opened with `follow_links: true` for reading (see [05-server.md](05-server.md)).

A file with a kept name in a directory that is being packed is left out of the tar and stays where it is. For example, `.tarstore-notes`, or an old `backup.tar` among the images in a store without a `depth`. `prune` does not remove it. Move or rename it if it is part of the data.

`pack` learns the `depth` from the nearest `tarstore.yml` above the directory. `unpack` does the same. `unpack` writes tar files back only when the files go back to their own place. `seal` and `prune` also use only the `depth` written in `tarstore.yml`, so that all commands agree. If the depth is given only with `--depth`, tar files are kept out at every level.

If you change the `depth` of a store, first check the `.tar` files at the new level. They become tars of the store (or, without an index, single files). They are no longer plain files.

## The index file of a tar

`D.tar.idx` is a text file. It has header lines, then the table of directories, then a line that gives the number of members, then one line for each member. In the example below, `→` stands for a tab.

```
#tarstore-index 2
#tar-size 10240
#tar-mtime 1767225600
#directory-bytes 67
#directories 5
→img→28→161
→x→189→33
img/→2014→28→82
img/→2015→110→41
x/→y→189→33
#entries 6
a.txt→512→1000→1767225600→-
img/2014/01.grib2→2048→1000→1767225600→-
img/2014/02.grib2→3584→1000→1767225600→-
img/2015/01.grib2→5120→1000→1767225600→-
img/readme.txt→6656→1000→1767225600→-
x/y/z.txt→8192→1000→1767225600→-
```

- A member line has five fields, separated by tabs: the name, the **offset of the content**, the size, the mtime in seconds since 1970, and the hash of the contents. tarstore uses sha256 as the hash of a file: 64 lower-case hex digits. The offset is not the offset of the header: long names and pax headers come before the content. `-` means that the index has no hash for the member. `prune` records it when the file agrees with the tar, and `tarstore index --fill-hash` records it from the tar alone.
- The table of directories has one line for each directory that holds a member, at any depth. `img/` is in the table, and so is `x/`, which holds only the directory `y`. A line has four fields, separated by tabs: the directory above it (empty at the top, otherwise ending with `/`), the name, the start, and the number of bytes. The start and the number of bytes give the member lines under the directory, at all depths. The start is counted from the first member line, which is at 0.
- `#directory-bytes` is the size in bytes of the lines of the table (without the `#directories` and `#entries` lines). A reader can go from the header to the `#entries` line without reading the table.
- The header lines are `#KEY VALUE`. `#tarstore-index` comes first and `#directories` last, and they all fit in the first 4096 bytes. The values of the keys above are numbers. A reader skips a key that it does not know, whatever its value, and the fields after the known ones in a line of the table or a member line. So a later tarstore can add keys and fields without making older ones refuse the index. The version changes only when an older tarstore could not read the index right. An index of a later version is reported and left as it is: `tarstore index` does not write over it.
- The lines of the table are sorted by the directory above, then by the name, as bytes before escaping. So the directories right under one directory come one after another.
- A listing of one directory reads the lines of its subdirectories from the table, and only the member lines that lie between the ranges of the subdirectories. For `img/` in the example, these are the 38 bytes at 151: the line of `img/readme.txt`. So a directory with many subdirectories is listed without reading the members under them.
- In a name, a tab is written `\t`, a newline `\n`, and a backslash `\\`. A name can be any bytes, not always UTF-8. Read the file as bytes.
- The lines are sorted by the **bytes of the name before escaping**. Lookups use binary search on the file, so the order matters. Do not sort an index by hand. `sort` compares whole escaped lines. Even `LC_ALL=C sort` puts a name with control characters or escaped characters in the wrong place. For example, take the names `a` and `a` followed by the byte `\x01`: the tab after `a` sorts after `\x01`, so `a` comes second. Make the index again with `tarstore index`. `tarstore verify` reports an index that is out of order, and a table of directories that does not agree with the member lines.

The offset and the size are byte positions in an uncompressed tar. So each member is one byte range of the tar file. Any tool that can read a byte range can read one file. For example, `dd` can, and so can an HTTP `Range` request to a tar and its index on a plain web server.

## How to know that a new tar is ready to use

A tar made by tarstore (`pack`, `seal`, `repack`, `snapshot`) is ready to use **when the tar appears under its final name**. Its index gets its name first, and the tar right after it. So when the tar is there, it was read back and checked, its index is there, and both files are complete on the disk. Work that must start on each new tar can wait for the tar:

- Wait for `D.tar`. Do not wait for `D.tar.idx`: an index without its tar is read by no one, and if the tar can not be named, the index is removed again.
- The tar is written under a temporary name that starts with `.tarstore-`, and gets its final name by a hard link (with inotify, `IN_CREATE`) or, where there are no hard links, by a rename (`IN_MOVED_TO`). Watch for the final name only.
- tarstore writes the index beside the tar if it can. If it can not, and an index directory is set (`index_dir`), the index is written there as `DIR/<path of the tar under the root of the store>.idx` (for example `DIR/2021/10.tar.idx`).
- The same name can appear again. `tarstore index` writes the index of the same tar again. `prune` does too, when it records hashes. `repack` makes a new `D.tar` with different contents. `repack` first writes the new tar as `D.tar.repack` with its index. Later it gives this tar the name `D.tar`, and removes the name `D.tar.repack` and its index. Make your work safe to run twice on the same tar, or tell tars apart by their inode, size and time.
- When there is no place to write the index, no tar is made: `pack` says `NG` with `no place to write the index`, and its exit status is 1. A tar that is not finished is never shown, and a tar is never there without its index. If a run was killed right after naming the index, the index stays without its tar; the next `pack` or `repack` of that directory removes it.
- Inside one pipeline, you do not need to watch. `pack`, `seal`, `repack` and `snapshot` print the line for a tar only after the tar and its index both have their names and are written to disk. `TarStore.pack` returns at the same point, and `TarStore.snapshot` gives its `:tar` event at the same point.
- A copy made by `snapshot` is complete when its file `.tarstore.snapshot` is gone. Before that, each tar in the copy is ready as described above.
