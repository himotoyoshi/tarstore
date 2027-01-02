# Troubleshooting

This page collects problems that you may meet, with their causes and what to do. Problems with `tarstore mount` are in the table at the end of [06-mount.md](06-mount.md).

Words used on this page: a *tar* `D.tar` holds the files of the directory `D`; its *index* `D.tar.idx` lists them; `D.tar.repack` is the new tar that `repack` writes while it works, and that is read before `D.tar`; `prune` removes the files that a tar holds; `NG` in the output means failed. The [README](../README.md) explains them with an example. In the examples, if the index is in an index directory given by `--index-dir`, its path is `DIR/<real path of the tar>.idx`; in the `index_dir` of a store, it is `DIR/<path of the tar under the root of the store>.idx` (see [01-commands.md](01-commands.md)).

## Before you try anything

If something looks wrong, and you do not know tarstore well, or the store was made long ago, do these steps first. They change nothing in the store, and they leave you a copy to return to.

1. Stop what writes to the store: a `seal` run by cron, and the programs that write new files. Then wait until no tarstore command is still running (for example, look with `ps`): a `prune` that runs is moving files aside and removing them. The file `.tarstore.lock` does not tell this: it stays there after every command.
2. Copy the store to another place, keeping the times: `cp -a`, or `rsync -a`. If that is too large, copy at least the tars, their indexes, the files whose names start with `.tarstore-prune.` (each may be the only copy of a file), and the files not in a tar that are newer than the tars. The indexes are small. If `tarstore.yml` has an `index_dir`, copy that directory too.
3. Look before you change anything. These commands only read: `tarstore status ROOT`, `tarstore list PATH`, `tarstore cat PATH`, and `tarstore verify TAR`. `seal`, `prune`, `repack`, `unpack` and `snapshot` take `-n` (`--dry-run`), which only tells what they would do. `pack` and `tarstore index` have no `-n`: do not run them before you know what they do.
4. Find the problem in the table of "Find the problem" below, and do what its section says.

Do not do these, even when they look like a fix:

