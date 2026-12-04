#!/usr/bin/env python3
"""Report sensitive data locations without echoing matched values."""
import argparse
import gzip
import hashlib
import ipaddress
import mmap
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
from urllib.parse import parse_qsl, urlsplit
from xml.parsers.expat import ExpatError

MAC_HOME = re.compile(rb"/Users/([a-zA-Z0-9_\x80-\xff][a-zA-Z0-9._\-\x80-\xff]*)")
EXAMPLE_USERS = {b"shared", b"example", b"username", b"user", b"me", b"you", b"alice", b"bob", b"x", b"test", b"tester"}
EMAIL = re.compile(
    rb"(?<![a-z0-9._%+-])[a-z0-9.!#$%&'*+/=?^_`{|}~-]+"
    rb"@([a-z0-9-]+(?:\.[a-z0-9-]+)*\.[a-z]{2,})(?![a-z0-9_-]|\.[a-z0-9])", re.I
)
EXAMPLE_EMAIL_DOMAINS = {b"example.com", b"example.net", b"example.org", b"example.invalid"}
SYSTEMD_GETTY = re.compile(rb"(?:serial-)?getty@(?:tty|hvc)[0-9]+\.service")
EXCLUDED_DIRS = {".git", ".runtime", ".build", "target"}
# SHA-256 of the GitHub MIT template body with whitespace normalized, excluding title and copyright.
MIT_BODY_SHA256 = "fe2a9817987f862eaced948f0468c7f51d2fedfc48c5c505b246a49a3870e9a5"
PRIVATE_KEY = re.compile(rb"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----|-----BEGIN PGP "
                         rb"PRIVATE KEY BLOCK-----|PuTTY-User-Key-File-[23]:")
