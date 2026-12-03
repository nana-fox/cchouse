#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

source = Path(sys.argv[1])
commit = "1" * 40
tag = "v0.1.7"
name = f"cchouse-{tag}-arm64.dmg"
digest = hashlib.sha256(b"dmg stapled").hexdigest()
assets = [name, "SHA256SUMS", "release-smoke.log", "release-acceptance.json"]

fixture = r'''#!/usr/bin/env python3
import json, os, shutil, sys
from pathlib import Path

tool, *args = [Path(sys.argv[0]).name, *sys.argv[1:]]
state_path = Path(os.environ["STATE"])
case = os.environ["CASE"]
state = json.loads(state_path.read_text())
commit, oid, tag, ref = "1" * 40, "2" * 40, "v0.1.7", "refs/tags/v0.1.7"
with open(os.environ["EVENTS"], "a") as out:
    print(json.dumps([tool, *args]), file=out)

def save(**changes):
    state.update(changes)
    state_path.write_text(json.dumps(state))

if tool == "git":
    if args[0] == "status":
        if case == "dirty-before-sign" and Path("app/build/cchouse.app").exists():
            print(" M app/Resources/Info.plist")
    elif args == ["rev-parse", "--verify", "HEAD"]:
        changed = case == "head-before-sign" and Path("app/build/cchouse.app").exists()
        print("3" * 40 if changed else commit)
    elif args == ["rev-parse", "--verify", ref]:
        if state["local"]:
            print(oid)
        else:
            sys.exit(1)
    elif args[0] == "remote":
        print("https://github.com/" + ("fixture/elsewhere" if case == "wrong-origin" else "nana-fox/cchouse.git"))
    elif args == ["show-ref", "--verify", "--quiet", ref]:
        sys.exit(0 if state["local"] else 1)
    elif args == ["ls-remote", "--exit-code", "--tags", "--refs", "origin", ref]:
        if state["remote"]:
            print(f"{oid}\t{ref}")
        else:
            sys.exit(128 if case == "unavailable" else 2)
    elif args[:4] == ["tag", "-a", tag, commit]:
        assert not state["local"]
        save(local=True, tag_message=args[-1])
        if case == "tag-response-lost":
            sys.exit(1)
    elif args[0] == "for-each-ref":
        if state["local"]:
            print(state["tag_message"])
    elif args == ["push", "--no-follow-tags", f"--force-with-lease={ref}:", "origin", f"{ref}:{ref}"]:
        assert state["local"] and not state["remote"]
        save(remote=True)
        if case == "push-response-lost":
            sys.exit(1)
    elif args == ["push", "--no-follow-tags", f"--force-with-lease={ref}:{oid}", "origin", f":{ref}"]:
        assert state["remote"] and not state["draft"] and not state["public"]
        save(remote=False)
    elif args == ["update-ref", "-d", ref, oid]:
        assert state["local"] and not state["remote"]
        save(local=False)
    else:
        sys.exit(99)
elif tool == "gh":
    if args[:2] == ["api", "--hostname"]:
        assert args[2] == "github.com"
        if "--paginate" in args:
            if state["draft"] or state["public"]:
                assert state["notes"].strip("<!--> ") in args[-1]
                print(f'42\t{str(state["draft"]).lower()}\ttrue')
        elif args[3:6] == ["--method", "DELETE", "repos/nana-fox/cchouse/releases/42"]:
            assert state["draft"] and not state["public"]
            save(draft=False)
        elif args[3:6] == ["--method", "PATCH", "repos/nana-fox/cchouse/releases/42"]:
            assert args[6:8] == ["-F", "draft=false"] and state["draft"]
            if case == "promotion-fails":
                sys.exit(1)
            save(draft=False, public=True)
            if case == "promotion-response-lost":
                sys.exit(1)
        else:
            sys.exit(98)
    else:
        assert args[-2:] == ["--repo", "github.com/nana-fox/cchouse"]
        assert args[0] == "release" and args[2] == tag and state["remote"]
        if args[1] == "create":
            assert args[3:5] == ["--verify-tag", "--draft"]
            paths = [Path(p) for p in args[-6:-2]]
            assert [p.name for p in paths] == ["cchouse-v0.1.7-arm64.dmg", "SHA256SUMS", "release-smoke.log", "release-acceptance.json"]
            upload_dir = state_path.parent / "uploaded"
            upload_dir.mkdir()
            for path in paths:
                shutil.copy2(path, upload_dir / path.name)
            save(draft=True, notes=args[args.index("--notes") + 1])
            if case == "upload-fails":
                sys.exit(1)
        elif args[1] == "download":
            assert state["draft"] and not state["public"]
            uploaded = state_path.parent / "uploaded"
            files = sorted(args[i+1] for i, arg in enumerate(args) if arg == "--pattern")
            assert files == sorted(p.name for p in uploaded.iterdir())
            for file in files:
                data = (uploaded / file).read_bytes()
                if case == f"bad-download-{file}":
                    data += b" corruption"
                (Path(args[4]) / file).write_bytes(data)
        else:
            sys.exit(97)
elif tool == "hdiutil":
    if args[0] == "create":
        shutil.copytree(Path(args[args.index("-srcfolder") + 1]) / "cchouse.app", "staged.app", dirs_exist_ok=True)
        Path(args[-1]).write_bytes(b"dmg")
    elif args[0] == "attach":
        assert "-readonly" in args
        mount = Path(args[args.index("-mountpoint") + 1])
        assert mount.parent.name.startswith("cch-release-build.") and mount.parent.parent == Path("/tmp"), mount
        shutil.copytree("staged.app", mount / "cchouse.app")
    elif args[0] == "detach":
        shutil.rmtree(Path(args[1]) / "cchouse.app")
    else:
        assert args[0] == "verify"
elif tool == "codesign":
    if args[0] == "--force" and args[-1].endswith(".dmg"):
        assert args[args.index("--identifier") + 1] == "com.cchouse.app"
    for arg in args:
        if arg.startswith("-R="):
            assert all(item in arg for item in ('anchor apple generic', 'identifier "com.cchouse.app"',
                                                '1.2.840.113635.100.6.1.13', 'subject.OU] = "LTLULSL8A2"'))
            if case == "bad-chain":
                sys.exit(1)
elif tool == "xcrun":
    if args[:2] == ["notarytool", "submit"]:
        assert args[3:] == ["--keychain-profile", "fixture-notary", "--wait"]
    elif args[:2] == ["stapler", "staple"]:
        with open(args[2], "ab") as image:
            image.write(b" stapled")
    else:
        assert args[:2] == ["stapler", "validate"]
        if case == "no-ticket":
            sys.exit(1)
elif tool == "spctl":
    assert args[:5] == ["--assess", "--type", "open", "--context", "context:primary-signature"]
    if case == "gatekeeper-fails":
        sys.exit(1)
elif tool == "ditto":
    shutil.copytree(*args)
elif tool == "lipo":
    print("arm64")
elif tool == "rustc":
    print("rustc 1.93.1 (fixture)")
else:
    sys.exit(96)
'''

