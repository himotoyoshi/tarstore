# The tarstore command

Each command, what it does, and what it changes on the disk:

| Command | What it does | What it changes |
|---|---|---|
| **The usual use** | | |
| [`pack`](#pack-make-a-tar-of-a-directory) | makes a tar of a directory, and its index | adds a tar and an index; the files are not changed |
| [`verify`](#verify-check-a-tar-its-index-and-its-contents) | checks a tar, its index and its contents | nothing |
| [`prune`](#prune-remove-the-files-that-a-tar-already-holds) | removes the files that a tar already holds | **removes files** (the only command that does); may record hashes in an index |
| [`list`](#list-cat-list-the-files-and-write-one-file-to-standard-output), [`cat`](#list-cat-list-the-files-and-write-one-file-to-standard-output) | list the files, and write one file to standard output | nothing |
| **A store that new files keep coming into** | | |
| [`status`](#status-show-the-state-of-each-directory-of-a-store) | shows the state of each directory, and what to run next | nothing |
| [`seal`](#seal-pack-the-directories-that-are-no-longer-written-to) | packs the directories that are no longer written to | adds tars and indexes; removes files only with `remove_sealed: true` |
| [`repack`](#repack-merge-the-tar-and-the-late-files-of-a-directory-into-one-new-dtar) | merges the tar and the late files of a directory into one new `D.tar` | **removes the old `D.tar`**; older contents that no reader sees are lost |
| **Other ways to read, and to get the files out** | | |
| [`unpack`](#unpack-write-the-members-of-a-tar-back-as-files) | writes the members of a tar back as files | adds files; never writes over one |
| [`snapshot`](#snapshot-make-a-store-of-tars-in-another-place-from-a-store-or-from-plain-files) | makes a store of tars in another place | writes only in the other place |
| [`mount`](#mount-show-a-store-as-a-read-only-directory-linux) | shows a store as a read-only directory (Linux) | nothing |
| **Repair, and stopping the use of tarstore** | | |
| [`index`](#index-make-the-index-of-a-tar-again) | makes the index of a tar again | writes an index; with `--fill-hash`, records hashes from the tar as it is now |
| [`remove-all-indexes`](#remove-all-indexes-stop-using-tarstore-and-keep-the-tars) | removes every index of a store, and keeps the tars | **removes the indexes**; their hashes are lost |

The sections below are in this order. [Exit status](#exit-status), [What the commands print](#what-the-commands-print) and [Where indexes are written](#where-indexes-are-written) are at the end of the page: they are the same for all commands.

```
tarstore pack   DIR... [-o TAR] [--order inode|name] [--skip-existing] [-q]
tarstore verify TAR...
tarstore prune  DIR... [-n] [-q]
tarstore prune  --store ROOT [-n] [-q] [--depth N]
tarstore list   [-l] [-0] PATH [--depth N]
tarstore list   [-l] [-0] TAR [PREFIX]
tarstore cat    PATH [--depth N]
tarstore cat    TAR NAME

tarstore status ROOT [--depth N]
tarstore seal   ROOT [-n] [-q] [--include-last] [--depth N] [--order inode|name]
tarstore repack DIR... [-n] [-q]
tarstore repack --store ROOT [-n] [-q] [--depth N]

tarstore unpack TAR [PREFIX] [-C DIR] [-n] [-q]
tarstore unpack --store ROOT [-C DIR] [-n] [-q] [--depth N]
tarstore snapshot SOURCE DEST [-n] [-q] [--depth N] [--order inode|name]
                  [--skip-unreadable [--unreadable-log FILE]]
tarstore mount  ROOT DIR [--user NAME] [--allow-other] [--cache SECONDS] [--umask MASK]
                [--threads N] [--depth N]

tarstore index  [--fill-hash] TAR...
tarstore remove-all-indexes ROOT [-n] [-q] [--yes] [--depth N]
```

Every command also takes `--index-dir DIR` (see [Where indexes are written](#where-indexes-are-written)), `-h` (`--help`, which shows the options of all commands, whatever command is given) and `--version`. If you give an option that a command does not take, tarstore does not ignore it: it is a usage error. The page [03-safety.md](03-safety.md) tells what each command does to protect your data, and what it does not do.

Words that this page uses: `D` is a directory that becomes a tar, and `D.tar` is its tar. A late file is a file that came into `D` after `D.tar` was made, or that replaces a file in `D.tar`. `D.tar.repack` is the new tar that `repack` writes while it works, and that is read before `D.tar`: one is left only when a run of `repack` stopped. The tar level of a store is the level of the directories that become tars, given by `depth` in `tarstore.yml` or by `--depth N`. The page [02-store.md](02-store.md) explains them.

## The example tree

The examples below were run on this tree:

```
images/
  tarstore.yml
  2021/10/01/0000.png
  2021/11/30/2350.png
  2021/12/08/1530.png
```

## pack: make a tar of a directory

```
$ tarstore pack images/2021/10
ok     /data/images/2021/10.tar: 1 file, 26 bytes
1 ok, 0 skip, 0 NG
```

For a directory `D`, `pack` makes `D.tar` and `D.tar.idx` beside it. The names in the tar are paths seen from the parent of `D` (`10/01/0000.png`).

- **The source directory is never changed.** Only `prune` removes files.
- In a store, the tar must be at the tar level of the store (`depth` in `tarstore.yml`): `pack` refuses a directory at another level ("would be at level N of the store"). A tar made outside the store (`-o`) can be of any directory in it.
- `pack` refuses a directory when a `D.tar.repack` is beside it ("a run of tarstore repack stopped"): run `tarstore repack` on the directory first.
- `pack` does not check that a directory is closed: it packs what is there. Stop the programs that write to the directory first. `pack` has no `--dry-run`.
- While the tar is written, its name is `.tarstore-part-D.tar`. Then tarstore reads it back and compares every member with its file by its hash (sha256). Only after this does the index get the name `D.tar.idx`, and then the tar the name `D.tar`. If there is no place to write the index, no tar is made. If a step fails (for example, the disk is full, or a file changed while it was packed), `.tarstore-part-D.tar` is removed at once, so that the disk gets its space back. If the run is killed, the working files stay, and the next run starts again from the beginning.
- If a source file changes while the directory is packed, no tar is made.
- The tar is read-only (0444). It is never overwritten, and nothing is added to it.
- Symbolic links and special files are not put into the tar.
- Files and directories with names that the store keeps for itself are not put into the tar either (`.tarstore-*`, `tarstore.yml`, ..., and `*.tar` unless the directory is in a store with a `depth`; see [02-store.md](02-store.md)). They stay in the directory, and `prune` does not remove them.

| Option | Meaning |
|---|---|
| `-o TAR`, `--output TAR` | the tar to make (with one directory only). In a store, it must be the tar of the directory, `D.tar` |
| `--order inode` | the default: in each directory, files go in inode order (fast to read from disk) |
| `--order name` | files go in name order |
| `--skip-existing` | a directory whose tar is already there is skipped, not an error; a tar there without an index is still an error (see below) |
| `-q`, `--quiet` | no line for a directory that was skipped |

Each thing that is left out of the tar (a symbolic link, a special file, a name the store keeps for itself) is reported on standard error.

A directory whose name is longer than 229 bytes is not packed. This is the name of the directory itself, not its path, counted in bytes (in UTF-8, a Japanese character takes 3 bytes): the working names of its tars (`.tarstore-part-D.tar.repack`) would not fit in the 255 bytes of a file name.

Without `--skip-existing`, a tar that already exists is an error (exit status 1). A tar that already exists but has no index is an error also with `--skip-existing`, as the store does not read it (a tar made by another tool, or one whose index was moved away; `tarstore index` makes one). Use this option when you pack many directories and run the command again after it was stopped:

```
$ tarstore pack images/2021/10
NG     images/2021/10: already exists: /data/images/2021/10.tar
0 ok, 0 skip, 1 NG
$ tarstore pack --skip-existing images/2021/10
skip   images/2021/10: already exists: /data/images/2021/10.tar
0 ok, 1 skip, 0 NG
```

```bash
find /data/cam -mindepth 2 -maxdepth 2 -type d -print0 | xargs -0 -n 1 -P 2 tarstore pack --skip-existing
```

## verify: check a tar, its index and its contents

```
$ tarstore verify images/2021/10.tar
ok     images/2021/10.tar: 1 member, 26 bytes
1 ok, 0 NG
```

`verify` checks these things. If any of them is wrong, the exit status is 1. A tar that fails gets an `NG` line, and under it one line for each problem.

1. The tar can be read from start to end (the checksums are right, the tar is not cut short, and the end marker is there).
2. The index agrees with what was found in the tar.
3. The contents agree with the hashes in the index.
4. If there is a `NAME.tar.list` (the output of `tar tvf`), the number of files and the total size agree with it.

Some members have no hash to compare with: the tar has no index, or the line of the member has `-`. This is not a problem, but the contents of these members are not checked. The `ok` line then ends with "contents of N not checked (no hash)", and a note on standard error tells why.

`verify` writes nothing. To record the missing hashes, see `tarstore index --fill-hash` in the section of `index`.

An index can record another time for the tar, because the tar was copied without its time. This is a note, not a problem: every member is compared all the same. `tarstore index` writes the index again with the time of the tar, and keeps its hashes. To give the tar back its old time instead, see [07-troubleshooting.md](07-troubleshooting.md).

## prune: remove the files that a tar already holds

```
$ tarstore prune -n images/2021/10
would remove /data/images/2021/10/01/0000.png
prune  /data/images/2021/10: would remove 1 file (26 bytes), kept 0
dry run: 1 prune, 0 skip, 0 NG; would remove 1 file, kept 0
```

**This is the only command that removes your files.** Name the directories, or give `--store ROOT` for every packed directory of a store. `--depth` goes only with `--store`. A named directory does not have to be in a store, and needs no `tarstore.yml`: it only needs `D.tar` beside it. This is for trees that were packed one directory at a time. If the directory is inside a store with a `depth`, it must be at the tar level.

- The tars are verified first. If one of them is damaged, nothing is removed.
- If a tar of the directory has no index that fits it, the directory is reported as `NG` (exit status 1), and nothing is removed. Run `tarstore index` on the tar first.
- A file is removed only if its size and hash are the same as those of the file that a reader would get from the tars in its place. The hash is the one computed from the bytes of the tar during the verification, not the one in an index. These files stay: files that are different, files that no tar holds, symbolic links (they are not followed either), and files with names that the store keeps for itself.
- All names of a hard-linked file are removed in the same run.
- A file that the system does not let `prune` remove (no permission, for example) stays too. Its directory is then reported as `NG` (exit status 1), after the other files were removed.
- Some lines of the index may have no hash (`-`). When the file of such a member is found to be the same, `prune` records its hash in the index before it removes any file. This is the safe way to record hashes: each one agrees with the original file. It prints a line for this. With `-n`, nothing is saved.
- In a store without a `depth`, a file that a tar of a deeper directory may give (`D/sub.tar` for `D/sub/x`) stays: a reader looks in that tar first.
- Directories that become empty are also removed. A named directory that is already gone, with its `D.tar` still there (as after a run that was killed right after it removed the directory), is skipped: nothing is left to remove.
- Run it with `--dry-run` first (with `-q`, only the lines of the directories are printed).

What `prune` protects against, and what it does not (for example, a program that is still writing to a file), is in [03-safety.md](03-safety.md).

| Option | Meaning |
|---|---|
| `-n`, `--dry-run` | only tell what would be done; nothing is removed or written |
| `-q`, `--quiet` | no line for each file removed or kept |
| `--store ROOT` | every packed directory of the store |
| `--depth N` | with `--store`: the tar level |

## list, cat: list the files, and write one file to standard output

When you give a path, `list` and `cat` show the files in the same way as the store shows them. A file can be in a tar or not. Its path is the same as before its directory was packed.

```
$ tarstore list -l images/2021/10
          26 2021-12-08 14:41:22 images/2021/10/01/0000.png
$ tarstore cat images/2021/10/01/0000.png > 0000.png
```

`list PATH` lists every file under the path, one line for each file. Each file is shown by the path that `cat PATH` takes. In a name, the control characters are written as `\n`, `\t`, `\r` or `\xNN` (for example, a newline in a name is shown as `\n`), so that every name takes one line. Other bytes, a backslash too, are shown as they are, so a name shown as `a\nb` may hold a newline or a backslash. These lines are for people to read.

**For a program that reads the names (a script, `xargs`, a loop in the shell), give `-0`.** Each name is then written as it is, and ends with a NUL byte, not with the end of a line: `tarstore list -0 PATH | xargs -0 ...`. Without `-0`, a name with a newline or a backslash in it can be read wrongly.

If a file was added after the tar was made, `list` shows that file and not the one in the tar. A reader of the store gets the same file. A directory that can not be listed is named on standard error, and the exit status is 1.

The store is the one of the nearest `tarstore.yml` at the path or above it. Its `depth` is used. If it has no `depth`, give one with `--depth N`. If there is no `tarstore.yml`, a directory `D` with a `D.tar` beside it is taken as packed, as `pack` and `prune` do.

When you give a tar, `list` and `cat` look only in that one tar. The member names start with the name of the directory:

```
$ tarstore list images/2021/10.tar 10/01/
10/01/0000.png
$ tarstore cat images/2021/10.tar 10/01/0000.png > 0000.png
```

| Option | Meaning |
|---|---|
| `-l`, `--long` | `list`: show the size and the time of each file |
| `-0`, `--null` | `list`: write each name as it is, and end it with a NUL byte, not with the end of a line |
| `--depth N` | with a path, not with a tar: the tar level, if `tarstore.yml` has no `depth` |

`list` of a tar reads only the index. If the tar has no index that fits it, `list`, `cat` and `unpack` still work on the tar. They read the whole tar and keep what they find in memory. For a large tar of many members, this takes time, and memory for each member, at each run. They write nothing, and they print a note on standard error:

```
tarstore: images/2021/11.tar has no index: make one with tarstore index; reading the whole tar
```

A tar without an index must end as a tar should, with its end marker. If the end marker is missing, the tar may be cut short, and files after the last one read may be missing. Then `list`, `cat` and `unpack` stop with an error, and the exit status is 1. `tarstore index` refuses such a tar too.

## status: show the state of each directory of a store

```
$ tarstore status images
directory     loose    packed      both      late  tars      tar bytes no index   hidden bytes  next
2021/10           1         1         1         0     1          10240        0              0  prune
2021/11           1         0         0         0     0              0        1              0  index
2021/12           1         0         0         0     0              0        0              0
next: index (1 directory), prune (1 directory)
tarstore: 1 tar has no index and is not read: tarstore index makes the index of a tar
```

A tar whose index file is there but can not be read (no permission, or a damaged head) is counted under `no index` too, as it is not read. But `index` is not advised for it, because `tarstore index` does not write over an index it can not read. `status` prints a line for it instead: "INDEX: index can not be read (why): the tar is not read; see tarstore verify".

| Column | Meaning |
|---|---|
| `loose` | files in the directory itself, not in a tar (also those that a tar holds too) |
| `packed` | files in the tars |
| `both` | loose files that are also in a tar, with the same size and time |
| `late` | loose files that the tars do not hold, or hold with another size or time (0 while the directory has no tar) |
| `tars` | number of tars that are read (they have an index) |
| `tar bytes` | total size of these tars |
| `no index` | tars without an index that fits them; they are not read until `tarstore index` makes one |

`status` compares only names, sizes and times. It does not read contents. `prune` compares the hashes before it removes a file.

A directory of the store that can not be listed (for example, this user may not read it), at any level, is named on standard error with "can not be listed", and the exit status is 1: what is in it is not counted.

`list`, `seal`, `prune`, `repack` and `unpack --store` also name it (`seal`, `prune`, `repack` and `unpack --store` with an `NG` line). So does a directory that has a `tarstore.yml` of its own: it is a store of its own, and is not looked into.

A setting in `tarstore.yml` that this version does not know stops `status` too, as it advises the commands that write.

Some tars have an index that records another time, because they were copied without their time. These tars are read, and their number is printed on standard error. `tarstore index` gives their indexes the new time.

`status` also looks for working files of tarstore in the directories at the tar level (`.tarstore-prune.…`, `.tarstore-unpack.…`), and beside their tars (`.tarstore-part-D.tar`, `.tarstore-idx.….D.tar.idx`). A working name ends with the name it is for. It prints one line on standard error for each one. Such a file was left by a run that stopped, unless a run is still going on.

It also prints a line for an index beside the tars whose tar is not there: "an index without its tar (the tar was removed or renamed?)". The files of that tar are read by no one; see "Files are missing or old, but nothing looks wrong" in [07-troubleshooting.md](07-troubleshooting.md).

`prune` also reports them, even with `-q`. See "Leftover working files" in [03-safety.md](03-safety.md#leftover-working-files) for what to do with them.

Two more columns help you decide what to run next. `status` does not run any command itself.

| Column | Meaning |
|---|---|
| `hidden bytes` | what no reader gets: members of `D.tar` hidden by a `D.tar.repack` (not 0 only after a `repack` that stopped), and files, in a tar or not, under a name that is also a directory |
| `next` | the commands advised, in the order to run them: `index`, `seal`, `repack`, `prune` |

`hidden bytes` and the words "hidden members left out" in the lines of `repack` and `snapshot` count different things. `hidden bytes` counts bytes, and it does not count a member of a tar that a file not in a tar replaces: that file is counted as late. "Hidden members left out" counts members, and it counts every member whose content is not in the new tar, also a member that a late file replaces.

`seal` is advised by the same rules that `seal` uses: the directory has no tar and has files, it is not the last directory of its series, nothing in it was written in the last `seal_after` seconds, and its name can have a tar.

A directory with files, no tar, and a name longer than 229 bytes can not have one; `status` prints a line for it on standard error, as `seal` skips it: "NAME: can not be packed: its name is longer than 229 bytes: the working names of its tars would not fit; give the directory another name".

If `tarstore.yml` has no `seal_after`, `seal` can not run. Then `seal` is not advised, and late files are left to `repack`.

The last line gives, for each command, the number of directories for which it is advised. The advice uses only names, sizes and times. Each command checks again for itself before it does anything.

## seal: pack the directories that are no longer written to

```
$ tarstore seal -n images
seal   2021/11: would pack 1 file
skip   2021/12: the last of its series, taken as still being written
dry run: 1 seal, 0 prune, 1 skip, 0 NG
```

`seal` packs each directory of a store in which nothing was written for `seal_after` seconds. It is meant to be run once a day, for example from cron. A directory that already has its tar is left as it is: files that came into it late stay as files, and `repack` merges them. The rules are in [02-store.md](02-store.md).

A directory that is skipped with "copied in, or rewritten with the time put back" was copied in, or written, less than `seal_after` seconds ago (see the rules in [02-store.md](02-store.md)). To pack such a tree at once, use `tarstore pack`.

If the index of a new tar can not be written, no tar is made, and the directory is reported as `NG` (exit status 1). A tar that is already there and has no index is reported as `NG` too, also when `seal` has nothing else to do with it. The store does not read a tar without an index. Make the index with `tarstore index`.

| Option | Meaning |
|---|---|
| `-n`, `--dry-run` | only tell what would be done; nothing is written |
| `-q`, `--quiet` | no line for each file removed or kept (`remove_sealed`), and no line for a directory that was skipped |
| `--order inode\|name` | the order of the files in the tars (as for `pack`) |
| `--include-last` | also pack the last directory of each series, in the byte order of the names (for trees that no longer grow) |
| `--depth N` | the tar level (default: from `tarstore.yml`; a different value is refused) |

## repack: merge the tar and the late files of a directory into one new D.tar

```
$ tarstore repack --store images
skip   2021/10: nothing to merge
repack 2021/11: 2 files, 1 of them late; hidden members left out: 1
skip   2021/12: no tar: seal or pack makes one
1 repack, 2 skip, 0 NG
```

`repack` merges `D.tar` and the files that came late into one new `D.tar`, in the same place. If a run that stopped left a `D.tar.repack`, `repack` first finishes the work of that run. What a reader sees does not change at any time. Name the directories, or give `--store ROOT`. A named directory must be at the tar level of a store whose `tarstore.yml` has a `depth`. The directory `D/` itself does not have to exist. `repack` runs only when you run it.

The label of each line tells what was done:

- `repack`: tarstore writes a new tar of what readers see, and checks it (the modes and owners too). The new tar is written first as `D.tar.repack`, which readers look in before `D.tar`, so readers find every file in it first. Every name that `D.tar` shows must be in the new tar. Then `D.tar` is removed, and the new tar gets the name `D.tar`. Its index gets its name just before the tar. A reader that meets a tar that was removed looks again, and gets the same files.

  The line says `N files, L of them late; hidden members left out: K`. N is the number of files in the new tar, and L of them came from late files. K is the number of members of `D.tar` whose content is not in the new tar: an older content under a name that a newer one replaced, or a member that the store never shows. A member is not counted when a file with the same content replaces it, for example a file that `prune` has not removed yet.
- `skip`: there is only `D.tar` and no late files (`prune` removes the files that `D.tar` holds), or there is no tar at all (`seal` and `pack` make tars).
- `NG`: a tar has no index that fits it (run `tarstore index`), or there is a `D.tar.repack` that `repack` did not leave: one that does not hold every file of `D.tar`, or one without `D.tar` that `repack` did not write. In these cases, the directory is not touched, because someone may have copied or removed a tar.

Also:

- **Make a backup of the tars first.** The old `D.tar` is removed, and the older contents that no reader sees can not be restored. Run `tarstore verify` on the tars before, and on the new `D.tar` after.
- `repack` does not touch a `D.tar.list` or the recovery files of par2 beside the tar: they are still those of the old `D.tar`. After `repack`, make them again for the new `D.tar` (`tar tvf D.tar > D.tar.list`; for par2, see [08-par2.md](08-par2.md)). Until then, `verify` reports the new `D.tar` as NG, because the old `D.tar.list` lists another number of files.
- This is another kind of loss than that of `prune`. `prune` removes files whose content a tar holds: the content stays in the tar. `repack` removes the old tar: an older content that a newer file replaced (the hidden members counted in its line) is then in no file and in no tar. Only a backup made before has it.
- Files that are not in a tar are never removed. Run `tarstore prune` after `repack`.
- If a run stops at any point, the next run continues the work.
- `repack` takes the lock of the store, as `seal` and `prune` do.

| Option | Meaning |
|---|---|
| `-n`, `--dry-run` | only tell what would be done; nothing is written |
| `-q`, `--quiet` | no line for each step on a tar, and no line for a directory that was skipped (`skip`) |
| `--store ROOT` | every directory of the store |
| `--depth N` | with `--store`: the tar level |

## unpack: write the members of a tar back as files

```
$ tarstore unpack -n images/2021/10.tar
same  10/01/0000.png
ok     images/2021/10.tar: would write 0 files, 1 already there
```

Here the file is still there with the same contents, so nothing would be written. For each file, `unpack` prints `write`, `link` (a hard link), `same`, or a reason why the file was not written.

By default, the files go to the directory that the tar is in. This is where they were before `pack`.

- **Existing files are never overwritten.** A file with the same contents is skipped. A file with other contents is reported (exit status 1).
- **Unpack `D.tar.repack` first.** When a directory has a `D.tar.repack` (a run of `repack` stopped; for example `10.tar.repack`), unpack it first, and `D.tar` (`10.tar`) last. This is the order in which the store reads them. When `D.tar` is unpacked to its own place, it does not write a file that `D.tar.repack` holds with other contents. If the file already has the newer contents, it counts as done ("newer in D.tar.repack"). If not, it is reported ("unpack it first", exit status 1).
- Nothing is taken out of a damaged tar.
- With `PREFIX`, only the members whose names start with `PREFIX` are written.
- Only files are written back. Empty directories, and the times and modes of directories, are not restored. `tar xf` restores them.
- Symbolic links, devices and fifos in the tar are not written. They are reported on standard error, with how many there are; the tar is still `ok`.
- A member that holds a file but can not be restored is a failure (`NG`, exit status 1): a sparse file, a name with a NUL byte, or a hard link whose target is not in the tar.

| Option | Meaning |
|---|---|
| `-C DIR`, `--directory DIR` | where to write |
| `-n`, `--dry-run` | only tell what would be done |
| `-q`, `--quiet` | no line for each file |
| `--store ROOT` | every tar of the store (see below) |
| `--depth N` | with `--store`: the tar level (default: from `tarstore.yml`) |

With `-C DIR`, the directory `DIR` must already exist. Each member goes under it by its name in the tar (`11/30/2350.png` becomes `DIR/11/30/2350.png`). When one tar is unpacked to another place, tarstore does not look at a `D.tar.repack` beside it. Unpack that one yourself, first. Then the newer contents stay, and the older contents are reported as different. With `--store`, tarstore handles this order for you.

### Unpack every tar of a store: `unpack --store`

```
$ tarstore unpack --store images -C /restore/images -q
ok     2021/10.tar: wrote 1 file, 0 already there
ok     2021/11.tar.repack: wrote 2 files, 0 already there
ok     2021/11.tar: wrote 0 files, 0 already there, 1 newer in D.tar.repack
3 ok, 0 NG
```

This unpacks every tar of the store and prints one line for each tar. In each directory, `D.tar.repack` comes first, if a run of `repack` that stopped left one, and `D.tar` comes last. So the files hold what a reader of the store gets from the tars.

- Without `-C`, the files go back beside their tars.
- With `-C DIR`, the files go under `DIR` in the same layout as the store (`2021/10.tar` of the store is unpacked into `DIR/2021/`). `DIR` must already exist. The directories under `DIR` are made as needed. If one of them is a symbolic link, tarstore refuses to write there. The files of the store that are not in a tar, and `tarstore.yml`, are not copied: `DIR` gets only what the tars hold.
- Each tar is unpacked with all the rules above. If one tar fails, the other tars are still unpacked, and the exit status is 1.
- A tar without an index is reported and is not unpacked. The store does not read it either. Make the index with `tarstore index`.
- Only the tars at the level of the store (its `depth`) are unpacked. A `.tar` file inside a directory is data. It is written as a file.

Files that are different, or that could not be written, are reported on standard error.

## snapshot: make a store of tars in another place, from a store or from plain files

```
$ tarstore snapshot -n images /mnt/usb/images
tar    2021/10: would pack 1 file, 26 bytes
tar    2021/11: would pack 1 file, 26 bytes
tar    2021/12: would pack 1 file, 26 bytes
dry run: 3 tar, 0 index, 0 copy, 0 same, 0 skip, 0 leave, 0 NG
```

`snapshot` makes a copy of SOURCE in DEST, in the form of a store. SOURCE can be a store or a tree of plain files. Each directory at the tar level becomes one `D.tar` in DEST, with its index beside it. The index has the hash of each file, except of a member that has none in the index of its tar in SOURCE. If SOURCE is a store, the files that are not in a tar and the tar of a directory are merged in the way a reader sees them. The result is one tar for each directory, with what the store shows and nothing more. The copy can be read by itself, wherever you put it. It holds the state of SOURCE at that time. It is not compared with SOURCE later, and nothing is added to it later. SOURCE is only read.

- The tar level comes from `--depth` or from `tarstore.yml` of SOURCE. DEST gets a `tarstore.yml` with the depth and the other settings of SOURCE, except `index_dir`.
- Every directory at the tar level is packed, closed or not. A directory without files makes no tar.
- Files above the tar level are copied as plain files, with their time and mode.
- These are left out and reported on standard error: symbolic links (also a link with the name of a tar), special files, and working files. A `.tar` file below the tar level is packed as a plain file.
- From a store, a directory that exists only as its tars (it was pruned) is copied too. The contents, time, mode and owner of each member are kept. The new tar is read back and checked for them before it gets its name. The line says `N files (M from tars), B bytes; hidden members left out: K`. K is the number of members whose content is not in the new tar: an older content that a newer one with another content replaced, or a member that the store never shows. The directory is reported as `NG` in these cases: a tar has no index that fits it, or a name is a file and also the directory of another file.
- `--index-dir` (or `index_dir:` in `tarstore.yml` of SOURCE) tells where the indexes of SOURCE are. The indexes of the copy are always beside its tars, because a copy that is moved to another place must hold them. A directory whose index can not be written is reported as `NG`.
- A directory that changes while it is packed is reported as `NG`, and the other directories are still copied (exit status 1). The same is true for a directory of SOURCE that can be listed but not entered: its contents are not taken as missing.
- On some file systems, two names that differ only in the case of letters (`A` and `a`) are the same file. If two names of SOURCE would become one file in DEST, they are not merged, in this run or in a later run. The name found with the other spelling is reported as `NG`.
- The copy is not more readable than SOURCE. Each directory made gets the mode of its source directory. A tar and its index are not more readable than the directory they were made from.
- SOURCE and DEST can not be inside each other.

DEST must be new or empty. While the copy is being made, DEST holds a mark file, `.tarstore.snapshot`, with the real path of SOURCE.

If a run stops, run it again with the same SOURCE and DEST. It continues from where it stopped: the tars already made are kept, and working files that were left are removed. A tar in DEST without its index gets one only after each member is compared by its hash with what the source gives now, and only if all of them are the same. The mark file is removed when every directory is done, after all that was written is synced to disk.

Any other DEST that is not empty is refused before anything is written (exit status 1). So a snapshot is never mixed into a real store or into a finished copy. A copy that an older version of tarstore began is also refused (its mark file has no version line). Make it again in an empty directory.

Inside DEST, no symbolic link is followed. Put DEST in a place where only you can write.

### Copying from a disk with read errors: `--skip-unreadable`

By default, a file of SOURCE that can not be read makes its directory `NG`. With `--skip-unreadable`, tarstore leaves out a file, a directory or a member of a tar that can not be read because of a bad sector or corrupt data (`EIO`, `EBADMSG`, `EUCLEAN`). It leaves out the whole thing, and copies the rest:

```
$ tarstore snapshot --skip-unreadable --unreadable-log ~/unread.log -q images /mnt/usb/images
unread 2021/10/01/0000.png: EIO: Input/output error
tar    2021/10: 30 files, 2734003 bytes
...
```

- Each thing left out is reported on a line that starts with `unread`, also with `-q`. With `--unreadable-log FILE`, a line is also added to FILE. The line has the path, a tab, `file` or `directory`, a tab, and the errno name. FILE must not be inside DEST or inside SOURCE.
- These are not skipped: missing permissions (`EACCES`; run as root or fix the permissions), errors when writing to DEST, and a SOURCE that changed while it was read.
- If a member of a `D.tar.repack` can not be read, the older member with the same name in `D.tar` is not used in its place. The copy never shows what SOURCE does not show.
- A directory in which nothing could be read makes no tar.
- The copy is finished, but the exit status is 3 (or 1 if anything is `NG`). Running it again would not read these things either.

Lines are printed at the time each thing is done. If the output is closed (for example by `| head`), the run stops with exit status 1, and the copy is not finished.

To copy the snapshot to another disk, a copy tool that keeps the times (`rsync -a`, `cp -p`) is fastest. A tool that does not keep the times also works (see [Where indexes are written](#where-indexes-are-written)). FAT32 can not hold files larger than 4 GB.

| Option | Meaning |
|---|---|
| `-n`, `--dry-run` | only tell what would be done; nothing is written |
| `-q`, `--quiet` | no line for each plain file copied or already there, and no line for what was skipped |
| `--skip-unreadable` | leave out what can not be read because of a bad sector or corrupt data (see above) |
| `--unreadable-log FILE` | with `--skip-unreadable`: add a line to FILE for each thing left out |
| `--depth N` | the tar level (default: from `tarstore.yml` of SOURCE) |
| `--order inode\|name` | the order of the files in the tars (as for `pack`) |

## mount: show a store as a read-only directory (Linux)

`tarstore mount` shows a store at a directory, as one tree of files. It shows the same tree as the server: the files in tars and the files that are not in a tar, by the same paths. Nothing can be written there. Any program can then read the files, and the directory can be shared with Samba. It needs Linux and FUSE.

```
# tarstore mount --user data images /srv/images
tarstore: images is mounted at /srv/images
```

Use an empty directory: the `fusermount` of FUSE 2 does not mount on a directory that is not empty. The command runs until the store is unmounted: stop it with Ctrl-C or the signal `TERM`, or with `fusermount -u /srv/images`.

**Everyone who can reach the mount can read everything that the user who reads the store can read in it.** See [06-mount.md](06-mount.md) for who can read the mount, what is needed on the server, sharing with Samba, running the mount as a service, and the problems that can come up.

The options are explained in "Mounting and unmounting" in [06-mount.md](06-mount.md#mounting-and-unmounting).

## index: make the index of a tar again

```
$ tarstore index images/2021/10.tar
ok     images/2021/10.tar: 1 member, 1 with a hash, in images/2021/10.tar.idx
1 ok, 0 NG
```

`index` reads the headers of the tar and writes a new index.

- A tar must end in the way a tar ends. If it does not (it was cut short, or a header was overwritten), it gets no index, and the exit status is 1. Without an index, the store shows the tar as a single file. This shows that something is wrong.
- When you name several tars, each tar is handled, even if a tar before it fails. `verify` does the same.
- A member name with a NUL byte can not be a file name on any file system. Such a member is left out, with a warning.
- tarstore reads only files. Symbolic links, devices and fifos in a tar made by another tool are not shown; a warning names them.
- The hashes of the old index are kept. A member gets the hash of the old index when it has the same name, place, size and time there. The size and time of the tar do not matter. So, for a tar that was copied without its time, `index` keeps every hash and records the new time; and a member found damaged before is still found damaged after.
- `index` does not write over an old index that it can not read (its head is damaged, or you may not read it), or one of a later version of tarstore: the hashes in it would be lost. It also keeps an old index that lists members the tar does not hold now (the tar lost them, or it is another tar), or a symbolic link in the place of the index. The exit status is then 1. When the index lists members the tar does not hold: if the tar is damaged, put back a good copy of it; if only the index is wrong, move it away and run `index` again. An index moved away takes its hashes with it: the new index has none.
- This also works for tars that tarstore did not make (GNU tar, bsdtar).

`index` reads only the headers of the tar, not the contents. So it does not make hashes: a member gets a hash only from the old index. A tar that tarstore made has a hash for every member, so this matters only for a tar from another tool, or when an index was lost.

With `--fill-hash`, `index` also reads the contents, and records the hash of each member that has none (`-`). If the tar has no index, one is made. First the whole tar is checked as `verify` checks it: if anything is wrong, or a content does not match a hash already in the index, nothing is written, and the line says `NG`. A hash already in the index is never changed. The `ok` line says "hash recorded for N".

- **What the tar holds now is taken as right.** If the tar is already damaged, the damage is recorded as right, and later runs of `verify` report the tar as `ok`. Damage that comes after it is found.
- Use it for a tar whose original files are gone, for example a tar from another tool that you put into a store. While the original files are still there, run `prune` instead: it records a hash only when the file agrees with the tar.
- Do not run it to make an `NG` go away.

If an index can not be written beside the tar, give `--index-dir`. The store and the server also look for indexes there. A running server shows a tar as a directory within `listing_ttl` (60 seconds) after its index was made.

## remove-all-indexes: stop using tarstore, and keep the tars

**This command removes every index of a store. The hashes in the indexes are lost, and they can not be made again as they were.** The tars stay as they are, and so do your files. After it, the store is a directory of ordinary tars, which `tar` reads (see "Getting the files back without tarstore" in the [README](../README.md#getting-the-files-back-without-tarstore)).

You do not need this command to stop using tarstore. The indexes do no harm when they stay: `tar` does not need them, and they keep the hashes, which you can use later to check the files with `sha256sum`. Use it only when you want the indexes gone. Do not remove the indexes by hand with `rm` or `find -delete`: a mistake in such a command can remove the tars too.

To get your files back as files instead of tars, use `tarstore unpack --store ROOT` (see above).

```
$ tarstore remove-all-indexes images
remove images/2021/10.tar.idx
remove images/2021/11.tar.idx
Remove all 2 indexes under images?
The tars stay, and tarstore index can make the indexes again.
But the hashes recorded when the files were packed are lost: hashes made again are taken from the tars as they are then, so damage that happened before is no longer found.
Type yes to continue: yes
removed 2 indexes (with the hashes of 5210 files)
tarstore: images/tarstore.yml and images/.tarstore.lock: kept; remove them yourself if you no longer use tarstore here
tarstore: tarstore index makes the index of a tar again (its hashes are then taken from the tar as it is)
```

- It first prints each file that it would remove, and how many hashes would be lost. Then it asks. Only the answer `yes` removes them. Any other answer removes nothing, and the exit status is 1.
- It asks only on a terminal. Elsewhere (cron, a pipe) it does not read standard input: it removes nothing, and the exit status is 1, unless `--yes` is given. `--yes` removes without asking. With `-n`, it only prints what it would remove, and does not ask.
- It removes only what tarstore made: the index of each tar of the store, beside the tar and in the index directory; indexes whose tar is gone; working files of indexes left by a run that stopped (`.tarstore-idx.…`); and in the `index_dir` of `tarstore.yml`, the file `.tarstore-store` and the directories that are left empty. Every index in that `index_dir` is removed only when its `.tarstore-store` names this store. Without that file, the `index_dir` may be a wrong path, or shared with other trees: then only the indexes of the tars of this store are removed from it.
- It does not remove the tars, your files, par2 files, `tarstore.yml`, `.tarstore.lock` or the `index_dir` itself. You wrote `tarstore.yml`, so you remove it, with `.tarstore.lock`, if you no longer use tarstore there.
- It takes the lock of the store: it stops if `seal`, `prune` or another command is writing there. After you answer, it looks again; if the indexes changed in the meantime, it removes nothing.
- If a directory has a `D.tar.repack` (a run of `repack` stopped), it says so. To get its files with `tar` alone, the order of extracting matters. Run `tarstore repack` before this command: it leaves one tar for each directory.
- `tarstore index` makes the index of a tar again, and `tarstore index --fill-hash` its hashes. But these hashes are taken from the tar as it is then. If the tar was damaged before, the damage is taken as the right content.

| Option | Meaning |
|---|---|
| `--yes` | remove without asking |
| `-n`, `--dry-run` | only print what would be removed |
| `-q`, `--quiet` | no line for each file to remove |
| `--depth N` | the tar level (default: from `tarstore.yml`) |

## Exit status

- 0: success.
- 1: something failed. For example: a check, a directory, a file that could not be read, or a destination that `snapshot` refused.
- 2: wrong usage. For example: an option that does not go with the command, a depth or an index directory that is not the one in `tarstore.yml`, a store with no depth, or `seal` on a store with no `seal_after`.
- 3: `snapshot --skip-unreadable` left out something that could not be read.

When the output is closed before the command ends (for example, the command is piped into `head`), `list` and `cat` end with 0. The other commands end with 1, as their report was not read whole.

A long option is given by its whole name: `--dry` is not `--dry-run`.

## What the commands print

All commands print in the same form:

- On standard output, there is one line for each directory or tar that the command worked on. The line has a label, the path, and what was done or why it was not done. The label is `ok`, `NG` for a failure, or the name of what was done (`seal`, `skip`, `repack`, ...). A command that takes several directories or tars ends with a line of counts. With `-n`, this line starts with `dry run: `.
- `unpack` and `prune` also print one line for each file, at the time they handle it. `seal` does this when it removes files (`remove_sealed`). `snapshot` does this for each file that it copies as a plain file. `repack` prints one line for each step on a tar, with the full path of the tar: `wrote /data/D.tar.repack`, then `removed /data/D.tar (merged into D.tar.repack)`, then `named /data/D.tar.repack as D.tar`. A dry run changes nothing, so it prints no such line.
- `-q` leaves out the lines for single files and the lines for what was skipped (`skip`). The line of counts still counts them.
- On standard error, tarstore prints `tarstore: ` and a message: what went wrong, what was left out, or advice.
- Each line is one line, whatever names it holds: a control character in a name (a newline, a tab, ...) is written `\n`, `\t`, `\r` or `\xNN`, as `list` writes it. Only `list -0` writes names as they are.

## Where indexes are written

Every command takes `--index-dir DIR`. When an index can not be written beside its tar, it is written to `DIR/<real path of the tar>.idx`. The real path is the absolute path with every link on the way resolved, so a tar reached through a link has the same index. The environment variable `TARSTORE_INDEX_DIR` does the same. If the tar is in a store whose `tarstore.yml` has `index_dir:`, that directory is used, and the index is named by the path of the tar under the root of the store (`DIR/2021/10.tar.idx`). Then a `--index-dir` or `TARSTORE_INDEX_DIR` that names another directory is an error.

Only `pack`, `seal`, `repack`, `snapshot`, `index` and `prune` (when it records hashes) write indexes. Commands that only read do not write indexes. An index is removed by `repack`, when it removes the tar of the index, by `pack`, `seal`, `repack` and `snapshot`, when they make a new tar under a name whose old tar is gone but whose index is still there, and by `remove-all-indexes`. No other command removes an index. A tar with no index, or with an index made for a tar of another size, is not read as part of a store. `tarstore index` makes an index for it.

Some copy tools do not keep the time of a file (plain `cp`, Finder, a cloud sync). A tar copied in this way can still use its index. When only the time is different, tarstore looks up a few members of the index in the tar. If their headers agree, the index is used. Before a member is read through such an index, its header is checked.
