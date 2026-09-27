#!/usr/bin/env python3
"""Bounded pin-file I/O for the top-bar dock.

Opens with O_NOFOLLOW | O_NONBLOCK so a swapped symlink, FIFO, or device
cannot redirect, block, or grow the long-lived shell. Reads are capped;
writes go to an exclusive temp file and are renamed into place.
"""
import os
import stat
import sys

MAX_DEFAULT = 65536
MAX_HARD = 1024 * 1024


def _die(code=1):
    raise SystemExit(code)


def _max_bytes(raw):
    try:
        n = int(raw)
    except (TypeError, ValueError):
        _die(2)
    if n <= 0 or n > MAX_HARD:
        _die(2)
    return n


def _open_regular(path, flags, max_bytes):
    try:
        fd = os.open(path, flags | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except OSError:
        _die(1)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            _die(1)
        if st.st_size > max_bytes:
            _die(1)
        lst = os.lstat(path)
        if stat.S_ISLNK(lst.st_mode) or (lst.st_dev, lst.st_ino) != (st.st_dev, st.st_ino):
            _die(1)
        return fd
    except SystemExit:
        os.close(fd)
        raise
    except OSError:
        os.close(fd)
        _die(1)


def read_cmd(path, max_bytes):
    fd = _open_regular(path, os.O_RDONLY, max_bytes)
    try:
        chunks = []
        got = 0
        while got < max_bytes:
            chunk = os.read(fd, max_bytes - got)
            if not chunk:
                break
            chunks.append(chunk)
            got += len(chunk)
        sys.stdout.buffer.write(b"".join(chunks))
    finally:
        os.close(fd)


def write_cmd(path, max_bytes, data):
    if len(data) > max_bytes:
        _die(1)
    parent = os.path.dirname(path) or "."
    dfd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        try:
            st = os.lstat(path)
            if not stat.S_ISREG(st.st_mode):
                _die(1)
        except FileNotFoundError:
            pass
        tmp = path + ".tmp"
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass
        try:
            tfd = os.open(
                tmp,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                0o600,
            )
        except OSError:
            _die(1)
        try:
            view = memoryview(data)
            while len(view):
                n = os.write(tfd, view)
                view = view[n:]
            os.fsync(tfd)
        finally:
            os.close(tfd)
        os.replace(tmp, path)
        os.fsync(dfd)
    finally:
        os.close(dfd)


def main(argv):
    if len(argv) < 4:
        _die(2)
    action, path, limit = argv[1], argv[2], _max_bytes(argv[3])
    if not path or path[0] != "/" or "\0" in path:
        _die(2)
    if action == "read":
        read_cmd(path, limit)
        return
    if action == "write":
        payload = argv[4].encode("utf-8") if len(argv) > 4 else b""
        write_cmd(path, limit, payload)
        return
    _die(2)


if __name__ == "__main__":
    main(sys.argv)
