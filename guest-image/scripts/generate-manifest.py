#!/usr/bin/env python3
"""Resolve a locked offline APT repository inside the pinned Debian ARM64 image.

On the host, verify the archive against DEBIAN_SHA512 in build.sh before
booting its disk, then pass the verified archive's SHA-256 and byte count.
"""

import argparse
import gzip
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shlex
import shutil
import subprocess
import tempfile
from urllib.parse import unquote, urlsplit
from urllib.request import urlopen


GUEST_IMAGE = Path(__file__).resolve().parents[1]
SNAPSHOT = "https://snapshot.debian.org/archive/"
ARCHIVES = {"debian": "debian_main", "debian-security": "debian_security"}
CLAUDE_RELEASES = "https://downloads.claude.ai/claude-code-releases/"
INDEX_FIELDS = (
    "Package", "Version", "Architecture", "Multi-Arch", "Priority", "Essential", "Important", "Protected",
    "Installed-Size", "Pre-Depends", "Depends", "Recommends", "Suggests", "Enhances", "Breaks",
    "Conflicts", "Provides", "Replaces", "Size", "SHA256",
)
# These five explicit IME inputs must remain in the offline repository even if the cloud image
# already carries one at the selected version (currently dbus).
IME_PACKAGES = {"ibus", "ibus-gtk3", "gir1.2-ibus-1.0", "python3-gi", "dbus"}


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
        filename = PurePosixPath(pool_path).name
        dest = out / filename
        if dest.exists():
            raise ValueError(f"duplicate pool path: {pool_path}")
        shutil.copyfile(source, dest)
        packages.append({
            "archive": ARCHIVES[archive], "name": fields["Package"],
            "version": fields["Version"], "arch": architecture, "filename": filename,
            "pool_path": pool_path, "size_bytes": size, "sha256": sha256,
        })
        stanza = [f"{key}: {fields[key]}" for key in INDEX_FIELDS if key in fields]
        stanza.append("Filename: ./" + filename)
        index.append("\n".join(stanza))
    return packages, "\n\n".join(index) + "\n\n"


def claude_code(version):
    root = CLAUDE_RELEASES + version + "/"
    result = {"version": version, "allowed_hosts": [urlsplit(root).hostname]}
    for key, filename, suffix, limit in [
        ("raw", "manifest.json", "claude", 1024 << 20),
        ("zst", "manifest.zst.json", "claude.zst", 512 << 20),
    ]:
        with urlopen(root + filename, timeout=60) as response:
            metadata = json.loads(response.read(256 << 10))
        artifact = metadata["platforms"]["linux-arm64"]
        if (metadata["version"] != version or not 0 < artifact["size"] <= limit
                or not re.fullmatch(r"[a-fA-F0-9]{64}", artifact["checksum"])):
            raise ValueError(f"invalid Claude Code artifact metadata in {filename}")
        result[f"{key}_url"] = root + "linux-arm64/" + suffix
        result[f"{key}_size_bytes"] = artifact["size"]
        result[f"{key}_sha256"] = artifact["checksum"].lower()
    return result


def mirror(url, *redirect_hosts):
    return {"base_url": url, "allowed_hosts": [urlsplit(url).hostname, *redirect_hosts]}


