# Mounting a store as a directory (Linux)

`tarstore mount` shows a store at a directory, as one read-only tree of files. The files in tars and the files that are not in a tar are shown at the same paths, as the server shows them. The tars, their indexes and `tarstore.yml` are not shown.

Any program can then read the files by their paths, with no change to the program: `cp`, `rsync`, a script, an image viewer. The directory can also be shared with Samba, so that people can open the files from Windows or macOS. This page tells how to set it up on a server, and how it works.

```
# tarstore mount --user data /data/images /srv/images
tarstore: /data/images is mounted at /srv/images
```

The mount uses FUSE (Filesystem in Userspace) of Linux. tarstore talks to the kernel itself, in Ruby: it needs no gem and no FUSE library. It does not work on macOS or BSD. Nothing can be written through the mount.

## What is needed

- **Linux 2.6.26 or later.** Older kernels do not have the version of FUSE that tarstore needs (protocol 7.9). With a newer kernel, tarstore reads larger parts of a file at once.
- **The device `/dev/fuse`.** If it is not there, load the module with `modprobe fuse`.
- **The program `fusermount`** (FUSE 2, from the package `fuse`) **or `fusermount3`** (FUSE 3, from the package `fuse3`). tarstore runs it to mount and to unmount. Either works.
- **Ruby 2.6 or later.** The size of the mount that `df` shows is read with Fiddle. Fiddle comes with Ruby, but from Ruby 4.0 it is a bundled gem: when tarstore runs under Bundler (`bundle exec`, or a `Gemfile`), add `gem "fiddle"` to the `Gemfile`. Without Fiddle, the mount still works, but shows the size 0 (see [Problems and their causes](#problems-and-their-causes)).

To check a server:

```bash
uname -r; ruby -v; ls -l /dev/fuse; ls -l $(command -v fusermount fusermount3)
grep fuse /proc/filesystems
ruby -rfiddle -e 'p Fiddle::VERSION'
```

### A user who is not root

Root can always mount. Another user may need two more things:

- **The right to run `fusermount`.** On some systems (for example CentOS 6), `fusermount` has the mode `rwsr-x---` and the group `fuse`: only the members of that group can run it. Add the user to the group (`usermod -aG fuse NAME`), then log in again: the group is given at login.
- **The line `user_allow_other` in `/etc/fuse.conf`**, if other users (Samba) must read the mount. See [Who can read the mounted store](#who-can-read-the-mounted-store).

## Mounting and unmounting

```
tarstore mount [--user NAME] [--allow-other] [--umask MASK] [--cache SECONDS] [--threads N] [--depth N] ROOT DIR
```

ROOT is the root directory of the store, and DIR is the directory to show it at.

| Option | Meaning |
|---|---|
| `--allow-other` | let other users read the mounted store (as Samba does); always on with `--user` |
| `--user NAME` | read the store as this user, with the user's groups; only root can give it, and root must give it |
| `--cache SECONDS` | for how long a listing is remembered (default: 60; 0 for not at all). A change to a file already looked at can take up to twice this time to be seen. |
| `--umask MASK` | removed from the modes 444 and 555 (default: 022) |
| `--threads N` | how many threads read large files, so that other requests do not wait for them (default: 4; 0 to 64) |
| `--depth N` | the level of the directories that become tars (default: from `tarstore.yml`) |

- **DIR must be an empty directory.** The `fusermount` of FUSE 2 does not mount on a directory that is not empty.
- **The command runs until the store is unmounted.** It does not go into the background. To keep it running, start it as a service (see [Running the mount as a service](#running-the-mount-as-a-service)).
- **To stop it,** press Ctrl-C, send the signal `TERM`, or unmount the directory with `fusermount -u DIR` (`fusermount3 -u DIR`). The command then ends with the exit status 0.
- **If a program is still using the mount** (for example, a shell whose current directory is in it), DIR is unmounted, but the command goes on answering that program until it leaves. A second Ctrl-C or `TERM` stops the command at once; that program then gets errors.
- **Only the mount that the command made is unmounted,** never a file system that was at DIR before it.
- **If the command can not mount,** it tells why and ends with the exit status 1. A wrong option or argument gives the exit status 2.

## Who can read the mounted store

By default, only the user who runs `tarstore mount` can read the mount. The store is read with that user's rights.

Samba reads the files as the user who connects, not as the user who mounted the store. So other users must be allowed to read the mount. There are two ways:

- **As root, with `--user NAME`.** Root only mounts and unmounts. The store is read as NAME, with NAME's groups, and other users may read the mount (`--allow-other` is always on). When root runs the command, `--user` must be given; `--user root` reads the store as root.

  ```
  # tarstore mount --user data images /srv/images
  ```

- **As another user, with `--allow-other`.** This needs the line `user_allow_other` in `/etc/fuse.conf`. The user must also be allowed to run `fusermount` (on some systems, only the group `fuse` can run it).

**Everyone who can reach the mount can read everything that the user who reads the store can read in it.** The mount does not show the modes of the files in the store: every file has the mode 444, and every directory 555, less `--umask`. A file of mode 600 in the store can be read by everyone through the mount. So choose the user of `--user` with care, and keep others away from the mount: give `--umask 027` (only the owner and the group can read), or put the mount point in a directory that only some users can enter.

## Sharing the mount with Samba

Share the directory in `smb.conf`, read-only:

```
[images]
   path = /srv/images
   read only = yes
```

Then reload Samba (`smbcontrol smbd reload-config`, or restart it).

- Samba reads the files as the user who connects. So the mount must let other users read it: mount it as root with `--user`, or with `--allow-other` (see above).
- The modes of the files in the store do not protect them through the mount. Use `valid users` in the share, or `--umask 027` and a group, to choose who can read.
- The names that Windows and macOS look for in each directory (`desktop.ini`, `Thumbs.db`, `.DS_Store`, `._*`, and others) are not shown, and looking for them does not read the disk. So these clients do not make the mount slow.
- Samba asks for the size of the file system when a directory is opened. The mount answers with the size of the file system that the store is on, with nothing free. (A size of 0 makes Samba write "dfree is broken on this system" in its log.)
- Mount the store before Samba starts, or Samba shows the empty directory DIR until the store is mounted. See [If the mount goes away](#if-the-mount-goes-away).

## Sharing with NFS

Do not share the mounted directory with NFS: it is not supported. This has not been tried. What follows is what is expected from the way NFS and the mount work.

- An NFS server gives each client a number for a file, and asks for the file by that number later. These are numbers between the kernel and the mount, not the inode numbers that `ls -i` shows. The mount does not keep them: it forgets a file when the kernel lets go of it, and it gives new numbers each time the store is mounted. So a client can read at first, and gets "Stale file handle" later. That is not damage in the store.
- If a directory above the mounted directory is shared with NFS, the clients see an empty directory at the place of the mount. The NFS server does not go into another file system, unless `crossmnt` or `nohide` is set in `/etc/exports`. Do not set them for the mount.

To read a store from another machine, use one of these:

- Share the mount with Samba (see above), or run the server ([05-server.md](05-server.md)).
- Share the directory of the store itself with NFS, read-only. The tars and their indexes are plain files, so NFS can carry them. On the other machine, read the store with the library ([04-library.md](04-library.md)), or mount it there with `tarstore mount` (Linux only). Run `pack`, `prune` and `seal` only on the machine that has the disk (see [03-safety.md](03-safety.md)). This way has not been tried yet.

## Running the mount as a service

With systemd, a unit like this one mounts the store at boot, before Samba starts. Change the paths and the user.

```ini
# /etc/systemd/system/tarstore-images.service
[Unit]
Description=tarstore mount of /data/images at /srv/images
After=local-fs.target
Before=smb.service

[Service]
ExecStart=/usr/local/bin/tarstore mount --user data /data/images /srv/images
# the command does not tell systemd when the store is mounted: wait for it here
ExecStartPost=/bin/sh -c 'until mountpoint -q /srv/images; do sleep 0.1; done'
KillSignal=SIGTERM
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

```bash
systemctl daemon-reload
systemctl enable --now tarstore-images
```

`ExecStartPost` waits until the store is mounted, so that Samba (`Before=smb.service`) starts only after that. On Debian and Ubuntu, the Samba service is `smbd.service`: write that in `Before=`. `systemctl stop tarstore-images` sends `TERM`, which unmounts the store, also when it comes right after the start. Use the path that `command -v tarstore` shows in `ExecStart`.

Without systemd (for example on CentOS 6), start the command in the background from a boot script such as `/etc/rc.local`, before Samba, and keep its messages in a log file:

```bash
nohup /usr/local/bin/tarstore mount --user data /data/images /srv/images \
      >> /var/log/tarstore-images.log 2>&1 &
```

## If the mount goes away

When the store is not mounted, DIR is the empty directory that was there before. A program that reads DIR then gets no error: it sees a directory with no files.

This happens in three cases:

- The command was stopped (Ctrl-C, `TERM`, `systemctl stop`, `fusermount -u`).
- The process that answers the kernel ended by itself: it failed, or the kernel stopped it because the server had no memory left. The command then unmounts DIR and ends with the exit status 1. If a signal stopped that process, the command writes `tarstore: the process that answers the kernel was stopped by the signal KILL: unmounting DIR`. With `Restart=on-failure`, systemd mounts the store again, but DIR is empty for a short time.
- The machine was started again (a reboot), and the store is not mounted yet.

**A program that removes what it does not find is dangerous here.** For example, `rsync --delete` from DIR to a copy removes every file of the copy when DIR is empty. A backup that keeps only the newest state loses its files in the same way.

So make every such program check the mount before it reads:

- **In a script,** stop if DIR is not a mount:

  ```bash
  mountpoint -q /srv/images || exit 1
  rsync -a --delete /srv/images/ /backup/images/
  ```

- **In a systemd unit,** bind the program to the service of the mount. It is then started only after the store is mounted, and stopped when the mount is stopped:

  ```ini
  [Unit]
  BindsTo=tarstore-images.service
  After=tarstore-images.service
  ```

- **When the command is run as root,** take away all rights from DIR before the store is mounted: `chmod 000 /srv/images`. While the store is mounted, this mode is not seen: the mount shows its own modes. When the store is not mounted, every user but root gets "Permission denied" in place of an empty directory. Root still sees an empty directory, so a program that runs as root needs one of the two checks above.

## What the mount shows

- Files have the mode 444 and directories 555, less `--umask` (default 022). With `--umask 027`, only the owner and the group can read. The owner and the group are those of the user who reads the store. A file that this user can not read in the store gives an error when it is read. A directory that this user can not read (r) gives "Permission denied" when it is listed, and one that this user can not enter (x) gives it also when a name in it is opened. If this user can not read the root of the store, the command unmounts it again at once, before anything is read, and ends with the exit status 1.
- A name that is both a file and a directory in the tars (a tar can hold both `a` and `a/b`) is shown as a directory.
- A file has the size and the time of its member in the tar, or of the file on the disk. A directory on the disk has its own time. A directory that is only in tars has no time of its own (a tar does not keep one): it shows the time when the store was mounted. The times of what is on the disk keep the part under one second; the times in a tar are whole seconds.
- The size of the mounted file system (as `df` shows it) is the size of the file system that the store is on, with nothing free, as nothing can be written. Samba needs a size that is not 0. The inodes (`df -i`) are those of the file system that the store is on.
- The names that `TarStore::Server` does not show are not shown here either (`desktop.ini`, `Thumbs.db`, `.DS_Store`, `._*`, and others; see [05-server.md](05-server.md)). Looking for such a name does not read the disk or an index.
- A name longer than 255 bytes is not shown. The kernel can not use it.
- The number of a file (its inode number) is made from its path (from its SHA-1). It is the same each time the store is mounted. Two paths get the same number only by a very small chance (for a million paths, about 1 in 18 million).

## Changes to the store

A directory, once listed, is remembered for `--cache` seconds (default 60). The size and the time of the files in it are answered from that listing. A file manager asks about each file it shows, one at a time, so this keeps a large directory fast.

Changes to the store (`seal`, `prune`, `repack`, new files) are seen after that time. The list of the tars of a directory is kept for the same time. The kernel, too, keeps what it was told about a file or a directory for `--cache` seconds. So a change to a name that was looked at a moment ago (a new version of a file after `repack`, for example) can take up to twice that time to be seen. With `--cache 0`, nothing is remembered, and every change is seen at once.

A file that is read while `prune` or `repack` works does not give an error: when its file or its tar is gone, the same content (the same size and time) is looked for again in the tars, and read from there. You do not need to unmount the store while they run. The disk space of a tar that `repack` removed comes back only when the mount closes it. See "Reading while seal, prune and repack run" in [02-store.md](02-store.md).

## How fast it is

Listing a large directory is fast, because a directory in a tar is listed from the index, without reading the tar. On one server (CentOS 7, Samba 4.10), listing a directory of 2385 files in a tar with `smbclient` took 1.4 seconds the first time, and 0.3 seconds the next time. In tests with the library, a directory in a tar was listed 1.6 to 8 times faster than a directory of the same files on the disk, where each file must be looked at.

One thread takes every request of the kernel and answers it at once, except a read of a large file: such reads go to 4 other threads (`--threads N` to change it). So while one user reads a large file, another user can still list a directory and open small files. With `--threads 0`, every request is answered in turn, by one thread. Which files count as large may change in a later version.

More threads for all requests would not be faster. Answering a request is mostly work in Ruby, and Ruby runs one thread at a time; with many small files read at once, such threads were 2 times slower in a test.

## How much memory it uses

The memory of the command grows with the number of files that programs have looked at, not with the size of the store. It is used for two things:

- **The listings that are remembered.** About 2,000,000 names are kept, in all directories together. When there are more, the oldest listings are dropped. The listing of the directory that was listed last is always kept, so one directory with more names than that is kept whole. A listing is not dropped when `--cache` seconds have passed: it stays until it is read again or until the oldest ones are dropped. With `--cache 0`, none is kept.
- **A table of the files and directories that the kernel knows.** The kernel asks for a file by a number, and the command must keep the path of each number until the kernel says that it no longer needs it. The kernel says so when it needs its own memory for something else, so a server with more memory keeps more of them.

So a store of 100 million files does not need more memory when programs read only a part of it. A program that looks at every file (`find`, `du`, `rsync`, a backup) makes the command use the most.

**The numbers here are from one machine only, and are given as a guide, not as a promise** (Linux 6.18, Ruby 3.3, 16 GB of memory, a test store with paths of 37 bytes and 20,000 files in a directory). Another kernel, another version of Ruby, longer paths or a different amount of memory give other numbers.

| What was done | Memory of the command |
|---|---|
| just mounted | 23 MB |
| `find` looked at each of 2 million files once | 650 to 670 MB in two runs (about 320 to 330 bytes for a file) |
| the same again, after more than `--cache` seconds | 760 MB |
| `find` listed 3 million files, with no look at each file | 370 MB; about 175 bytes for a name up to 2,000,000 names, then almost nothing more |

If the server has little memory and a program walks through the whole store, watch the memory of the command the first time. When the server has no memory left, the kernel stops the process that answers, and DIR is unmounted: see [If the mount goes away](#if-the-mount-goes-away).

## How it works

- `tarstore mount` runs `fusermount`, which mounts an empty FUSE file system at DIR and gives tarstore the open device `/dev/fuse`. The kernel then sends each request on that device (look up a name, list a directory, read part of a file), and tarstore writes the answers back.
- There are two processes. The first one mounts, waits for the signals, and unmounts. The second one answers the kernel: one thread takes the requests from `/dev/fuse`, and other threads read the large files. When the command is run as root with `--user`, the second one runs as that user, with that user's groups: the store is read with that user's rights, not root's.
- A file in a tar is read from its place in the tar, as the library reads it. Nothing is extracted.
- Requests that would change something (write, make a directory, remove, rename) are refused with "Read-only file system".

## Problems and their causes

Other problems are in [07-troubleshooting.md](07-troubleshooting.md).

| What you see | Cause | What to do |
|---|---|---|
| `fusermount: mountpoint is not empty` | FUSE 2 mounts only on an empty directory | mount on an empty directory |
| `tarstore: this user may not run PATH` (PATH is the `fusermount` or `fusermount3` that was found, for example `/usr/bin/fusermount`) | only the group `fuse` may run it | add the user to the group, and log in again |
| `fusermount: option allow_other only allowed if 'user_allow_other' is set in /etc/fuse.conf` | `--allow-other` by a user who is not root | add `user_allow_other` to `/etc/fuse.conf`, or mount as root with `--user` |
| `tarstore: fusermount was not found` | FUSE is not installed | install the package `fuse` or `fuse3` |
| `tarstore: run as root, give --user NAME ...` | root must say whose rights the store is read with | give `--user NAME` (`--user root` to read it as root) |
| `tarstore: the user NAME can not read the store ...` | that user can not open ROOT, or a directory above it | give the user the right to read, or choose another user |
| "Permission denied" on a directory in the mount | the user who reads the store can not read that directory on the disk | change the rights of the directory on the disk |
| Samba writes `dfree is broken on this system` | Fiddle can not be loaded, so the size is 0: Ruby 4.0 or later under Bundler without `gem "fiddle"` in the `Gemfile`, or a Ruby built without `libffi` | add `gem "fiddle"` to the `Gemfile`, or use a Ruby with Fiddle; reading still works |
| `warning: fiddle used to be loaded from the standard library, but is not part of the default gems since Ruby 4.0.0` (once, when the mount starts) | Ruby 4.0 or later under Bundler, without `gem "fiddle"` in the `Gemfile`: the size of the mount is 0 | add `gem "fiddle"` to the `Gemfile`; the mount works without it, and reading is not changed |
| `Transport endpoint is not connected` | the command was stopped with `KILL`, so it could not unmount | `fusermount -u -z DIR`, then mount again |
| `tarstore: the process that answers the kernel was stopped by the signal KILL: unmounting DIR` | something stopped the process that answers; the kernel does this when the server has no memory left | look at the log of the kernel (`dmesg`) for "Out of memory"; mount again |
| DIR is empty, with no error | the store is not mounted: the command was stopped, or it ended by itself | see [If the mount goes away](#if-the-mount-goes-away); look at the messages of the command (`journalctl -u tarstore-images`) |
| a Mac shows some names twice in a large directory of the share | the Mac reads several directories at once and mixes them up; not tarstore | see [07-troubleshooting.md](07-troubleshooting.md#a-mac-shows-names-twice-in-a-directory-shared-with-samba) |
| new files do not appear at once | a listing is remembered for `--cache` seconds (up to twice that for a file already looked at) | wait, or mount with a smaller `--cache` |
