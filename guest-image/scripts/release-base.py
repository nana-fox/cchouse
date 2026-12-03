#!/usr/bin/env python3
"""Package and install only the three files specified by the public base format."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tarfile
import tempfile

MANIFEST = "manifest.json"
RAW = "debian13-arm64.raw"
EFI = "debian13-arm64.efi"
MEMBERS = (MANIFEST, RAW, EFI)
VERSION = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}")
HEX256 = re.compile(r"[0-9a-f]{64}")
SUM_LINE = re.compile(r"([0-9A-Fa-f]{64}) [ *](.+)")
MANIFEST_LIMIT = 1024 * 1024
MAX_UNPACKED = 16 * 1024**3
# Keep the verified compressed snapshot bounded as well, allowing for zstd framing overhead.
MAX_COMPRESSED = MAX_UNPACKED + 128 * 1024**2
DEFAULT_BASE = Path(os.environ.get("CCHOUSE_HOME") or Path.home() / "Library/Application Support/cchouse") / "base"


class BoundedReader:
    def __init__(self, stream, limit, error):
        self.stream = stream
        self.remaining = limit
        self.error = error

    def read(self, size):
        data = self.stream.read(min(size, self.remaining + 1))
        self.remaining -= len(data)
        if self.remaining < 0:
            raise ValueError(self.error)
        return data


class ReleaseTarInfo(tarfile.TarInfo):
    def _proc_member(self, archive):
        # tarfile loads these extension bodies into memory before yielding a member.
        if self.type in (tarfile.XHDTYPE, tarfile.XGLTYPE, tarfile.SOLARIS_XHDTYPE,
                         tarfile.GNUTYPE_LONGNAME, tarfile.GNUTYPE_LONGLINK) and self.size > MANIFEST_LIMIT:
            raise ValueError("tar metadata exceeds 1 MiB")
        return super()._proc_member(archive)


def sha256(stream, snapshot=None):
    digest = hashlib.sha256()
    for data in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(data)
        if snapshot is not None:
            snapshot.write(data)
    return digest.hexdigest()


def file_hash(path):
    with path.open("rb") as stream:
        return sha256(stream)


def read_manifest(path):
    with path.open("rb") as stream:
        data = stream.read(MANIFEST_LIMIT + 1)
    if len(data) > MANIFEST_LIMIT:
        raise ValueError("base manifest is too large")
    manifest = json.loads(data)
    if not isinstance(manifest, dict):
        raise ValueError("invalid base manifest")
    policy = manifest.get("release_policy")
    if (not isinstance(policy, dict) or policy.get("host_ssh_keys_included") is not False
            or policy.get("claude_code_baked") is not False or manifest.get("claude_code_version") is not None):
        raise ValueError("base is not a public build; rebuild with both developer opt-ins disabled")
    for key, name in (("disk", RAW), ("efi", EFI)):
        entry = manifest.get(key)
        if (not isinstance(entry, dict) or entry.get("file") != name
                or not isinstance(entry.get("sha256"), str) or not HEX256.fullmatch(entry["sha256"])):
            raise ValueError(f"invalid manifest entry for {name}")
    size = manifest["disk"].get("size_bytes")
    if type(size) is not int or size <= 0:
        raise ValueError("invalid manifest disk size")
    if size > MAX_UNPACKED:
        raise ValueError("base exceeds the 16 GiB unpack limit")
    return manifest


def verify_base(base):
    total = 0
    for name in MEMBERS:
        path = base / name
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"missing or non-regular base member: {name}")
        total += path.stat().st_size
    if total > MAX_UNPACKED:
        raise ValueError("base exceeds the 16 GiB unpack limit")
    manifest = read_manifest(base / MANIFEST)
    if (base / RAW).stat().st_size != manifest["disk"]["size_bytes"]:
        raise ValueError("raw disk size does not match manifest")
    for key, name in (("disk", RAW), ("efi", EFI)):
        if file_hash(base / name) != manifest[key]["sha256"]:
            raise ValueError(f"SHA256 does not match manifest: {name}")
    return manifest


def archive_options():
    version = subprocess.check_output(["tar", "--version"], text=True)
    if "bsdtar" in version:
        return ["--no-mac-metadata", "--no-xattrs", "--no-acls", "--no-fflags",
                "--uid", "0", "--gid", "0", "--uname", "root", "--gname", "root"]
    if "GNU tar" in version:
        return ["--sparse", "--owner=0", "--group=0", "--numeric-owner",
                "--pax-option=delete=atime,delete=ctime"]
    raise ValueError("export requires bsdtar or GNU tar with sparse PAX support")


def export(args):
    base = args.base.resolve(strict=True)
    manifest = verify_base(base)
    version = args.version or manifest.get("version")
    if not isinstance(version, str) or not VERSION.fullmatch(version):
        raise ValueError("invalid release version")
    filename = f"cchouse-base-{version}-arm64.tar.zst"
    out = args.out.resolve()
    if out == base or base in out.parents:
        raise ValueError("release output must be outside the input base")
    out.mkdir(parents=True, exist_ok=True)
    archive_path, sums_path = out / filename, out / "SHA256SUMS"
    if os.path.lexists(archive_path):
        raise ValueError("output archive already exists")
    tar_command = ["tar", "-c", "--format", "pax", *archive_options(), "-f", "-", "-C", str(base), *MEMBERS]
    with tempfile.TemporaryDirectory(prefix=".cch-base-export.", dir=out) as directory:
        stage = Path(directory)
        compressed = stage / filename
        with subprocess.Popen(tar_command, stdout=subprocess.PIPE) as archive:
            try:
                subprocess.run(["zstd", "-q", "-19", "-T0", "-o", str(compressed)], stdin=archive.stdout, check=True)
            finally:
                archive.stdout.close()
            if archive.wait() != 0:
                raise ValueError("tar creation failed")
        digest = file_hash(compressed)
        lock = out / ".SHA256SUMS.lock"
        try:
            lock.mkdir()
        except FileExistsError:
            raise ValueError("SHA256SUMS is being updated by another packager; retry after it finishes") from None
        try:
            if sums_path.is_symlink() or (sums_path.exists() and not sums_path.is_file()):
                raise ValueError("SHA256SUMS must be a regular file")
            entries = sums_path.read_text(encoding="ascii").splitlines() if sums_path.exists() else []
            sums = stage / "SHA256SUMS"
            with sums.open("w", encoding="ascii") as stream:
                for line in entries:
                    match = SUM_LINE.fullmatch(line)
                    if not match or match[2] != filename:
                        stream.write(line + "\n")
                stream.write(f"{digest}  {filename}\n")
            os.link(compressed, archive_path)
            try:
                os.replace(sums, sums_path)
            except BaseException:
                archive_path.unlink()
                raise
        finally:
            lock.rmdir()
    print(archive_path)
    print(sums_path)


def expected_checksum(sums, filename):
    matches = []
    with sums.open("r", encoding="ascii") as stream:
        for line in stream:
            match = SUM_LINE.fullmatch(line.rstrip("\r\n"))
            if match and match[2] == filename:
                matches.append(match[1].lower())
    if len(matches) != 1:
        raise ValueError("SHA256SUMS must contain exactly one entry for the archive basename")
    return matches[0]


def extract(stream, stage):
    stream = BoundedReader(stream, MAX_UNPACKED, "decompressed archive exceeds the 16 GiB unpack limit")
    manifest = None
    seen = set()
    total = 0
    with tarfile.open(fileobj=stream, mode="r|", tarinfo=ReleaseTarInfo) as archive:
        for member in archive:
            name = member.name
            if name not in MEMBERS or name in seen or not member.isreg():
                raise ValueError("unexpected, duplicate or non-regular archive member")
            if name == MANIFEST:
                if member.size > MANIFEST_LIMIT:
                    raise ValueError("base manifest is too large")
            elif manifest is None:
                raise ValueError("manifest must precede the disk and EFI files")
            elif name == RAW and member.size != manifest["disk"]["size_bytes"]:
                raise ValueError("archive raw disk size does not match manifest")
            if member.size <= 0:
                raise ValueError("empty archive member")
            # GNU sparse members may occupy far more logical bytes than the tar stream.
            total += member.size
            if total > MAX_UNPACKED:
                raise ValueError("base members exceed the 16 GiB unpack limit")
            end = 0
            for offset, size in member.sparse or ():
                if offset < end or size < 0 or offset + size > member.size:
                    raise ValueError("invalid sparse extent")
                end = offset + size
            path = stage / name
            # Use only the tar data, bypassing archive paths, links, owners, flags and permissions.
            archive.makefile(member, str(path))
            path.chmod(0o600)
            seen.add(name)
            if name == MANIFEST:
                manifest = read_manifest(path)
    if seen != set(MEMBERS):
        raise ValueError("archive does not contain all base files")
    for _ in iter(lambda: stream.read(1024 * 1024), b""):
        pass  # let zstd finish and verify its integrity before publication


def unpack(args):
    filename = args.archive.name
    checksum = expected_checksum(args.sha256, filename)
    out = args.out.absolute()
    if out.is_symlink() or (out.exists() and (not out.is_dir() or any(out.iterdir()))):
        raise ValueError("output base must be new or empty")
    if not args.archive.is_file():
        raise ValueError("archive must be a regular file")
    stage_parent = next(parent for parent in out.parents if parent.is_dir())
    # Hash a private snapshot before starting zstd. Later edits to the input file
    # cannot change what is decoded, even when the file is modified in place.
    with tempfile.TemporaryFile(dir=stage_parent) as verified:
        with args.archive.open("rb") as compressed:
            bounded = BoundedReader(compressed, MAX_COMPRESSED, "compressed archive is too large")
            actual = sha256(bounded, verified)
        if actual != checksum:
            raise ValueError("archive SHA256 verification failed")
        verified.seek(0)
        with tempfile.TemporaryDirectory(prefix=".cch-base-unpack.", dir=stage_parent) as directory:
            stage = Path(directory)
            with subprocess.Popen(["zstd", "-M128MiB", "-qdc"], stdin=verified, stdout=subprocess.PIPE) as decoder:
                try:
                    extract(decoder.stdout, stage)
                except BaseException:
                    decoder.kill()
                    raise
                if decoder.wait() != 0:
                    raise ValueError("zstd decompression failed")
            verify_base(stage)
            out.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            if args.prepare_layout:
                marker = out.parent / "layout-version"
                try:
                    fd = os.open(marker, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                except FileExistsError:
                    if marker.is_symlink() or marker.read_text(encoding="ascii").strip() not in ("1", "2"):
                        raise ValueError("unsupported or invalid data-root marker") from None
                else:
                    with os.fdopen(fd, "w", encoding="ascii") as stream:
                        stream.write("1\n")
            os.rename(stage, out)  # same filesystem, replaces only a still-empty directory
    print(out)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    pack = commands.add_parser("export", help="export a public base")
    pack.add_argument("--base", type=Path, default=DEFAULT_BASE)
    pack.add_argument("--out", type=Path, default=Path("dist"))
    pack.add_argument("--version", help="archive version (defaults to the base manifest version)")
    install = commands.add_parser("unpack", help="verify and install a base")
    install.add_argument("archive", type=Path)
    install.add_argument("--sha256", required=True, type=Path)
    install.add_argument("--out", required=True, type=Path)
    install.add_argument("--prepare-layout", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    def interrupted(_signum, _frame):
        raise InterruptedError("interrupted")

    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    try:
        (export if args.action == "export" else unpack)(args)
    except (OSError, ValueError, subprocess.SubprocessError, tarfile.TarError) as error:
        print(f"base release: {error}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
