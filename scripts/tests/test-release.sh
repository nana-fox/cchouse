#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -u -I - "$ROOT" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time

source = Path(sys.argv[1])
commit = "1" * 40
tag = "v0.1.7"
name = f"cchouse-{tag}-arm64.dmg"
digest = hashlib.sha256(b"dmg stapled").hexdigest()
assets = [name, "SHA256SUMS"]

fixture = r'''#!/usr/bin/env python3
import hashlib, json, os, shutil, signal, sys
from pathlib import Path

tool, *args = [Path(sys.argv[0]).name, *sys.argv[1:]]
state_path = Path(os.environ["STATE"])
case = os.environ["CASE"]
state = json.loads(state_path.read_text())
commit, oid = "1" * 40, "2" * 40
tag = os.environ["TEST_TAG"]
ref = f"refs/tags/{tag}"
promotion_ref = "refs/notes/cchouse-latest-lock"
with open(os.environ["EVENTS"], "a") as out:
    print(json.dumps([tool, *args]), file=out)

def save(**changes):
    state.update(changes)
    state_path.write_text(json.dumps(state))

if tool == "git":
    if args[0] == "status":
        if ((case == "dirty-before-sign" and Path("app/build/cchouse.app").exists())
            or (case == "dirty-before-tag" and state.get("checked_release_rows"))
            or (case == "dirty-before-dmg-sign" and state.get("created_image") and not state.get("signed_image"))):
            print(" M app/Resources/Info.plist")
    elif args == ["rev-parse", "--verify", "HEAD"]:
        changed = case == "head-before-sign" and Path("app/build/cchouse.app").exists()
        print("3" * 40 if changed else commit)
    elif args[:1] == ["fetch"]:
        assert args == ["fetch", "--no-tags", "origin", "+refs/heads/main:refs/remotes/origin/main"]
        save(fetches=state.get("fetches", 0) + 1)
    elif args == ["rev-parse", "--verify", "refs/remotes/origin/main"]:
        moved = case == "not-main" or (case == "main-moved-before-tag" and state["fetches"] == 2)
        print("3" * 40 if moved else commit)
    elif args == [f"show", f"{'4' * 40}:app/Resources/Info.plist"]:
        print(Path("app/Resources/Info.plist").read_text())
    elif args == ["rev-parse", "--verify", ref]:
        if state["local"]:
            print(oid)
        else:
            sys.exit(1)
    elif args[0] == "remote":
        print("https://github.com/" + ("fixture/elsewhere" if case == "wrong-origin" else "nana-fox/cchouse.git"))
    elif args == ["show-ref", "--verify", "--quiet", ref]:
        sys.exit(0 if state["local"] else 1)
    elif args == ["ls-remote", "--exit-code", "--refs", "origin", promotion_ref]:
        if state.get("promotion_lock"):
            print(f"{state['promotion_lock']}\t{promotion_ref}")
        else:
            sys.exit(2)
    elif args == ["push", "--no-follow-tags", f"--force-with-lease={promotion_ref}:", "origin", f"{oid}:{promotion_ref}"]:
        if state.get("promotion_lock"):
            sys.exit(1)
        save(promotion_lock=oid)
    elif args == ["push", "--no-follow-tags", f"--force-with-lease={promotion_ref}:{oid}", "origin", f":{promotion_ref}"]:
        assert state["promotion_lock"] == oid
        save(promotion_lock=None)
    elif args == ["ls-remote", "--exit-code", "--tags", "--refs", "origin", ref]:
        if state["remote"]:
            wrong = case == "wrong-tag-after-push" and not state.get("read_pushed_tag")
            save(read_pushed_tag=True)
            print(f"{'4' * 40 if wrong else oid}\t{ref}")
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
    if args[:2] == ["run", "list"]:
        assert args[2:14] == ["--repo", "github.com/nana-fox/cchouse", "--workflow", "ci.yml",
                              "--branch", "main", "--event", "push", "--commit", commit, "--limit", "1"]
        assert "--json" in args
        status = "in_progress" if case == "ci-pending" else "completed"
        failure = case == "ci-failure" or (case == "ci-failed-before-tag" and state["fetches"] == 2)
        # Return malformed fields despite correct request filters, only on the pre-tag query.
        second = state["fetches"] == 2
        sha = "3" * 40 if second and case == "ci-wrong-sha" else commit
        branch = "feature" if second and case == "ci-wrong-branch" else "main"
        event = "pull_request" if second and case == "ci-wrong-event" else "push"
        extra = " trailing" if second and case == "ci-extra-field" else ""
        print(f"12345 {sha} {branch} {event} {status} {'failure' if failure else 'success'}{extra}")
    elif args[:2] == ["api", "--hostname"]:
        assert args[2] == "github.com"
        if "--paginate" in args:
            if not state["remote"]:
                save(checked_release_rows=True)
            if state["draft"] or state["public"]:
                assert state["notes"].strip().splitlines()[-1].strip("<!--> ") in args[-1]
                print(f'42\t{str(state["draft"]).lower()}\ttrue')
        elif args[3] == "repos/nana-fox/cchouse/releases/latest":
            promoted_tag = case == "newer-latest" or (case == "latest-moved-before-promotion" and state["draft"])
            print(tag if case == "equal-latest" else
                  "v0.1.10" if promoted_tag or state.get("latest_during_notes") else "v0.1.6")
        elif args[3:] == ["repos/nana-fox/cchouse/releases/42", "--jq", ".body"]:
            body = state["notes"]
            if case == "latest-during-notes":
                save(latest_during_notes=True)
            print(body.replace("Release fixture", "Altered fixture") if case == "notes-readback" else body)
        elif args[3:6] == ["--method", "DELETE", "repos/nana-fox/cchouse/releases/42"]:
            assert state["draft"] and not state["public"]
            if case in ("recovery-interrupt", "abort-interrupt") and not state.get("resume"):
                sys.exit(1)
            shutil.rmtree(state_path.parent / "uploaded")
            save(draft=False)
        elif args[3:5] == ["repos/nana-fox/cchouse/releases/42/assets", "--jq"]:
            for path in (state_path.parent / "uploaded").iterdir():
                if args[-1] == ".[].name":
                    print(path.name)
                else:
                    print(f"{path.name}\tsha256:{hashlib.sha256(path.read_bytes()).hexdigest()}\tuploaded")
        elif args[3:6] == ["--method", "PATCH", "repos/nana-fox/cchouse/releases/42"]:
            latest = "false" if "-" in tag else "true"
            assert args[6:10] == ["-F", "draft=false", "-f", f"make_latest={latest}"] and state["draft"]
            assert latest != "true" or state["promotion_lock"] == oid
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
            assert ("--prerelease" in args) == ("-" in tag)
            paths = [Path(p) for p in args[-4:-2]]
            assert [p.name for p in paths] == [f"cchouse-{tag}-arm64.dmg", "SHA256SUMS"]
            upload_dir = state_path.parent / "uploaded"
            upload_dir.mkdir()
            for path in paths:
                shutil.copy2(path, upload_dir / path.name)
            body = Path(args[args.index("--notes-file") + 1]).read_text()
            assert body.startswith("## Release fixture\n") and body.strip().endswith("-->")
            save(draft=True, notes=body)
            if case == "recovery-kill" and not state.get("resume"):
                os.kill(os.getppid(), signal.SIGKILL)
                sys.exit(1)
            if case == "upload-fails" or (case in ("recovery-interrupt", "abort-interrupt") and not state.get("resume")):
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
        save(created_image=True, image=args[-1])
    elif args[0] == "attach":
        assert "-readonly" in args
        mount = Path(args[args.index("-mountpoint") + 1])
        assert mount.parent.name.startswith("cch-release-build.") and mount.parent.parent == Path("/tmp"), mount
        shutil.copytree("staged.app", mount / "cchouse.app")
    elif args[0] == "detach":
        shutil.rmtree(Path(args[1]) / "cchouse.app")
        if case == "changed-before-acceptance":
            Path(state["image"]).chmod(0o600)
            with open(state["image"], "ab") as image:
                image.write(b" changed")
    else:
        assert args[0] == "verify"
elif tool == "codesign":
    if args[0] == "--force" and args[-1].endswith(".dmg"):
        assert args[args.index("--identifier") + 1] == "com.cchouse.app"
        save(signed_image=True)
    for arg in args:
        if arg.startswith("-R="):
            assert all(item in arg for item in ('anchor apple generic', 'identifier "com.cchouse.app"',
                                                '1.2.840.113635.100.6.1.13', 'subject.OU] = "LTLULSL8A2"'))
            if case == "bad-chain":
                sys.exit(1)
elif tool == "xcrun":
    if args[:2] == ["notarytool", "submit"]:
        assert args[3:] == ["--keychain-profile", "fixture-notary", "--output-format", "json"]
        assert Path(args[2]).read_bytes() == b"dmg"
        print(json.dumps({"id": "12345678-1234-1234-1234-123456789abc"}))
    elif args[:2] == ["notarytool", "info"]:
        print(json.dumps({"id": args[2], "status": "Accepted"}))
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
    print(str(Path.cwd() / "toolchain") if args == ["--print", "sysroot"] else
          "host: aarch64-apple-darwin" if args == ["-vV"] else "rustc 1.93.1 (fixture)")
elif tool == "rustup":
    assert args == ["target", "list", "--installed"]
    if case != "missing-musl":
        print("aarch64-unknown-linux-musl")
else:
    sys.exit(96)
'''

