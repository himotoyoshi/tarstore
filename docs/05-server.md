# Serving over HTTP

`TarStore::Server` is a Rack application that serves a store. It needs no other gem. It does not need rack either.

```ruby
# config.ru
require "tarstore/server"
run TarStore::Server.new("/data/images", depth: 2)
```

Start it with a Rack server, in the directory of `config.ru`. For example, with puma (`gem install puma`):

```
$ puma -b tcp://127.0.0.1:8080 config.ru
```

or with `rackup -o 127.0.0.1 -p 8080` (from the `rackup` gem, which uses any Rack server that is installed). Then `http://localhost:8080/` shows the root of the store.

With `-b tcp://127.0.0.1:8080`, the Rack server takes connections only from this machine. Without it, puma takes connections from every network.

The URL path is the path in the store. For example, `/2021/11/30/2350.png` is read from `2021/11.tar` or from the file `2021/11/30/2350.png`. If both exist, the server uses the file that is not in a tar, as every reader of the store does.

**The server has no authentication and no TLS.** Anyone who can connect can read every file and list every directory. So the server answers only requests that come from its own machine, unless you give `allow_remote: true`. Before you give it, read [Answering other machines](#answering-other-machines).

## Answering other machines

A request that comes from another machine gets 403. This is so even when the Rack server takes connections from every network.

There are two ways to let other machines read the store:

- **Put a reverse proxy (nginx, Apache) on the same machine, in front of the server.** Nothing changes in `config.ru`: the proxy connects from this machine. The proxy decides who can connect, and it can add passwords and TLS. Keep the Rack server on `127.0.0.1`. If it also takes connections from the network, nothing is lost: those requests get 403.
- **Give `allow_remote: true`.** Then the server answers every machine that can connect. Do this only on a network where everyone may read every file, or behind a firewall that limits who can connect.

```ruby
# config.ru
require "tarstore/server"
run TarStore::Server.new("/data/images", depth: 2, allow_remote: true)
```

A reverse proxy on another machine also needs `allow_remote: true`. Then limit the Rack server with a firewall, so that only the proxy can connect.

The server looks at the address of the other end of the connection (`REMOTE_ADDR`), not at headers such as `X-Forwarded-For`. The addresses of this machine are `127.x.x.x` and `::1`. A request with no address, as some Rack servers give for a Unix socket, is taken as this machine. A request that this machine sends to its own network address (not to `localhost` or `127.0.0.1`) comes from that address, so it gets 403 too.

This check keeps the server from being open to a network by mistake. It is not a protection against an attack, and there are two things that it does not see:

- **A program on this machine that passes connections on.** With `ssh -L` or `ssh -R`, `socat`, or the port forwarding of some containers, a request of another machine comes from `127.0.0.1`. It is answered.
- **A web page in a browser on this machine.** The server does not look at the `Host` header. A site can change the address of its own name to `127.0.0.1` (this is called DNS rebinding). Its page in the browser may then read the store. This has not been tried with a browser. If the files must stay private, do not run the server on a machine where people browse the web.

## Running the server

- **Run the server as a user that can only read the store**, not as root.
- **The server writes nothing**, neither in the store nor in an index directory. Indexes are made by `pack`, `seal` and `tarstore index`. If these commands write to an index directory, give the server the same index directory. Set it with `index_dir:` in `tarstore.yml` (every command and the server read it), or give `index_dir:` to `TarStore::Server.new`.
- After an index is made for a tar, the tar is shown as a directory within `listing_ttl` seconds (60 by default). You do not need to restart the server. When an index is removed, the change may take effect only after the open tar is closed. This happens when `cache_size` makes the server close it, or when the server restarts.
- When `repack` makes a new tar, the server reads files from the new tar at once. It does not wait for `listing_ttl`.
- You do not need to stop the server while `seal`, `prune`, `repack` or `tarstore index` run: it gives the same files with the same contents at every moment. The disk space of a tar that `repack` removed comes back only when the server closes it. See "Reading while seal, prune and repack run" in [02-store.md](02-store.md).
- There is no authentication and no TLS. See [Answering other machines](#answering-other-machines).
- The server works with threaded servers (puma) and with thin. It keeps open tars, up to `cache_size` of them.

## Options of TarStore::Server.new

```ruby
TarStore::Server.new(root_or_store,
                     types:         { ".grib2" => "application/octet-stream" },
                     cache_control: "public, max-age=86400",
                     inline_limit:  1 << 20,
                     listing:       :html,
                     index_dir:     "/var/cache/tarstore")
```

| Option | Meaning |
|---|---|
| `types` | more content types, by extension. Write the extension in lower case: the extension of a request is changed to lower case before it is looked up. |
| `cache_control` | the `Cache-Control` header for files that come from a tar. The default is `"public, max-age=86400"`. `nil` sends no header. Files that are not in a tar get no `Cache-Control`. |
| `inline_limit` | files up to this size are read in one piece. Larger files are sent 64KB at a time. The default is 1MB. |
| `listing` | the format of a directory listing when the request does not ask for one: `:html` (the default) or `:json`. `:none` turns listings off (see [Turning listings off](#turning-listings-off)). |
| `allow_remote` | answer requests that come from other machines (see [Answering other machines](#answering-other-machines)). The default is false: such a request gets 403. |
| `ignore` | names that are never shown. The default is `TarStore::Ignore::DEFAULT`. `[]` shows everything. |
| `follow_links` | follow symbolic links (passed to the store; see [Showing several stores through links](#showing-several-stores-through-links)). The default is false. |
| others | passed to `Store.new`: `depth`, `index_dir`, `cache_size`, `listing_ttl`, `time_pattern`, `time_skip`, `time_zone`. |

The first argument is the root directory of a store, or a `TarStore::Store`. If you give a `Store`, give no store options. They are refused with an `ArgumentError`.

## Using the server inside Sinatra

```ruby
# inside Sinatra
SERVER = TarStore::Server.new("/data/images", depth: 2)
get "/images/*" do
  SERVER.call(env.merge("SCRIPT_NAME" => env["SCRIPT_NAME"] + "/images",
                        "PATH_INFO"   => env["PATH_INFO"].delete_prefix("/images")))
end
```

Sinatra passes the address of the client in `env`. So if other machines use the Sinatra application, give `allow_remote: true` here too.

Pass `PATH_INFO` as it came in. Do not pass `params[:splat]`: Sinatra has already decoded the `%XX` in it, and the server decodes it a second time.

## Which requests the server answers

- The server answers `GET`, `HEAD` and `OPTIONS`. Every other method (`PUT`, `DELETE`, `PROPFIND`, and so on) gets 405. There is no WebDAV: to show a store as a directory, mount it on Linux (see [06-mount.md](06-mount.md)).
- The path is percent-decoded and used as bytes. So names that are not valid UTF-8 can be fetched.
- A request for a directory without the trailing `/` gets a 301 redirect to the same path with the `/`. With `listing: :none` it gets 404.
- These paths get 404:
  - paths with `..`, `.`, an empty component or a NUL byte;
  - the names that a store keeps for itself (`.tarstore-*`, `tarstore.yml`, `.tarstore.lock`, `.tarstore.snapshot`, and `*.tar`, `*.tar.idx`, `*.tar.list`, `*.tar.par2`, `*.tar.repack`, `*.tar.repack.idx` at the tar level; see [02-store.md](02-store.md));
  - anything behind a symbolic link (unless `follow_links` is set; see below).
- There is one exception: a tar at the tar level that has no index that fits it. It is listed and served as one plain file, `NAME.tar` (`application/x-tar`, and `Range` works). The names inside it get 404. With `listing: :none` the tar itself also gets 404. A tar with an index is shown as a directory. So a listing shows which tars still need `tarstore index`.
- Some systems look for certain names by themselves in every directory of a tree that they mount (for example, a Mac that mounts the server with `rclone`): `._*`, `.DS_Store`, `.Spotlight-V100`, `.Trashes`, `desktop.ini`, `Thumbs.db`, and some more (the `ignore` option). A path with such a name in any component gets 404, in any letter case, and the server does not look at the disk for it. Listings leave these names out too. This changes only what the server shows: `tarstore list` and `tarstore cat` still show such files.

## What a file response contains

- `Content-Type` comes from the extension. An unknown extension gives `application/octet-stream`.
- `Last-Modified` comes from the time of the file. `ETag` comes from the time and the size. So a file keeps its `ETag` when it is moved from a plain file into a tar.
- `If-None-Match` and `If-Modified-Since` give 304 when the file has not changed. If both are sent, only `If-None-Match` is used.
- A `Range` with one range gives 206. A range that starts after the end of the file gives 416. A `Range` with several ranges, or an `If-Range` that does not match the `ETag`, gives the whole file with 200.
- A damaged tar gives 500. So does an error of the disk while reading. A file larger than `inline_limit` is opened before the status is sent, so a file that can not be opened, or a tar that is shorter than its index says, gives 500 too. An error that comes later, while such a file is sent, can only cut the answer short. A directory of the store that the user of the server may not read gives 500 as well, for its listing and for the files in it: it is not "not found", so a program that copies the tree does not leave it out without an error. (The listing of the directory above still shows its name, and the path without the final `/` still gets 301.) The reason is written to `rack.errors`, and tells the two apart. The server does not remember a failure: each request reads again, so an error that went away gives 200 again, and a damaged tar gives 500 each time. Run `tarstore verify` on the tar to know which it is.

## Directory listings

A path that ends in `/` gives one level of the store as an HTML page or as JSON. Files that are not in a tar and files in tars are merged into one list.

The server decides the format in this order:

1. `?format=json` or `?format=html` in the URL.
2. `Accept` contains `application/json`: JSON.
3. `Accept` contains `text/html` (browsers send it): HTML.
4. Otherwise, the `listing:` option of the server (`:html` by default).

A type in `Accept` with `q=0` is not counted. A request with no `Accept`, or with only `*/*`, asks for neither format. So a browser, curl, wget and rclone all get the HTML page. A program that wants JSON must ask for it by name. The response has `Vary: Accept` and `Cache-Control: no-cache`.

### The HTML listing

The page has the same layout as the index pages of Apache. It has the title "Index of /path/" and a table with the columns Name, Last modified and Size. The table has a "Parent Directory" row (not at the root), directories come first, and every name is a link. Files that are not in a tar and files in a tar look the same.

- Sizes are short, in the same form as Apache (`47K`, `3.1M`). The exact number of bytes is shown when the mouse pointer is on the size.
- The column headings sort the table. They use the same query as Apache: `?C=N` (name), `?C=M` (last modified) or `?C=S` (size), with `;O=A` (ascending) or `;O=D` (descending). Directories always stay first.
- Below the table, the page shows the number of directories and files, and the version of tarstore.
- The page uses no outside files (no CSS files, JavaScript or images). A short `<style>` is inside the page, with a dark mode.
- Links are relative. Every byte outside `A-Z a-z 0-9 - . _ ~` is written as `%XX`, so names that are not valid UTF-8 can be followed.
- A tar without an index is shown as the file `NAME.tar`. Its row has the mark `(no index)` after the link. The mark warns that the file may be some gigabytes large, and it makes a missing index easy to see. The mark is outside the link, so tools that read only the links see the name `NAME.tar` without change. The JSON listing has no such mark.
- Tools that mount the page skip the sorting links and the parent link, as they do on Apache.

Some tools mount an Apache-style index page by reading its links: `rclone` with its `http` backend, and `httpdirfs`. These were tried and work: listing and copying a store with `rclone`, and mounting a store on a Mac with `rclone nfsmount ... --read-only -o rdonly`. Without `-o rdonly`, macOS tries to write `._` files, and Quick Look stops responding. `rclone mount` on Linux and `httpdirfs` have not been tried yet.

### The JSON listing

```
GET /2021/11/30/?format=json

{"path":"2021/11/30/","dirs":[],"files":[{"name":"2350.png","size":26,"mtime":1638942082}]}
```

`path` is `""` at the root. `mtime` is in seconds since 1970 (Unix time). In a name that is not valid UTF-8, the invalid bytes are shown as `?`. The file can still be fetched: write its bytes as `%XX` in the URL.

To send JSON when the request does not ask for a format, create the server with `listing: :json`.

### Turning listings off

```ruby
run TarStore::Server.new("/data/images", depth: 2, listing: :none)
```

With `listing: :none`, the server gives no listing, whatever the request asks for. Only a person who knows the path of a file can fetch it. The files are still not secret: anyone who learns a path can fetch the file.

- Every directory gets 404, with or without the trailing `/`. This includes the root. The answer is the same as for a path where nothing exists. So a client can not tell a directory from a missing path. (A 403 or a redirect would tell it.)
- A tar without an index is not served as a file. Its name is easy to guess, and it contains all of its files.
- Files are served in the same way as before, with `Range`, `ETag` and 304.

This is not access control. It only hides names. Names made from times, for example `2021/11/30/2350.png`, are easy to guess. Hiding names helps only when the names have a part that can not be guessed. Names can also become known in other ways: as URLs in `Referer` headers, in access logs, in proxies and caches (`cache_control` is still `public` by default), and in links sent to other people. A 200 or a 404 also tells whether a file exists. Who may see which files must still be decided by what stands in front of the server (see [Running the server](#running-the-server)).

## Showing several stores through links

One server can show stores that are kept in different places. Make a directory of symbolic links to the stores, and use `follow_links: true`:

```ruby
# /srv/hub/images -> /data/images (depth 1), /srv/hub/cam -> /mnt/usb/cam (depth 2)
run TarStore::Server.new("/srv/hub", follow_links: true)
```

- Links to files and directories are followed to any place. There is one exception: a link back to a directory on the path from the root to the link (for example `ln -s .. up`, or two links that point at each other in a ring). Such a link is not listed, and its paths get 404. This makes `find`, `wget -r` and `rclone` come to an end. The server does not stop a directory that can be reached by different paths. For example, links that point at each other, or several links to one directory at each level, make the tree finite but very large: each level multiplies the number of paths (two links on each of 12 levels give 4096 paths). Do not make such links, and do not make a link to `/`.
- A tar file that is itself a link is still not opened.
- Put no `tarstore.yml` in the hub directory, and do not pass `depth`. Without a depth, a tar with an index is read as a tar at any level, so stores with different depths can be in one hub. With a depth, the tars of a store that are not at that level are shown as the plain files `NAME.tar` and `NAME.tar.idx`.
- The names that a store keeps for itself (its `tarstore.yml`, tars and indexes) stay hidden. The server decides this by the name in the path. A link with another name (for example `conf -> .../tarstore.yml`) shows the file it points to, like any other file.
- On a file system that ignores letter case, other spellings of a name are found too (for example `/IMAGES/...`). The names that a store keeps for itself stay hidden in any letter case.
- Put the indexes in the same directory as the tars, or set `index_dir:` in `tarstore.yml` of each store. An index in a directory given only by `--index-dir` (or `index_dir:`) is found by the real path of the tar (every link on the way resolved).
- Anyone who can write in the hub or in a store can make any file of the machine visible with one link. Use this feature only where that is not a problem.

This was tried with `rclone` (`http`). One of the stores had a link back up. It listed every file once and then stopped.

## Memory use of the server

The server keeps little in memory, and that amount has a limit.

- An index is not loaded into memory. The server searches it on the disk by bisection, so it keeps only a file handle, however many lines the index has.
- At most `cache_size` tars (64 by default) are kept open. When there are more, the tar that was used least recently is closed.
- The server remembers which tars a directory has. The number of directories it remembers is limited, and each entry is dropped after `listing_ttl` seconds.
- A file up to `inline_limit` (1MB by default) is read as one string. A larger file is sent 64KB at a time.

Some requests use more memory while they run:

- The listing of a directory is collected completely before it is sent. The HTML page and the JSON are each built as one string, so that the answer can give its length (`Content-Length`), for `HEAD` too. A directory with tens of thousands of entries needs some megabytes.

These amounts add up over the requests that are served at the same time. Ruby gives little memory back to the system, so the process stays near its highest memory use. It does not keep growing. A tar without an index is never scanned, so no index is ever built in memory.