SSH_KEY = re.compile(rb"\b(?:ssh-(?:rsa|ed25519)|ecdsa-sha2-nistp(?:256|384|521)) +[A-Za-z0-9+/=]{32,}")
TOKEN = re.compile(
    rb"\b(?:sk-(?:ant-|proj-)?[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|"
    rb"github_pat_[A-Za-z0-9_]{20,}|xox[baprs]-[A-Za-z0-9-]{15,}|AKIA[A-Z0-9]{16}|"
    rb"AIza[A-Za-z0-9_-]{35}|eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{12,})\b"
)
SECRET = re.compile(
    rb"(?:^|[^A-Za-z0-9_])(?:[A-Za-z0-9]+_)*(?:api[_-]?key|client[_-]?secret|auth[_-]?token|"
    rb"access[_-]?token|password|passwd|secret)[\"']?\s*[:=]\s*[\"']([A-Za-z0-9._+/=-]{12,})[\"']", re.I
)
PLACEHOLDER = re.compile(rb"(?i)^(?:test|dummy|example|sample|fixture|synthetic|fake|placeholder|not[-_]?secret|redacted|x{8,})")
IPV4 = re.compile(rb"(?<![A-Za-z0-9_.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![A-Za-z0-9_]|\.[A-Za-z0-9])")
# Stable, explicit ranges instead of ipaddress.is_private, whose classification varies by Python version.
PUBLIC_RESOLVERS = {"1.1.1.1", "1.0.0.1", "8.8.8.8", "8.8.4.4", "9.9.9.9", "149.112.112.112"}
DOCUMENTATION_NETWORKS = tuple(map(ipaddress.IPv4Network, ("192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24")))
NONPUBLIC_NETWORKS = DOCUMENTATION_NETWORKS + tuple(ipaddress.IPv4Network(net) for net in (
    "127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
    "0.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16", "198.18.0.0/15", "224.0.0.0/4", "240.0.0.0/4",
    "192.0.0.0/24", "192.88.99.2/32",
))
# The two globally reachable exceptions inside the IETF protocol assignments block.
PROTOCOL_ANYCAST = {ipaddress.IPv4Address("192.0.0.0") + host for host in (9, 10)}
URI = re.compile(rb"\b(?:https?|socks5h?|vless|vmess|trojan|ss|hy2|hysteria2)://[^\s<>\"'`]+", re.I)
PROXY_SCHEMES = {"socks5", "socks5h", "vless", "vmess", "trojan", "ss", "hy2", "hysteria2"}
SECRET_QUERY_FIELDS = {"token", "access_token", "api_key", "apikey", "client_secret", "password", "passwd"}
SYMBOLIC_AUTHORITY = re.compile(r"(?:\\\([A-Za-z_]\w*\)@\\\(|\{[A-Za-z_]\w*\}@\{[A-Za-z_]\w*\})")
FIXTURE_CATEGORIES = {"non-example-ipv4", "credential", "uri-credential"}
EXECUTABLE_STRINGS = re.compile(rb"[\x20-\x7e\x80-\xff]{4,}")
GUEST_BUILD_PATH = re.compile(rb"/(?:home|root|tmp|var/folders)/|/\.cargo/registry")
HOST_HOME_PREFIX = os.fsencode(Path.home()).rstrip(b"/") + b"/"
MACHO_MAGICS = {
    bytes.fromhex(magic) for magic in (
        "feedface", "cefaedfe", "feedfacf", "cffaedfe", "cafebabe", "bebafeca", "cafebabf", "bfbafeca",
    )
}
# Reviewed test literals that must look public/secret to exercise classifiers and redactors.
# Each entry pins the relative path, line number and SHA-256 of the entire line without its newline.
# Keep home paths, email, keys, filenames and symlink targets outside this exception mechanism.
APPROVED_FIXTURES = {
    b"app/Tests/CCHCoreTests/CoreTests.swift": {
        105: ("non-example-ipv4", "98acd59581348b66bbfd0114e44f67315c3ad73cba0717e6ff04dfb45d7ccc92"),
        111: ("non-example-ipv4", "6055762de1355bf9e20cb9580c1d9e9fb045adc3daf95944bfaccc5e57fb71fc"),
    },
    b"app/Tests/CCHCoreTests/ProbeTests.swift": {
        78: ("non-example-ipv4", "be6738850faf27007e8e4ce8378b4cf6c87740e2d4d1fcacce9f54e3a3e55eb9"),
    },
    b"app/Tests/CCHCoreTests/SecurityTests.swift": {
        188: ("non-example-ipv4", "562ffdd83eded606e1c212e46944aa81f9324bc95c0e747e1c690cbb5f07c4d0"),
    },
    b"app/Tests/CCHGatewayTests/ReservedIPv4Tests.swift": {
        31: ("non-example-ipv4", "2b87af09b23b95f0eee9fb1ab81e0b26d7115511724f74eb22afb4901c7180c4"),
    },
    b"app/Tests/CCHouseKitTests/V011Tests.swift": {
        117: ("credential", "80f72abbaef08aca496446b7cb9392b6ae67ceefad1edce84376dd6f239bd411"),
        122: ("uri-credential", "84f85301eb63374273edd30c8a831b92c18e9c62b819c4f0c464f910e7e47789"),
        123: ("uri-credential", "245e8b17299ae20f14ae8b3e174c65076afdc0a91e0c0497faa308092a1026c4"),
    },
    b"rust/cch-gateway/src/policy.rs": {
        81: ("non-example-ipv4", "f107b9824291d3cc084655720a0a76f49190852697cb45bdd6781503cf023d5b"),
        100: ("non-example-ipv4", "51039b6619c4ccbbf0c2eb7930c0d495819f3977942e3c1a7685456773f21c6f"),
        101: ("non-example-ipv4", "4b6a585a8e208a33c486213ed291b34f14b2214aa5b96df3e5f745942d29c942"),
        102: ("non-example-ipv4", "633a00a01e102ba44af9b9b4ef5cd01e68e9844f3a02703a9de7d52fd110c7ca"),
        103: ("non-example-ipv4", "9c2f4f447057296c6a27d5e374457d88cee006bd1646e2d7537b65285f3a4c33"),
        104: ("non-example-ipv4", "45a8a0b6635d1b4f5b8b09710bdd4584ad6379c6db2ca78e6462b9eae15c1675"),
        105: ("non-example-ipv4", "eae3d69d61e8766fba70f8a196a8ecc62145ba932d3ec59f79f93767c270fbb3"),
        106: ("non-example-ipv4", "20a99f2039c8e6d3e4dae8a99e3d0cc6db8fd705af0f5cb52a4d2c7f28ca8edd"),
        107: ("non-example-ipv4", "2f3d59fc4e47f2ccc7d7cf02a3d634d26e712db1c128626a12a09555520331d1"),
        108: ("non-example-ipv4", "411f232819dac7a09971f8be7c79da39a36104c8e69cbce288ebdf4b8c15dd76"),
        109: ("non-example-ipv4", "dbf20ce3925a7f7190aedf8fce4cd20f40cf8b1ba63d58d8bdf7647f1ac4b30e"),
        110: ("non-example-ipv4", "8cb1013d8b0264fd0a9b54bac929a2957af51be51afc701d112c986e1e00c7bc"),
        111: ("non-example-ipv4", "6faaee973f2734b2250974800263e4b626560b047be883602a4029e4f11dd20c"),
        112: ("non-example-ipv4", "0993efbef76375b9850e80f23246d4f273f6b2f980b7c7cb6e185f7c07895355"),
        113: ("non-example-ipv4", "91d42ba6c4e46703cf34fa226a961cbcd21776b2c12dbdde43868f12f3ea80c1"),
        114: ("non-example-ipv4", "25584d5448b82e00f74107581d4e6c218e953f7f0309888e36e4b2a28d993b4c"),
    },
    b"rust/cch-nethelper/src/probe.rs": {
        481: ("non-example-ipv4", "badc4c64a6155f09a2a48c925d040c2e2d53c5a20cff12946255ce5445989949"),
        491: ("non-example-ipv4", "badc4c64a6155f09a2a48c925d040c2e2d53c5a20cff12946255ce5445989949"),
        492: ("non-example-ipv4", "badc4c64a6155f09a2a48c925d040c2e2d53c5a20cff12946255ce5445989949"),
    },
}


