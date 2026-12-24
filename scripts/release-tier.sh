#!/usr/bin/env bash
# Print a machine-readable tier for the complete public-release-to-candidate diff.
set -euo pipefail
exec python3 -I - "$(dirname "$0")/release-github.sh" "$@" <<'PY'
import argparse
from fnmatch import fnmatchcase
import json
import plistlib
import re
import subprocess
import sys
from xml.parsers.expat import ExpatError

parser = argparse.ArgumentParser(description="Classify a candidate against the last public cchouse release.")
parser.add_argument("--head", default="HEAD")
parser.add_argument("--tier", choices=["heavy", "light"])
parser.add_argument("--reason")
parser.add_argument("--info-plist-version-only", nargs=2, metavar=("BASE", "HEAD"),
                    help="only exit 0 if Info.plist differs in nothing but its version keys")
github = ("bash", sys.argv[1], "read", "--timeout", "30")
args = parser.parse_args(sys.argv[2:])
if args.tier == "light":
    if not args.reason or not args.reason.strip() or len(args.reason.splitlines()) != 1 or args.reason.endswith(("\n", "\r")):
        parser.error("--tier light requires a non-empty single-line --reason")
elif args.reason is not None:
    parser.error("--reason requires --tier light")
result = {"tier": "heavy", "reason": "", "previous_tag": None, "previous_commit": None}


def command(*argv):
    return subprocess.check_output(argv, timeout=30, stderr=subprocess.DEVNULL)


def remote(*argv):
    return subprocess.check_output((*github, *argv))


# Paths that change the shipped DMG bytes or a security boundary. No maintainer override.
HARD_PATHS = (
    "rust/*", "guest-image/*", "app/Sources/CCHCore/*", "app/Sources/CCHGateway*",
    "app/Sources/cchouse/*", "app/Package.swift", "app/Resources/Packages.gz", "app/scripts/*",
    "scripts/dmg-package*", "scripts/build-dmg*", "scripts/build-app*", "scripts/release-network.py",
)
HARD_NAMES = {"runtime-manifest.json", "cchouse.entitlements", "Package.resolved", "Cargo.lock"}
INFO_PLIST = "app/Resources/Info.plist"
ALLOWLIST = "scripts/release-tier-allowlist.txt"


class UniquePlistDict(dict):
    def __setitem__(self, key, value):
        if key in self:
            raise ValueError("duplicate plist key")
        super().__setitem__(key, value)


def version_only(base, head):
    try:
        def nonversion_fields(revision):
            fields = plistlib.loads(command("git", "show", f"{revision}:{INFO_PLIST}"), dict_type=UniquePlistDict)
            for key in ("CFBundleVersion", "CFBundleShortVersionString"):
                if not isinstance(fields.pop(key), str):
                    raise ValueError("invalid version field")
            return plistlib.dumps(fields, fmt=plistlib.FMT_BINARY)

        return nonversion_fields(base) == nonversion_fields(head)
    except (ValueError, KeyError, AttributeError, TypeError, ExpatError, plistlib.InvalidFileException,
            subprocess.SubprocessError):
        return False


if args.info_plist_version_only:
    sys.exit(not version_only(*args.info_plist_version_only))


def hard_path(path, base, head):
    if path == INFO_PLIST:
        return not version_only(base, head)
    if path.startswith("app/Sources/CCHouseKit/") and not path.startswith("app/Sources/CCHouseKit/UI/"):
        return True
    return path.rsplit("/", 1)[-1] in HARD_NAMES or any(fnmatchcase(path, rule) for rule in HARD_PATHS)


