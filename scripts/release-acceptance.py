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
import uuid
from pathlib import Path


SCENARIOS = ("fresh-install", "previous-base-upgrade")
SMOKE_KIND = "official-base-installer-model-smoke"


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


def base_pin(info):
    pin, version = info["CCHBaseSHA256"], info["CCHBaseVersion"]
    if not isinstance(pin, str) or not re.fullmatch(r"[a-fA-F0-9]{64}", pin) or not version:
        raise ValueError("missing or invalid official base pin")
    return {"archive_sha256": pin.lower(), "version": version}


def read_plist(path):
    with open(path, "rb") as stream:
        return plistlib.load(stream)


def recent_file(path, started_ns):
    path = regular_file(path)
    if path.stat().st_mtime_ns < started_ns:
        raise ValueError(f"evidence predates this release round: {path.name}")
    return path


def scene_metadata(round_info, directory, scenario):
    return {
        "round": round_info["round"],
        "dmg_sha256": round_info["dmg_sha256"],
        "app_commit": round_info["app_commit"],
        "scenario": scenario,
        "base": round_info["base"],
        "previous_base": round_info["previous_base"] if scenario == SCENARIOS[1] else None,
        "verdict": "PASS",
        "screenshots": screenshots(directory / scenario, round_info["started_ns"]),
    }


def create_scene(directory, scenario, dmg):
    verify_private_directory(directory)
    round_info = json_document(regular_file(directory / "round.json").read_bytes())
    with open(dmg, "rb") as stream:
        digest = hashlib.sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    if digest.hexdigest() != round_info["dmg_sha256"]:
        raise ValueError("scene DMG does not match the evidence round")
    # Capture during attestation. A pre-existing directory must never supply this scene's image.
    scene_dir = directory / scenario
    scene_dir.mkdir(mode=0o700)
    image = scene_dir / "scene.png"
    try:
        subprocess.run(["screencapture", "-x", "-i", str(image)], check=True)
        atomic_receipt(directory / f"{scenario}.json", scene_metadata(round_info, directory, scenario))
    except (OSError, ValueError, subprocess.SubprocessError):
        image.unlink(missing_ok=True)
        scene_dir.rmdir()
        raise


def create_round(path, commit, digest, candidate, previous):
    atomic_receipt(path, {
        "round": uuid.uuid4().hex,
        "started_ns": time.time_ns(),
        "app_commit": commit,
        "dmg_sha256": digest,
        "base": base_pin(read_plist(candidate)),
        "previous_base": base_pin(read_plist(previous)),
    })


def regular_file(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"missing regular evidence file: {path.name}")
    return path


def screenshots(directory, started_ns):
    if directory.is_symlink() or not directory.is_dir():
        raise ValueError(f"missing screenshots directory: {directory.name}")
    images = []
    for path in sorted(directory.iterdir()):
        suffix = path.suffix.lower()
        if suffix not in (".png", ".jpg", ".jpeg"):
            continue
        data = recent_file(path, started_ns).read_bytes()
        header = b"\x89PNG\r\n\x1a\n" if suffix == ".png" else b"\xff\xd8\xff"
        if not data.startswith(header) or len(data) == len(header):
            raise ValueError(f"invalid screenshot: {path.name}")
        images.append({"name": path.name, "sha256": hashlib.sha256(data).hexdigest()})
    if not images:
        raise ValueError(f"no screenshots in {directory.name}")
    return images


def verify_private_directory(directory):
    if directory.is_symlink() or not directory.is_dir():
        raise ValueError("private evidence directory is missing")
    stat = directory.stat()
    if stat.st_uid != os.getuid() or stat.st_mode & 0o777 != 0o700:
        raise ValueError("evidence directory must be private")


def verify_smoke_evidence(directory, commit, digest, candidate, previous):
    path = regular_file(directory / "release-smoke.json")
    if path.stat().st_mode & 0o777 != 0o600:
        raise ValueError("release smoke result must have mode 0600")

    current_base, previous_base = base_pin(candidate), base_pin(previous)
    same_pin = current_base["archive_sha256"] == previous_base["archive_sha256"]
    expected = {
        "dmg_sha256": digest,
        "app_commit": commit,
        "base": current_base,
        "previous_base": previous_base,
        "kind": SMOKE_KIND,
        "scenarios": {"fresh_base_install": "pass", "previous_official_base": "retained" if same_pin else "updated"},
    }
    receipt = path.read_bytes()
    if json_document(receipt) != expected:
        raise ValueError("release smoke result does not match the candidate DMG, App commit, both base pins and scenarios")
    return expected, (json.dumps(expected, indent=2) + "\n").encode()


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