def ip_addresses(line):
    for data in IPV4.findall(line):
        try:
            address = ipaddress.IPv4Address(data.decode("ascii"))
        except ValueError:
            continue
        if str(address) not in PUBLIC_RESOLVERS and (address in PROTOCOL_ANYCAST
                                                    or not any(address in net for net in NONPUBLIC_NETWORKS)):
            yield address


def has_personal_email(line):
    for match in EMAIL.finditer(line):
        address = match[0].lower()
        domain = match[1].lower()
        if address == b"noreply@github.com" or SYSTEMD_GETTY.fullmatch(address):
            continue
        if any(domain == example or domain.endswith(b"." + example) for example in EXAMPLE_EMAIL_DOMAINS):
            continue
        return True
    return False


def has_uri_credentials(line):
    for match in URI.finditer(line):
        text = match[0].decode("utf-8", errors="replace")
        query = text.split("#", 1)[0].partition("?")[2]
        if any(key.lower() in SECRET_QUERY_FIELDS and len(value) >= 12
               and not PLACEHOLDER.match(value.encode("utf-8")) for key, value in parse_qsl(query)):
            return True
        # The SS parsers construct an authority at runtime, with neither a literal
        # endpoint nor literal credentials in these source expressions.
        if text == "ss://x@" or SYMBOLIC_AUTHORITY.match(text.partition("://")[2]):
            continue
        try:
            uri = urlsplit(text)
            host = (uri.hostname or "").removesuffix(".")
        except ValueError:
            if "@" in text:
                return True
            continue
        if uri.username is not None and (uri.password is not None or uri.scheme in PROXY_SCHEMES):
            # A fully elided credential is a display placeholder. An ellipsis in the
            # host, fragment or the other credential field cannot hide literal auth.
            if "…" in (uri.username, uri.password) and all(
                field in ("", "…", None) for field in (uri.username, uri.password)
            ):
                continue
            # Reserved documentation hosts and loopback are used with synthetic userinfo.
            try:
                addr = ipaddress.IPv4Address(host)
                fixture = addr.is_loopback or any(addr in net for net in DOCUMENTATION_NETWORKS)
            except ValueError:
                fixture = host in {"host", "localhost", "example.com", "example.net", "example.org"} or host.endswith(
                    (".example.com", ".invalid", ".example", ".test")
                )
            if not fixture:
                return True
        if uri.scheme in {"vmess", "ss"} and uri.username is None and re.fullmatch(r"[A-Za-z0-9_+/=-]{24,}", uri.netloc + uri.path):
            return True
    return False


def debian_index_lines(stream):
    # An APT dependency version with an epoch or Debian revision can resemble an IPv4 address.
    relationship = re.compile(rb"^(?:Pre-Depends|Depends|Recommends|Suggests|Breaks|Conflicts|Provides|Replaces):")
    version = re.compile(rb"\((?:<<|<=|=|>=|>>) (?:[0-9]+:[0-9][A-Za-z0-9.+~:-]*|[0-9][A-Za-z0-9.+~]*-[0-9][A-Za-z0-9.+~]*)\)")
    for line in stream:
        yield version.sub(b"(version)", line) if relationship.match(line) else line


