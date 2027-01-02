# tarstore

Embed tar archives in an ordinary directory tree, and read the files in them as ordinary files, by their paths, without extracting. tarstore also maintains such a tree: it packs finished directories into tars, and it checks each tar before it removes the files that the tar holds. The tars stay plain — `tar xf` still works.

A tree that tarstore reads in this way is called a store. Here is a store of images, kept in one directory for each month, as it is on the disk. `depth: 2` in `tarstore.yml` says that the directories two levels below `images/` (the months) are the ones that become tars:

```
images/
├── tarstore.yml          the settings of the store (depth: 2)
├── 2020/
│   ├── 11.tar            the files of 2020/11, in a tar
│   ├── 11.tar.idx        its index
│   ├── 12.tar            the files of 2020/12, in a tar
│   └── 12.tar.idx
└── 2021/
    ├── 09.tar            the files of 2021/09, in a tar; the files are also still in 09/
    ├── 09.tar.idx
    ├── 09/
    │   └── 01/0000.png ...
    └── 10/               2021/10, still being written: no tar yet
        └── 01/0000.png ...
```

And as the store shows it: the same paths, in a tar or not.

```
2020/11/01/0000.png ...
2020/12/01/0000.png ...
2021/09/01/0000.png ...
2021/10/01/0000.png ...
```

When a file is both in a tar and on the disk (as in `2021/09`), readers read the file on the disk.

tarstore has a command, `tarstore`, to manage a store, and a Ruby library to read it.

- The tars are ordinary GNU tar files, not compressed: `tar xf` extracts them without tarstore.
- A sorted text index (`NAME.tar.idx`) is beside each tar. To read one file, tarstore finds it in the index and reads only that part of the tar.
- The tree can be served over HTTP, as a Rack application, or mounted as a read-only directory on Linux (FUSE), for example to share it with Samba.
- Pure Ruby, no other gems. Linux, BSD and macOS (Windows is not supported). The mount works on Linux only.
- A file is removed from the tree only after tarstore checked that the tar holds the same content.

## Why tarstore was made, and for what data

Some data is made of many small files of 10 to 100 KB each: images from webcams and weather charts, CSV files from instruments, GIS TIFF files. When there are tens of millions of such files, backups, removing files and counting files become slow, only because there are so many files. If the files are put into tars, for example one tar for each camera and year, there are much fewer files. But the programs that read the files need to read one file at a time, by its name.

tarstore does both. It puts the files into tars, so there are thousands of times fewer files. Each file can still be read by its path, through the library or the server, without extracting the tar.

tarstore is useful for data like this:

- **Many small files.** The problem is the number of files. tarstore does not help with a few large files.
- **Files that are not changed after they are written.** New files can be added: they stay as ordinary files, and older directories become tars. tarstore is not useful if old files are changed or removed one by one.
- **Files that are read by name**, for example "the image at this time".
- **Files in directories by day, month or year**, so that nothing is written to old directories after some time.

Programs must read the files through the library, the server, or the mount (Linux). A program that opens a path in the store itself can not read a file inside a tar.

## Install

tarstore needs Ruby 2.6 or later.

```bash
gem install tarstore
```

Or, with Bundler, add this line to your `Gemfile`:

```ruby
gem "tarstore"
```

## Usage

The examples use the tree `images/` from above, before anything in it was packed.

### 1. Pack a directory, then remove its files

Do these steps in this order. Pack only a directory that is closed: no program writes to it any more (here, a past month). Stop the programs that write to it before you start.

```bash
tarstore pack images/2020/11
```

This makes `images/2020/11.tar` and its index `images/2020/11.tar.idx`. The files in `images/2020/11/` are not changed.

```bash
tarstore verify images/2020/11.tar
```

This reads the whole tar and checks it.

Then make a backup of the tar and its index. After `prune`, the tar is the only copy of the files, and tarstore makes no backup.

```bash
tarstore prune --dry-run images/2020/11
```

This only shows which files would be removed. Nothing is removed yet.

```bash
tarstore prune images/2020/11
```