def verify_mac_evidence(directory, commit, digest, current, previous, round_file):
    round_info = json_document(regular_file(round_file).read_bytes())
    pin = base_pin(current)
    base_digest, base_version = pin["archive_sha256"], pin["version"]
    if (round_info["app_commit"] != commit or round_info["dmg_sha256"] != digest or round_info["base"] != pin
            or round_info["previous_base"] != base_pin(previous)):
        raise ValueError("evidence round does not match the candidate and previous official base")
    started_ns = round_info["started_ns"]
    result_path = recent_file(directory / "m1-result.json", started_ns)
    if result_path.stat().st_mode & 0o777 != 0o600:
        raise ValueError("M1 result must have mode 0600")
    result = json_document(result_path.read_bytes())
    if not isinstance(result, dict) or result.get("dmg_sha256") != digest or result.get("app_commit") != commit:
        raise ValueError("M1 result does not match the candidate DMG and App commit")

    if result.get("round") != round_info["round"]:
        raise ValueError("M1 result belongs to another evidence round")
    counts = [result.get(key) for key in ("passes", "fails", "blocked")]
    if (result.get("levels") != "L2" or result.get("verdict") != "PASS"
            or any(type(count) is not int for count in counts)
            or counts[0] <= 0 or counts[1:] != [0, 0]):
        raise ValueError("M1 L2 must be PASS with no failures or blocks")

    disk_sha = result.get("base_disk_sha256")
    if result.get("base_archive_sha256") != base_digest or result.get("base_version") != base_version:
        raise ValueError("M1 base archive digest or version does not match the candidate App pin")
    if not isinstance(disk_sha, str) or not re.fullmatch(r"[a-f0-9]{64}", disk_sha):
        raise ValueError("missing or invalid M1 base disk SHA-256")

    report = recent_file(directory / "m1-result.md", started_ns).read_bytes()
    if hashlib.sha256(report).hexdigest() != result.get("report_sha256"):
        raise ValueError("M1 report SHA-256 does not match the result")
    lines = report.decode("utf-8").splitlines()
    required = {
        "- levels: L2",
        f"- 候选 App 提交：{commit}",
        f"- 候选 DMG SHA-256：{digest}",
        f"- 官方底包归档 SHA-256：{base_digest}",
        f"- 底包磁盘 SHA-256：{disk_sha}",
        f"- 底包：{base_version}",
        f"- 通过 {counts[0]} · 失败 0 · 阻塞 0",
    }
    if not required.issubset(lines) or lines[-2:] != ["- 报告明文凭据扫描：0 命中", "- 结果：**PASS**"]:
        raise ValueError("M1 report does not contain the matching scanned PASS verdict")

    shots = {}
    seen = set()
    for scenario in SCENARIOS:
        expected = scene_metadata(round_info, directory, scenario)
        receipt_path = recent_file(directory / f"{scenario}.json", started_ns)
        if receipt_path.stat().st_mode & 0o777 != 0o600 or json_document(receipt_path.read_bytes()) != expected:
            raise ValueError(f"scene receipt does not match this round and its screenshots: {scenario}")
        hashes = {image["sha256"] for image in expected["screenshots"]}
        if hashes & seen:
            raise ValueError("the two scenarios share a screenshot")
        seen.update(hashes)
        shots[scenario.replace("-", "_")] = expected["screenshots"]
    fields = ("levels", "verdict", "passes", "fails", "blocked", "report_sha256",
              "base_archive_sha256", "base_version", "base_disk_sha256")
    metadata = {key: result[key] for key in fields}
    return metadata, report, shots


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
    parser.add_argument("--wait-timeout", type=int, default=0)
    parser.add_argument("--previous-plist", type=Path)
    parser.add_argument("--round-file", type=Path)
    parser.add_argument("--evidence", type=Path)
    parser.add_argument("--ci-run", type=int)
    parser.add_argument("--report-out", type=Path)
    args = parser.parse_args()
    with args.plist.open("rb") as stream:
        info = plistlib.load(stream)

    tests = ("m1_l2", "fresh_install", "previous_base_upgrade")
    result = {test: "pending" for test in tests}
    m1 = shots = smoke = None
    if args.team or args.tier == "light":
        if not args.evidence or not args.report_out or (args.team and (not args.ci_run or args.ci_run < 1)):
            parser.error("release requires final-DMG evidence and publication requires a successful CI run")
        if not args.previous_plist:
            parser.error("release evidence requires the previous public App's base pin")
        previous = read_plist(args.previous_plist)
        if args.tier == "heavy" and not args.round_file:
            parser.error("heavy publication requires a release evidence round")

        def verify():
            verify_private_directory(args.evidence)
            if args.tier == "light":
                return verify_smoke_evidence(args.evidence, args.commit, args.digest, info, previous)
            return verify_mac_evidence(args.evidence, args.commit, args.digest, info, previous, args.round_file)

        try:
            checked = wait_for_evidence(args.wait_timeout, verify)
            if args.tier == "light":
                smoke, report = checked
                result = {test: "not-covered" for test in tests}
            else:
                m1, report, shots = checked
                result = {test: "pass" for test in tests}
            with args.report_out.open("xb") as stream:
                stream.write(report)
        except (OSError, ValueError) as error:
            parser.error(str(error))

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
        "ci_run_id": args.ci_run,
        "tier": args.tier,
        "official_archive_test": "pass" if args.tier == "heavy" else "not-required",
        "automated_base_smoke": (["fresh", "outdated-fixture", "retain"] if args.tier == "heavy"
                                  else ["fresh-base-install", "previous-official-base"]),
        "release_smoke": smoke,
        "real_mac": result,
        "m1_gate": m1,
        "screenshots": shots,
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
    try:
        if len(sys.argv) > 1 and sys.argv[1] == "new-round":
            path, commit, digest, current, previous = sys.argv[2:]
            create_round(Path(path), commit, digest, current, previous)
        elif len(sys.argv) > 1 and sys.argv[1] == "scene":
            parser = argparse.ArgumentParser(description="Attest a completed desktop scene with this round's images.")
            parser.add_argument("directory", type=Path)
            parser.add_argument("scenario", choices=SCENARIOS)
            parser.add_argument("dmg", type=Path)
            args = parser.parse_args(sys.argv[2:])
            create_scene(args.directory, args.scenario, args.dmg)
        else:
            main()
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        sys.exit(f"release evidence: {error}")
