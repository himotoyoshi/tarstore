#!/usr/bin/env python3
"""Rebuilds the test archives and their expected indexes.

    python3 test/fixtures/make_fixtures.py

The archives are written by tools other than tarstore (GNU tar, bsdtar, and
the tarfile module of Python), and each NAME.tar.idx.expected is computed
here with tarfile, not with tarstore. The pairs are therefore an
answer key that does not depend on the Ruby code, and can be used as is to
check an implementation in another language.

Requires bsdtar (the "tar" of macOS) and GNU tar. Both are called by their
own names, because "tar" is bsdtar on macOS and GNU tar on Linux. GNU tar is
looked for as "gtar" (Homebrew: brew install gnu-tar), then as "tar" if that
one says it is GNU tar.

gtar-gnu.tar.list is the output of "tar tvf" of GNU tar, the form of the
NAME.tar.list files that verify compares with.
"""

import hashlib
import io
import os
import shutil
import subprocess
import tarfile
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
MTIME = 1609426800  # 2021-01-01 00:00:00 +09:00

LONG_DIR = "名前1番_フォルダー_" + "あ" * 30                 # 118 bytes
VERY_LONG = LONG_DIR + "/" + "い" * 40 + "/" + "う" * 40 + "/x.txt"  # over 255 bytes

FILES = {
    "2021/01/02/0900.jpg": b"\xff\xd8 jpeg 0900\n",
    "2021/01/02/0910.jpg": b"\xff\xd8 jpeg 0910, a little longer\n",
    "2021/01/02/empty.dat": b"",
    "2021/01/02/obs.csv": b"time,value\n0900,1.5\n0910,2.5\n",
    "2021/数字/１.txt": "full-width one\n".encode("utf-8"),
    "2021/数字/２.txt": "full-width two\n".encode("utf-8"),
    "a" * 94 + "/b.txt": b"a name of exactly 100 bytes\n",
    LONG_DIR + "/2021/0900.jpg": b"a name that needs the ustar prefix field\n",
}

LONG_FILES = {
    VERY_LONG: b"a name of more than 255 bytes\n",
}


