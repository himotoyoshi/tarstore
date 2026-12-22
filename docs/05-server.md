# Serving over HTTP

`TarStore::Server` is a Rack application that serves a store. It needs no other gem. It does not need rack either.

```ruby
# config.ru
require "tarstore/server"
run TarStore::Server.new("/data/images", depth: 2)
```

Start it with a Rack server, in the directory of `config.ru`. For example, with puma (`gem install puma`):

```
$ puma -p 8080 config.ru
```

or with `rackup -p 8080` (from the `rackup` gem, which uses any Rack server that is installed). Then `http://localhost:8080/` shows the root of the store. For WebDAV under puma, see [Mounting a store with WebDAV](#mounting-a-store-with-webdav) below.

The URL path is the path in the store. For example, `/2021/11/30/2350.png` is read from `2021/11.tar` or from the file `2021/11/30/2350.png`. If both exist, the server uses the file that is not in a tar, as every reader of the store does.

**The server has no authentication and no TLS.** Anyone who can connect can read every file and list every directory. Before you start it on a network, read [Running the server](#running-the-server).

## Running the server

- **Run the server as a user that can only read the store**, not as root.
- **The server writes nothing**, neither in the store nor in an index directory. Indexes are made by `pack`, `seal` and `tarstore index`. If these commands write to an index directory, give the server the same index directory. Set it with `index_dir:` in `tarstore.yml` (every command and the server read it) or with `TARSTORE_INDEX_DIR`.
- After an index is made for a tar, the tar is shown as a directory within `listing_ttl` seconds (60 by default). You do not need to restart the server. When an index is removed, the change may take effect only after the open tar is closed. This happens when `cache_size` makes the server close it, or when the server restarts.
- A file that is read is taken from the new tar at once: a new tar made meanwhile (by `repack`) is not passed over for `listing_ttl`.
- You do not need to stop the server while `seal`, `prune`, `repack` or `tarstore index` run: it gives the same files with the same contents at every moment. The disk space of a tar that `repack` removed comes back only when the server closes it. See "Reading while seal, prune and repack run" in [02-store.md](02-store.md).
- There is no authentication and no TLS. Limit who can connect with a firewall, or put a reverse proxy (nginx, Apache) in front of the server.
- The server works with threaded servers (puma) and with thin. It keeps open tars, up to `cache_size` of them. For WebDAV under puma 6 or later, see [Mounting a store with WebDAV](#mounting-a-store-with-webdav).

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

Pass `PATH_INFO` as it came in. Do not pass `params[:splat]`: Sinatra has already decoded the `%XX` in it, and the server decodes it a second time. A Sinatra `get` route also passes on only `GET` and `HEAD`, so WebDAV does not work through it.

## Which requests the server answers

- The server answers `GET` and `HEAD`, and for WebDAV `OPTIONS` and `PROPFIND`. Every other method (`PUT`, `DELETE`, `MKCOL`, `LOCK`, and so on) gets 405.
- The path is percent-decoded and used as bytes. So names that are not valid UTF-8 can be fetched.
- A request for a directory without the trailing `/` gets a 301 redirect to the same path with the `/`. With `listing: :none` it gets 404.
- These paths get 404:
  - paths with `..`, `.`, an empty component or a NUL byte;
  - the names that a store keeps for itself (`.tarstore-*`, `tarstore.yml`, `.tarstore.lock`, `.tarstore.snapshot`, and `*.tar`, `*.tar.idx`, `*.tar.list`, `*.tar.par2`, `*.tar.repack`, `*.tar.repack.idx` at the tar level; see [02-store.md](02-store.md));
  - anything behind a symbolic link (unless `follow_links` is set; see below).
- There is one exception: a tar at the tar level that has no index that fits it. It is listed and served as one plain file, `NAME.tar` (`application/x-tar`, and `Range` works). The names inside it get 404. With `listing: :none` the tar itself also gets 404. A tar with an index is shown as a directory. So a listing shows which tars still need `tarstore index`.
- Some systems look for certain names by themselves when they mount a share: `._*`, `.DS_Store`, `.Spotlight-V100`, `.Trashes`, `desktop.ini`, `Thumbs.db`, and some more (the `ignore` option). A path with such a name in any component gets 404, in any letter case, and the server does not look at the disk for it. Listings leave these names out too. This changes only what the server shows: `tarstore list` and `tarstore cat` still show such files.

## What a file response contains

- `Content-Type` comes from the extension. An unknown extension gives `application/octet-stream`.
- `Last-Modified` comes from the time of the file. `ETag` comes from the time and the size. So a file keeps its `ETag` when it is moved from a plain file into a tar.
- `If-None-Match` and `If-Modified-Since` give 304 when the file has not changed. If both are sent, only `If-None-Match` is used.
- A `Range` with one range gives 206. A range that starts after the end of the file gives 416. A `Range` with several ranges, or an `If-Range` that does not match the `ETag`, gives the whole file with 200.
- A damaged tar gives 500. So does an error of the disk while reading. The reason is written to `rack.errors`, and tells the two apart. The server does not remember a failure: each request reads again, so an error that went away gives 200 again, and a damaged tar gives 500 each time. Run `tarstore verify` on the tar to know which it is.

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
- WebDAV is off. `PROPFIND` gets 405. `OPTIONS` answers `Allow: OPTIONS, GET, HEAD` without a `DAV` header, so a client does not try to mount the store.
- A tar without an index is not served as a file. Its name is easy to guess, and it contains all of its files.
- Files are served in the same way as before, with `Range`, `ETag` and 304.

This is not access control. It only hides names. Names made from times, for example `2021/11/30/2350.png`, are easy to guess. Hiding names helps only when the names have a part that can not be guessed. Names can also become known in other ways: as URLs in `Referer` headers, in access logs, in proxies and caches (`cache_control` is still `public` by default), and in links sent to other people. A 200 or a 404 also tells whether a file exists. You still have to decide who may see what in front of the server (see [Running the server](#running-the-server)).

## Mounting a store with WebDAV

The server supports WebDAV class 1, read-only (`DAV: 1`, no locks). So a store can be mounted as a read-only directory.

```bash
mount_webdav -S -o rdonly http://host:9292/ /Volumes/images   # macOS
```

```bash
rclone lsl --webdav-url http://host:9292/ :webdav:
```

In the Finder, "Connect to Server" with `http://host:9292/` does the same.

**With puma 6 or later**, add `supported_http_methods :any` to the puma config (`puma -C puma.rb`). Without it, puma itself answers `PROPFIND` with 501, and the request never reaches the server. Then no WebDAV client can list a directory. (This was tried with puma 7.1 and 8.1. WEBrick passes `PROPFIND` to the server.)

```ruby
# puma.rb
supported_http_methods :any
```

- `PROPFIND` accepts `Depth: 0` or `Depth: 1`. `Depth: infinity`, or no `Depth` header, gets 403 (`propfind-finite-depth`). The server does not walk a whole tree for one request.
- The body may ask for `allprop`, `propname`, or some `prop`s. An empty body means `allprop`. The server reads only the elements and their namespaces. Namespace declarations have the same scope as in XML. Comments and CDATA are skipped. The body may be up to 64KB: a larger body gets 413, and a body that can not be read gets 400. A request may ask for at most 64 properties.
- A file has `resourcetype`, `getcontentlength`, `getlastmodified`, `getetag` (the same value as `GET` gives), `getcontenttype` and `displayname`. A directory has only `resourcetype` and `displayname`. A directory has no time, because the server would have to look into every directory below it.
- `href` starts with `SCRIPT_NAME`, without any change. Pass `SCRIPT_NAME` percent-encoded, as Rack does. In the rest of the path, every byte outside `A-Za-z0-9-._~/` is written as `%XX`, so every name can be sent back in a request. A name that is not valid UTF-8, or that has a character XML can not hold, has no `displayname`.
- The answer to `Depth: 1` is sent one entry at a time.

These clients were tried:

- macOS `mount_webdav`. It mounts read-only even without `-o rdonly`, because the server has no locks. Files in tars read back byte for byte. The `._` names that it asks for get 404, and the server does not look at the disk for them.
- `rclone` with its `webdav` backend: list and copy work, and writes are refused. With the `http` backend, `rclone` sends one `HEAD` per file to get sizes and times. With the `webdav` backend, it gets them for a whole directory in one `PROPFIND`.

Windows has not been tried.

## Showing several stores through links

One server can show stores that are kept in different places. Make a directory of symbolic links to the stores, and use `follow_links: true`:

```ruby
# /srv/hub/images -> /data/images (depth 1), /srv/hub/cam -> /mnt/usb/cam (depth 2)
run TarStore::Server.new("/srv/hub", follow_links: true)
```

- Links to files and directories are followed to any place. There is one exception: a link back to a directory on the path from the root to the link (for example `ln -s .. up`, or two links that point at each other in a ring). Such a link is not listed, and its paths get 404. So that `find`, `wget -r` and `rclone` stop at some point. The server does not stop a directory that can be reached by different paths. For example, links that point at each other, or several links to one directory at each level, make the tree finite but very large: the number of paths grows with the number of ways (two links on each of 12 levels give 4096 paths). Do not make such links, and do not make a link to `/`.
- A tar file that is itself a link is still not opened.
- Put no `tarstore.yml` in the hub directory, and do not pass `depth`. Without a depth, a tar with an index is read as a tar at any level, so stores with different depths can be in one hub. With a depth, the tars of a store that are not at that level are shown as the plain files `NAME.tar` and `NAME.tar.idx`.
- The names that a store keeps for itself (its `tarstore.yml`, tars and indexes) stay hidden. The server decides this by the name in the path. A link with another name (for example `conf -> .../tarstore.yml`) shows the file it points to, like any other file.
- On a file system that ignores letter case, other spellings of a name are found too (for example `/IMAGES/...`). The names that a store keeps for itself stay hidden in any letter case.
- Put the indexes in the same directory as the tars, or set `index_dir:` in `tarstore.yml` of each store. An index in a directory given only by `--index-dir` or `TARSTORE_INDEX_DIR` is found by the real path of the tar (every link on the way resolved).
- Anyone who can write in the hub or in a store can make any file of the machine visible with one link. Use this feature only where that is not a problem.

This was tried with `rclone` (`http` and `webdav`) and with `find` on a macOS WebDAV mount. One of the stores had a link back up. Each tool listed every file once and then stopped.

## Memory use of the server

The server keeps little in memory, and that amount has a limit.

- An index is not loaded into memory. The server searches it on the disk by bisection, so it keeps only a file handle, however many lines the index has.
- At most `cache_size` tars (64 by default) are kept open. When there are more, the tar that was used least recently is closed.
- The server remembers which tars a directory has. The number of directories it remembers is limited, and each entry is dropped after `listing_ttl` seconds.
- A file up to `inline_limit` (1MB by default) is read as one string. A larger file is sent 64KB at a time.

Some requests use more memory while they run:

- The listing of a directory is collected completely before it is sent. The HTML page and the JSON are each built as one string, so that the answer can give its length (`Content-Length`), for `HEAD` too. A directory with tens of thousands of entries needs some megabytes.

These amounts add up over the requests that are served at the same time. Ruby gives little memory back to the system, so the process stays near its highest memory use. It does not keep growing. A tar without an index is never scanned, so no index is ever built in memory.
