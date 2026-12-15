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
COMMIT_NOREPLY_EMAILS = frozenset(
    b"noreply" + b"@" + domain
    for domain in (b"github.com", b"anthropic.com", b"openai.com", b"google.com")
)
COMMIT_NOREPLY_DOMAINS = frozenset({b"users.noreply.github.com"})
SYSTEMD_GETTY = re.compile(rb"(?:serial-)?getty@(?:tty|hvc)[0-9]+\.service")
EXCLUDED_DIRS = {".git", ".runtime", ".build", "target"}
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
UNQUOTED_SECRET = re.compile(
    rb"(?:^|[^A-Za-z0-9_])(?:[A-Za-z0-9]+_)*(?:api[_-]?key|client[_-]?secret|auth[_-]?token|"
    rb"access[_-]?token|password|passwd|secret)\s*[:=]\s*([A-Za-z0-9._+/=-]{12,})(?=$|[\s#,;}\]])", re.I
)
CODE_IDENTIFIER = re.compile(rb"[A-Za-z_][A-Za-z_]*(?:\.[A-Za-z_][A-Za-z_]*)*")
PLACEHOLDER = re.compile(rb"(?i)^(?:test|dummy|example|sample|fixture|synthetic|fake|placeholder|not[-_]?secret|redacted|x{8,})")
IPV4 = re.compile(rb"(?<![A-Za-z0-9_.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![A-Za-z0-9_]|\.[A-Za-z0-9])")
IPV6 = re.compile(
    rb"(?<![A-Za-z0-9_:.])(?:"
    rb"(?:[0-9a-fA-F]{0,4}:){2,6}(?:[0-9]{1,3}\.){3}[0-9]{1,3}"
    rb"|(?:[0-9a-fA-F]{1,4}:){1,7}:(?:[0-9a-fA-F]{1,4}(?::[0-9a-fA-F]{1,4})*)?"
    rb"|(?:[0-9a-fA-F]{1,4}:){7}[0-9a-fA-F]{1,4}"
    rb"|::(?:[0-9a-fA-F]{1,4}(?::[0-9a-fA-F]{1,4})*)?"
    rb")(?![A-Za-z0-9_:.])"
)
# Stable, explicit ranges instead of ipaddress.is_private, whose classification varies by Python version.
PUBLIC_RESOLVERS = {
    "1.1.1.1", "1.0.0.1", "8.8.8.8", "8.8.4.4", "9.9.9.9", "149.112.112.112",
    "208.67.222.222", "208.67.220.220",
}
PUBLIC_IPV6_RESOLVERS = {
    ipaddress.IPv6Address(addr) for addr in (
        "2606:4700:4700::1111", "2606:4700:4700::1001", "2606:4700:4700::64", "2606:4700:4700::6400",
        "2001:4860:4860::8888", "2001:4860:4860::8844", "2001:4860:4860::64", "2001:4860:4860::6464",
        "2620:fe::fe", "2620:fe::9",
        "2620:119:35::35", "2620:119:53::53",
    )
}
DOCUMENTATION_NETWORKS = tuple(map(ipaddress.IPv4Network, ("192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24")))
NONPUBLIC_NETWORKS = DOCUMENTATION_NETWORKS + tuple(ipaddress.IPv4Network(net) for net in (
    "127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
    "0.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16", "198.18.0.0/15", "224.0.0.0/4", "240.0.0.0/4",
    "192.0.0.0/24", "192.88.99.2/32",
))
IPV6_GLOBAL_UNICAST = ipaddress.IPv6Network((0x2000 << 112, 3))
IPV6_DOCUMENTATION_NETWORKS = tuple(map(ipaddress.IPv6Network, ("2001:db8::/32", "3fff::/20")))
IPV6_NONPUBLIC_GLOBAL = IPV6_DOCUMENTATION_NETWORKS + tuple(map(ipaddress.IPv6Network, (
    "2001:2::/48",
    "2001:10::/28",
    "2001:20::/28",
    "2001:30::/28",
    "2002::/16",
)))
# The two globally reachable exceptions inside the IETF protocol assignments block.
PROTOCOL_ANYCAST = {ipaddress.IPv4Address("192.0.0.0") + host for host in (9, 10)}
URI = re.compile(rb"\b(?:https?|socks5h?|vless|vmess|trojan|ss|hy2|hysteria2)://[^\s<>\"'`]+", re.I)
PROXY_SCHEMES = {"socks5", "socks5h", "vless", "vmess", "trojan", "ss", "hy2", "hysteria2"}
SECRET_QUERY_FIELDS = {"token", "access_token", "api_key", "apikey", "client_secret", "password", "passwd"}
SYMBOLIC_AUTHORITY = re.compile(r"(?:\\\([A-Za-z_]\w*\)@\\\(|\{[A-Za-z_]\w*\}@\{[A-Za-z_]\w*\})")
FIXTURE_CATEGORIES = {"non-example-ipv4", "non-example-ipv6", "credential", "uri-credential"}
EXECUTABLE_STRINGS = re.compile(rb"[\x20-\x7e\x80-\xff]{4,}")
GUEST_BUILD_PATH = re.compile(rb"/(?:home|root|tmp|var/folders)/|/\.cargo/registry")
HOST_HOME_PREFIX = os.fsencode(Path.home()).rstrip(b"/") + b"/"
MACHO_MAGICS = {
    bytes.fromhex(magic) for magic in (
        "feedface", "cefaedfe", "feedfacf", "cffaedfe", "cafebabe", "bebafeca", "cafebabf", "bfbafeca",
    )
}
OPAQUE_BINARY_MAGICS = (
    b"\x89PNG\r\n\x1a\n",
    b"\x1f\x8b",
    b"icns",
    b"PK\x03\x04",
    b"%PDF-",
    b"\x7fELF",
    b"\x28\xb5\x2f\xfd",
    b"\xff\xd8\xff",
    b"GIF87a",
    b"GIF89a",
    b"RIFF",
)
EXTRA_PATTERNS_ENV = "CCH_PRIVACY_EXTRA_PATTERNS_FILE"
EXTRA_PATTERNS = ()
# Reviewed test literals that must look public/secret to exercise classifiers and redactors.
# Each entry pins the relative path and SHA-256 of the entire line without its newline, so moving
# a reviewed line keeps its approval while any edit to it, including an inline comment, voids it.
# Keep home paths, email, keys, filenames and symlink targets outside this exception mechanism.
APPROVED_FIXTURES = {
    b'app/Tests/CCHCoreTests/CoreTests.swift': {
        "98acd59581348b66bbfd0114e44f67315c3ad73cba0717e6ff04dfb45d7ccc92": "non-example-ipv4",
        "6055762de1355bf9e20cb9580c1d9e9fb045adc3daf95944bfaccc5e57fb71fc": "non-example-ipv4",
    },
    b'app/Tests/CCHCoreTests/ProbeTests.swift': {
        "be6738850faf27007e8e4ce8378b4cf6c87740e2d4d1fcacce9f54e3a3e55eb9": "non-example-ipv4",
    },
    b'app/Tests/CCHGatewayTests/ReservedIPv4Tests.swift': {
        "2b87af09b23b95f0eee9fb1ab81e0b26d7115511724f74eb22afb4901c7180c4": "non-example-ipv4",
    },
    b'app/Tests/CCHouseKitTests/V011Tests.swift': {
        "d9594875c731488ad8e86b78471f90c287e7abc03f1ef3ff03492d5bbfd1aed0": "credential",
        "80f72abbaef08aca496446b7cb9392b6ae67ceefad1edce84376dd6f239bd411": "credential",
        "84f85301eb63374273edd30c8a831b92c18e9c62b819c4f0c464f910e7e47789": "uri-credential",
        "245e8b17299ae20f14ae8b3e174c65076afdc0a91e0c0497faa308092a1026c4": "uri-credential",
    },
    b'rust/cch-gateway/src/policy.rs': {
        "f107b9824291d3cc084655720a0a76f49190852697cb45bdd6781503cf023d5b": "non-example-ipv4",
        "51039b6619c4ccbbf0c2eb7930c0d495819f3977942e3c1a7685456773f21c6f": "non-example-ipv4",
        "4b6a585a8e208a33c486213ed291b34f14b2214aa5b96df3e5f745942d29c942": "non-example-ipv4",
        "633a00a01e102ba44af9b9b4ef5cd01e68e9844f3a02703a9de7d52fd110c7ca": "non-example-ipv4",
        "9c2f4f447057296c6a27d5e374457d88cee006bd1646e2d7537b65285f3a4c33": "non-example-ipv4",
        "45a8a0b6635d1b4f5b8b09710bdd4584ad6379c6db2ca78e6462b9eae15c1675": "non-example-ipv4",
        "eae3d69d61e8766fba70f8a196a8ecc62145ba932d3ec59f79f93767c270fbb3": "non-example-ipv4",
        "20a99f2039c8e6d3e4dae8a99e3d0cc6db8fd705af0f5cb52a4d2c7f28ca8edd": "non-example-ipv4",
        "2f3d59fc4e47f2ccc7d7cf02a3d634d26e712db1c128626a12a09555520331d1": "non-example-ipv4",
        "411f232819dac7a09971f8be7c79da39a36104c8e69cbce288ebdf4b8c15dd76": "non-example-ipv4",
        "dbf20ce3925a7f7190aedf8fce4cd20f40cf8b1ba63d58d8bdf7647f1ac4b30e": "non-example-ipv4",
        "8cb1013d8b0264fd0a9b54bac929a2957af51be51afc701d112c986e1e00c7bc": "non-example-ipv4",
        "6faaee973f2734b2250974800263e4b626560b047be883602a4029e4f11dd20c": "non-example-ipv4",
        "0993efbef76375b9850e80f23246d4f273f6b2f980b7c7cb6e185f7c07895355": "non-example-ipv4",
        "91d42ba6c4e46703cf34fa226a961cbcd21776b2c12dbdde43868f12f3ea80c1": "non-example-ipv4",
        "25584d5448b82e00f74107581d4e6c218e953f7f0309888e36e4b2a28d993b4c": "non-example-ipv4",
    },
    b'rust/cch-gateway/src/dns.rs': {
        "2039c59dfe35b30ec7f5c8157006a8e0b376d5be402a858824b48d871c440475": "non-example-ipv6",
    },
    b'rust/cch-nethelper/src/dns_probe.rs': {
        "3266272365d3d63e165487f85f163789bac538936965d0f3cf7d50aaad8ab5d5": "non-example-ipv6",
        "6aa685d1069b2ed829a8eb7977b084a55bf1e096e5503cb581606d0bb541bc58": "non-example-ipv6",
        "23ea6a88cfd782cb7d6899b87a9c38a90d0f0622b448cd003fd8e6511c4d5dce": "non-example-ipv6",
        "e8c79217014905035be618078d355e0cf8458540af1358695bb46bd8e9850343": "non-example-ipv6",
    },
    b'rust/cch-nethelper/src/probe.rs': {
        "badc4c64a6155f09a2a48c925d040c2e2d53c5a20cff12946255ce5445989949": frozenset({"non-example-ipv4", "non-example-ipv6"}),
    },
}