with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    for directory in ("tools", "scripts/tests", "app/Resources", "app/scripts", "guest-image/tests", "rust"):
        (root / directory).mkdir(parents=True)
    for name_ in ("release.sh", "release-acceptance.py", "release-test-stage.sh", "dmg-package.sh"):
        shutil.copy2(source / "scripts" / name_, root / "scripts")
    for notice in ("LICENSE", "THIRD_PARTY_NOTICES.md"):
        (root / notice).touch()
    lock = root / "rust/Cargo.lock"
    lock.write_text("fixture locked Rust")
    info = {
        "CFBundleIdentifier": "com.cchouse.app", "CFBundleShortVersionString": tag[1:],
        "CCHGitCommit": commit, "CCHXrayVersion": "v1.2.3", "CCHXraySHA256": "a" * 64,
        "CCHBaseURL": "https://example.test/base.tar.zst", "CCHBaseVersion": "13.1.2", "CCHBaseSHA256": "b" * 64,
    }
    (root / "app/Resources/Info.plist").write_bytes(plistlib.dumps(info))

    def script(name, contents):
        path = root / name
        path.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + contents + "\n")
        path.chmod(0o755)

    runner = root / "tools/dispatch"
    runner.write_text(fixture)
    runner.chmod(0o755)
    for tool in ("git", "gh", "codesign", "hdiutil", "xcrun", "spctl", "lipo", "ditto", "rustc"):
        (runner.parent / tool).symlink_to(runner)
    script("tools/swift", '''
[ "$CCH_NETHELPER" = "$CCH_GATEWAY_LIB_DIR/cch-nethelper" ] && [ -x "$CCH_NETHELPER" ]
[[ "$CCHOUSE_HOME" == /tmp/cch-release-build.*/test-home ]]
echo reached-tests
''')
    script("tools/cargo", '''
[[ "$*" == *"build --manifest-path "* && "$*" == *"--locked --release --target aarch64-apple-darwin"* ]]
while [ "$1" != --target-dir ]; do shift; done
target="$2"
[ ! -e "$target" ]
mkdir -p "$target/aarch64-apple-darwin/release"
touch "$target/aarch64-apple-darwin/release/libcch_gateway.a" "$target/aarch64-apple-darwin/release/cch-nethelper"
chmod +x "$target/aarch64-apple-darwin/release/cch-nethelper"
echo built-rust
''')
    for test in ("guest-image/tests/test-first-use-claude.sh", "scripts/tests/test-build-dmg.sh",
                 "scripts/tests/test-release.sh", "scripts/privacy-audit.sh"):
        script(test, ':')
    script("app/scripts/build-app.sh", '''
[ "$1" = --release ]
test -f "$CCH_RELEASE_BUILD_MARKER"
test -f "$CCH_GATEWAY_LIB_DIR/libcch_gateway.a"
test -x "$CCH_GATEWAY_LIB_DIR/cch-nethelper"
app=app/build/cchouse.app/Contents
mkdir -p "$app/MacOS" "$app/Resources/bin"
cp app/Resources/Info.plist "$app/"
touch "$app/MacOS/cchouse" "$app/Resources/bin/"{cch,cch-nethelper,xray}
if [ "$CASE" = stale-commit ]; then
  /usr/libexec/PlistBuddy -c 'Set :CCHGitCommit 1111111' "$app/Info.plist"
fi
if [ "$CASE" = wrong-bundle ]; then
  /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.other.app' "$app/Info.plist"
fi
''')
    script("scripts/release-smoke.sh", '''
test -f "$1/Contents/Info.plist"
[ "$#" -eq 1 ]
[ ! -e "$FINAL_OUT" ]
echo "PASS fresh"
[ "$CASE" != smoke-fails ]
echo "PASS outdated fixture"
echo "PASS retain"
[ "$CASE" != official-fails ]
echo "PASS testOfficialArchiveInstallsSparse"
''')

    def run(case, publish=False, evidence=True, wait_for_m1=False, **overrides):
        shutil.rmtree(root / "app/build", ignore_errors=True)
        shutil.rmtree(root / "staged.app", ignore_errors=True)
        area = root / case
        area.mkdir()
        state = area / "state.json"
        state.write_text(json.dumps(dict(local=case == "local", remote=case == "remote", draft=False, public=False)))
        events = area / "events.jsonl"
        events.touch()
        output = area / "output"
        proof = area / "evidence.json"
        if evidence:
            data = dict(dmg_sha256="c" * 64 if case == "wrong-digest" else digest,
                        m1_l2="pass", fresh_install="pass", previous_base_upgrade="pass")
            if case == "incomplete-evidence":
                del data["m1_l2"]
            proof.write_text(json.dumps(data))
        env = dict(os.environ, PATH=f"{root}/tools:{os.environ['PATH']}", CASE=case, FINAL_OUT=str(output),
                   CODESIGN_IDENTITY="Developer ID Application: Fixture", NOTARY_PROFILE="fixture-notary",
                   STATE=str(state), EVENTS=str(events))
        env.pop("CCH_ALLOW_ADHOC", None)
        env.update(overrides)
        flags = ["--publish", "--m1-evidence", proof] if publish else (["--dry-run"] if case == "explicit" else [])
        command = ["bash", root / "scripts/release.sh", tag, "--out", output, *flags]
        if wait_for_m1:
            master, terminal = os.openpty()
            try:
                os.write(master, b"\n")
                result = subprocess.run([*command, "--wait-for-m1"], stdin=terminal, env=env,
                                        text=True, capture_output=True, timeout=30)
            finally:
                os.close(master)
                os.close(terminal)
        else:
            result = subprocess.run(command, env=env, text=True, capture_output=True, timeout=30)
        activity = [json.loads(line) for line in events.read_text().splitlines()]
        return result, output, activity, json.loads(state.read_text())

    def git_mutations(events):
        return [event for event in events if event[:2] in [["git", "tag"], ["git", "push"], ["git", "update-ref"]]]

    for case in ("default", "explicit"):
        result, output, events, state = run(case)
        assert result.returncode == 0, result
        assert "built-rust" in result.stdout and "reached-tests" in result.stdout
        assert not git_mutations(events) and all(e[0] not in ("gh", "xcrun", "spctl") for e in events), events
        assert not any(state.values()), state
        dev = name.replace(".dmg", "-dev.dmg")
        assert (output / dev).read_bytes() == b"dmg"
        record = json.loads((output / "release-acceptance.json").read_text())
        assert record["result"] == "dry-run" and record["signing_team"] is None
        assert record["real_mac"]["m1_l2"] == "pending"
    print("PASS default and explicit dry-run avoid remote writes and notarization")

    for case, message, overrides in [
        ("local", "local tag already exists", {}),
        ("remote", "remote tag already exists", {}),
        ("unavailable", "unable to check remote tags", {}),
        ("wrong-origin", "origin must point", {}),
        ("adhoc", "CCH_ALLOW_ADHOC is forbidden", {"CCH_ALLOW_ADHOC": "1"}),
        ("no-identity", "must select a Developer ID", {"CODESIGN_IDENTITY": "-"}),
        ("no-profile", "NOTARY_PROFILE is required", {"NOTARY_PROFILE": ""}),
        ("absent-proof", "M1 evidence is missing", {}),
    ]:
        result, output, events, _ = run(case, publish=True, evidence=case != "absent-proof", **overrides)
        assert result.returncode != 0 and message in result.stderr, result
        assert not output.exists() and not git_mutations(events) and "built-rust" not in result.stdout, result
    print("PASS publish preflight refuses conflicts, missing evidence and wrong signing configuration")

    for case in ("dirty-before-sign", "head-before-sign", "bad-chain", "no-ticket", "gatekeeper-fails",
                 "stale-commit", "wrong-bundle", "smoke-fails", "official-fails", "wrong-digest", "incomplete-evidence"):
        result, output, events, _ = run(case, publish=True)
        assert result.returncode != 0 and not output.exists() and not git_mutations(events), (case, result)
        if case in ("dirty-before-sign", "head-before-sign"):
            assert not any(e[:2] == ["codesign", "--force"] for e in events), events
    print("PASS changed checkout, signer, bundle, commit, official archive and digest-bound M1 gates")

    for case in ("tag-response-lost", "push-response-lost", "upload-fails", "promotion-fails", *(f"bad-download-{a}" for a in assets)):
        result, output, events, state = run(case, publish=True)
        assert result.returncode != 0 and output.exists() and git_mutations(events), (case, result)
        assert not any(state[k] for k in ("local", "remote", "draft", "public")), (case, state, result)
        assert any(e[:2] == ["git", "update-ref"] for e in events), events
        if case not in ("tag-response-lost", "push-response-lost"):
            assert any("DELETE" in e for e in events), events
    print("PASS failed push, upload, readback of each asset, and promotion roll back")

    result, output, events, state = run("success", publish=True)
    assert result.returncode == 0 and state["local"] and state["remote"] and state["public"] and not state["draft"], (result, state)
    assert sorted(p.name for p in output.iterdir()) == sorted(assets)
    steps = [["git", "tag"], ["git", "push"], ["gh", "release", "create"], ["gh", "release", "download"],
             ["gh", "api", "--hostname", "github.com", "--method", "PATCH"]]
    positions = [next(i for i, event in enumerate(events) if event[:len(step)] == step) for step in steps]
    assert positions == sorted(positions), events
    record = json.loads((output / "release-acceptance.json").read_text())
    assert record["commit"] == commit and record["dmg_sha256"] == digest
    assert record["official_archive_test"] == "pass" and record["real_mac"]["m1_l2"] == "pass"
    assert record["signing_team"] == "LTLULSL8A2" and record["bundle_identifier"] == info["CFBundleIdentifier"]
    assert record["pins"]["cargo_lock_sha256"] == hashlib.sha256(lock.read_bytes()).hexdigest()
    assert record["pins"]["xray_sha256"] == info["CCHXraySHA256"] and record["pins"]["base_sha256"] == info["CCHBaseSHA256"]
    assert (output / "SHA256SUMS").read_text() == f"{digest}  {name}\n"
    assert (output / "release-smoke.log").read_text().splitlines()[-1] == "PASS testOfficialArchiveInstallsSparse"
    reviewed, _, _, remote = run("review", publish=True, wait_for_m1=True)
    assert reviewed.returncode == 0 and remote["public"] and "press Return" in reviewed.stderr, (reviewed, remote)
    recovered, _, _, remote = run("promotion-response-lost", publish=True)
    assert recovered.returncode == 0 and remote["public"] and remote["local"] and remote["remote"], (recovered, remote)
    print("PASS annotated tag, fixed publisher, exact four assets, acceptance record and post-download promotion")

    # Run the real build-app.sh preflight in a different fixture, without fetching or compiling.
    stale_app = root / "stale-app"
    (stale_app / "app/scripts").mkdir(parents=True)
    (stale_app / "rust/cch-gateway/include").mkdir(parents=True)
    shutil.copy2(source / "app/scripts/build-app.sh", stale_app / "app/scripts")
    header = stale_app / "rust/cch-gateway/include/cch_gateway.h"
    header.touch()
    vendored = stale_app / "app/Sources/CCHGatewayC/include"
    vendored.mkdir(parents=True)
    (vendored / header.name).touch()
    binaries = stale_app / "binaries"
    binaries.mkdir()
    gateway = binaries / "libcch_gateway.a"
    gateway.touch()
    helper = binaries / "cch-nethelper"
    helper.touch()
    helper.chmod(0o755)
    marker = stale_app / "marker"
    marker.touch()
    for artifact in (gateway, helper):
        os.utime(artifact, (1000, 1000))
    xray = stale_app / "fake-xray.zip"
    xray.touch()
    env = dict(os.environ, CCH_GATEWAY_LIB_DIR=str(binaries), CCH_RELEASE_BUILD_MARKER=str(marker), CCH_XRAY_ZIP=str(xray))

    def preflight():
        return subprocess.run(["bash", stale_app / "app/scripts/build-app.sh", "--release"],
                              env=env, text=True, capture_output=True, timeout=10)

    result = preflight()
    assert result.returncode != 0 and "stale Rust release artifact" in result.stderr, result
    fresh = marker.stat().st_mtime + 2
    os.utime(gateway, (fresh, fresh))
    result = preflight()
    assert result.returncode != 0 and "stale Rust release artifact" in result.stderr and "cch-nethelper" in result.stderr, result
    os.utime(helper, (fresh, fresh))
    result = preflight()
    assert result.returncode != 0 and "xray archive SHA-256 mismatch" in result.stderr, result
    print("PASS release build-app rejects both stale Rust inputs and accepts fresh inputs")
PY