def classify():
    published = remote(
        "gh", "api", "--hostname", "github.com", "--paginate",
        "repos/nana-fox/cchouse/releases?per_page=100", "--jq",
        '.[] | select(.draft == false and .published_at != null) | .tag_name as $tag | '
        '[.assets[] | select(.name == ("cchouse-" + $tag + "-arm64.dmg"))] as $images | '
        'select(($images | length) > 0) | '
        '[ (.body // "") | scan("(?m)^<!-- cchouse-release-cch-release[.][A-Za-z0-9]{6}-([a-f0-9]{40}) -->$") | .[0] ] as $commits | '
        '[.published_at, $tag, '
        '(if ($images | length) == 1 and $images[0].state == "uploaded" and $images[0].size > 0 '
        'then ($images[0].digest // "-") else "-" end), '
        '(if ($commits | length) == 0 then "-" elif ($commits | length) == 1 '
        'then $commits[0] else "ambiguous" end)] | @tsv',
    ).decode().splitlines()
    if not published:
        return "no public release baseline"
    latest = max(row.split("\t")[0] for row in published)
    rows = {row for row in published if row.startswith(latest + "\t")}
    if len(rows) != 1:
        return "ambiguous most recent public App release"
    _, tag, digest, published_commit = rows.pop().split("\t")
    if not re.fullmatch(r"sha256:[a-f0-9]{64}", digest):
        return "public App asset has missing or contradictory digest evidence"
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9][A-Za-z0-9.-]*)?", tag):
        return "invalid public release tag"
    checksums = remote("gh", "release", "download", tag, "--repo", "github.com/nana-fox/cchouse",
                       "--pattern", "SHA256SUMS", "--output", "-").decode()
    expected_name = f"cchouse-{tag}-arm64.dmg"
    matching = [parts[0] for line in checksums.splitlines() if len(parts := line.split()) == 2
                and parts[1] == expected_name]
    if matching != [digest.removeprefix("sha256:")]:
        return "public App asset and SHA256SUMS disagree"
    ref = f"refs/tags/{tag}"
    local_ref = command("git", "rev-parse", "--verify", ref).strip()
    if remote("git", "ls-remote", "--exit-code", "--tags", "--refs", "origin", ref).strip() != local_ref + b"\t" + ref.encode():
        return "local tag disagrees with the public remote"
    if command("git", "cat-file", "-t", local_ref).strip() != b"tag":
        return "public release tag is not annotated"
    base = command("git", "rev-parse", "--verify", f"{ref}^{{commit}}").strip().decode()
    tag_commits = re.findall(rb"(?m)^cchouse-release-cch-release\.[A-Za-z0-9]{6}-([a-f0-9]{40})$",
                             command("git", "for-each-ref", "--format=%(contents)", ref))
    if published_commit not in ("-", base) or (tag_commits and tag_commits != [base.encode()]):
        return "public App release marker disagrees with the tag commit"
    head = command("git", "rev-parse", "--verify", "--end-of-options", f"{args.head}^{{commit}}").strip().decode()
    command("git", "merge-base", "--is-ancestor", base, head)
    result.update(previous_tag=tag, previous_commit=base)

    # Disable rename detection so a rename always contains an add and a delete. Raw mode catches
    # executable-bit changes and file-type changes as well as additions/deletions.
    raw = command("git", "diff", "--no-ext-diff", "--no-renames", "--ignore-submodules=none", "--raw", "-z", base, head, "--")
    fields = raw.split(b"\0")[:-1]
    if not fields:
        return "no changed paths since the public release"
    paths = [path.decode() for path in fields[1::2]]
    for metadata, path in zip(fields[::2], paths):
        if hard_path(path, base, head):
            return f"hard release boundary: {path!r}"
        old, new = metadata[1:].split()[:2]
        modes = {old, new} - {b"000000"}
        executable = path.startswith("scripts/") or path == "install.sh"
        if modes != {b"100644"} and not (modes == {b"100755"} and executable):
            return f"non-regular path or unsupported mode in the diff: {path!r}"
    allowed = [line for line in command("git", "show", f"{head}:{ALLOWLIST}").decode().splitlines()
               if line and not line.startswith("#")]
    # A candidate cannot widen its own automatic light scope; a policy edit needs an explicit tier.
    outside = [path for path in paths
               if path == ALLOWLIST or not any(fnmatchcase(path, rule) for rule in allowed)]
    if args.tier == "heavy":
        return "operator required heavy"
    if args.tier == "light":
        result["tier"] = "light"
        return f"maintainer override: {args.reason}"
    if outside:
        return f"{len(outside)} path(s) outside the allowlist, including {outside[0]!r}"
    result["tier"] = "light"
    return f"all {len(paths)} changed paths match the allowlist"


try:
    result["reason"] = classify()
except (OSError, ValueError, subprocess.SubprocessError):
    result["reason"] = "could not verify the public release baseline or its complete diff"
if args.tier == "light" and result["tier"] == "heavy":
    sys.exit(f"release tier: cannot override heavy ({result['reason']})")
print(json.dumps(result, ensure_ascii=True))
PY
