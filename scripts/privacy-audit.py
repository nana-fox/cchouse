#!/usr/bin/env python3
"""Report sensitive data locations without echoing matched values."""
import argparse
import ipaddress
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
from urllib.parse import parse_qsl, urlsplit

MAC_HOME = re.compile(rb"/Users/([a-zA-Z0-9._-]+)")
EXAMPLE_USERS = {b"shared", b"example", b"username", b"user", b"me", b"you", b"alice", b"bob", b"x", b"test", b"tester"}
GMAIL = re.compile(rb"[a-z0-9.!#$%&'*+/=?^_`{|}~-]+@gmail\.com\b", re.I)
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
IPV4 = re.compile(rb"(?<![A-Za-z0-9_.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![A-Za-z0-9_.])")
# Project virtual subnets and known infrastructure, plus special-use address ranges rather than real endpoints.
PUBLIC_RESOLVERS = {"1.1.1.1", "1.0.0.1", "8.8.8.8", "8.8.4.4", "9.9.9.9", "149.112.112.112"}
EXAMPLE_NETWORKS = tuple(ipaddress.IPv4Network(net) for net in (
    "192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24", "127.0.0.0/8",
    "0.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16", "198.18.0.0/15", "224.0.0.0/4", "240.0.0.0/4",
    "10.98.0.0/24", "192.168.64.0/24",
))
URI = re.compile(rb"\b(?:https?|socks5h?|vless|vmess|trojan|ss|hy2|hysteria2)://[^\s<>\"'`]+", re.I)
PROXY_SCHEMES = {"socks5", "socks5h", "vless", "vmess", "trojan", "ss", "hy2", "hysteria2"}
SECRET_QUERY_FIELDS = {"token", "access_token", "api_key", "apikey", "client_secret", "password", "passwd"}


def ip_addresses(line):
    for data in IPV4.findall(line):
        try:
            address = ipaddress.IPv4Address(data.decode("ascii"))
        except ValueError:
            continue
        if str(address) not in PUBLIC_RESOLVERS and not any(address in net for net in EXAMPLE_NETWORKS):
            yield address


def has_uri_credentials(line):
    for match in URI.finditer(line):
        text = match[0].decode("ascii", errors="replace")
        try:
            uri = urlsplit(text)
            host = uri.hostname or ""
        except ValueError:
            continue
        if any(key.lower() in SECRET_QUERY_FIELDS and len(value) >= 12
               and not PLACEHOLDER.match(value.encode("utf-8")) for key, value in parse_qsl(uri.query)):
            return True
        if uri.username is not None and (uri.password is not None or uri.scheme in PROXY_SCHEMES):
            # Proxy fixtures can use documentation destinations and loopback with synthetic auth.
            # Common public docs use reserved names such as example.invalid.
            try:
                addr = ipaddress.IPv4Address(host)
                fixture = addr.is_loopback or any(addr in net for net in EXAMPLE_NETWORKS[:3])
            except ValueError:
                fixture = host in {"host", "localhost", "example.com", "example.net", "example.org"} or host.endswith((".invalid", ".example", ".test"))
            if not host or any(char in text for char in "{}<>"):
                continue  # source-code templates, not a literal connection URI
            if not fixture:
                return True
        if uri.scheme in {"vmess", "ss"} and uri.username is None and re.fullmatch(r"[A-Za-z0-9_+/=-]{24,}", uri.netloc + uri.path):
            return True
    return False


def categories(line):
    if any(user.lower() not in EXAMPLE_USERS for user in MAC_HOME.findall(line)):
        yield "personal-home-path"
    if GMAIL.search(line):
        yield "personal-gmail"
    if PRIVATE_KEY.search(line):
        yield "private-key"
    if SSH_KEY.search(line):
        yield "ssh-public-key-material"
    if TOKEN.search(line) or any(not PLACEHOLDER.match(secret) for secret in SECRET.findall(line)):
        yield "credential"
    if has_uri_credentials(line):
        yield "uri-credential"
    if next(ip_addresses(line), None) is not None:
        yield "non-example-ipv4"


def git(*args, cwd=None):
    return subprocess.check_output(["git", *args], cwd=cwd)


def hits(stream):
    for number, line in enumerate(stream, 1):
        for category in categories(line):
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
    failures = 0
    for path in sorted(set(git("ls-files", "-z", cwd=root).split(b"\0")) - {b""}):
        full = root / os.fsdecode(path)
        if not full.parent.resolve().is_relative_to(root):
            failures += report(((1, "tracked-path-outside-repo"),), path, "worktree:")
            continue
        try:
            mode = full.lstat().st_mode
        except FileNotFoundError:
            continue  # deletion in the worktree; --git-history still covers its committed contents
        if stat.S_ISLNK(mode):
            failures += report(hits([os.fsencode(os.readlink(full))]), path, "worktree:")
        elif stat.S_ISREG(mode):
            with full.open("rb") as stream:
                failures += report(hits(stream), path, "worktree:")
        elif not stat.S_ISDIR(mode):
            raise ValueError(f"tracked non-file: {display_path(path)}")
        failures += report(((1, kind) for kind in categories(path)), path, "worktree path:")
    return failures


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
            _, kind, oid = header.split()
            if kind != b"blob" or (oid, path) in locations:
                continue
            locations.add((oid, path))
            if oid not in scanned:
                scanned[oid] = tuple(hits(git("cat-file", "blob", oid.decode("ascii"), cwd=root).splitlines()))
            failures += report(scanned[oid], path, prefix)
            failures += report(((1, kind) for kind in categories(path)), path, f"{prefix}path:")
    return failures


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--git-history", action="store_true", help="also inspect all reachable Git commits and blobs")
    args = parser.parse_args()
    try:
        root = Path(os.fsdecode(git("rev-parse", "--show-toplevel").rstrip(b"\n"))).resolve()
        failures = scan_worktree(root)
        if args.git_history:
            failures += scan_history(root)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"privacy-audit: scan failed ({type(error).__name__})", file=sys.stderr)
        return 2
    print(f"privacy-audit: {failures} finding(s)", file=sys.stderr)
    return int(failures != 0)


if __name__ == "__main__":
    sys.exit(main())