def categories(line, executable=False, guest_resource=False):
    homes = MAC_HOME.findall(line)
    if homes and (guest_resource or any(user.lower() not in EXAMPLE_USERS for user in homes)):
        yield "personal-home-path"
    if guest_resource and (GUEST_BUILD_PATH.search(line)
                           or (HOST_HOME_PREFIX != b"/" and HOST_HOME_PREFIX in line)):
        yield "build-machine-path"
    if not executable and has_personal_email(line):
        yield "personal-email"
    if PRIVATE_KEY.search(line):
        yield "private-key"
    if SSH_KEY.search(line):
        yield "ssh-public-key-material"
    if TOKEN.search(line) or any(not PLACEHOLDER.match(secret) for secret in SECRET.findall(line)):
        yield "credential"
    if has_uri_credentials(line):
        yield "uri-credential"
    if not executable and next(ip_addresses(line), None) is not None:
        yield "non-example-ipv4"


def git(*args, cwd=None):
    return subprocess.check_output(["git", *args], cwd=cwd)


def hits(stream, fixture_path=None, *, executable=False, guest_resource=False):
    approvals = APPROVED_FIXTURES.get(fixture_path, {})
    for number, line in enumerate(stream, 1):
        approval = approvals.get(number)
        allowed = None
        if approval is not None:
            kind, digest = approval
            if kind in FIXTURE_CATEGORIES and hashlib.sha256(line.rstrip(b"\r\n")).hexdigest() == digest:
                allowed = kind
        for category in categories(line, executable=executable, guest_resource=guest_resource):
            if category != allowed:
                yield number, category


def display_path(path):
    if any(categories(path)):
        return "[sensitive path name redacted]"
    return os.fsdecode(path).encode("unicode_escape").decode("ascii")


def report(results, path, source):
    count = 0
    for line, category in results:
        print(f"{source}{display_path(path)}:{line}: {category}")
        count += 1
    return count


def scan_worktree(root):
    def unreadable(error):
        raise error

    failures = check_license(root / "LICENSE")
    for directory, dirs, files in os.walk(root, onerror=unreadable):
        dirs[:] = sorted(set(dirs) - EXCLUDED_DIRS)
        for name in sorted(set(dirs + files) - EXCLUDED_DIRS):
            full = Path(directory) / name
            path = os.fsencode(full.relative_to(root))
            mode = full.lstat().st_mode
            if stat.S_ISLNK(mode):
                failures += report(hits([os.fsencode(os.readlink(full))]), path, "worktree:")
            elif stat.S_ISREG(mode):
                with full.open("rb") as stream:
                    # Source text, including ignored and new files. Skip opaque compiled/image data.
                    if b"\0" not in stream.read(8192):
                        stream.seek(0)
                        failures += report(hits(stream, path), path, "worktree:")
            elif not stat.S_ISDIR(mode):
                failures += report(((1, "unsupported-file-type"),), path, "worktree:")
            failures += report(((1, kind) for kind in categories(path)), path, "worktree path:")
    return failures


def plist_fields(value):
    if isinstance(value, dict):
        for key, item in value.items():
            if isinstance(item, str):
                yield f'"{key}": "{item}"'.encode("utf-8")
            else:
                yield key.encode("utf-8")
                yield from plist_fields(item)
    elif isinstance(value, list):
        for item in value:
            yield from plist_fields(item)
    elif isinstance(value, str):
        yield value.encode("utf-8")
    elif isinstance(value, bytes):
        yield value


def scan_bundle(root):
    if not root.is_dir() or root.is_symlink():
        raise ValueError("expected a regular bundle directory")
    root = root.resolve()

    def unreadable(error):
        raise error

    failures = 0
    for directory, dirs, files in os.walk(root, onerror=unreadable):
        for name in sorted(dirs + files):
            full = Path(directory) / name
            relative = full.relative_to(root)
            path = os.fsencode(relative)
            mode = full.lstat().st_mode
            failures += report(((1, kind) for kind in categories(path)), path, "bundle path:")
            guest_resource = any(parent.parts[-3:] == ("Contents", "Resources", "guest")
                                 for parent in (*relative.parents, relative))
            if stat.S_ISLNK(mode):
                failures += report(hits([os.fsencode(os.readlink(full))]), path, "bundle:")
                if guest_resource:
                    failures += report(((1, "guest-resource-symlink"),), path, "bundle:")
                elif not full.resolve().is_relative_to(root):
                    failures += report(((1, "external-symlink"),), path, "bundle:")
            elif stat.S_ISREG(mode):
                with full.open("rb") as stream:
                    header = stream.read(8192)
                    stream.seek(0)
                    if not guest_resource and (full.suffix.lower() == ".plist" or header.startswith(b"bplist00")):
                        failures += report(hits(plist_fields(plistlib.load(stream))), path, "bundle:")
                    elif header and (guest_resource or header[:4] in MACHO_MAGICS or (mode & 0o111 and b"\0" in header)):
                        # Scan literal host paths and credentials in executable strings. Embedded
                        # library contacts and service addresses are not bundle text resources.
                        with mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as data:
                            strings = (match[0] for match in EXECUTABLE_STRINGS.finditer(data))
                            failures += report(hits(strings, executable=True, guest_resource=guest_resource),
                                               path, "bundle strings:")
                    elif path == b"Contents/Resources/Packages.gz":
                        with gzip.GzipFile(fileobj=stream) as index:
                            failures += report(hits(debian_index_lines(index)), path, "bundle:")
                    elif header.startswith((b"\xff\xfe", b"\xfe\xff")):
                        text = stream.read().decode("utf-16").encode("utf-8")
                        failures += report(hits(text.split(b"\n")), path, "bundle:")
                    elif b"\0" not in header:
                        failures += report(hits(stream), path, "bundle:")
            elif not stat.S_ISDIR(mode):
                failures += report(((1, "unsupported-file-type"),), path, "bundle:")
    return failures