def load_extra_patterns(env=None):
    source_env = os.environ if env is None else env
    raw_path = (source_env.get(EXTRA_PATTERNS_ENV) or "").strip()
    if not raw_path:
        return ()
    patterns_path = Path(raw_path)
    if not patterns_path.is_file():
        raise ValueError("extra patterns file is not a regular file")
    compiled = []
    for raw_line in patterns_path.read_text(encoding="utf-8").splitlines():
        entry = raw_line.strip()
        if not entry or entry.startswith("#"):
            continue
        if entry.startswith("re:"):
            expr = entry[3:]
            if not expr:
                raise ValueError("empty regex in extra patterns file")
            try:
                compiled.append(re.compile(expr.encode("utf-8"), re.I))
            except re.error as exc:
                raise ValueError("invalid regex in extra patterns file") from exc
        else:
            compiled.append(re.compile(re.escape(entry.encode("utf-8")), re.I))
    return tuple(compiled)


def is_public_ipv4(address):
    return str(address) not in PUBLIC_RESOLVERS and (
        address in PROTOCOL_ANYCAST or not any(address in net for net in NONPUBLIC_NETWORKS)
    )


def ip_addresses(line):
    for data in IPV4.findall(line):
        try:
            address = ipaddress.IPv4Address(data.decode("ascii"))
        except ValueError:
            continue
        if is_public_ipv4(address):
            yield address