with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    for directory in ("tools", "scripts/tests", "app/Resources", "app/scripts", "guest-image/tests", "rust", "docs/releases"):
        (root / directory).mkdir(parents=True)
    for name_ in ("release.sh", "release-acceptance.py", "release-test-stage.sh", "dmg-package.sh", "release-network.py"):
        shutil.copy2(source / "scripts" / name_, root / "scripts")
    for notice in ("LICENSE", "THIRD_PARTY_NOTICES.md"):
        (root / notice).touch()
    lock = root / "rust/Cargo.lock"
    lock.write_text("fixture locked Rust")
    # Minimal static ARM64 ELF headers. These fixtures are only read by file and the packager.
    ident = b"\x7fELF\x02\x01\x01".ljust(16, b"\0")
    arm64_elf = struct.pack("<16sHHIQQQIHHHHHH", ident, 2, 183, 1, 0, 64, 0, 0, 64, 56, 1, 0, 0, 0)
    arm64_elf += struct.pack("<IIQQQQQQ", 1, 5, 0, 0x400000, 0x400000, 120, 120, 4096)
    guest_fixture = arm64_elf + commit.encode()
    (root / "fixture-aarch64-elf").write_bytes(guest_fixture)
    lld = root / "toolchain/lib/rustlib/aarch64-apple-darwin/bin/rust-lld"
    lld.parent.mkdir(parents=True)
    lld.touch(mode=0o755)
    index = (source / "app/Resources/Packages.gz").read_bytes()
    (root / "app/Resources/Packages.gz").write_bytes(index)
    runtime = dict(disk_id="b" * 64, manifest_version="13.1.2",
                   packages_index=dict(resource="Packages.gz", sha256=hashlib.sha256(index).hexdigest()))
    (root / "app/Resources/runtime-manifest.json").write_text(json.dumps(runtime))
    guest_files = root / "guest-image/files"
    guest_files.mkdir()
    for item in ("cch-provision.sh", "cch-packages", "cch-guestd-launch", "cch-guestd.service"):
        (guest_files / item).touch()
    info = {
        "CFBundleIdentifier": "com.cchouse.app", "CFBundleShortVersionString": tag[1:],
        "CCHGitCommit": commit, "CCHXrayVersion": "v1.2.3", "CCHXraySHA256": "a" * 64,
        "CCHGuestdCommit": commit, "CCHGuestBinChecksums": {"cch-guestd": hashlib.sha256(guest_fixture).hexdigest()},
    }
    (root / "app/Resources/Info.plist").write_bytes(plistlib.dumps(info))

    def script(name, contents):
        path = root / name
        path.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + contents + "\n")
        path.chmod(0o755)

    runner = root / "tools/dispatch"
    runner.write_text(fixture)
    runner.chmod(0o755)
    for tool in ("git", "gh", "codesign", "hdiutil", "xcrun", "spctl", "lipo", "ditto", "rustc", "rustup"):
        (runner.parent / tool).symlink_to(runner)
    script("scripts/release-tier.sh", r'''
tier=heavy
case "$CASE" in light-*) tier=light ;; esac
if [ "$#" -gt 2 ]; then
  [ "$3" = --tier ]
  case "$4" in
    heavy) tier=heavy ;;
    light) [ "$5" = "--reason=display-only change" ]; tier=light ;;
    *) exit 99 ;;
  esac
fi
printf '{"tier":"%s","reason":"fixture","previous_tag":"v0.1.6","previous_commit":"4444444444444444444444444444444444444444"}\n' "$tier"
''')
    script("scripts/with-case-sensitive-apfs.sh", '''
[[ "$1 $2 $3 $4" == 'swift test --package-path app' ]]
exec "$@"
''')
    script("tools/swift", '''
[ "$CCH_NETHELPER" = "$CCH_GATEWAY_LIB_DIR/cch-nethelper" ] && [ -x "$CCH_NETHELPER" ]
[[ "$CCHOUSE_HOME" == /tmp/cch-release-build.*/test-home ]]
if [ "$1" = package ]; then
  echo cleaned-swift-products
else
  echo reached-tests
fi
''')
    script("tools/cargo", '''
[[ "$*" == *"build --manifest-path "* && "$*" == *"--locked --release --target "* ]] || exit 1
case "$*" in
  *"--target aarch64-apple-darwin "*) platform=aarch64-apple-darwin ;;
  *"--target aarch64-unknown-linux-musl "*) platform=aarch64-unknown-linux-musl ;;
  *) exit 1 ;;
esac
while [ "$1" != --target-dir ]; do shift; done
target="$2"
[ ! -e "$target" ]
case "$platform" in
  aarch64-apple-darwin) [[ "$target" == */target/host ]] || exit 1; sleep 0.15 ;;
  aarch64-unknown-linux-musl) [[ "$target" == */target/linux ]] || exit 1 ;;
esac
artifacts="$target/$platform/release"
mkdir -p "$artifacts"
if [ -n "${CARGO_CHILD_PID_FILE:-}" ]; then
  sleep 60 &
  printf '%s\n' "$!" >>"$CARGO_CHILD_PID_FILE"
  wait
  exit 0
fi
if [ "$platform" = aarch64-apple-darwin ]; then
  if [ "$CASE" = host-slow-guest-fail ]; then
    trap 'exit 143' TERM
    sleep 10
    exit 0
  fi
  touch "$artifacts/libcch_gateway.a" "$artifacts/cch-nethelper"
  chmod +x "$artifacts/cch-nethelper"
  echo built-rust
else
  if [ "$CASE" = guest-rust-fails ] || [ "$CASE" = host-slow-guest-fail ]; then echo "guest-rust-build-failed" >&2; exit 1; fi
  [ "$CCH_GUESTD_BUILD" = "$EXPECTED_GUEST_BUILD" ]
  [[ "$CARGO_ENCODED_RUSTFLAGS" == *"-Clinker=rust-lld"* && "$CARGO_ENCODED_RUSTFLAGS" == *"=/src"* ]] || exit 1
  [[ "$*" == *"--package cch-guestd --bins"* ]] || exit 1
  for guest in cch-guestd cch-open-url; do install -m 0755 fixture-aarch64-elf "$artifacts/$guest"; done
  # A fixture build can finish in the same timestamp tick as the release marker.
  python3 -c 'import os, sys, time; fresh = time.time() + 2; [os.utime(path, (fresh, fresh)) for path in sys.argv[1:]]' \
    "$artifacts/cch-guestd" "$artifacts/cch-open-url"
fi
''')
    for test in ("guest-image/tests/test-first-use-claude.sh", "scripts/tests/test-build-dmg.sh",
                 "scripts/tests/test-release.sh"):
        script(test, ':')
    script("scripts/privacy-audit.sh", '''
if [ "${1:-}" = --text ]; then
  exec python3 -I "$TEST_PRIVACY_AUDIT" "$@"
fi
''')
    script("app/scripts/build-app.sh", '''
[ "$1" = --release ]
test -f "$CCH_RELEASE_BUILD_MARKER"
test -f "$CCH_GATEWAY_LIB_DIR/libcch_gateway.a"
test -x "$CCH_GATEWAY_LIB_DIR/cch-nethelper"
app=app/build/cchouse.app/Contents
mkdir -p "$app/MacOS" "$app/Resources/bin" "$app/Resources/guest"
for guest in cch-guestd cch-open-url; do
  if [ ! -x "$CCH_GUESTD_DIR/$guest" ] || [ ! "$CCH_GUESTD_DIR/$guest" -nt "$CCH_RELEASE_BUILD_MARKER" ]; then
    echo "missing or stale guest fixture: $guest" >&2
    exit 1
  fi
  cp "$CCH_GUESTD_DIR/$guest" "$app/Resources/guest/"
done
cp app/Resources/Info.plist "$app/"
cp app/Resources/{runtime-manifest.json,Packages.gz} "$app/Resources/"
cp -R guest-image/files "$app/Resources/guest-files"
if [ "$CASE" = invalid-runtime ]; then echo '{}' >"$app/Resources/runtime-manifest.json"; fi
if [ -n "$CCH_RELEASE_VERSION" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $CCH_RELEASE_VERSION" "$app/Info.plist"
fi
touch "$app/MacOS/cchouse" "$app/Resources/bin/"{cch,cch-nethelper,xray}
if [ "$CASE" = stale-commit ]; then
  /usr/libexec/PlistBuddy -c 'Set :CCHGitCommit 1111111' "$app/Info.plist"
fi
if [ "$CASE" = wrong-bundle ]; then
  /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.other.app' "$app/Info.plist"
fi
''')
    script("scripts/release-smoke.sh", '''
[ "$1" = --dmg ] && [ -f "$2" ] && [ "$3" = --receipt ]
[ "$CASE" != smoke-fails ]
if [ "$CASE" = smoke-slow-l2-fail ]; then
  trap 'exit 143' TERM
  sleep 10
  exit 0
fi
if [ "$CASE" = light-duplicate ]; then
  printf '{"app_commit":"synthetic private data",%s\n' "${MOCK_SMOKE_RECEIPT:1}" >"$4"
else
  printf '%s\n' "$MOCK_SMOKE_RECEIPT" >"$4"
fi
echo "PASS packaged runtime smoke"
''')
    script("scripts/m1-gate.sh", r'''
[ "$1" = L2 ]
[ -f "$CCH_GATE_DMG" ] && [ -f "$CCH_GATE_NODES" ] && [ ! -L "$CCH_GATE_NODES" ]
[ "$(stat -f %Lp "$CCH_GATE_NODES")" = "600" ]
[ -f "$CCH_GATE_REPORT_DIR/round.json" ]
printf '%s\n' "$CCH_GATE_NODES" >"$CCH_GATE_REPORT_DIR/nodes-path"
if [ "$CASE" = l2-slow-drain-term ]; then
  l2_child_pid=""
  on_term() {
    sleep 7
    if [ -n "$l2_child_pid" ]; then
      kill -KILL -- "-$l2_child_pid" 2>/dev/null || kill -KILL "$l2_child_pid" 2>/dev/null || true
      wait "$l2_child_pid" 2>/dev/null || true
    fi
    : >"$L2_CLEANUP_MARKER"
    exit 143
  }
  trap on_term TERM
  python3 -I -c 'import os, sys; os.setpgid(0, 0); os.execvp("sleep", ["sleep", "30"])' &
  l2_child_pid=$!
  printf '%s\n' "$l2_child_pid" >"$L2_CHILD_PID_FILE"
  wait "$l2_child_pid" || true
  exit 1
fi
if [ "$CASE" = auto-l2-fails ] || [ "$CASE" = smoke-slow-l2-fail ]; then
  echo "m1-gate: failed" >&2
  exit 1
fi
python3 -I -c 'import json, os, pathlib, sys; d = pathlib.Path(sys.argv[1]); r = json.loads((d / "round.json").read_text())["round"]; data = json.loads(sys.argv[2]); data["round"] = r; (d / "m1-result.md").write_text(sys.argv[3]); p = d / "m1-result.json"; p.write_text(json.dumps(data)); os.chmod(p, 0o600)' "$CCH_GATE_REPORT_DIR" "$MOCK_M1_RESULT" "$MOCK_M1_REPORT"
echo "m1-gate: PASS"
''')

    def run(case, publish=False, evidence=True, wait_for_m1=True, version_tag=tag, recovery_mode=None, extra_flags=(), **overrides):
        shutil.rmtree(root / "app/build", ignore_errors=True)
        shutil.rmtree(root / "staged.app", ignore_errors=True)
        area = root / case
        area.mkdir()
        state = area / "state.json"
        state.write_text(json.dumps(dict(local=case == "local", remote=case == "remote", draft=False, public=False,
                                         promotion_lock="9" * 40 if case == "promotion-lock-held" else None)))
        events = area / "events.jsonl"
        events.touch()
        output = area / "output"
        proof = area / "evidence"
        notes = area / "notes.md"
        if case == "empty-notes":
            notes.write_text("   \n")
        elif case == "private-notes":
            notes.write_text("private hostname under /Users/" + "fixture-notes-user/ secret checkout\n")
        else:
            notes.write_text("## Release fixture\n\n- Tested candidate\n")
        pin = dict(disk_id=runtime["disk_id"], version=runtime["manifest_version"], guestd_commit=commit)
        smoke = dict(dmg_sha256=digest if publish else hashlib.sha256(b"dmg").hexdigest(), app_commit=commit, runtime=pin,
                     kind="packaged-runtime-smoke",
                     scenarios=dict(fresh_install="pass", layout_2_refusal="pass"))
        if evidence:
            proof.mkdir(mode=0o700)
        report = data = None
        if evidence and not case.startswith("light-"):
            evidence_commit = "3" * 40 if case == "wrong-evidence-commit" else commit
            evidence_digest = "c" * 64 if case == "wrong-digest" else digest
            verdict = {"blocked-result": "BLOCKED", "failed-result": "FAIL"}.get(case, "PASS")
            evidence_base = "d" * 64 if case == "wrong-evidence-base" else runtime["disk_id"]
            base_version = runtime["manifest_version"]
            disk_sha = "e" * 64
            report = (f"# M1 gate report fixture\n- levels: L2\n- 候选 App 提交：{evidence_commit}\n"
                      f"- 候选 DMG SHA-256：{evidence_digest}\n- 运行环境 disk_id：{evidence_base}\n- guestd 提交：{commit}\n"
                      f"- 公共盘 SHA-256：{disk_sha}\n- 运行环境清单：{base_version}\n"
                      f"- 通过 31 · 失败 {int(verdict == 'FAIL')} · "
                      f"阻塞 {int(verdict == 'BLOCKED')}\n- 报告明文凭据扫描：0 命中\n- 结果：**{verdict}**\n")
            data = dict(dmg_sha256=evidence_digest, app_commit=evidence_commit, levels="L2", verdict=verdict,
                        passes=31, fails=int(verdict == "FAIL"), blocked=int(verdict == "BLOCKED"),
                        report_sha256=hashlib.sha256(report.encode()).hexdigest(),
                        disk_id=evidence_base, guestd_commit=commit, base_version=base_version, base_disk_sha256=disk_sha)
            if case == "incomplete-evidence":
                del data["verdict"]
        if case in ("light-wrong-pin", "light-missing-scenario", "light-wrong-dmg"):
            if case == "light-wrong-pin":
                smoke["runtime"]["disk_id"] = "e" * 64
            elif case == "light-wrong-dmg":
                smoke["dmg_sha256"] = "e" * 64
            else:
                del smoke["scenarios"]["layout_2_refusal"]
        if case == "light-success" and evidence:
            # Even a stale external file with the old valid schema must be ignored.
            external = (proof / "release-smoke.json")
            external.write_text('{"caller_supplied":true}')
            external.chmod(0o600)
        source_version = "0.1.6" if case.startswith("light-") else version_tag[1:]
        (root / "app/Resources/Info.plist").write_bytes(plistlib.dumps(
            dict(info, CFBundleShortVersionString=source_version)))
        env = dict(os.environ, PATH=f"{root}/tools:{os.environ['PATH']}", CASE=case, FINAL_OUT=str(output),
                   CODESIGN_IDENTITY="Developer ID Application: Fixture", NOTARY_PROFILE="fixture-notary",
                   STATE=str(state), EVENTS=str(events), TEST_TAG=version_tag,
                   TEST_PRIVACY_AUDIT=str(source / "scripts/privacy-audit.py"), MOCK_SMOKE_RECEIPT=json.dumps(smoke),
                   MOCK_M1_RESULT=json.dumps(data), MOCK_M1_REPORT=report or "",
                   EXPECTED_GUEST_BUILD=commit)
        env.pop("CCH_ALLOW_ADHOC", None)
        env.update(overrides)
        flags = ["--publish", "--m1-evidence", proof] if publish else (["--dry-run"] if case in ("explicit", "light-dry-run") else [])
        if publish and case != "missing-notes":
            flags += ["--notes-file", notes]
        command = ["bash", root / "scripts/release.sh", version_tag, "--out", output, *flags, *extra_flags]
        if publish and wait_for_m1:
            command += ["--wait-for-m1", "--evidence-timeout", "8" if case == "late-evidence" else "1"]
        stop = threading.Event()

        def write_evidence():
            while not stop.is_set():
                rounds = list(proof.glob("cch-proof.*/round.json"))
                if not rounds:
                    stop.wait(0.02)
                    continue
                try:
                    round_info = json.loads(rounds[0].read_text())
                except ValueError:
                    stop.wait(0.02)
                    continue
                round_dir = rounds[0].parent
                if case in ("missing-l2", "resume-evidence"):
                    return
                if case == "late-evidence" and stop.wait(0.5):
                    return
                save_evidence(round_dir, round_info)
                return

        def save_evidence(round_dir, round_info):
            if case != "missing-report":
                report_path = round_dir / "m1-result.md"
                report_path.write_text(report if case != "altered-report" else report + "changed")
            result_data = dict(data, round=round_info["round"])
            if case == "foreign-round":
                result_data["round"] = "0" * 32
            temporary = round_dir / "result.tmp"
            temporary.write_text(json.dumps(result_data))
            temporary.chmod(0o600)
            if case == "stale-l2":
                os.utime(temporary, (1, 1))
            temporary.rename(round_dir / "m1-result.json")

        writer = None
        if publish and report is not None and "--m1-nodes" not in extra_flags:
            writer = threading.Thread(target=write_evidence, daemon=True)
            writer.start()
        result = subprocess.run(command, stdin=subprocess.DEVNULL, env=env,
                                text=True, capture_output=True, timeout=30)
        stop.set()
        if writer:
            writer.join()
        if recovery_mode:
            assert result.returncode != 0 and (output / name).read_bytes() == b"dmg stapled", result
            prior_events = events.read_text().splitlines()
            before = json.loads(state.read_text())
            if case == "resume-evidence":
                round_file, = proof.glob("cch-proof.*/round.json")
                save_evidence(round_file.parent, json.loads(round_file.read_text()))
            if case in ("recovery-interrupt", "recovery-kill", "abort-interrupt"):
                assert before["draft"] and before["local"] and before["remote"], before
            state.write_text(json.dumps(dict(before, resume=True)))
            result = subprocess.run(["bash", root / "scripts/release.sh", version_tag, recovery_mode, "--out", output,
                                     "--evidence-timeout", "5"], stdin=subprocess.DEVNULL, env=env,
                                    text=True, capture_output=True, timeout=30)
            recovery_events = [json.loads(line) for line in events.read_text().splitlines()[len(prior_events):]]
            assert not any(e[:3] == ["xcrun", "notarytool", "submit"] for e in recovery_events), recovery_events
            assert not any(e[:2] == ["hdiutil", "create"] for e in recovery_events), recovery_events
            assert result.returncode == 0, (case, result)
        activity = [json.loads(line) for line in events.read_text().splitlines()]
        return result, output, activity, json.loads(state.read_text())

    def git_mutations(events):
        return [event for event in events if event[:2] in [["git", "tag"], ["git", "push"], ["git", "update-ref"]]]

    guards = {
        "dirty-before-tag": ("git worktree is dirty", False),
        "wrong-tag-after-push": ("remote annotated tag does not match", True),
        "dirty-before-dmg-sign": ("git worktree is dirty", False),
        "changed-before-acceptance": ("candidate DMG changed during acceptance", False),
    }

    def assert_guard(case):
        message, tagged = guards[case]
        result, _, events, state = run(case, publish=True)
        assert result.returncode != 0 and message in result.stderr, (case, result)
        assert any(e[:2] == ["git", "tag"] for e in events) == tagged, events
        assert not any(state[k] for k in ("local", "remote", "draft", "public")), state
        if case == "dirty-before-dmg-sign":
            assert not state.get("signed_image"), events
        if case == "wrong-tag-after-push":
            assert not any(e[:3] == ["gh", "release", "create"] for e in events), events
        print(f"PASS phase guard {case}")

    specific_guard = os.environ.get("TEST_RELEASE_GUARD")
    if specific_guard:
        assert_guard(specific_guard)
        sys.exit(0)

    ci_field_cases = ("ci-wrong-sha", "ci-wrong-branch", "ci-wrong-event", "ci-extra-field")

    def assert_ci_field(case):
        result, _, events, state = run(case, publish=True)
        assert result.returncode != 0 and "no matching ci.yml push run" in result.stderr, (case, result)
        assert state["fetches"] == 2 and not git_mutations(events), events
        print(f"PASS second CI field guard {case}")

    specific_ci_field = os.environ.get("TEST_RELEASE_CI_FIELD")
    if specific_ci_field:
        assert specific_ci_field in ci_field_cases
        assert_ci_field(specific_ci_field)
        sys.exit(0)

    review = os.environ.get("TEST_RELEASE_REVIEW")
    if review == "recovery-kill":
        _, output, _, state = run("recovery-kill", publish=True, recovery_mode="--resume")
        assert state["public"] and (output / name).read_bytes() == b"dmg stapled"
        print("PASS SIGKILL after draft creation leaves the same image resumable")
        sys.exit(0)
    if review == "latest":
        result, _, events, state = run("latest-during-notes", publish=True)
        assert result.returncode != 0 and not state["public"], result
        assert not any("PATCH" in event for event in events), events
        print("PASS later Latest published during draft readback is never replaced")
        sys.exit(0)
    if review == "private":
        result, output, events, state = run("success", publish=True)
        assert result.returncode == 0 and state["public"], result
        assert set(p.name for p in (output.parent / "uploaded").iterdir()) == {name, "SHA256SUMS"}
        print("PASS uploaded draft contains only DMG and checksum")
        sys.exit(0)
    if review == "stale":
        result, _, events, state = run("stale-l2", publish=True)
        assert result.returncode != 0 and not state["public"], result
        assert not git_mutations(events), events
        print("PASS stale L2 evidence cannot approve a candidate")
        sys.exit(0)
    if review == "retained":
        result, output, events, state = run("missing-l2", publish=True)
        assert result.returncode != 0 and not state["public"], result
        assert (output / name).read_bytes() == b"dmg stapled"
        assert not git_mutations(events), events
        print("PASS acceptance timeout preserves the signed and stapled image")
        sys.exit(0)
    if review == "light-scope":
        result, output, _, state = run("light-success", publish=True, version_tag="v0.1.8")
        assert result.returncode == 0 and state["public"], result
        record = json.loads((output / "release-acceptance.json").read_text())
        assert record["real_mac"] == dict(fresh_install="pass", layout_2_refusal="pass", m1_l2="not-covered")
        assert record["release_smoke"]["kind"] == "packaged-runtime-smoke"
        print("PASS light receipt states cold launch and refusal scope")
        sys.exit(0)

    for case in ("default", "explicit", "light-dry-run"):
        result, output, events, state = run(case)
        assert result.returncode == 0, result
        assert "built-rust" in result.stdout and "reached-tests" in result.stdout
        assert not git_mutations(events) and all(e[0] not in ("gh", "xcrun", "spctl") for e in events), events
        assert not any(state[k] for k in ("local", "remote", "draft", "public")), state
        dev = name.replace(".dmg", "-dev.dmg")
        assert (output / dev).read_bytes() == b"dmg"
        record = json.loads((output / "release-acceptance.json").read_text())
        assert record["result"] == "dry-run" and record["signing_team"] is None
        assert record["real_mac"]["m1_l2"] == ("not-covered" if case == "light-dry-run" else "pending")
        assert record["release_smoke"]["scenarios"] == dict(fresh_install="pass", layout_2_refusal="pass")
    print("PASS default and explicit dry-run avoid remote writes and notarization")

    for case, message, overrides in [
        ("local", "local tag already exists", {}),
        ("remote", "remote tag already exists", {}),
        ("unavailable", "unable to check remote tags", {}),
        ("wrong-origin", "origin must point", {}),
        ("adhoc", "CCH_ALLOW_ADHOC is forbidden", {"CCH_ALLOW_ADHOC": "1"}),
        ("no-identity", "must select a Developer ID", {"CODESIGN_IDENTITY": "-"}),
        ("no-profile", "NOTARY_PROFILE is required", {"NOTARY_PROFILE": ""}),
        ("absent-proof", "private M1 evidence directory", {}),
        ("not-main", "candidate must equal origin/main", {}),
        ("ci-failure", "CI conclusion is not success", {}),
        ("ci-pending", "CI run has not completed", {}),
        ("newer-latest", "must be strictly newer than current Latest", {}),
        ("equal-latest", "must be strictly newer than current Latest", {}),
        ("missing-notes", "requires --notes-file", {}),
        ("empty-notes", "must be a non-empty text file", {}),
        ("private-notes", "release notes privacy audit failed", {}),
    ]:
        result, output, events, _ = run(case, publish=True, evidence=case != "absent-proof", **overrides)
        assert result.returncode != 0 and message in result.stderr, result
        assert not output.exists() and not git_mutations(events) and "built-rust" not in result.stdout, result
    result, output, events, _ = run("no-wait", publish=True, wait_for_m1=False)
    assert result.returncode != 0 and "requires --wait-for-m1" in result.stderr, result
    assert not output.exists() and not git_mutations(events)
    print("PASS publish preflight refuses wrong main, CI, versions, missing proof options and signing configuration")

    evidence_refusals = {
        "blocked-result": "M1 L2 must be PASS",
        "failed-result": "M1 L2 must be PASS",
        "missing-report": "missing regular evidence file: m1-result.md",
        "altered-report": "M1 report SHA-256 does not match",
        "wrong-evidence-commit": "M1 result does not match",
        "wrong-evidence-base": "M1 runtime disk ID, version or guestd commit does not match",
        "missing-l2": "missing regular evidence file: m1-result.json",
        "foreign-round": "belongs to another evidence round",
        "stale-l2": "predates this release round",
    }
    for case in ci_field_cases:
        assert_ci_field(case)

    for case in ("dirty-before-sign", "head-before-sign", "bad-chain", "no-ticket", "gatekeeper-fails",
                 "stale-commit", "wrong-bundle", "smoke-fails", "invalid-runtime", "missing-musl", "wrong-digest", "incomplete-evidence",
                 *evidence_refusals, "main-moved-before-tag", "ci-failed-before-tag"):
        result, output, events, _ = run(case, publish=True)
        assert result.returncode != 0 and not git_mutations(events), (case, result)
        if case in evidence_refusals:
            assert evidence_refusals[case] in result.stderr, result
        if case in ("dirty-before-sign", "head-before-sign"):
            assert not any(e[:2] == ["codesign", "--force"] for e in events), events
    print("PASS changed checkout, signer, bundle, commit, runtime and digest-bound M1 gates")

    for case in guards:
        assert_guard(case)

    for case in ("tag-response-lost", "push-response-lost", "upload-fails", "promotion-fails", "latest-moved-before-promotion", "notes-readback", "latest-during-notes", *(f"bad-download-{a}" for a in assets)):
        result, output, events, state = run(case, publish=True)
        assert result.returncode != 0 and output.exists() and git_mutations(events), (case, result)
        assert not any(state[k] for k in ("local", "remote", "draft", "public")), (case, state, result)
        assert any(e[:2] == ["git", "update-ref"] for e in events), events
        if case not in ("tag-response-lost", "push-response-lost"):
            assert any("DELETE" in e for e in events), events
    print("PASS failed push, upload, readback of each asset, and promotion roll back")

    result, _, events, state = run("promotion-lock-held", publish=True)
    assert result.returncode != 0 and state["promotion_lock"] == "9" * 40 and not state["public"], result
    assert not any("PATCH" in event for event in events), events
    result, output, events, state = run("success", publish=True)
    assert result.returncode == 0 and state["local"] and state["remote"] and state["public"] and not state["draft"], (result, state)
    assert {p.name for p in output.iterdir()} >= {*assets, "release.log", "m1-gate.md", "release-acceptance.json"}
    assert {p.name for p in (output.parent / "uploaded").iterdir()} == set(assets)
    log = (output / "release.log").read_text()
    assert "Release tier" in log and "START draft-readback" in log and "END promotion" in log and "TOTAL " in log
    assert "cleaned-swift-products" in result.stdout and "reached-tests" not in result.stdout, result
    assert "Skipping duplicate tests after successful main push CI 12345" in log
    assert not list((root / "docs/releases").iterdir())
    forced, _, _, remote = run("requested-tests", publish=True, extra_flags=("--run-tests",))
    assert forced.returncode == 0 and remote["public"] and "reached-tests" in forced.stdout, forced
    steps = [["git", "tag"], ["git", "push"], ["gh", "release", "create"], ["gh", "release", "download"],
             ["gh", "api", "--hostname", "github.com", "--method", "PATCH"]]
    positions = [next(i for i, event in enumerate(events) if event[:len(step)] == step) for step in steps]
    assert positions == sorted(positions), events
    record = json.loads((output / "release-acceptance.json").read_text())
    assert record["commit"] == commit and record["dmg_sha256"] == digest
    assert record["real_mac"]["m1_l2"] == "pass"
    assert record["ci_run_id"] == 12345 and state["fetches"] == 2
    assert record["m1_gate"]["report_sha256"] == hashlib.sha256((output / "m1-gate.md").read_bytes()).hexdigest()
    assert record["m1_gate"]["disk_id"] == runtime["disk_id"]
    assert record["release_smoke"] == json.loads((output / "release-smoke.json").read_text())
    assert record["real_mac"] == dict(fresh_install="pass", layout_2_refusal="pass", m1_l2="pass")
    assert record["signing_team"] == "LTLULSL8A2" and record["bundle_identifier"] == info["CFBundleIdentifier"]
    assert record["pins"]["cargo_lock_sha256"] == hashlib.sha256(lock.read_bytes()).hexdigest()
    assert record["pins"]["xray_sha256"] == info["CCHXraySHA256"] and record["pins"]["runtime"]["disk_id"] == runtime["disk_id"]
    assert (output / "SHA256SUMS").read_text() == f"{digest}  {name}\n"
    assert (output / "release-smoke.log").read_text().splitlines()[-1] == "PASS packaged runtime smoke"
    reviewed, _, _, remote = run("review", publish=True, wait_for_m1=True)
    assert reviewed.returncode == 0 and remote["public"] and "Waiting for heavy evidence" in reviewed.stderr, (reviewed, remote)
    late, _, _, remote = run("late-evidence", publish=True)
    assert late.returncode == 0 and remote["public"], late
    for case in ("light-wrong-pin", "light-missing-scenario", "light-wrong-dmg", "light-duplicate"):
        result, _, events, state = run(case, publish=True)
        assert not state["public"] and not git_mutations(events)
        assert result.returncode != 0 and "release evidence:" in result.stderr, result
    light, output, events, remote = run("light-success", publish=True, version_tag="v0.1.8")
    assert light.returncode == 0 and remote["public"] and "reached-tests" not in light.stdout, light
    record = json.loads((output / "release-acceptance.json").read_text())
    assert record["tier"] == "light" and record["real_mac"] == dict(fresh_install="pass", layout_2_refusal="pass", m1_l2="not-covered")
    assert record["release_smoke"] == json.loads((output / "release-smoke.json").read_text())
    assert not (output / "m1-gate.md").exists()
    override, output, _, _ = run("light-override", extra_flags=("--tier", "light", "--reason", "display-only change"))
    assert override.returncode == 0, override
    assert json.loads((output / "release-acceptance.json").read_text())["tier_reason"] == "display-only change"
    nodes_file = root / "nodes.conf"
    nodes_file.write_text("exit=socks5://192.0.2.1:1080\nexpect_ip=1.1.1.1\n")
    nodes_file.chmod(0o600)
    auto_l2, output, _, remote = run("auto-l2-success", publish=True, extra_flags=("--m1-nodes", str(nodes_file)))
    assert auto_l2.returncode == 0 and remote["public"] and "m1-gate: PASS" in auto_l2.stdout, (auto_l2, remote)
    assert "Evidence dir " in auto_l2.stdout and auto_l2.stdout.index("Evidence dir ") < auto_l2.stdout.index("m1-gate: PASS")
    assert "nodes.conf" not in (output / "release-state").read_text()
    assert not any(output.rglob("m1-nodes.env"))
    round_nodes = [p.read_text().strip() for p in (root / "auto-l2-success/evidence").glob("cch-proof.*/nodes-path")]
    assert round_nodes == [str(nodes_file)], round_nodes
    auto_l2_fail, _, events, state = run("auto-l2-fails", publish=True, extra_flags=("--m1-nodes", str(nodes_file)))
    assert auto_l2_fail.returncode != 0 and not state["public"] and not git_mutations(events), auto_l2_fail
    assert run("guest-rust-fails", publish=True)[0].returncode != 0
    t0 = time.monotonic()
    fast_guest = run("host-slow-guest-fail", publish=True)[0]
    assert fast_guest.returncode != 0 and time.monotonic() - t0 < 5.0, fast_guest
    t0 = time.monotonic()
    fast_l2 = run("smoke-slow-l2-fail", publish=True, extra_flags=("--m1-nodes", str(nodes_file)))[0]
    assert fast_l2.returncode != 0 and "automatic M1 L2 gate failed" in fast_l2.stderr and time.monotonic() - t0 < 5.0, fast_l2
    assert run("nodes-dry-run", publish=False, extra_flags=("--m1-nodes", str(nodes_file)))[0].returncode != 0
    assert run("nodes-missing", publish=True, extra_flags=("--m1-nodes", str(root / "missing.conf")))[0].returncode != 0
    bad_nodes = root / "Library/Application Support/cchouse/nodes.conf"
    bad_nodes.parent.mkdir(parents=True)
    bad_nodes.write_text("exit=socks5://192.0.2.1:1080\n")
    assert run("nodes-data-root", publish=True, extra_flags=("--m1-nodes", str(bad_nodes)))[0].returncode != 0
    nodes_link = root / "nodes-link.conf"
    nodes_link.symlink_to(nodes_file)
    res = run("nodes-symlink", publish=True, extra_flags=("--m1-nodes", str(nodes_link)))[0]
    assert res.returncode != 0 and "built-rust" not in res.stdout, res
    nodes_644 = root / "nodes-644.conf"
    nodes_644.write_text("exit=socks5://192.0.2.1:1080\n")
    nodes_644.chmod(0o644)
    res = run("nodes-bad-perm", publish=True, extra_flags=("--m1-nodes", str(nodes_644)))[0]
    assert res.returncode != 0 and "built-rust" not in res.stdout, res
    nodes_500 = root / "nodes-500.conf"
    nodes_500.write_text("exit=socks5://192.0.2.1:1080\n")
    nodes_500.chmod(0o500)
    res = run("nodes-bad-500", publish=True, extra_flags=("--m1-nodes", str(nodes_500)))[0]
    assert res.returncode != 0 and "built-rust" not in res.stdout, res
    nodes_fifo = root / "nodes.fifo"
    os.mkfifo(nodes_fifo, 0o600)
    t0 = time.monotonic()
    res = run("nodes-fifo", publish=True, extra_flags=("--m1-nodes", str(nodes_fifo)))[0]
    assert res.returncode != 0 and time.monotonic() - t0 < 3.0 and "built-rust" not in res.stdout, res
    for bad_name, bad_body in [
        ("nodes-bad-fmt", "exit=socks5://192.0.2.1:1080\nunknown_key=foo\n"),
        ("nodes-bad-scheme", "exit=foo://192.0.2.1:1080\n"),
        ("nodes-ipv6-expect", "exit=socks5://192.0.2.1:1080\nexpect_ip=2001:db8::1\n"),
        ("nodes-priv-expect", "exit=socks5://192.0.2.1:1080\nexpect_ip=10.0.0.1\n"),
    ]:
        bad_f = root / f"{bad_name}.conf"
        bad_f.write_text(bad_body)
        bad_f.chmod(0o600)
        res = run(bad_name, publish=True, extra_flags=("--m1-nodes", str(bad_f)))[0]
        assert res.returncode != 0 and "built-rust" not in res.stdout, (bad_name, res)
    custom_home = root / "custom-data-root"
    (custom_home / "sub").mkdir(parents=True)
    (custom_home / "layout-version").write_text("2\n")
    custom_nodes = custom_home / "sub/nodes.conf"
    custom_nodes.write_text("exit=socks5://192.0.2.1:1080\n")
    custom_nodes.chmod(0o600)
    res = run("nodes-custom-layout", publish=True, extra_flags=("--m1-nodes", str(custom_nodes)), CCHOUSE_HOME=str(custom_home))[0]
    assert res.returncode != 0 and "built-rust" not in res.stdout, res
    cred_arg = "vless://secret-token-no-echo@198.51.100.2:443#node"
    res = run("nodes-cred-arg", publish=True, extra_flags=("--m1-nodes", cred_arg))[0]
    assert res.returncode != 0 and "secret-token-no-echo" not in res.stderr and "built-rust" not in res.stdout, res
    res = run("light-nodes-rejected", publish=True, version_tag="v0.1.9",
              extra_flags=("--tier", "light", "--reason", "display-only change", "--m1-nodes", str(nodes_file)))[0]
    assert res.returncode != 0 and "--m1-nodes is only valid for heavy releases" in res.stderr and "built-rust" not in res.stdout, res
    # SIGTERM while slow L2 is stopping its detached App waits cleanly within L2 grace and cleans up.
    l2_area = root / "l2-slow-drain-area"
    l2_area.mkdir()
    l2_proof = l2_area / "evidence"
    l2_proof.mkdir(mode=0o700)
    l2_notes = l2_area / "notes.md"
    l2_notes.write_text("release notes\n")
    l2_child_file = l2_area / "l2-child.pid"
    l2_marker_file = l2_area / "l2-cleanup-ok"
    (l2_area / "state.json").write_text(json.dumps(dict(local=False, remote=False, draft=False, public=False, fetches=0)))
    (l2_area / "events.jsonl").write_text("")
    (root / "app/Resources/Info.plist").write_bytes(plistlib.dumps(dict(info, CFBundleShortVersionString=tag[1:])))
    l2_env = dict(os.environ, PATH=f"{root}/tools:{os.environ['PATH']}", CASE="l2-slow-drain-term", FINAL_OUT=str(l2_area / "out"),
                  CODESIGN_IDENTITY="Developer ID Application: Fixture", NOTARY_PROFILE="fixture-notary",
                  STATE=str(l2_area / "state.json"), EVENTS=str(l2_area / "events.jsonl"),
                  TEST_TAG=tag, TEST_PRIVACY_AUDIT=str(source / "scripts/privacy-audit.py"),
                  MOCK_SMOKE_RECEIPT=json.dumps({"dmg_sha256": "0" * 64, "app_commit": commit, "runtime": dict(disk_id=runtime["disk_id"], version=runtime["manifest_version"], guestd_commit=commit), "kind": "packaged-runtime-smoke", "scenarios": {"fresh_install": "pass", "layout_2_refusal": "pass"}}),
                  MOCK_M1_RESULT="{}", MOCK_M1_REPORT="report", EXPECTED_GUEST_BUILD=commit,
                  L2_CHILD_PID_FILE=str(l2_child_file), L2_CLEANUP_MARKER=str(l2_marker_file))
    l2_proc = subprocess.Popen(["bash", root / "scripts/release.sh", tag, "--publish", "--wait-for-m1",
                                "--m1-evidence", l2_proof, "--m1-nodes", nodes_file,
                                "--notes-file", l2_notes, "--out", l2_area / "out"],
                               stdin=subprocess.DEVNULL, env=l2_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline and not (l2_child_file.exists() and l2_child_file.read_text().strip()):
        time.sleep(0.05)
    l2_child_pid = int(l2_child_file.read_text().strip())
    l2_proc.terminate()
    l2_proc.wait(timeout=20)
    assert l2_proc.returncode != 0 and l2_marker_file.exists()
    try:
        os.kill(l2_child_pid, 0)
        raise AssertionError(f"detached L2 child PID {l2_child_pid} survived")
    except ProcessLookupError:
        pass
    # SIGTERM during parallel Rust build reaps grandchild cargo descendants promptly.
    term_pid_file = root / "cargo-children.pids"
    term_out = root / "cargo-term-out"
    term_notes = root / "notes.md"
    term_proof = root / "proof"
    term_notes.write_text("release notes\n")
    term_proof.mkdir(exist_ok=True, mode=0o700)
    (root / "app/Resources/Info.plist").write_bytes(plistlib.dumps(dict(info, CFBundleShortVersionString=tag[1:])))
    term_env = dict(os.environ, PATH=f"{root}/tools:{os.environ['PATH']}", CASE="cargo-term", FINAL_OUT=str(term_out),
                    CODESIGN_IDENTITY="Developer ID Application: Fixture", NOTARY_PROFILE="fixture-notary",
                    STATE=str(root / "cargo-term-state.json"), EVENTS=str(root / "cargo-term-events.jsonl"),
                    TEST_TAG=tag, TEST_PRIVACY_AUDIT=str(source / "scripts/privacy-audit.py"),
                    MOCK_SMOKE_RECEIPT=json.dumps({"dmg_sha256": "0" * 64, "app_commit": commit, "runtime": dict(disk_id=runtime["disk_id"], version=runtime["manifest_version"], guestd_commit=commit), "kind": "packaged-runtime-smoke", "scenarios": {"fresh_install": "pass", "layout_2_refusal": "pass"}}),
                    MOCK_M1_RESULT="{}", MOCK_M1_REPORT="report", EXPECTED_GUEST_BUILD=commit, CARGO_CHILD_PID_FILE=str(term_pid_file))
    (root / "cargo-term-state.json").write_text(json.dumps(dict(local=False, remote=False, draft=False, public=False, fetches=0)))
    (root / "cargo-term-events.jsonl").write_text("")
    term_proc = subprocess.Popen(["bash", root / "scripts/release.sh", tag, "--dry-run", "--out", term_out],
                                 stdin=subprocess.DEVNULL, env=term_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        if term_pid_file.exists() and len(term_pid_file.read_text().splitlines()) >= 2:
            break
        time.sleep(0.05)
    child_pids = [int(line) for line in term_pid_file.read_text().splitlines() if line.strip()]
    assert len(child_pids) >= 2, child_pids
    term_proc.terminate()
    term_proc.wait(timeout=12)
    assert term_proc.returncode != 0
    for cpid in child_pids:
        for _ in range(20):
            try:
                os.kill(cpid, 0)
            except ProcessLookupError:
                break
            time.sleep(0.1)
        else:
            raise AssertionError(f"grandchild cargo PID {cpid} survived SIGTERM")
    print("PASS automatic smoke, L2 polling and timeout, light override reason and local timing log")
    recovered, _, _, remote = run("promotion-response-lost", publish=True)
    assert recovered.returncode == 0 and remote["public"] and remote["local"] and remote["remote"], (recovered, remote)
    preview, _, _, remote = run("preview", publish=True, version_tag="v0.1.7-rc.1")
    assert preview.returncode == 0 and remote["public"], (preview, remote)
    assert not remote.get("promotion_lock")
    for case in ("recovery-interrupt", "recovery-kill"):
        assert run(case, publish=True, recovery_mode="--resume")[3]["public"]
    # A kill before upload leaves no tag; the same signed image accepts delayed heavy evidence.
    result, output, _, state = run("resume-evidence", publish=True, recovery_mode="--resume")
    assert state["public"] and (output / name).read_bytes() == b"dmg stapled", result
    _, output, _, state = run("abort-interrupt", publish=True, recovery_mode="--abort")
    assert not any(state[k] for k in ("local", "remote", "draft", "public")) and (output / "release-aborted").exists()
    print("PASS interrupted uploads and timed-out evidence reconcile or resume without rebuilding")
    print("PASS annotated tag, CI provenance, private receipts, and stable/prerelease promotion")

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
    musl = stale_app / "musl"
    musl.mkdir()
    guestd, open_url = (musl / name for name in ("cch-guestd", "cch-open-url"))
    for binary in (guestd, open_url):
        binary.write_bytes(arm64_elf)
        binary.chmod(0o755)
    marker = stale_app / "marker"
    marker.touch()
    for artifact in (gateway, helper, guestd, open_url):
        os.utime(artifact, (1000, 1000))
    xray = stale_app / "fake-xray.zip"
    xray.touch()
    env = dict(os.environ, CCH_GATEWAY_LIB_DIR=str(binaries), CCH_RELEASE_BUILD_MARKER=str(marker), CCH_XRAY_ZIP=str(xray))
    env.pop("CCH_GUESTD_DIR", None)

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
    assert result.returncode != 0 and "requires an explicit musl guest artifact directory" in result.stderr, result
    env["CCH_GUESTD_DIR"] = str(musl)
    for binary in (guestd, open_url):
        result = preflight()
        assert result.returncode != 0 and "stale Rust release artifact" in result.stderr and binary.name in result.stderr, result
        os.utime(binary, (fresh, fresh))
    result = preflight()
    assert result.returncode != 0 and "xray archive SHA-256 mismatch" in result.stderr, result
    open_url.write_bytes(b"not an ELF")
    os.utime(open_url, (fresh, fresh))
    result = preflight()
    assert result.returncode != 0 and "expected static ARM64 ELF" in result.stderr, result
    print("PASS build-app requires fresh host and musl artifacts and validates ARM64 ELF")
PY
