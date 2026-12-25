#!/usr/bin/env python3
"""Check signed manifest source reachability without downloading artifacts."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import subprocess
from urllib.parse import urljoin, urlsplit


def mirror_sources(mirrors, path):
    return [(urljoin(item["base_url"].rstrip("/") + "/", path), item["allowed_hosts"]) for item in mirrors]


def components(manifest):
    mirrors = manifest["mirrors"]
    image = manifest["debian_image"]
    yield "Debian cloud image", mirror_sources(mirrors["debian_cloud"], image["relative_path"]), None
    for package in manifest["deb_packages"]:
        snapshot = mirrors["snapshot"]
        archive = "debian" if package["archive"] == "debian_main" else "debian-security"
        base = snapshot["base_url"].rstrip("/")
        if urlsplit(base).hostname == "snapshot.debian.org" and not urlsplit(base).path:
            base += "/archive"
        sources = mirror_sources(mirrors[package["archive"]], package["pool_path"])
        fallback = (f'{base}/{archive}/{snapshot["timestamp"]}/{package["pool_path"]}', snapshot["allowed_hosts"])
        yield package["filename"], sources, fallback
    claude = manifest["claude_code"]
    yield "Claude Code", [(claude[key], claude["allowed_hosts"]) for key in ("zst_url", "raw_url")], None


def probe(source):
    url, allowed = source
    # Follow the same HTTPS and host allowlist policy as the App, including every redirect hop.
    for _ in range(6):
        host = urlsplit(url).hostname
        if urlsplit(url).scheme != "https" or host not in allowed:
            return False, "disallowed redirect"
        result = subprocess.run(
            ["curl", "-q", "--head", "--silent", "--output", "/dev/null",
             "--proto", "=https", "--retry", "1", "--connect-timeout", "6", "--max-time", "12",
             "--write-out", "%{http_code}\n%{redirect_url}", url],
            text=True, capture_output=True, check=False,
        )
        code, _, redirect = result.stdout.partition("\n")
        if result.returncode:
            return False, f"curl {result.returncode} (HTTP {code or '000'})"
        if code.startswith("2"):
            return True, f"HTTP {code}"
        if code.startswith("3") and redirect:
            url = redirect.strip()
            continue
        return False, f"HTTP {code}"
    return False, "redirect limit"


def check(item):
    name, sources, fallback = item
    reachable = False
    misses = []
    for source in sources:
        available, status = probe(source)
        reachable |= available
        if not available:
            misses.append(f"{urlsplit(source[0]).hostname} {status}")
    # Still diagnose snapshot outages, but require at least one ordinary mirror.
    if fallback:
        available, status = probe(fallback)
        if not available or not reachable:
            misses.append(f"{urlsplit(fallback[0]).hostname} {status} (fallback)")
    return name, reachable, misses


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    args = parser.parse_args()
    manifest = json.loads(args.manifest.read_bytes())
    failures = 0
    # Debian snapshot is rate-limited to two concurrent requests.
    with ThreadPoolExecutor(max_workers=2) as pool:
        for name, available, misses in pool.map(check, components(manifest)):
            failures += not available
            if misses:
                print(f"{'WARNING' if available else 'ERROR'} {name}: {'; '.join(misses)}", flush=True)
    print(f"runtime sources: {failures} components without a reachable regular source")
    return int(failures > 0)


if __name__ == "__main__":
    raise SystemExit(main())