def ipv6_addresses(line):
    for data in IPV6.findall(line):
        try:
            address = ipaddress.IPv6Address(data.decode("ascii"))
        except ValueError:
            continue
        if address.ipv4_mapped is not None:
            if is_public_ipv4(address.ipv4_mapped):
                yield address
        elif address.sixtofour is not None:
            if is_public_ipv4(address.sixtofour):
                yield address
        elif (
            address in IPV6_GLOBAL_UNICAST
            and address not in PUBLIC_IPV6_RESOLVERS
            and not any(address in net for net in IPV6_NONPUBLIC_GLOBAL)
        ):
            yield address


def has_personal_email(line, *, commit_metadata=False):
    for match in EMAIL.finditer(line):
        address = match[0].lower()
        domain = match[1].lower()
        if address == b"noreply@github.com" or SYSTEMD_GETTY.fullmatch(address):
            continue
        if commit_metadata and (address in COMMIT_NOREPLY_EMAILS or domain in COMMIT_NOREPLY_DOMAINS):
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
                addr = ipaddress.ip_address(host)
                if isinstance(addr, ipaddress.IPv4Address):
                    fixture = addr.is_loopback or any(addr in net for net in DOCUMENTATION_NETWORKS)
                else:
                    fixture = addr.is_loopback or any(addr in net for net in IPV6_DOCUMENTATION_NETWORKS)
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