def build_tree(root, with_very_long):
    files = dict(FILES)
    if with_very_long:
        files.update(LONG_FILES)
    for name, content in files.items():
        path = os.path.join(root, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as out:
            out.write(content)
    os.link(os.path.join(root, "2021/01/02/0900.jpg"),
            os.path.join(root, "2021/01/02/0900-copy.jpg"))
    os.symlink("01/02/0910.jpg", os.path.join(root, "2021/latest.jpg"))
    for top, dirs, names in os.walk(root, topdown=False):
        for name in names + dirs:
            os.utime(os.path.join(top, name), (MTIME, MTIME), follow_symlinks=False)
    os.utime(root, (MTIME, MTIME))


def run_bsdtar(root, out, fmt):
    env = dict(os.environ, COPYFILE_DISABLE="1")
    command = ["bsdtar", "-cf", out, "--format", fmt,
               "--uid", "0", "--gid", "0", "--uname", "root", "--gname", "root",
               "--no-mac-metadata", "--no-xattrs", "-C", root]
    subprocess.run(command + sorted(os.listdir(root)), check=True, env=env)


def gnu_tar():
    for name in ("gtar", "tar"):
        path = shutil.which(name)
        if path is None:
            continue
        version = subprocess.run([path, "--version"], capture_output=True, text=True).stdout
        if "GNU tar" in version:
            return path
    raise SystemExit("GNU tar is not installed (gtar)")


def run_gtar(root, out, fmt):
    command = [gnu_tar(), "-cf", out, "--format", fmt, "--sort=name",
               "--owner=root:0", "--group=root:0", "-C", root]
    if fmt == "posix":
        # without these, the pax headers carry atime and ctime, and the pid in their names
        command += ["--pax-option=delete=atime,delete=ctime,exthdr.name=%d/PaxHeaders/%f"]
    subprocess.run(command + sorted(os.listdir(root)), check=True)


def write_list(tar_path):
    env = dict(os.environ, LC_ALL="C", TZ="Asia/Tokyo")
    with open(tar_path + ".list", "wb") as out:
        subprocess.run([gnu_tar(), "-tvf", tar_path], check=True, env=env, stdout=out)


def run_python_gnu(root, out):
    def anonymous(info):
        info.uid = info.gid = 0
        info.uname = info.gname = "root"
        return info
    with tarfile.open(out, "w", format=tarfile.GNU_FORMAT) as archive:
        for top in sorted(os.listdir(root)):
            archive.add(os.path.join(root, top), arcname=top, filter=anonymous)


# Names that are not UTF-8: Shift_JIS, as left by old Windows machines.
# The second one has 0x5C (a backslash) as the second byte of a character,
# which the index must escape. Such names can not be created on every file
# system (macOS refuses them), so this archive is written from memory.
BYTE_NAMES = {
    "2021/漢字.txt".encode("cp932"): b"kanji\n",
    "2021/表示.txt".encode("cp932"): b"hyouji\n",
    "2021/utf8-名前.txt".encode("utf-8"): b"utf-8\n",
}


def run_python_bytes(out):
    with tarfile.open(out, "w", format=tarfile.GNU_FORMAT) as archive:
        for name, content in BYTE_NAMES.items():
            info = tarfile.TarInfo(name.decode("utf-8", "surrogateescape"))
            info.size = len(content)
            info.mtime = MTIME
            info.mode = 0o644
            info.uname = info.gname = "root"
            archive.addfile(info, io.BytesIO(content))


def to_bytes(name):
    name = name.encode("utf-8", "surrogateescape")
    while name.startswith(b"./"):
        name = name[2:]
    return name


def escape(name):
    return name.replace(b"\\", b"\\\\").replace(b"\t", b"\\t").replace(b"\n", b"\\n")


def write_expected(tar_path):
    entries = {}
    with tarfile.open(tar_path, "r:") as archive:
        for member in archive:
            name = to_bytes(member.name)
            if member.isreg():
                entries[name] = (member.offset_data, member.size, int(member.mtime))
            elif member.islnk():
                target = entries.get(to_bytes(member.linkname))
                if target is not None:
                    entries[name] = (target[0], target[1], int(member.mtime))
    lines = []
    with open(tar_path, "rb") as raw:
        for name in sorted(entries):
            offset, size, mtime = entries[name]
            raw.seek(offset)
            digest = hashlib.sha256(raw.read(size)).hexdigest().encode("ascii")
            lines.append((name, b"%s\t%d\t%d\t%d\t%s\n" % (escape(name), offset, size, mtime, digest)))
    # the table of directories: [start, end) of the member lines under each
    ranges = {}
    position = 0
    for name, line in lines:
        parts = name.split(b"/")
        for i in range(1, len(parts)):
            directory = b"/".join(parts[:i]) + b"/"
            if directory in ranges:
                ranges[directory][1] = position + len(line)
            else:
                ranges[directory] = [position, position + len(line)]
        position += len(line)
    rows = []
    for directory, (start, end) in ranges.items():
        body = directory[:-1]
        slash = body.rfind(b"/")
        parent, base = (b"", body) if slash < 0 else (body[:slash + 1], body[slash + 1:])
        rows.append((parent, base, start, end - start))
    table = [b"%s\t%s\t%d\t%d\n" % (escape(parent), escape(base), start, length)
             for parent, base, start, length in sorted(rows)]
    with open(tar_path + ".idx.expected", "wb") as out:
        out.write(b"#tarstore-index 2\n")
        out.write(b"#tar-size %d\n" % os.path.getsize(tar_path))
        out.write(b"#tar-mtime 0\n")
        out.write(b"#directory-bytes %d\n" % sum(len(line) for line in table))
        out.write(b"#directories %d\n" % len(table))
        for line in table:
            out.write(line)
        out.write(b"#entries %d\n" % len(lines))
        for _name, line in lines:
            out.write(line)


def main():
    work = tempfile.mkdtemp(prefix="tarstore-fixtures-")
    try:
        full = os.path.join(work, "full")
        short = os.path.join(work, "short")
        os.mkdir(full)
        os.mkdir(short)
        build_tree(full, True)
        build_tree(short, False)
        targets = [
            ("bsdtar-pax.tar", lambda out: run_bsdtar(full, out, "pax")),
            ("bsdtar-gnutar.tar", lambda out: run_bsdtar(full, out, "gnutar")),
            ("bsdtar-ustar.tar", lambda out: run_bsdtar(short, out, "ustar")),
            ("gtar-gnu.tar", lambda out: run_gtar(full, out, "gnu")),
            ("gtar-pax.tar", lambda out: run_gtar(full, out, "posix")),
            ("gtar-oldgnu.tar", lambda out: run_gtar(full, out, "oldgnu")),
            ("python-gnu.tar", lambda out: run_python_gnu(full, out)),
            ("python-gnu-bytes.tar", run_python_bytes),
        ]
        for name, make in targets:
            out = os.path.join(HERE, name)
            make(out)
            write_expected(out)
            print(name, os.path.getsize(out))
        write_list(os.path.join(HERE, "gtar-gnu.tar"))
    finally:
        shutil.rmtree(work)


if __name__ == "__main__":
    main()
