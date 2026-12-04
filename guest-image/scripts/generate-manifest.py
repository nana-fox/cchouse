#!/usr/bin/env python3
"""Resolve a locked offline APT repository inside the pinned Debian ARM64 image."""

import argparse
import gzip
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import shlex
import shutil
import subprocess
import tempfile
from urllib.parse import unquote, urlsplit
from urllib.request import urlopen


GUEST_IMAGE = Path(__file__).resolve().parents[1]
SNAPSHOT = "https://snapshot.debian.org/archive"
ARCHIVES = {"debian": "debian_main", "debian-security": "debian_security"}
CLAUDE_RELEASES = "https://downloads.claude.ai/claude-code-releases/"
INDEX_FIELDS = (
    "Package", "Version", "Architecture", "Multi-Arch", "Priority", "Essential", "Important", "Protected",
    "Installed-Size", "Pre-Depends", "Depends", "Recommends", "Suggests", "Enhances", "Breaks",
    "Conflicts", "Provides", "Replaces", "Size", "SHA256",
)


def run(*args, capture=False):
    if capture:
        return subprocess.check_output(args, text=True)
    subprocess.run(args, check=True)


def locked_inputs(build_script):
    text = build_script.read_text()
    keys = {
        "DEBIAN_BUILD": r"\d{8}-\d+",
        "DEBIAN_SHA512": r"[0-9a-f]{128}",
        "CLAUDE_CODE_VERSION": r"\d+\.\d+\.\d+",
    }
    pins = {}
    for key, pattern in keys.items():
        match = re.search(rf'^{key}="({pattern})"$', text, re.MULTILINE)
        if not match:
            raise ValueError(f"missing or invalid {key} in build script")
        pins[key] = match[1]
    return pins


def paragraphs(lines):
    fields = {}
    key = None
    for line in lines:
        line = line.rstrip("\n")
        if not line:
            if fields:
                yield fields
                fields = {}
                key = None
        elif line.startswith((" ", "\t")) and key:
            fields[key] += "\n" + line
        else:
            key, value = line.split(": ", 1)
            fields[key] = value
    if fields:
        yield fields


def pending_downloads(apt, install, roots):
    pending = {}
    stdout = run(*apt, "--print-uris", *install, capture=True)
    for line in stdout.splitlines():
        if not line.startswith("'"):
            continue
        uri, name, size, *_ = shlex.split(line)
        for archive, root in roots.items():
            if uri.startswith(root + "/"):
                pool_path = unquote(uri.removeprefix(root + "/"))
                path = PurePosixPath(pool_path)
                if (not pool_path.startswith("pool/") or ".." in path.parts
                        or path.suffix != ".deb" or Path(name).name != name):
                    raise ValueError(f"unexpected package URI: {uri}")
                key = (archive, pool_path)
                if key in pending:
                    raise ValueError(f"duplicate package URI: {uri}")
                pending[key] = (name, int(size))
                break
        else:
            raise ValueError(f"package URI outside locked snapshots: {uri}")
    if not pending:
        raise ValueError("APT selected zero downloads on the base image")
    return pending


def signed_package_records(apt, pending):
    targets = run(*apt, "indextargets", "--format", "$(FILENAME) $(REPO_URI)",
                  "Identifier: Packages", capture=True)
    result = {}
    for line in targets.splitlines():
        filename, uri = line.split()
        archive = urlsplit(uri).path.strip("/").split("/")[1]
        with subprocess.Popen(["/usr/lib/apt/apt-helper", "cat-file", filename],
                              stdout=subprocess.PIPE, text=True) as process:
            for fields in paragraphs(process.stdout):
                key = (archive, fields["Filename"])
                if key in pending:
                    if key in result and result[key]["SHA256"] != fields["SHA256"]:
                        raise ValueError(f"conflicting index records: {key}")
                    result[key] = fields
            if process.wait():
                raise RuntimeError(f"cannot read APT index {filename}")
    if pending.keys() != result.keys():
        raise ValueError("download plan contains packages absent from the signed indices")
    return result


def write_repo(out, cache, pending, records):
    packages = []
    index = []
    for (archive, pool_path), (name, size) in sorted(pending.items()):
        fields = records[(archive, pool_path)]
        sha256 = fields["SHA256"]
        architecture = fields["Architecture"]
        source = cache / name
        with source.open("rb") as stream:
            actual_hash = hashlib.file_digest(stream, "sha256").hexdigest()
        if (architecture not in {"arm64", "all"} or int(fields["Size"]) != size
                or source.stat().st_size != size or actual_hash != sha256):
            raise ValueError(f"download does not match signed index: {pool_path}")
        dest = out / pool_path
        if dest.exists():
            raise ValueError(f"duplicate pool path: {pool_path}")
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, dest)
        packages.append({
            "archive": ARCHIVES[archive], "package": fields["Package"],
            "version": fields["Version"], "architecture": architecture,
            "pool_path": pool_path, "size_bytes": size, "sha256": sha256,
        })
        stanza = [f"{key}: {fields[key]}" for key in INDEX_FIELDS if key in fields]
        stanza.append("Filename: ./" + pool_path)
        index.append("\n".join(stanza))
    return packages, "\n\n".join(index) + "\n\n"