def check_license(path):
    valid = False
    if path.is_file() and not path.is_symlink():
        with path.open("rb") as stream:
            data = stream.read(8193)
        paragraphs = re.split(rb"\r?\n[ \t]*\r?\n", data.strip(), maxsplit=2)
        if len(data) <= 8192 and len(paragraphs) == 3:
            title, copyright_line, body = paragraphs
            valid = (title == b"MIT License"
                     and re.fullmatch(rb"Copyright \(c\) [0-9]{4}(?:[-, ]+[0-9]{4})* [^\r\n]+", copyright_line)
                     and hashlib.sha256(b" ".join(body.split())).hexdigest() == MIT_BODY_SHA256)
    if not valid:
        return report(((1, "nonstandard-mit-license"),), b"LICENSE", "worktree:")
    return 0


def scan_history(root):
    failures = 0
    scanned = {}
    locations = set()
    refs = ["--all"]
    if subprocess.run(["git", "rev-parse", "--verify", "-q", "HEAD"], cwd=root, stdout=subprocess.DEVNULL).returncode == 0:
        refs.append("HEAD")
    for commit in git("rev-list", *refs, cwd=root).decode("ascii").splitlines():
        prefix = f"git:{commit}:"
        metadata = git("cat-file", "commit", commit, cwd=root)
        failures += report(hits(metadata.splitlines()), b"<commit>", prefix)
        for entry in git("ls-tree", "-rz", commit, cwd=root).split(b"\0"):
            if not entry:
                continue
            header, path = entry.split(b"\t", 1)
            mode, kind, oid = header.split()
            if kind != b"blob" or (oid, path, mode) in locations:
                continue
            locations.add((oid, path, mode))
            fixture_path = path if path in APPROVED_FIXTURES and mode in {b"100644", b"100755"} else None
            key = (oid, fixture_path)
            if key not in scanned:
                data = git("cat-file", "blob", oid.decode("ascii"), cwd=root)
                scanned[key] = tuple(hits(data.split(b"\n"), fixture_path))
            failures += report(scanned[key], path, prefix)
            failures += report(((1, kind) for kind in categories(path)), path, f"{prefix}path:")
    return failures


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    scope = parser.add_mutually_exclusive_group()
    scope.add_argument("--git-history", action="store_true", help="also inspect all reachable Git commits and blobs")
    scope.add_argument("--bundle", type=Path, help="inspect a staged .app before packaging")
    scope.add_argument("--text", type=Path, help="inspect a UTF-8 release note file")
    args = parser.parse_args()
    try:
        if args.text is not None:
            if not args.text.is_file():
                raise ValueError("expected a regular text file")
            data = args.text.read_bytes()
            data.decode("utf-8")
            if b"\0" in data:
                raise ValueError("release notes are not plain text")
            failures = report(hits(data.splitlines()), b"<release-notes>", "text:")
        elif args.bundle is not None:
            failures = scan_bundle(args.bundle)
        else:
            root = Path(os.fsdecode(git("rev-parse", "--show-toplevel").rstrip(b"\n"))).resolve()
            failures = scan_worktree(root)
            if args.git_history:
                failures += scan_history(root)
    except (OSError, ValueError, ExpatError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"privacy-audit: scan failed ({type(error).__name__})", file=sys.stderr)
        return 2
    print(f"privacy-audit: {failures} finding(s)", file=sys.stderr)
    return int(failures != 0)


if __name__ == "__main__":
    sys.exit(main())
