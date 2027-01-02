# Changelog

## 2.0.0 (not released yet)

Removed:

- WebDAV in `TarStore::Server`: `PROPFIND` now gets 405, and `OPTIONS` no longer sends a `DAV` header. To show a store as a directory, use `tarstore mount` (Linux).
- The environment variable `TARSTORE_INDEX_DIR`: it is no longer read. Give `--index-dir`, the argument `index_dir:`, or `index_dir:` in `tarstore.yml`.
- `verify` no longer compares a tar with `NAME.tar.list`. The name is still kept for the store, so such a file is not shown or packed.
- `snapshot --skip-unreadable` and `--unreadable-log`, with the exit status 3. A file that can not be read makes its directory fail, as it did without the option. A copy that version 1.0.0 began with `--skip-unreadable` and did not finish must be made again.
- In the library, the same for `TarStore.snapshot`: `skip_unreadable:`, `unreadable_log:`, `result.unread`, the action `:unread`, and `TarStore::NothingReadError`.
- `skipped` of the result of `TarStore.pack`. Use `result.left.map { |left| left.name }`.
- `TarStore::Store#stat`. Use `Store#locate`, which gives the same answer. (`Archive#stat` stays.)

Added:

- `mount`: when the process that answers the kernel is stopped by a signal, the command says so on the error output before it unmounts.

Changed:

- `TarStore::Server` answers only requests that come from its own machine; a request from another machine gets 403. Give `allow_remote: true` to answer every machine, as before. A reverse proxy on the same machine needs no change.
- `mount`: about a third less memory for the files that programs have looked at.

Fixed:

- `snapshot`: a directory whose only content could not be listed was reported as "no files", and the copy ended as finished without it (exit status 0). It is now `NG`, and the copy is not finished.
- `snapshot --dry-run` said that it would pack a directory which the real run reports as `NG`, because a part of it can not be listed.
- `mount`: a directory to mount at that was given through a symbolic link did not work. With fusermount 3.14 the mount failed ("Transport endpoint is not connected").
- The server took seconds or minutes to answer 404 for a path of hundreds of components, in a store without a depth.
- The server answered 200 and then sent nothing for a file larger than `inline_limit` that it could not open. It now answers 500.
- The server answered 404 for a directory that it may not read, and for the files in it. It now answers 500, with a line in the log.

## 1.0.0

The first release.
