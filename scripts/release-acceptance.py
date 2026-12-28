#!/usr/bin/env python3
"""Bind a release record to the mounted app and the exact installation image."""

import argparse
import hashlib
import json
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path


SMOKE_KIND = "packaged-runtime-smoke"
# light accepts either smoke mode; heavy requires the cold empty-root provisioning run.
SMOKE_MODES = {"light": ("layout-only", "full"), "heavy": ("full",)}
SMOKE_COMPONENTS = ("cache", "download")
TOOLS = {"xcodebuild": "-version", "swift": "--version", "rustc": "-vV", "cargo": "--version"}


def json_document(data):
    def unique(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError("duplicate key in evidence JSON")
            result[key] = value
        return result

    return json.loads(data, object_pairs_hook=unique)


def atomic_receipt(path, value):
    fd, temporary = tempfile.mkstemp(prefix=".receipt.", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(value, stream, indent=2)
            stream.write("\n")
        os.link(temporary, path)
    finally:
        os.unlink(temporary)


def runtime_pin(manifest, info):
    disk_id = manifest["disk_id"]
    version = manifest["manifest_version"]
    guest = info["CCHGuestdCommit"]
    if not re.fullmatch(r"[a-f0-9]{64}", disk_id) or not re.fullmatch(r"[0-9A-Za-z.+-]{1,64}", version):
        raise ValueError("invalid runtime manifest identity")
    if not re.fullmatch(r"[a-f0-9]{40}", guest) or guest != info["CCHGitCommit"]:
        raise ValueError("guestd commit does not match the candidate App")
    return {"disk_id": disk_id, "version": version, "guestd_commit": guest}


def bundled_runtime(app):
    info = read_plist(app / "Contents/Info.plist")
    resources = app / "Contents/Resources"
    manifest = json_document(regular_file(resources / "runtime-manifest.json").read_bytes())
    pin = runtime_pin(manifest, info)
    guest = regular_file(resources / "guest/cch-guestd").read_bytes()
    if pin["guestd_commit"].encode() not in guest:
        raise ValueError("bundled guestd lacks the candidate build commit")
    if hashlib.sha256(guest).hexdigest() != info["CCHGuestBinChecksums"]["cch-guestd"]:
        raise ValueError("bundled guestd SHA-256 disagrees with the App pin")
    index = regular_file(resources / "Packages.gz").read_bytes()
    if manifest["packages_index"]["resource"] != "Packages.gz" or hashlib.sha256(index).hexdigest() != manifest["packages_index"]["sha256"]:
        raise ValueError("bundled package index SHA-256 disagrees with the runtime manifest")
    return pin


def smoke_result(commit, digest, pin, mode, components=None):
    scenarios = {"layout_2_refusal": "pass"}
    if mode == "full":
        scenarios["fresh_install"] = "pass"
    elif mode != "layout-only":
        raise ValueError(f"invalid smoke mode: {mode}")
    # Where a full smoke got the pinned runtime components from.
    if components not in (SMOKE_COMPONENTS if mode == "full" else (None,)):
        raise ValueError(f"invalid smoke components: {components}")
    result = {"dmg_sha256": digest, "app_commit": commit, "runtime": pin, "kind": SMOKE_KIND,
              "mode": mode, "scenarios": scenarios}
    if components:
        result["components"] = components
    return result


def read_plist(path):
    with open(path, "rb") as stream:
        return plistlib.load(stream)


def regular_file(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"missing regular evidence file: {path.name}")
    return path


def verify_private_directory(directory):
    if directory.is_symlink() or not directory.is_dir():
        raise ValueError("private evidence directory is missing")
    stat = directory.stat()
    if stat.st_uid != os.getuid() or stat.st_mode & 0o777 != 0o700:
        raise ValueError("evidence directory must be private")


def git(*args):
    try:
        return subprocess.run(("git", *args), check=True, capture_output=True, timeout=60).stdout
    except subprocess.CalledProcessError as error:
        raise ValueError(f"git {args[0]} failed") from error


def info_plist_version_only(base, head):
    # release-tier.sh owns the strict plist comparison.
    tier = Path(__file__).resolve().with_name("release-tier.sh")
    return subprocess.run(("bash", tier, "--info-plist-version-only", base, head),
                          capture_output=True, timeout=60).returncode == 0


def tool_versions():
    return {name: subprocess.check_output([os.getenv("RUSTC", name) if name == "rustc" else name, flag],
                                          text=True, timeout=60).strip() for name, flag in TOOLS.items()}


def test_packages(commit):
    paths = git("ls-tree", "-rz", "--name-only", commit, "--", "app/Tests", "cli/Tests", "rust",
                "guest-image/tests", "scripts/tests").decode().split("\0")
    groups = []
    for pattern in (r"(app/Tests/[^/]+Tests)/.*", r"(cli/Tests/[^/]+Tests)/.*", r"(rust/[^/]+)/Cargo\.toml",
                    r"(guest-image/tests/test-[^/]+\.sh)", r"(scripts/tests/test-[^/]+\.sh)"):
        names = {match[1] for path in paths if (match := re.fullmatch(pattern, path))} - {"rust/cch-guestd"}
        if not names:
            raise ValueError("empty test group")
        groups.extend(names)
    return sorted(groups)


def verify_record(record, head, *, live=False):
    # Compare Git objects, including the nested plist check. Squash merges need not preserve ancestry.
    os.environ["GIT_NO_REPLACE_OBJECTS"] = "1"
    base = record["commit"]
    if not re.fullmatch("[a-f0-9]{40}", base) or git("cat-file", "-t", base) != b"commit\n":
        raise ValueError("invalid tested commit")
    tree = git("rev-parse", "--verify", base + "^{tree}").decode().strip()
    if not re.fullmatch("[a-f0-9]{40}", tree):
        raise ValueError("invalid tested tree")
    if tree != git("rev-parse", "--verify", head + "^{tree}").decode().strip():
        diff = git("diff", "--no-ext-diff", "--no-renames", "--ignore-submodules=none", "--raw", "--no-abbrev",
                   "-z", base, head, "--")
        if not (re.fullmatch(rb":100644 100644 [a-f0-9]{40} [a-f0-9]{40} M\0app/Resources/Info\.plist\0", diff)
                and info_plist_version_only(base, head)):
            raise ValueError("tested source differs")
    tools = record["tools"]
    if (tools.keys() != TOOLS.keys() or not all(isinstance(v, str) and v.strip() for v in tools.values())
            or (live and tools != tool_versions())):
        raise ValueError("different toolchain")
    expected = dict(commit=base, tree=tree, scope="clean-all-v1", tools=tools, passed=test_packages(head),
                    failures=0, finished=record["finished"], log_sha256=record["log_sha256"])
    expected["sha256"] = hashlib.sha256(json.dumps(expected, sort_keys=True).encode()).hexdigest()
    time.strptime(record["finished"], "%Y-%m-%d %H:%M:%S")
    if (not re.fullmatch("[a-f0-9]{64}", record["log_sha256"]) or type(record["failures"]) is not int
            or expected != record):
        raise ValueError("incomplete full test record")
    return record


def local_tests_result(commit, digest, tier, mode, reused=None):
    if mode != "clean" and not (tier == "light" and mode == "incremental"):
        raise ValueError("invalid Swift mode in release-tests.json")
    result = {"app_commit": commit, "dmg_sha256": digest, "tier": tier, "swift_mode": mode, "result": "pass"}
    if reused is not None:
        if mode != "clean":
            raise ValueError("reused tests require clean builds")
        result["reused"] = verify_record(reused, commit)
    return result


def verify_local_tests(directory, commit, digest, tier, expected_sha256):
    path = regular_file(directory / "release-tests.json")
    if path.stat().st_mode & 0o7777 != 0o600:
        raise ValueError("release-tests.json must have mode 0600")
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != expected_sha256:
        raise ValueError("release-tests.json does not match the checkpoint")
    receipt = json_document(data)
    if not isinstance(receipt, dict) or receipt != local_tests_result(commit, digest, tier, receipt.get("swift_mode"),
                                                                      receipt.get("reused")):
        raise ValueError("release-tests.json does not match the candidate")
    return receipt


def verify_smoke_evidence(directory, commit, digest, pin, tier, smoke_mode, components_unchanged):
    path = regular_file(directory / "release-smoke.json")
    if path.stat().st_mode & 0o777 != 0o600:
        raise ValueError("release smoke result must have mode 0600")

    receipt = json_document(path.read_bytes())
    mode = receipt.get("mode") if isinstance(receipt, dict) else None
    if mode not in SMOKE_MODES[tier]:
        raise ValueError(f"{tier} release requires a {' or '.join(SMOKE_MODES[tier])} smoke, not {mode!r}")
    if mode != smoke_mode:
        raise ValueError(f"this release requires a {smoke_mode} smoke, not {mode!r}")
    expected = smoke_result(commit, digest, pin, mode, receipt.get("components"))
    if receipt.get("components") == "cache" and not components_unchanged:
        raise ValueError("release smoke used cached components although the runtime manifest changed")
    if receipt != expected:
        raise ValueError("release smoke result does not match the candidate DMG, App commit, runtime manifest, guestd commit and scenarios")
    return expected


def wait_for_evidence(timeout, verify):
    deadline = time.monotonic() + timeout
    while True:
        try:
            return verify()
        except (OSError, ValueError) as error:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise ValueError(f"evidence wait timed out: {error}") from error
            time.sleep(min(2, remaining))


def verify_mac_evidence(directory, commit, digest, pin):
    # The DMG digest is unique to this signed build, so it binds the result to this round.
    result_path = regular_file(directory / "m1-result.json")
    if result_path.stat().st_mode & 0o777 != 0o600:
        raise ValueError("M1 result must have mode 0600")
    result = json_document(result_path.read_bytes())
    if not isinstance(result, dict) or result.get("dmg_sha256") != digest or result.get("app_commit") != commit:
        raise ValueError("M1 result does not match the candidate DMG and App commit")
    counts = [result.get(key) for key in ("passes", "fails", "blocked")]
    if (result.get("levels") != "L2" or result.get("verdict") != "PASS"
            or any(type(count) is not int for count in counts)
            or counts[0] <= 0 or counts[1:] != [0, 0]):
        raise ValueError("M1 L2 must be PASS with no failures or blocks")
    if any(result.get(key) != value for key, value in {
        "disk_id": pin["disk_id"], "base_version": pin["version"], "guestd_commit": pin["guestd_commit"],
    }.items()):
        raise ValueError("M1 runtime disk ID, version or guestd commit does not match the candidate")

    # The L2 host hashes raw and EFI. Only the report and JSON travel to the release host.
    report_path = regular_file(directory / "m1-result.md")
    if report_path.stat().st_mode & 0o7777 != 0o600:
        raise ValueError("M1 report must have mode 0600")
    report = report_path.read_bytes()
    for key in ("report_sha256", "base_disk_sha256"):
        if not isinstance(result.get(key), str) or not re.fullmatch(r"[a-fA-F0-9]{64}", result[key]):
            raise ValueError(f"invalid M1 {key}")
    if hashlib.sha256(report).hexdigest() != result["report_sha256"].lower():
        raise ValueError("M1 report_sha256 does not match m1-result.md")
    prefix = "- 公共盘 SHA-256："
    records = [line[len(prefix):] for line in report.decode().splitlines() if line.startswith(prefix)]
    if len(records) != 1 or records[0].lower() != result["base_disk_sha256"].lower():
        raise ValueError("M1 base_disk_sha256 must match a unique record in m1-result.md")

    fields = ("levels", "verdict", "passes", "fails", "blocked", "report_sha256",
              "disk_id", "base_version", "base_disk_sha256", "guestd_commit")
    return {key: result.get(key) for key in fields}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--plist", type=Path, required=True)
    parser.add_argument("--commit", required=True)
    parser.add_argument("--dmg", required=True)
    parser.add_argument("--digest", required=True)
    parser.add_argument("--rust", required=True)
    parser.add_argument("--cargo-lock", required=True)
    parser.add_argument("--team")
    parser.add_argument("--tier", choices=("heavy", "light"), default="heavy")
    parser.add_argument("--tier-reason")
    parser.add_argument("--smoke-dir", type=Path)
    parser.add_argument("--smoke-mode", choices=("layout-only", "full"))
    parser.add_argument("--local-tests-sha256")
    parser.add_argument("--components-unchanged", action="store_true")
    parser.add_argument("--wait-timeout", type=int, default=0)
    parser.add_argument("--runtime-manifest", type=Path, required=True)
    parser.add_argument("--evidence", type=Path)
    parser.add_argument("--ci-run", type=int)
    args = parser.parse_args()
    with args.plist.open("rb") as stream:
        info = plistlib.load(stream)

    pin = runtime_pin(json_document(args.runtime_manifest.read_bytes()), info)
    # A standalone L2 check can verify an existing report without issuing a release receipt.
    standalone_l2 = args.smoke_dir is None and bool(args.team) and args.tier == "heavy"
    smoke = local_tests = None
    result = {"fresh_install": "not-covered", "layout_2_refusal": "not-covered",
              "m1_l2": "not-covered" if args.tier == "light" else "pending"}
    if args.smoke_dir:
        verify_private_directory(args.smoke_dir)
        local_tests = verify_local_tests(args.smoke_dir, args.commit, args.digest, args.tier, args.local_tests_sha256)
        smoke = verify_smoke_evidence(args.smoke_dir, args.commit, args.digest, pin, args.tier, args.smoke_mode,
                                      args.components_unchanged)
        result.update(smoke["scenarios"])
    elif not standalone_l2:
        parser.error("release requires final-DMG smoke evidence")
    m1 = None
    if args.team and (not args.ci_run or args.ci_run < 1):
        parser.error("publication requires a successful CI run")
    if args.team and args.tier == "heavy":
        if not args.evidence:
            parser.error("heavy publication requires a private L2 evidence directory")

        def verify():
            verify_private_directory(args.evidence)
            return verify_mac_evidence(args.evidence, args.commit, args.digest, pin)

        try:
            m1 = wait_for_evidence(args.wait_timeout, verify)
        except (OSError, ValueError) as error:
            parser.error(str(error))
        result["m1_l2"] = "pass"

    def sha256(value):
        if not isinstance(value, str) or not re.fullmatch(r"[a-fA-F0-9]{64}", value):
            parser.error("missing or invalid SHA-256 pin")
        return value.lower()

    print(json.dumps({
        "result": "l2-verified" if standalone_l2 else ("accepted" if args.team else "dry-run"),
        "commit": args.commit,
        "dmg": args.dmg,
        "dmg_sha256": sha256(args.digest),
        "signing_team": args.team,
        "bundle_identifier": info["CFBundleIdentifier"],
        "ci_run_id": args.ci_run,
        "tier": args.tier,
        "tier_reason": args.tier_reason,
        "local_tests": local_tests,
        "release_smoke": smoke,
        "real_mac": result,
        "m1_gate": m1,
        "pins": {
            "rust_toolchain": args.rust,
            "cargo_lock_sha256": sha256(args.cargo_lock),
            "xray_version": info["CCHXrayVersion"],
            "xray_sha256": sha256(info["CCHXraySHA256"]),
            "runtime": pin,
        },
    }, indent=2))


if __name__ == "__main__":
    try:
        if len(sys.argv) > 1 and sys.argv[1] == "runtime-pin":
            print(json.dumps(bundled_runtime(Path(sys.argv[2]))))
        elif len(sys.argv) > 1 and sys.argv[1] == "smoke-receipt":
            receipt, commit, digest, pin, mode, *components = sys.argv[2:]
            atomic_receipt(Path(receipt), smoke_result(commit, digest, json_document(pin), mode, *components))
        elif len(sys.argv) > 1 and sys.argv[1] == "tests-receipt":
            receipt, commit, digest, tier, mode, *saved = sys.argv[2:]
            reused = json_document(saved[0]) if saved and saved[0] else None
            atomic_receipt(Path(receipt), local_tests_result(commit, digest, tier, mode, reused))
        elif len(sys.argv) > 1 and sys.argv[1] == "check-record":
            path = regular_file(Path(sys.argv[3]))
            info = path.stat()
            if info.st_uid != os.getuid() or info.st_mode & 0o7777 != 0o600 or info.st_size > 65536:
                raise ValueError("invalid private test record")
            try:
                print(json.dumps(verify_record(json_document(path.read_bytes()), sys.argv[2], live=True)))
            except Exception:
                sys.exit("release evidence: cannot verify test record, running all tests")
        elif len(sys.argv) > 1 and sys.argv[1] == "verify-tests":
            directory, commit, digest, tier, tests_sha256 = sys.argv[2:]
            verify_local_tests(Path(directory), commit, digest, tier, tests_sha256)
        else:
            main()
    except (OSError, ValueError, KeyError) as error:
        sys.exit(f"release evidence: {error}")