def has_secret_assignment(line):
    if any(not PLACEHOLDER.match(secret) for secret in SECRET.findall(line)):
        return True
    for secret in UNQUOTED_SECRET.findall(line):
        if not PLACEHOLDER.match(secret) and not CODE_IDENTIFIER.fullmatch(secret):
            return True
    return False


def categories(line, executable=False, guest_resource=False, commit_metadata=False):
    homes = MAC_HOME.findall(line)
    if homes and (guest_resource or any(user.lower() not in EXAMPLE_USERS for user in homes)):
        yield "personal-home-path"
    if guest_resource and (GUEST_BUILD_PATH.search(line)
                           or (HOST_HOME_PREFIX != b"/" and HOST_HOME_PREFIX in line)):
        yield "build-machine-path"
    if not executable and has_personal_email(line, commit_metadata=commit_metadata):
        yield "personal-email"
    if PRIVATE_KEY.search(line):
        yield "private-key"
    if SSH_KEY.search(line):
        yield "ssh-public-key-material"
    if TOKEN.search(line) or has_secret_assignment(line):
        yield "credential"
    if has_uri_credentials(line):
        yield "uri-credential"
    if not executable and next(ip_addresses(line), None) is not None:
        yield "non-example-ipv4"
    if not executable and next(ipv6_addresses(line), None) is not None:
        yield "non-example-ipv6"
    if EXTRA_PATTERNS and any(pattern.search(line) for pattern in EXTRA_PATTERNS):
        yield "custom-pattern"


def git(*args, cwd=None):
    return subprocess.check_output(["git", *args], cwd=cwd)


def hits(stream, fixture_path=None, *, executable=False, guest_resource=False, commit_metadata=False):
    approvals = APPROVED_FIXTURES.get(fixture_path, {})
    for number, line in enumerate(stream, 1):
        raw_allowed = approvals.get(hashlib.sha256(line.rstrip(b"\r\n")).hexdigest()) if approvals else None
        if isinstance(raw_allowed, str):
            allowed = {raw_allowed} & FIXTURE_CATEGORIES
        elif isinstance(raw_allowed, (set, frozenset, tuple, list)):
            allowed = set(raw_allowed) & FIXTURE_CATEGORIES
        else:
            allowed = set()
        for category in categories(
            line,
            executable=executable,
            guest_resource=guest_resource,
            commit_metadata=commit_metadata,
        ):
            if category not in allowed:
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