def generate(args):
    pins = locked_inputs(args.build_script)
    if run("dpkg", "--print-architecture", capture=True).strip() != "arm64":
        raise ValueError("run inside the pinned Debian ARM64 cloud image")
    requests = args.packages.read_text().splitlines()
    if not requests or any(not re.fullmatch(r"[a-z0-9][a-z0-9+.-]+", name) for name in requests):
        raise ValueError("invalid provision package list")
    roots = {archive: f"{SNAPSHOT}{archive}/{args.snapshot}" for archive in ARCHIVES}
    name = f"debian-13-generic-arm64-{pins['DEBIAN_BUILD']}.tar.xz"
    manifest = {
        "schema_version": 1,
        "manifest_version": args.manifest_version,
        "required_free_bytes": args.required_free_bytes,
        "mirrors": {
            "debian_cloud": [
                mirror("https://mirrors.nju.edu.cn/debian-cdimage/cloud/trixie/"),
                mirror("https://cloud.debian.org/images/cloud/trixie/", "laotzu.ftp.acc.umu.se"),
                mirror("https://laotzu.ftp.acc.umu.se/images/cloud/trixie/"),
            ],
            "debian_main": [
                mirror("https://mirrors.tuna.tsinghua.edu.cn/debian/"),
                mirror("https://deb.debian.org/debian/"),
            ],
            "debian_security": [
                mirror("https://mirrors.tuna.tsinghua.edu.cn/debian-security/"),
                mirror("https://security.debian.org/debian-security/"),
            ],
            "snapshot": {**mirror(SNAPSHOT), "timestamp": args.snapshot, "max_concurrency": 2},
        },
        "debian_image": {
            "build": pins["DEBIAN_BUILD"],
            "relative_path": f"{pins['DEBIAN_BUILD']}/{name}",
            "sha256": args.image_sha256,
            "size_bytes": args.image_size,
        },
        "claude_code": claude_code(pins["CLAUDE_CODE_VERSION"]),
    }
    args.out.mkdir(exist_ok=True)
    if any(args.out.iterdir()):
        raise ValueError("output directory must be empty")
    with tempfile.TemporaryDirectory(prefix="cch-p1a-apt-") as directory:
        root = Path(directory)
        # APT runs as root in the disposable resolver and uses a private directory.
        if os.geteuid() != 0:
            raise ValueError("the ARM64 resolver must run as root")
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
               "-o", "APT::Sandbox::User=root",
               "-o", "Acquire::Languages=none", "-o", "Acquire::Retries=5",
               "-o", "Acquire::https::Timeout=30", "-o", "Acquire::https::Pipeline-Depth=0"]
        install = ["install", "-y", "--no-install-recommends", "--no-remove", "--download-only", *requests]
        run(*apt, "update", "--error-on=any")
        pending = pending_downloads(apt, install, roots)
        records = signed_package_records(apt, pending)
        installed_ime = sorted((IME_PACKAGES & set(requests)) - {record["Package"] for record in records.values()})
        reinstall = None
        if installed_ime:
            reinstall = ["--reinstall", "install", "-y", "--no-install-recommends", "--no-remove",
                         "--download-only", *installed_ime]
            extra = pending_downloads(apt, reinstall, roots)
            pending.update(extra)
            records.update(signed_package_records(apt, extra))
            if not set(installed_ime) <= {record["Package"] for record in records.values()}:
                raise ValueError("the signed indices did not supply all requested IME packages")
        if args.reuse_debs:
            for archive, pool_path in pending:
                cached = args.reuse_debs / PurePosixPath(pool_path).name
                if cached.is_file():
                    shutil.copyfile(cached, cache / pending[(archive, pool_path)][0])
        print(f"APT selected {len(pending)} packages", flush=True)
        run(*apt, *install)
        if reinstall:
            run(*apt, *reinstall)
        manifest["deb_packages"], index = write_repo(args.out, cache, pending, records)

    index_bytes = gzip.compress(index.encode(), mtime=0)
    manifest["packages_index"] = {
        "resource": "Packages.gz", "sha256": hashlib.sha256(index_bytes).hexdigest(),
    }
    # Bump the base version when its guest recipe changes. Claude, the space budget, mirror
    # selection and supersedes_disk_ids are independent of the installed system disk.
    disk_inputs = {key: manifest[key] for key in ("manifest_version", "debian_image", "packages_index", "deb_packages")}
    contents = json.dumps(disk_inputs, sort_keys=True, separators=(",", ":")).encode()
    manifest["disk_id"] = hashlib.sha256(contents).hexdigest()
    supersedes = list(dict.fromkeys(args.supersedes_disk_id))
    if supersedes:
        if manifest["disk_id"] in supersedes:
            raise SystemExit("supersedes_disk_ids must not include the generated disk_id")
        manifest["supersedes_disk_ids"] = supersedes
    (args.out / "Packages.gz").write_bytes(index_bytes)
    (args.out / "runtime-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True, help="empty output directory")
    parser.add_argument("--snapshot", required=True, help="UTC snapshot boundary YYYYMMDDThhmmssZ")
    parser.add_argument("--image-size", type=int, required=True, help="verified compressed image size in bytes")
    parser.add_argument("--image-sha256", required=True, help="SHA-256 of the verified compressed image")
    parser.add_argument("--manifest-version", required=True, help="installed base version")
    parser.add_argument("--required-free-bytes", type=int, required=True, help="measured peak with headroom")
    parser.add_argument("--build-script", type=Path, default=GUEST_IMAGE / "build.sh")
    parser.add_argument("--packages", type=Path, default=GUEST_IMAGE / "files/cch-packages")
    parser.add_argument("--reuse-debs", type=Path, help="reuse previously downloaded debs after SHA-256 verification")
    parser.add_argument(
        "--supersedes-disk-id", action="append", default=[],
        help="explicit same-version predecessor disk_id allowed for automatic forward upgrade (repeatable)",
    )
    args = parser.parse_args()
    if (not re.fullmatch(r"\d{8}T\d{6}Z", args.snapshot)
            or not re.fullmatch(r"[a-f0-9]{64}", args.image_sha256)
            or args.image_size <= 0 or args.required_free_bytes <= 0):
        parser.error("invalid snapshot timestamp, image hash or size")
    for disk_id in args.supersedes_disk_id:
        if not re.fullmatch(r"[a-f0-9]{64}", disk_id):
            parser.error(f"invalid --supersedes-disk-id: {disk_id}")
    generate(args)


if __name__ == "__main__":
    main()
