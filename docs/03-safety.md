# Safety: what is covered, and what is not

tarstore can run without a person watching it, for example from cron, on files that may have no other copy. The usual use is: pack a tree that already exists, prune it, and read the files through the server or the library. This page tells what tarstore does to keep your data, and what it does not do. It tells this first for the usual use, then for the other commands.

## In short

- **Only `prune` removes your files**, and `seal` when `tarstore.yml` has `remove_sealed: true` (it then prunes as `prune` does). `pack`, `seal` (by default), `repack`, `snapshot`, `unpack`, `index` and `verify` never remove or change a file you wrote.
- **Only `remove-all-indexes` removes all indexes**, after it asks. It is for when you stop using tarstore. The tars stay, but the hashes in the indexes are lost. Other commands remove an index only when they remove or replace its tar (see "Where indexes are written" in [01-commands.md](01-commands.md)).
- **A file is removed only when** every tar of its directory was read through and checked, and the file has the size and the hash of what a reader gets from the tar in its place. Anything else is kept.
- **How tarstore checks**: the contents of each file by its hash (tarstore uses sha256 as the hash of a file), and the tar itself by its header checksums and its index.
- **Once a file is pruned, the tar is the only copy.** tarstore makes no backups.

## What tarstore protects against

tarstore keeps your data safe against:

- its own runs that stop at any point: killed, out of disk space, or a write that fails. Run the command again; it goes on from what is on the disk. The tests kill each command that writes right after every step that writes, names or removes a file. After each kill they check that a reader sees the same files with the same contents, and that running the command again finishes the work.
- a power failure, as far as the disk keeps what was written out: each file is written out (`fsync`) before the next step, and so is its directory after a name was given or removed. This is not tested, and a disk that loses what it reported as written out is not covered.
- ordinary programs that write in the store while it runs, within the limits below: programs that add files, append to a file, write a new file and rename it over the old one, or write a file again in place. Such a write is seen, and the file is not packed in a changed state or removed by `prune`. A program that keeps a file open and goes on writing to it after `prune` removed it is not covered (see "What is not covered" below).
- the advice in its own messages: doing what a message advises does not put your data at risk.

It does not protect against:

- a person or program that swaps directories or symbolic links inside the store while a command runs, on purpose (for example, to make the server, the mount or `unpack` follow a link out of the store). Do not give such users write access to the store, and run the server as a user that can only read it.
- a file written again in place, with its modification time set back, within a few microseconds of when `prune` looked at it; or the same on a file system that keeps times only to the second.
- the reuse of inode numbers under the mount (FUSE), and file systems that do not change the time of a directory when a name in it changes.

## Pack, prune, read

### What is covered

**pack**
- The directory is only read. An existing `D.tar` is never written over.
- The tar is written as `.tarstore-part-D.tar`, written out to the disk (`fsync`), and read back before it is named: every member must have the hash of the file it was read from. A tar is never written over or appended to.
- The directory is listed again before the tar is named; if anything appeared, went away or changed, no tar is made. A file that can not be read stops the pack: no file is left out without an error.

**prune**
- Nothing is removed from a directory if any of its tars can not be read through and checked.
- Each file is compared, by size and hash, with what a reader would get in its place. Before it is removed, it is looked at again (also its change time, which shows a rewrite even when the modification time was set back), moved aside, and looked at once more. If another program wrote a new file with the same name in that time, the new file gets its name back. If a tar of the directory came or went while the files were compared, nothing is removed.
- What differs, what no tar holds, links and what can not be read are kept, with the reason printed. So is a file that a reader sees as a directory, because a tar holds files under its name.
- `-n` (`--dry-run`) tells what would be removed, and removes nothing.

**read**
- `status`, `list`, `cat`, the Ruby API for reading, and the server write nothing. Run the server as a user that can only read the store (see [05-server.md](05-server.md)).
- Readers need not stop while `pack`, `seal`, `prune` or `repack` runs. A file that `prune` removes while it is being looked up is read from the tar instead. A file that is already open stays readable until it is closed.
- The index gives the place and the size of each file in the tar. So the data is a little more redundant: a file whose tar header is damaged can still be read through the index (see [07-troubleshooting.md](07-troubleshooting.md)).