def claude_code(version):
    root = CLAUDE_RELEASES + version + "/"
    result = {"version": version}
    for key, filename, suffix, limit in [
        ("raw", "manifest.json", "claude", 1024 << 20),
        ("zstd", "manifest.zst.json", "claude.zst", 512 << 20),
    ]:
        with urlopen(root + filename, timeout=60) as response:
            metadata = json.loads(response.read(256 << 10))
        artifact = metadata["platforms"]["linux-arm64"]
        if (metadata["version"] != version or not 0 < artifact["size"] <= limit
                or not re.fullmatch(r"[a-fA-F0-9]{64}", artifact["checksum"])):
            raise ValueError(f"invalid Claude Code artifact metadata in {filename}")
        result[key] = {
            "url": root + "linux-arm64/" + suffix, "size_bytes": artifact["size"],
            "sha256": artifact["checksum"].lower(),
        }
    return result


def generate(args):
    pins = locked_inputs(args.build_script)
    if run("dpkg", "--print-architecture", capture=True).strip() != "arm64":
        raise ValueError("run inside the pinned Debian ARM64 cloud image")
    requests = args.packages.read_text().splitlines()
    if not requests or any(not re.fullmatch(r"[a-z0-9][a-z0-9+.-]+", name) for name in requests):
        raise ValueError("invalid provision package list")
    roots = {archive: f"{SNAPSHOT}/{archive}/{args.snapshot}" for archive in ARCHIVES}
    name = f"debian-13-generic-arm64-{pins['DEBIAN_BUILD']}.tar.xz"
    manifest = {
        "schema_version": 1,
        "debian_image": {
            "url": f"https://cloud.debian.org/images/cloud/trixie/{pins['DEBIAN_BUILD']}/{name}",
            "sha512": pins["DEBIAN_SHA512"],
            "size_bytes": args.image_size,
        },
        "debian_main": {"snapshot": args.snapshot, "base_url": roots["debian"]},
        "debian_security": {"snapshot": args.snapshot, "base_url": roots["debian-security"]},
        "claude_code": claude_code(pins["CLAUDE_CODE_VERSION"]),
        "requested_packages": requests,
    }
    args.out.mkdir(exist_ok=True)
    if any(args.out.iterdir()):
        raise ValueError("output directory must be empty")
    with tempfile.TemporaryDirectory(prefix="cch-apt-") as directory:
        root = Path(directory)
        root.chmod(0o755)
        cache = root / "archives"
        cache.mkdir()
        (root / "lists").mkdir()
        sources = root / "snapshot.list"
        options = "[check-valid-until=no signed-by=/usr/share/keyrings/debian-archive-keyring.gpg]"
        sources.write_text(
            f"deb {options} {roots['debian']} trixie main\n"
            f"deb {options} {roots['debian']} trixie-updates main\n"
            f"deb {options} {roots['debian-security']} trixie-security main\n"
        )
        apt = ["apt-get", "-o", f"Dir::Etc::sourcelist={sources}", "-o", "Dir::Etc::sourceparts=-",
               "-o", f"Dir::State::lists={root / 'lists'}", "-o", f"Dir::Cache::archives={cache}",
               "-o", "Dir::Cache::pkgcache=", "-o", "Dir::Cache::srcpkgcache=",
               "-o", "Acquire::Languages=none", "-o", "Acquire::Retries=5",
               "-o", "Acquire::https::Timeout=30", "-o", "Acquire::https::Pipeline-Depth=0"]
        install = ["install", "-y", "--no-install-recommends", "--no-remove", "--download-only", *requests]
        run(*apt, "update", "--error-on=any")
        pending = pending_downloads(apt, install, roots)
        records = signed_package_records(apt, pending)
        print(f"APT selected {len(pending)} packages", flush=True)
        run(*apt, *install)
        manifest["packages"], index = write_repo(args.out, cache, pending, records)

    contents = json.dumps(manifest, sort_keys=True, separators=(",", ":")).encode()
    manifest["disk_id"] = hashlib.sha256(contents).hexdigest()
    (args.out / "Packages.gz").write_bytes(gzip.compress(index.encode(), mtime=0))
    (args.out / "runtime-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True, help="empty output directory")
    parser.add_argument("--snapshot", required=True, help="UTC snapshot boundary YYYYMMDDThhmmssZ")
    parser.add_argument("--image-size", type=int, required=True, help="verified compressed image size in bytes")
    parser.add_argument("--build-script", type=Path, default=GUEST_IMAGE / "build.sh")
    parser.add_argument("--packages", type=Path, default=GUEST_IMAGE / "files/cch-packages")
    args = parser.parse_args()
    if not re.fullmatch(r"\d{8}T\d{6}Z", args.snapshot) or args.image_size <= 0:
        parser.error("invalid snapshot timestamp or image size")
    generate(args)


if __name__ == "__main__":
    main()
