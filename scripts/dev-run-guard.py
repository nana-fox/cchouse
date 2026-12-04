"""Path checks for scripts/dev-run.sh (run with python3 -I).

guard HOME RELEASE   print HOME's real path, or exit 3 when HOME is, is inside, or contains RELEASE.
                     The printed path is the one checked: symlinks (dangling ones too) are resolved first.
                     Existing parts compare by (st_dev, st_ino), so firmlink (/System/Volumes/Data/...),
                     symlink, case and Unicode spellings of one directory are the same directory; parts
                     not created yet compare NFD-normalized and case-folded, as APFS looks them up.
                     Control characters are refused (the shell's $(...) would drop a trailing newline).
tree DIR [FILE...]   exit 1 unless DIR and everything under it are real directories or regular files with
                     one link (no symlink anywhere, nothing followed) and each FILE is such a file in DIR.
disk-id ROOT         print ROOT/base/manifest.json's disk_id, opened step by step without following any link
                     and read only as a single-link regular file (fstat of the same fd); "" otherwise.
"""
import json
import os
import stat
import sys
import unicodedata


def fold(name):
    return unicodedata.normalize("NFD", name).casefold()


def canonical(path):
    """Absolute path with every symlink resolved, dangling ones included."""
    return os.path.realpath(os.path.abspath(os.path.expanduser(path)))


def split(path):
    """(identity of the nearest existing ancestor, its real path, folded names of the missing rest)."""
    path = canonical(path)
    rest = []
    while not os.path.exists(path):
        parent, name = os.path.split(path)
        if parent == path:
            break
        if name:
            rest.insert(0, fold(name))
        path = parent
    real = os.path.realpath(path)
    st = os.stat(real)
    return (st.st_dev, st.st_ino), real, rest


def ancestors(real):
    """Identities of an existing real path and every directory above it."""
    out = []
    while True:
        st = os.stat(real)
        out.append((st.st_dev, st.st_ino))
        parent = os.path.dirname(real)
        if parent == real:
            return out
        real = parent


def within(inner, outer):
    """True when path `inner` is `outer` or below it."""
    i_id, i_real, i_rest = inner
    o_id, _, o_rest = outer
    if not o_rest:
        return o_id in ancestors(i_real)
    return i_id == o_id and i_rest[: len(o_rest)] == o_rest


def has_control(path):
    return any(ord(c) < 0x20 or ord(c) == 0x7F for c in path)


def guard(home, release):
    # Both the given and the resolved spelling: ~ or a symlink target can bring in a newline too.
    resolved = canonical(home)
    if has_control(home) or has_control(resolved):
        print(f"dev-run: refusing a data root with control characters: {home!r} -> {resolved!r}", file=sys.stderr)
        return 3
    home = resolved
    h, r = split(home), split(release)
    if within(h, r):
        print(f"dev-run: refusing the release data root: {home}", file=sys.stderr)
        return 3
    if within(r, h):
        print(f"dev-run: refusing a data root that contains the release data root: {home}", file=sys.stderr)
        return 3
    print(home)
    return 0


def plain_file(path):
    st = os.lstat(path)
    return stat.S_ISREG(st.st_mode) and st.st_nlink == 1


def tree(top, files):
    try:
        if not stat.S_ISDIR(os.lstat(top).st_mode):
            raise ValueError(f"{top} is not a real directory")
        for name in files:
            if not plain_file(os.path.join(top, name)):
                raise ValueError(f"{name} is not a plain file")
        for dirpath, dirnames, filenames in os.walk(top, followlinks=False):
            for name in dirnames + filenames:
                path = os.path.join(dirpath, name)
                mode = os.lstat(path).st_mode
                if stat.S_ISDIR(mode):
                    continue
                if not plain_file(path):
                    raise ValueError(f"{os.path.relpath(path, top)} is a symlink, special or hard-linked file")
    except (OSError, ValueError) as error:
        print(f"dev-run: not seeding {os.path.basename(top)}/: {error}", file=sys.stderr)
        return 1
    return 0


def disk_id(root):
    fds = []
    try:
        directory = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
        fds.append(os.open(root, directory))
        fds.append(os.open("base", directory, dir_fd=fds[-1]))
        fd = os.open("manifest.json", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fds[-1])
        with os.fdopen(fd, "rb") as stream:
            st = os.fstat(stream.fileno())
            if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1 or st.st_size > 1 << 20:
                raise ValueError
            value = json.loads(stream.read(1 << 20)).get("disk_id", "")
        print(value if isinstance(value, str) else "")
    except (OSError, ValueError, AttributeError):
        print("")
    finally:
        for fd in fds:
            os.close(fd)
    return 0


def main(argv):
    if len(argv) == 3 and argv[0] == "guard":
        return guard(argv[1], argv[2])
    if len(argv) >= 2 and argv[0] == "tree":
        return tree(argv[1], argv[2:])
    if len(argv) == 2 and argv[0] == "disk-id":
        return disk_id(argv[1])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