**every run**
- Commands that change a store lock it: a second tarstore run stops at once with an error. `unpack` only adds files, and takes no lock (the list is in "Only one command writes at a time: the lock" in [02-store.md](02-store.md#only-one-command-writes-at-a-time-the-lock)). A directory in the store that has a `tarstore.yml` of its own is a store of its own: the commands of the outer store do not go into it, and say so.
- The `index_dir` of a store belongs to that store. A copy of the store with the same `tarstore.yml` can not write in it (see [02-store.md](02-store.md)).
- A setting in `tarstore.yml` that this version does not know (one of a later version) is ignored when reading; commands that write stop on it.
- A run that stops can be run again: it goes on from what is on the disk. A tar gets its name only after its index has its name, so a reader never sees a tar without its index.

### What is not covered

- **After prune, the tar is the only copy.** tarstore does not check that you made a backup. Nothing checks a tar again later unless you run `tarstore verify`.
- **tarstore finds damage, but does not repair it.** To be able to repair a tar, make recovery files for it with par2 (see [08-par2.md](08-par2.md)).
- **Do not prune a file that is still being written.** A program that holds a file open (an appending log, a download) and writes to it after prune removed it writes into a file that has no name any more: that data is lost. Prune does not look for open files.
- **Not in a tar**: symbolic links, devices, fifos and sockets (left out and reported); extended attributes, ACLs and file flags; times finer than a second. `prune` keeps such files where they are.
- **Run `prune` and `seal` on the machine that has the disk.** `prune` sees that a program wrote to a file by its change time, and by looking at the file again after it moved it aside. Over NFS or SMB, a write from another machine may not be seen at once. Do not run them over a network share while programs on other machines write into the same directories.
- **`prune` removes directories left empty**, `D` included, and also directories that were empty before. A program that writes into `D` later must make the directory again.
- **An index made by `tarstore index` may have no hashes**, because `index` does not read contents. It keeps the hashes of an old index of the tar, if there is one; the other members get none. So an index that you move away is not the same when it is made again: its hashes are lost. `prune` then records the hash of each member it finds the same as its file; other members stay unchecked unless you run `tarstore index --fill-hash` (below). `index` does not write over an old index that it can not read, or one that lists members the tar no longer holds, and not through a symbolic link.
- **A run that is killed can leave working files**, whose names start with `.tarstore-`. One kind may hold the only copy of a file. See [Leftover working files](#leftover-working-files) below before you remove or rename any of them.

## Leftover working files

A run that is killed can leave files whose names start with `.tarstore-`. Readers do not see them, and `status` and `prune` report them. Make sure no tarstore command is running, then do what this list says for each kind:

- `.tarstore-part-D.tar` and `.tarstore-part-D.tar.repack` (a tar not finished), `.tarstore-idx.…` (an index not named), `.tarstore-unpack.…` (a file `unpack` did not finish) and `.tarstore-owner.…`: remove them. The next run makes them again.
- `D.tar.repack` (no `.tarstore-` at the start of its name) is not a leftover working file. It is the new tar of a `repack` that stopped, and it may be the only tar that holds the files. Do not remove it: run `tarstore repack` again.
- `.tarstore.snapshot` in a destination: run the same `snapshot` again to finish the copy. Remove it only if you remove the copy too.
- `.tarstore-prune.PID.RANDOM.NAME`: before prune removes a file, it renames the file to this name, where NAME is the old name (left out only when the whole name would be too long). **This is the only kind that may hold the only copy of a file.** Do not remove it, and do not rename it back, before these steps:
  1. Compare the leftover file with what the store gives for NAME, in the same directory: `tarstore cat DIR/NAME | cmp - DIR/LEFTOVER`. (`tarstore cat` with a path gives the file that readers get: from the tar that holds it, or the file NAME on the disk if there is one.) If they are the same, there is another copy: remove the leftover file.
  2. Otherwise, if there is no file NAME on the disk in that directory (`ls DIR`), rename the leftover file back to NAME. The next `prune` compares it with the tar again.
  3. Otherwise, a program wrote a new NAME after prune took the old one. Keep the new NAME, and move the leftover file out of the store to decide about it by hand.

## Other commands

### seal

Packs the directories of a store that are no longer written to, as `pack` does, with all its checks.

- **The last name of a series is taken as still being written**, by byte order. If another name comes later in that order (`2025-old`, `zz`, or `9` after `10`), seal takes that name as the last one. Then the directory that is really still being written is sealed when nothing was written to it for `seal_after` seconds. Give the names of a series the same length (`09`, not `9`).
- **With `remove_sealed`, seal prunes**, and everything above about prune is true for it too. This is the only setting with which a command run by cron removes your files, with no person looking at the result. If a directory is sealed while it is still in use, data written to an open file can then be lost. `remove_after` is only a time to wait, counted from the time of the tar. It does not check that a backup was made. `remove_after: 0` removes the files in the same run, with no time for a backup. See "Removing the original files automatically after sealing" in [02-store.md](02-store.md) before you turn it on.

### verify

- **Covered**: it reads the whole tar, and checks each member against the index and its hash. It writes nothing.

### index --fill-hash

- **What the tar holds now is taken as correct.** It records the hash of the tar's current contents in the index. If the tar is already damaged, the damaged contents are then taken as correct, and later runs of `verify` report the tar as `ok`.
  - Use it only for a tar whose original files are gone. While the original files are there, run `prune` instead: it records a hash only for a file that agrees with the tar, and keeps a file whose member was damaged, with "content differs from the tar".
  - Do not run it to make an `NG` of `verify` go away. Find the cause first (see [07-troubleshooting.md](07-troubleshooting.md)).

### repack

- **Covered**: the tar is read through and checked first. The new tar must hold every name a reader sees, or nothing is changed. A reader of the store sees the same files at every moment.
- **What a reader can not see is removed, and can not be restored**: older contents hidden by a newer file. The report counts them as hidden members left out.

### unpack

- **Covered**: a file that is already there is never written over; one with another content is reported. Each file is checked against the hash in the index, when there is one, before it is named, and a member the index does not list is reported. A symbolic link in the path is refused. A member that holds a file but can not be restored (a sparse file, a name with a NUL byte, a hard link whose target is not in the tar) is a failure (`NG`).
- **Reported, not restored**: symbolic links, devices and fifos in the tar (one line on standard error).
- **Not restored**: empty directories, the mode and time of directories, setuid, setgid and sticky bits, and the owners in the tar. Files with the same content become hard links, also to a file that was already there with that content: change one, and the other changes too.
- **No lock is taken.** Do not run it while `repack` or `prune` works on the same directory.

### snapshot

- **Covered**: the source is only read. The destination must be new, empty, or a stopped copy of the same source, and no symbolic link in it is followed. Each tar is checked as `pack` does; other files are read back and compared by hash. When a stopped copy is run again and a tar has no index, each member of the tar is compared with what the source gives now, by its hash, before an index is made. A tar that differs gets no index.
- **A member without a hash in the source** is copied without a check, and stays marked `-` in the copy.
