#!/usr/bin/env bash
# Print a machine-readable tier for the complete public-release-to-candidate diff.
set -euo pipefail
exec python3 -I - "$@" <<'PY'
import argparse
import json
import re
import subprocess

parser = argparse.ArgumentParser(description="Classify a candidate against the last public cchouse release.")
parser.add_argument("--head", default="HEAD")
parser.add_argument("--tier", choices=["heavy"])
args = parser.parse_args()
result = {"tier": "heavy", "reason": "", "previous_tag": None, "previous_commit": None}


def command(*argv):
    return subprocess.check_output(argv, timeout=30, stderr=subprocess.DEVNULL)


def classify():
    published = command(
        "gh", "api", "--hostname", "github.com", "--paginate",
        "repos/nana-fox/cchouse/releases?per_page=100", "--jq",
        '.[] | select(.draft == false and .published_at != null) | [.published_at, .tag_name] | @tsv',
    ).decode().splitlines()
    if not published:
        return "no public release baseline"
    latest = max(row.split("\t")[0] for row in published)
    tags = {row.split("\t")[1] for row in published if row.startswith(latest + "\t")}
    if len(tags) != 1:
        return "ambiguous most recent public release"
    tag = tags.pop()
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9][A-Za-z0-9.-]*)?", tag):
        return "invalid public release tag"
    ref = f"refs/tags/{tag}"
    local_ref = command("git", "rev-parse", "--verify", ref).strip()
    if command("git", "ls-remote", "--exit-code", "--tags", "--refs", "origin", ref).strip() != local_ref + b"\t" + ref.encode():
        return "local tag disagrees with the public remote"
    base = command("git", "rev-parse", "--verify", f"{ref}^{{commit}}").strip().decode()
    head = command("git", "rev-parse", "--verify", "--end-of-options", f"{args.head}^{{commit}}").strip().decode()
    command("git", "merge-base", "--is-ancestor", base, head)
    result.update(previous_tag=tag, previous_commit=base)

    # Disable rename detection so a rename always contains an add and a delete. Raw mode catches
    # executable-bit changes and file-type changes as well as additions/deletions.
    raw = command("git", "diff", "--no-ext-diff", "--no-renames", "--ignore-submodules=none", "--raw", "-z", base, head, "--")
    fields = raw.split(b"\0")[:-1]
    if not fields:
        return "no changed paths since the public release"
    if any(fields[i].split()[0:2] != [b":100644", b"100644"] or fields[i].split()[-1] != b"M"
           for i in range(0, len(fields), 2)):
        return "new, deleted, renamed or non-regular path in the diff"

    allowlist = "scripts/release-tier-allowlist.txt"
    paths = fields[1::2]
    if allowlist.encode() in paths:
        return "allowlist changed"
    allowed = {line for line in command("git", "show", f"{head}:{allowlist}").splitlines()
               if line and not line.startswith(b"#")}
    outside = [path.decode("utf-8", "backslashreplace") for path in paths if path not in allowed]
    if outside:
        return f"{len(outside)} path(s) outside the allowlist, including {outside[0]}"
    if args.tier == "heavy":
        return "operator required heavy"
    result["tier"] = "light"
    return f"all {len(paths)} modified paths match the allowlist"


try:
    result["reason"] = classify()
except (OSError, ValueError, subprocess.SubprocessError):
    result["reason"] = "could not verify the public release baseline or its complete diff"
print(json.dumps(result, ensure_ascii=True))
PY
