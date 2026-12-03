"""Validate and write installer output using directory-relative file descriptors."""

import errno
import os
import secrets
import shutil
import stat
import sys
from contextlib import contextmanager


DIRECTORY_FLAGS = os.O_DIRECTORY | os.O_NOFOLLOW
DIRECTORY_LOOKUP = DIRECTORY_FLAGS | os.O_PATH
FILE_FLAGS = os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW


def require_trusted_directory(fd, path):
    info = os.fstat(fd)
    if info.st_uid not in (0, os.geteuid()):
        raise PermissionError(f"output directory must be owned by root or the installer user: {path!r}")
    if info.st_mode & (stat.S_IWGRP | stat.S_IWOTH) and not info.st_mode & stat.S_ISVTX:
        raise PermissionError(f"writable output directory requires the sticky bit: {path!r}")
    return info


def open_existing_directory(fd, name, path):
    try:
        return os.open(name, DIRECTORY_LOOKUP, dir_fd=fd)
    except OSError as error:
        if error.errno in (errno.ELOOP, errno.ENOTDIR):
            raise ValueError(f"output parent component must be a directory without symlinks: {path!r}") from error
        raise


def open_child_directory(fd, name, parent):
    path = os.path.join(parent, name)
    try:
        return open_existing_directory(fd, name, path)
    except FileNotFoundError:
        require_trusted_directory(fd, parent)

    try:
        os.mkdir(name, mode=0o700, dir_fd=fd)
    except FileExistsError:
        # Another writer created the entry. Reopen it with the same checks.
        return open_existing_directory(fd, name, path)

    child = os.open(name, DIRECTORY_FLAGS | os.O_RDONLY, dir_fd=fd)
    try:
        info = require_trusted_directory(child, path)
        # A new directory can inherit setgid from its parent.
        if stat.S_IMODE(info.st_mode) != 0o700:
            os.fchmod(child, 0o700)
    except BaseException:
        os.close(child)
        raise
    return child


@contextmanager
def output_parent(path):
    parent, name = os.path.split(path)
    if name in ("", ".", ".."):
        raise ValueError("output path must name a file")
    if not os.path.isabs(parent):
        parent = os.path.join(os.getcwd(), parent)
    walked = "/"
    fd = os.open(walked, DIRECTORY_LOOKUP)
    try:
        for part in parent.split("/"):
            if part in ("", "."):
                continue
            child = open_child_directory(fd, part, walked)
            os.close(fd)
            fd = child
            walked = os.path.join(walked, part)
        require_trusted_directory(fd, walked)
        yield fd, name
    finally:
        os.close(fd)


def write_report(parent_fd, name, data):
    temp_name = f".soc-output.{secrets.token_hex(16)}"
    fd = os.open(temp_name, FILE_FLAGS | os.O_EXCL, 0o600, dir_fd=parent_fd)
    try:
        with os.fdopen(fd, "wb") as output:
            shutil.copyfileobj(data, output)
        # Replace the destination directory entry, including any symlink.
        os.replace(temp_name, name, src_dir_fd=parent_fd, dst_dir_fd=parent_fd)
    except BaseException:
        os.unlink(temp_name, dir_fd=parent_fd)
        raise


def append_log(parent_fd, name, data):
    try:
        fd = os.open(name, FILE_FLAGS | os.O_APPEND | os.O_NONBLOCK, 0o600, dir_fd=parent_fd)
    except OSError as error:
        if error.errno == errno.ELOOP:
            raise ValueError("log destination must not be a symlink") from error
        raise
    with os.fdopen(fd, "ab") as output:
        info = os.fstat(output.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid():
            raise PermissionError("log destination must be a regular file owned by the installer user")
        output.write(data.read())


def main():
    operation, path = sys.argv[1:]
    writer = {"report": write_report, "log": append_log}[operation]
    os.umask(0o077)
    try:
        with output_parent(path) as (parent_fd, name):
            writer(parent_fd, name, sys.stdin.buffer)
    except (OSError, ValueError) as error:
        print(f"soc-stack: cannot write {operation} {path!r}: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