- **Do not remove a `.tar.idx` file.** The files of its tar then disappear from the store, though the tar is still there. `tarstore index` makes the index again, but not the hashes that were in it: they are lost. When a message advises to move an index away, move it out of the store and keep it. If you stop using tarstore and want all indexes gone, use `tarstore remove-all-indexes`, not `rm` (see [01-commands.md](01-commands.md)).
- **Do not remove a `D.tar.repack`.** It is not a working file to clean up: `repack` writes its new tar under this name while it works, and after a run that stopped, that tar may be the only one that holds the files. See "A tar D.tar.repack is left" below.
- **Do not remove or rename a file whose name starts with `.tarstore-`** before you read "Leftover working files" in [03-safety.md](03-safety.md#leftover-working-files). A `.tarstore-prune.…` file may be the only copy of a file.
- **Do not run `tarstore index --fill-hash`** to make an `NG` go away. It records what the tar holds now as correct.
- **Do not run `tarstore repack`** to repair a store. It is not a repair: it removes older contents that no reader sees, and they can not be restored.
- **Do not extract a tar with `tar xf` without `--skip-old-files`** (`-k` for bsdtar). It writes the older files of the tar over newer files of the same names. See "Getting the files back without tarstore" in the [README](../README.md#getting-the-files-back-without-tarstore).
- **Do not rename a tar or its directory.** The tar of a directory `D` must be `D.tar`, beside `D`.
- **The `next` column of `status` is not a repair.** It advises the next step of normal work (`repack`, `prune`, ...). While something is wrong, do not run what it advises.

## Find the problem

| What you see | Section |
|---|---|
| A program that reads the store does not find some files, or gets older contents; `status` may show nothing wrong | [Files are missing or old, but nothing looks wrong](#files-are-missing-or-old-but-nothing-looks-wrong) |
| `status`: "N tars have no index and are not read", or "index can not be read"; the files of a tar are not listed | [A tar is not read](#a-tar-is-not-read) |
| `status`: the number of tars whose index records another time | [A tar was copied without its time](#a-tar-was-copied-without-its-time) |
| `verify` reports a tar as `NG`; `tar` says "Skipping to next header" | [A tar header is damaged](#a-tar-header-is-damaged) |
| `verify` reports a tar as `NG`, and the tar has par2 files | [A tar is damaged, and it has par2 files](#a-tar-is-damaged-and-it-has-par2-files) |
| `verify` reports a file as damaged, but it reads well through a mount | [A mount shows contents that verify finds damaged](#a-mount-shows-contents-that-verify-finds-damaged) |
| `list`, `cat` or `unpack` of a tar without an index stops; `tarstore index` refuses the tar | [A tar ends before its end marker](#a-tar-ends-before-its-end-marker) |
| A tar `D.tar.repack` is in the store | [A tar D.tar.repack is left](#a-tar-dtarrepack-is-left) |
| "another tarstore command is writing in ..." | [Another tarstore command is writing](#another-tarstore-command-is-writing) |
| `prune` prints `NG` for a directory | [prune reports a directory as NG](#prune-reports-a-directory-as-ng) |
| "left by a tarstore run that stopped, or in use by one running now"; files named `.tarstore-…` | [Files named .tarstore-… are left](#files-named-tarstore--are-left) |
| "a store of its own (it has tarstore.yml): not looked into", or "index_dir … is the one of the store at …" | [A store of its own, or an index_dir of another store](#a-store-of-its-own-or-an-index_dir-of-another-store) |
| "unknown setting: KEY" | [An unknown setting in tarstore.yml](#an-unknown-setting-in-tarstoreyml) |
| The HTTP server answers 403 to another machine: "forbidden: this server answers only requests from its own machine" | [The server answers 403 to another machine](#the-server-answers-403-to-another-machine) |
| On a Mac, a directory of a store shared with Samba shows some names twice | [A Mac shows names twice in a directory shared with Samba](#a-mac-shows-names-twice-in-a-directory-shared-with-samba) |
| On a Mac, the Finder or Quick Look stops responding on a store mounted with rclone | [The Finder stops responding on a store mounted with rclone](#the-finder-stops-responding-on-a-store-mounted-with-rclone) |
| A message of `tarstore mount`, of `fusermount` or of Samba | "Problems and their causes" in [06-mount.md](06-mount.md#problems-and-their-causes) |

## Files are missing or old, but nothing looks wrong

**What you see**: a program that reads the store does not find some files, or gets older contents than it should. `status` may show nothing wrong.

**Cause**: a tar or an index was removed, moved or renamed. tarstore can not know that a tar was there: without it, the files in it are not there. If a `D.tar.repack` that a run of `repack` left was removed, an older version of a file, from `D.tar`, is read instead. When a tar is gone but its index is still there, `status` prints "an index without its tar (the tar was removed or renamed?)".

**What to do**:

1. Compare the tars and indexes in the store with those in your backup: `ls D.tar*` in the directory of the tars. A tar that the backup has and the store does not is the cause.
2. Copy the missing tar, with its index, back from the backup into its place, keeping its time (`cp -a`).
3. Run `tarstore status ROOT` and `tarstore verify` on the tar that you copied back.

## A tar is not read

**What you see**: `status` shows the tar under `no index`, and prints "N tars have no index and are not read" (or "1 tar has no index and is not read"). The files of the tar do not appear in a listing.

**Cause**: the tar has no index that fits it. A store reads a tar only through its index. This happens when:

- the tar was made by another tool (GNU tar, bsdtar), or copied in from another place without its index;
- the size of the tar is not the size that the index records;
- the indexes are in an index directory that the command was not told about. Version 1 read the environment variable `TARSTORE_INDEX_DIR`; version 2 does not. Give `--index-dir DIR`, or set `index_dir:` in `tarstore.yml`.

If `status` says "index can not be read" for the tar instead, the index file is there but can not be read. `tarstore index` does not write over it, as the hashes in it would be lost. Run `tarstore verify` on the tar to see why, and give the index back its permissions, or restore it from a backup.

**What to do**: first look for a copy of the index in your backup (`D.tar.idx`), and copy it back into its place, keeping its time (`cp -a`). An index from a backup has the hashes that check the contents. Only if there is none, make the index:

```bash
tarstore index D.tar
```

The index made then has no hashes, except those it can take from an old index of the tar. Run `tarstore index --fill-hash D.tar` only if you trust the tar (see [03-safety.md](03-safety.md)).

If the index can not be written beside the tar (for example, the directory can not be written), give `--index-dir DIR`, or set `index_dir:` in `tarstore.yml`.

## A tar was copied without its time

**What you see**: `status` prints the number of tars whose index records another time.

**Cause**: the tar was copied with a tool that does not keep the time of a file (plain `cp`, `rsync` without `-t` or `-a`, the Finder, a cloud sync), or it was restored from a backup, or it was touched. The size is the same, so the index is still used. But each time a file is read through it, the tar header before the file is checked first. Reading still works, and is a little slower.

**What to do**: there are two ways. Both make the index fit by its time again, and then no header is checked.

1. Give the tar back the time that the index records (the line `#tar-mtime`). The tar is not read, and the index is not changed. With GNU `touch` (Linux):

   ```bash
   touch -d @$(sed -n 's/^#tar-mtime //p' D.tar.idx) D.tar
   ```

   With Ruby (also on macOS):

   ```bash
   ruby -e 't = File.read("D.tar.idx")[/^#tar-mtime (\d+)/, 1].to_i; File.utime(t, t, "D.tar")'
   ```

2. Make the index again. It records the new time of the tar. The whole tar is read. The hashes of the old index are kept.

   ```bash
   tarstore index D.tar
   ```

**Which way to choose**:

- If a tar header may be damaged, choose 1. `tarstore index` reads every header, and stops at a damaged one (see the next section).
- Otherwise, both are good. For many tars, 2 is easier: `tarstore index` takes many tars at once.
- Do not use `tarstore index --fill-hash` only to fix the time. It also writes the time, but it takes what the tar holds now as correct, and records its hashes.

## A tar header is damaged

**What you see**: `tarstore verify` reports the tar as `NG`. GNU tar stops, or skips files with a message like "Skipping to next header".

**Cause**: a few bytes of the tar changed on the disk, in the header of a file.

**What to do**: if the index fits the tar by its size and its time, files are read through the index, and the headers are not read. So the files can still be read, also the file whose header is damaged:

```bash
tarstore cat D.tar NAME > NAME
```

`NAME` is the name of the member as the index lists it. It starts with the name of the directory, for example `10/01/0000.png` in `10.tar`.

The index is a text file. A line of a file gives its name, the place (offset) of its content, and its size, so any tool that reads a byte range can get the file, even without tarstore:

```bash
tail -c +$((OFFSET + 1)) D.tar | head -c SIZE > NAME
```

If the index has a hash for the file (an index made by `pack` or `seal` has one for every file), compare it with the output of `sha256sum NAME`. If `tarstore cat` fails (see below), use this way: it reads no header.

Things to keep in mind:

- Do not run `tarstore index` on the tar. It reads the headers, so it stops, and it can not make an index of a damaged tar.
- Do not change the time of the tar. If the time differs from the one in the index, headers are checked before reading. The file with the damaged header can then not be read. If the damaged header is one of those checked when the tar is opened, the index is not used at all, and no file of the tar can be read. If the time was changed, give it back as in the section above, way 1. The files can then be read again.
- An index can not be made again from a damaged tar. Keep a copy of the indexes with your backup. They are small.

## A tar is damaged, and it has par2 files

**What you see**: `tarstore verify` reports the tar as `NG`, and the tar has recovery files made with par2.

**What to do**: repair it with par2. See "Repairing a tar" in [08-par2.md](08-par2.md).

## A mount shows contents that verify finds damaged

**What you see**: `tarstore verify` reports a file of a tar as damaged, but the file reads well through a mount.

**Cause**: the tar was damaged in place (its bytes changed, but it stayed the same file). The mount can still give the contents that it read before the damage, from the memory of the kernel. A tar put back under its name (by par2, `cp` or `rsync`) is a new file, and the mount reads it anew.

**What to do**: to know whether a tar is damaged, use `tarstore verify`, not a mount.

## A tar ends before its end marker

**What you see**: `list`, `cat` or `unpack` of a tar without an index stops with an error. `tarstore index` refuses the tar.

**Cause**: a tar must end with its end marker. Without it, the tar may be cut short (for example, a copy that did not finish), and files after the last one read may be missing.

**What to do**: copy the tar again from where it came from. If the tar has an index that fits it, its files can still be read through the index.

## A tar D.tar.repack is left

**What you see**: a tar `D.tar.repack` beside `D.tar`, or without it. `status` advises `repack` for the directory. `seal`, `prune` and `pack` report the directory and name `repack`.

**Cause**: a run of `tarstore repack` stopped. `repack` writes its new tar as `D.tar.repack`, removes `D.tar`, and then gives the new tar the name `D.tar`. Readers read the same files at every point of this.

**What to do**: run `tarstore repack` on the directory again. It continues the work, and one `D.tar` is left. Do not remove `D.tar.repack`: it may be the only tar that holds the files.

If `repack` reports "D.tar.repack is there, but it is not a tar that repack left", the file did not come from `repack`: it does not hold every file of `D.tar`, or it has no entry for the directory `D/` itself. tarstore does not write such a file, so someone copied or renamed a file to this name. As long as it is there and has an index, readers look in it before `D.tar`. Do not remove it at once: it may hold files that `D.tar` does not hold. Compare what the two hold (`tarstore list D.tar.repack` and `tarstore list D.tar`). If every file of `D.tar.repack` is also in `D.tar` or in your backup, move `D.tar.repack` and its index out of the store. If not, copy the store first (see "Before you try anything"), unpack both tars into another place (`tarstore unpack D.tar.repack -C DIR`, then `tarstore unpack D.tar -C DIR`), and decide there which files to keep.

## Another tarstore command is writing

**What you see**: "another tarstore command is writing in ...".

**Cause**: only one command at a time writes in a store. `seal`, `prune`, `repack`, `pack` into a store and `tarstore index` take a lock at the root of the store. The second command does not wait.

**What to do**: wait until the other command ends, then run it again. A command run from cron runs again at its next time.

## prune reports a directory as NG

**What you see**: `prune` prints `NG` for a directory, and removes nothing from it.

**Cause**: a tar of the directory could not be read through and checked, or it has no index that fits it.

**What to do**: run `tarstore verify` on the tars of the directory. If a tar has no index, run `tarstore index` on it first. If its index "can not be read", do not make it again: see "A tar is not read" above. Nothing was removed, so no data was lost.

## Files named .tarstore-… are left

**What you see**: `status` or `prune` prints a line for each such file, ending with "left by a tarstore run that stopped, or in use by one running now".

**Cause**: a run of `pack`, `seal`, `repack`, `prune`, `unpack` or `snapshot` was stopped, unless a run is still going on.

**What to do**: it depends on the kind of file. Only a `.tarstore-prune.…` file may hold the only copy of a file; the others can be removed. See "Leftover working files" in [03-safety.md](03-safety.md#leftover-working-files).

## A store of its own, or an index_dir of another store

**What you see**: "a store of its own (it has tarstore.yml): not looked into", or "index_dir … is the one of the store at …".

**Cause**: a directory in the store has a `tarstore.yml` of its own; or the store was copied (or moved) with a `tarstore.yml` that names an `index_dir`, and that directory belongs to the first store.

**What to do**: run the command on the inner store itself. For a copy, give it an `index_dir` of its own. For a store that was moved, write its new real path in `DIR/.tarstore-store` (see [02-store.md](02-store.md)).

## An unknown setting in tarstore.yml

**What you see**: "unknown setting: KEY (it is passed over when reading; a command that writes stops)".

**Cause**: the key is misspelled, or it is a setting of a later version of tarstore.

**What to do**: correct the key. If a later version wrote it, write in the store with that version.

## The server answers 403 to another machine

**What you see**: a request to `TarStore::Server` from another machine gets 403, with "forbidden: this server answers only requests from its own machine". The same request made on the machine of the server is answered.

**Cause**: this is not damage. The server has no authentication, so from version 2.0.0 it answers only its own machine unless it is told otherwise. Version 1.0.0 answered every machine.

**What to do**: read "Answering other machines" in [05-server.md](05-server.md#answering-other-machines). Put a reverse proxy on the same machine, or give `allow_remote: true` to `TarStore::Server.new` if everyone who can connect may read every file.

## A Mac shows names twice in a directory shared with Samba

**What you see**: a store is mounted with `tarstore mount` and shared with Samba. On a Mac, a directory with many files (more than about 1000) shows some names twice, in the Finder or with `ls`. On the server, the same directory is listed correctly.

**Cause**: this is not damage, and it does not come from tarstore. The Mac asks for several directories at the same time, and then mixes up its own record of them. On the server where this was seen (CentOS 7, Samba 4.10), a Mac showed names twice also for a directory of plain files on the disk, when it read several directories at once. `smbclient` listed the same directories correctly.

**How to check**: on the server, `ls DIR | sort | uniq -d` must print nothing for the mounted directory. Then list the share with `smbclient` from another machine. If both are right, the fault is on the Mac.

**What to do**: on the Mac, tell it to read one directory at a time. Write these lines in `~/Library/Preferences/nsmb.conf` (make the file if it is not there), then disconnect the share and connect again:

```
[default]
dir_cache_async_cnt=1
```

This was tried with one Mac and one server. It was not tried whether connecting again is enough without the setting. The setting is described in `man nsmb.conf` on the Mac.

## The Finder stops responding on a store mounted with rclone

**What you see**: on a Mac, Quick Look stops responding, and the Finder tries to write `._` files.

**What to do**: mount with `-o rdonly`, as in `rclone nfsmount ... --read-only -o rdonly`. See [05-server.md](05-server.md).