def _looks_like_opaque_binary(header):
    if len(header) >= 4 and header[:4] in MACHO_MAGICS:
        return True
    return any(header.startswith(magic) for magic in OPAQUE_BINARY_MAGICS)


def _decode_bomless_utf16(raw):
    if len(raw) < 4 or len(raw) % 2 != 0:
        return None
    sample = raw[:min(len(raw), 512)]
    if len(sample) % 2 != 0:
        sample = sample[:-1]
    pairs = len(sample) // 2
    if pairs < 2:
        return None
    even = sample[0::2]
    odd = sample[1::2]
    def is_text_byte(b):
        return b in (9, 10, 13) or 0x20 <= b <= 0x7E
    if odd.count(0) * 10 >= pairs * 7 and sum(is_text_byte(b) for b in even) * 10 >= pairs * 7:
        encoding = "utf-16-le"
    elif even.count(0) * 10 >= pairs * 7 and sum(is_text_byte(b) for b in odd) * 10 >= pairs * 7:
        encoding = "utf-16-be"
    else:
        return None
    try:
        return raw.decode(encoding).encode("utf-8").splitlines()
    except UnicodeDecodeError:
        return None


def decode_source_bytes(raw, path):
    header = raw[:8192]
    if header.startswith(b"bplist00") or (path.lower().endswith(b".plist") and b"\0" in header):
        return tuple(plist_fields(plistlib.loads(raw)))
    if header.startswith((b"\xff\xfe\x00\x00", b"\x00\x00\xfe\xff")):
        return raw.decode("utf-32").encode("utf-8").splitlines()
    if header.startswith((b"\xff\xfe", b"\xfe\xff")):
        return raw.decode("utf-16").encode("utf-8").splitlines()
    if b"\0" not in header:
        return raw.split(b"\n")
    if _looks_like_opaque_binary(header):
        return None
    return _decode_bomless_utf16(raw)


def scan_worktree(root):
    # Tracked files plus new files Git would pick up; .gitignore'd local logs and notes stay out.
    listed = git("ls-files", "-z", "--cached", "--others", "--exclude-standard", cwd=root).split(b"\0")
    failures = 0
    reported_symlink_ancestors = set()
    for path in sorted(set(filter(None, listed))):
        if EXCLUDED_DIRS.intersection(os.fsdecode(path).split("/")):
            continue
        parts = os.fsdecode(path).split("/")
        ancestor_symlink = None
        ancestor_nondir = False
        try:
            # Never follow a cached path through an ancestor that is now a symlink or a file.
            # Report symlink parent directories as findings instead of silently skipping them.
            for depth in range(1, len(parts)):
                ancestor = root.joinpath(*parts[:depth])
                ancestor_mode = ancestor.lstat().st_mode
                if stat.S_ISLNK(ancestor_mode):
                    ancestor_symlink = ancestor
                    break
                if not stat.S_ISDIR(ancestor_mode):
                    ancestor_nondir = True
                    break
            if ancestor_symlink is not None:
                failures += report(((1, "symlink-parent-dir"),), path, "worktree:")
                if ancestor_symlink not in reported_symlink_ancestors:
                    reported_symlink_ancestors.add(ancestor_symlink)
                    anc_rel = os.fsencode(ancestor_symlink.relative_to(root).as_posix())
                    failures += report(hits([os.fsencode(os.readlink(ancestor_symlink))]), anc_rel, "worktree:")
                continue
            if ancestor_nondir:
                continue
            full = root.joinpath(*parts)
            mode = full.lstat().st_mode
        except FileNotFoundError:
            continue  # tracked but deleted in the worktree
        if stat.S_ISLNK(mode):
            failures += report(hits([os.fsencode(os.readlink(full))]), path, "worktree:")
        elif stat.S_ISREG(mode):
            with full.open("rb") as stream:
                header = stream.read(8192)
                if header.startswith((b"bplist00", b"\xff\xfe", b"\xfe\xff", b"\x00\x00\xfe\xff")) or b"\0" in header:
                    stream.seek(0)
                    lines = decode_source_bytes(stream.read(), path)
                    if lines is not None:
                        failures += report(hits(lines, path), path, "worktree:")
                else:
                    stream.seek(0)
                    failures += report(hits(stream, path), path, "worktree:")
        elif not stat.S_ISDIR(mode):  # a submodule gitlink is a directory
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


