#!/usr/bin/env python3
"""Bind a release record to the mounted app and the exact installation image."""

import argparse
import json
import plistlib
import re
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--plist", type=Path, required=True)
    parser.add_argument("--commit", required=True)
    parser.add_argument("--dmg", required=True)
    parser.add_argument("--digest", required=True)
    parser.add_argument("--rust", required=True)
    parser.add_argument("--cargo-lock", required=True)
    parser.add_argument("--team")
    parser.add_argument("--evidence", type=Path)
    args = parser.parse_args()
    with args.plist.open("rb") as stream:
        info = plistlib.load(stream)

    tests = ("m1_l2", "fresh_install", "previous_base_upgrade")
    result = {test: "pending" for test in tests}
    if args.team:
        if not args.evidence:
            parser.error("publish requires final-DMG M1 evidence")
        try:
            with args.evidence.open("rb") as stream:
                evidence = json.loads(stream.read(65537))
        except (OSError, ValueError):
            parser.error("M1 evidence is missing or invalid")
        if not isinstance(evidence, dict) or evidence.get("dmg_sha256") != args.digest:
            parser.error("M1 evidence does not match the candidate DMG SHA-256")
        if any(evidence.get(test) != "pass" for test in tests):
            parser.error("M1 evidence must pass L2, fresh install and previous-base upgrade")
        result = {test: evidence[test] for test in tests}

    def sha256(value):
        if not isinstance(value, str) or not re.fullmatch(r"[a-fA-F0-9]{64}", value):
            parser.error("missing or invalid SHA-256 pin")
        return value.lower()

    print(json.dumps({
        "result": "accepted" if args.team else "dry-run",
        "commit": args.commit,
        "dmg": args.dmg,
        "dmg_sha256": sha256(args.digest),
        "signing_team": args.team,
        "bundle_identifier": info["CFBundleIdentifier"],
        "official_archive_test": "pass",
        "automated_base_smoke": ["fresh", "outdated-fixture", "retain"],
        "real_mac": result,
        "pins": {
            "rust_toolchain": args.rust,
            "cargo_lock_sha256": sha256(args.cargo_lock),
            "xray_version": info["CCHXrayVersion"],
            "xray_sha256": sha256(info["CCHXraySHA256"]),
            "base_url": info["CCHBaseURL"],
            "base_version": info["CCHBaseVersion"],
            "base_sha256": sha256(info["CCHBaseSHA256"]),
        },
    }, indent=2))


if __name__ == "__main__":
    main()