This removes the files in `images/2020/11/` that `11.tar` holds. A file is removed only if it has the same content as in the tar. The directories that are then empty are removed too, `images/2020/11/` included: the files are now read from `11.tar`, by the same paths (step 2).

### 2. Read the files

A file is read by the same path as before `pack` and `prune`, whether it is now in a tar or not. There are several ways to read it.

From the command line:

```
$ tarstore list images/2020/11
images/2020/11/01/0000.png
images/2020/11/01/0001.png
...
$ tarstore cat images/2020/11/01/0000.png > 0000.png
```

From Ruby (see [docs/04-library.md](docs/04-library.md)):

```ruby
require "tarstore"

store = TarStore::Store.new("images")
store.read("2020/11/01/0000.png")
```

Over HTTP, as a Rack application (see [docs/05-server.md](docs/05-server.md); the server has no authentication, and answers only its own machine unless told otherwise):

```ruby
# config.ru
require "tarstore/server"
run TarStore::Server.new("images")
```

On Linux, as a read-only directory that any program can read (see [docs/06-mount.md](docs/06-mount.md)):

```
# tarstore mount --user data images /srv/images
```

### 3. When new files keep coming

If new directories are added every day or month, put a file `tarstore.yml` at the top of the tree. It tells tarstore which directories become tars, and when:

```yaml
# images/tarstore.yml
depth: 2              # the directories two levels below images/ become tars
seal_after: 259200    # pack a directory when nothing was written to it for 3 days
```

Then these commands work on the whole tree:

```bash
tarstore seal images             # pack the directories that are no longer written to
tarstore prune --store images    # remove the files that the tars hold
tarstore status images           # for each directory: packed or not, and what to do next
```

Run `tarstore seal` regularly, for example every day from cron. See [docs/02-store.md](docs/02-store.md) for the settings and for how a store is kept.

## Getting the files back without tarstore

If something looks wrong in a store, read "Before you try anything" in [docs/07-troubleshooting.md](docs/07-troubleshooting.md) first.

The tars are ordinary GNU tar files, not compressed, and the indexes are text files. To get the files back, only `tar` is needed, on any machine. Run `tar` in the directory that holds the tars: the names in a tar start with the name of the directory.

Always tell `tar` not to write over a file that is already there. A file still in the directory (`10/...`) may be newer than the one in the tar, because the store shows it before the file in the tar. Without this option, `tar` writes the older file over it.

For example, for `2021/10.tar`:

```bash
cd images/2021
tar xf 10.tar --skip-old-files    # GNU tar; with bsdtar (macOS), use -k
```

The index is not needed to extract the files. It is a sorted text file, with one line for each file in the tar: the name, the offset, the size, the time and the sha256 of the contents (see "The index file of a tar" in [docs/02-store.md](docs/02-store.md)).

## Documentation

In the order to read them:

1. [docs/01-commands.md](docs/01-commands.md): the commands
2. [docs/02-store.md](docs/02-store.md): stores (files and tars together, `seal`, `prune`)
3. [docs/03-safety.md](docs/03-safety.md): what is covered, and what is not (read this before you let tarstore remove anything)
4. [docs/04-library.md](docs/04-library.md): the Ruby API
5. [docs/05-server.md](docs/05-server.md): serving over HTTP
6. [docs/06-mount.md](docs/06-mount.md): mounting a store as a directory (Linux, FUSE), and sharing it with Samba
7. [docs/07-troubleshooting.md](docs/07-troubleshooting.md): problems that you may meet, and what to do
8. [docs/08-par2.md](docs/08-par2.md): using tarstore with par2, to repair damaged tars

## Status

The author uses tarstore on an archive of 7 TB, where more than 100 million files became 2.9 million, in tars of a few GB each. `pack`, `verify` and `prune` have been run on it many times.

This covers the use shown in this README. Other uses are less tested: try them on a copy of your data first.

## Credits

tarstore is designed and maintained by himotoyoshi. The code was written with AI coding tools, and checked by the test suite and by real use.

## License

MIT. tarstore comes with no warranty: keep a backup of your data (see [docs/03-safety.md](docs/03-safety.md)).