def bundle_string_hits(data, path, guest_resource):
    for number, match in enumerate(EXECUTABLE_STRINGS.finditer(data), 1):
        for category in categories(match[0], executable=True, guest_resource=guest_resource):
            # This guest runtime socket is not a build path. Pin the entire source line,
            # including both LF boundaries, since tabs and NULs also split executable strings.
            if (category == "build-machine-path"
                    and path == b"Contents/Resources/guest/cch-set-color-scheme"
                    and data[match.start() - 1:match.end() + 1] ==
                    b'\n        check(not os.environ.get("DISPLAY") or not Path("/tmp/.X11-unix/X0").exists())\n'):
                continue
            yield number, category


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
                            failures += report(bundle_string_hits(data, path, guest_resource),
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


def scan_history(root, rev_range=None):
    failures = 0
    scanned = {}
    locations = set()
    if rev_range is not None:
        if not rev_range.strip() or rev_range.startswith("-"):
            raise ValueError("invalid git revision range")
        refs = [rev_range, "--"]
    else:
        refs = ["--all"]
        if subprocess.run(["git", "rev-parse", "--verify", "-q", "HEAD"], cwd=root, stdout=subprocess.DEVNULL).returncode == 0:
            refs.append("HEAD")
    for commit in git("rev-list", *refs, cwd=root).decode("ascii").splitlines():
        prefix = f"git:{commit}:"
        metadata = git("cat-file", "commit", commit, cwd=root)
        failures += report(hits(metadata.splitlines(), commit_metadata=True), b"<commit>", prefix)
        for entry in git("ls-tree", "-rz", commit, cwd=root).split(b"\0"):
            if not entry:
                continue
            header, path = entry.split(b"\t", 1)
            mode, kind, oid = header.split()
            if kind != b"blob" or (oid, path, mode) in locations:
                continue
            locations.add((oid, path, mode))
            fixture_path = path if path in APPROVED_FIXTURES and mode in {b"100644", b"100755"} else None
            key = (oid, fixture_path, path.lower().endswith(b".plist"))
            if key not in scanned:
                data = git("cat-file", "blob", oid.decode("ascii"), cwd=root)
                lines = decode_source_bytes(data, path)
                scanned[key] = tuple(hits(lines, fixture_path)) if lines is not None else ()
            failures += report(scanned[key], path, prefix)
            failures += report(((1, kind) for kind in categories(path)), path, f"{prefix}path:")
    return failures


def main():
    global EXTRA_PATTERNS
    parser = argparse.ArgumentParser(description=__doc__)
    scope = parser.add_mutually_exclusive_group()
    scope.add_argument(
        "--git-history",
        nargs="?",
        const="__ALL__",
        default=None,
        metavar="RANGE",
        help="also inspect Git commits and blobs (all reachable refs, or a rev-list RANGE like base..head)",
    )
    scope.add_argument("--bundle", type=Path, help="inspect a staged .app before packaging")
    scope.add_argument("--text", type=Path, help="inspect a UTF-8 release note file")
    args = parser.parse_args()
    try:
        EXTRA_PATTERNS = load_extra_patterns()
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
            if args.git_history is not None:
                rev_range = None if args.git_history == "__ALL__" else args.git_history
                failures += scan_history(root, rev_range=rev_range)
    except (OSError, ValueError, ExpatError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"privacy-audit: scan failed ({type(error).__name__})", file=sys.stderr)
        return 2
    print(f"privacy-audit: {failures} finding(s)", file=sys.stderr)
    return int(failures != 0)


if __name__ == "__main__":
    sys.exit(main())
