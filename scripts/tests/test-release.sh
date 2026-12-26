#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -u -I - "$ROOT" <<'PY'
import base64
from concurrent.futures import ThreadPoolExecutor
import contextlib
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
from xml.etree import ElementTree as ET

source = Path(sys.argv[1])
commit = "1" * 40
tag = "v0.1.7"
name = f"cchouse-{tag}-arm64.dmg"
digest = hashlib.sha256(b"dmg stapled").hexdigest()
assets = [name, "SHA256SUMS"]

fixture = r'''#!/usr/bin/env python3
import hashlib, json, os, plistlib, shutil, signal, subprocess, sys
from pathlib import Path

tool, *args = [Path(sys.argv[0]).name, *sys.argv[1:]]
state_path = Path(os.environ["STATE"])
case = os.environ["CASE"]
# Expose the changed remote only once the promotion retry has actually waited.
during_wait = case if Path(str(state_path) + ".wait").exists() else ""
state = json.loads(state_path.read_text())
commit, oid = "1" * 40, "2" * 40
tag = os.environ["TEST_TAG"]
ref = f"refs/tags/{tag}"
with open(os.environ["EVENTS"], "a") as out:
    print(json.dumps([tool, *args]), file=out)

def save(**changes):
    state.update(changes)
    state_path.write_text(json.dumps(state))

def kill_release():
    # gh and git run below release-github.sh, so walk up to the release script itself.
    pid = os.getppid()
    while "scripts/release.sh" not in subprocess.check_output(["ps", "-o", "command=", "-p", str(pid)], text=True):
        pid = int(subprocess.check_output(["ps", "-o", "ppid=", "-p", str(pid)]))
    os.kill(pid, signal.SIGKILL)

# FAULTS holds [command text, times, stderr, exit status, "before" or "after" the command takes effect].
lost = None
for text, times, message, status, moment in json.loads(os.environ.get("FAULTS", "[]")):
    seen = state.get(f"fault {text}", 0)
    if text in " ".join([tool, *args]) and seen < times:
        save(**{f"fault {text}": seen + 1})
        if moment == "before":
            print("partial output of a failed call")
            print(message, file=sys.stderr)
            sys.exit(status)
        lost = message, status

if tool == "git":
    if args[0] == "status":
        if ((case == "dirty-before-sign" and Path("app/build/cchouse.app").exists())
            or (case == "dirty-before-tag" and state.get("checked_release_rows"))
            or (case == "dirty-before-dmg-sign" and state.get("created_image") and not state.get("signed_image"))):
            print(" M app/Resources/Info.plist")
    elif args == ["rev-parse", "--verify", "HEAD"]:
        changed = case == "resume-other-commit" or (case == "head-before-sign" and Path("app/build/cchouse.app").exists())
        print("3" * 40 if changed else commit)
    elif args[:1] == ["fetch"]:
        if args == ["fetch", "--no-tags", "origin", "+refs/heads/main:refs/remotes/origin/main"]:
            save(fetches=state.get("fetches", 0) + 1)
        elif len(args) == 4 and args[:3] == ["fetch", "--no-tags", "origin"] and args[3].startswith("+refs/tags/"):
            left, sep, right = args[3][1:].partition(":")
            assert sep == ":" and left == right and left.startswith("refs/tags/v"), args
            if case == "fetch-latest-tag-fails":
                sys.exit(1)
            fetched = sorted(set(state.get("fetched_tags", [])) | {left})
            save(fetched_tags=fetched)
        else:
            sys.exit(99)
    elif args == ["rev-parse", "--verify", "refs/remotes/origin/main"]:
        print("3" * 40 if case == "not-main" else commit)
    elif args == ["show", f"{'4' * 40}:app/Resources/runtime-manifest.json"]:
        if case.endswith("previous-manifest-unreadable"):
            sys.exit(128)
        text = Path("app/Resources/runtime-manifest.json").read_text()
        sys.stdout.write(text if case.endswith("same-components") else text + " ")
    elif args == ["show", f"{'4' * 40}:app/Resources/Info.plist"]:
        print(Path("app/Resources/Info.plist").read_text())
    elif args[:1] == ["show"] and len(args) == 2 and args[1].startswith("refs/tags/") and args[1].endswith(":app/Resources/Info.plist"):
        tag_ref = args[1].split(":", 1)[0]
        assert tag_ref in state.get("fetched_tags", []), (tag_ref, state)
        prev_build = "abc" if case == "prev-build-non-int" else "7"
        prev_plist = (
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
            '<plist version="1.0"><dict>\n'
            '<key>CFBundleIdentifier</key><string>com.cchouse.app</string>\n'
            '<key>CFBundleShortVersionString</key><string>0.1.6</string>\n'
            f'<key>CFBundleVersion</key><string>{prev_build}</string>\n'
            '</dict></plist>'
        )
        print(prev_plist)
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
            wrong = case.startswith("wrong-tag-after-push") and not state.get("read_pushed_tag")
            save(read_pushed_tag=True)
            print(f"{'4' * 40 if wrong or during_wait == 'promotion-wait-tag' else oid}\t{ref}")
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
    elif case.endswith("skip-script-tests") and args == ["cat-file", "-t", "refs/tags/v0.1.6"]:
        print("tag")
    elif case.endswith("skip-script-tests") and args == ["rev-parse", "--verify", "refs/tags/v0.1.6^{commit}"]:
        print("4" * 40)
    elif case.endswith("skip-script-tests") and args == ["merge-base", "--is-ancestor", "4" * 40, commit]:
        pass
    elif case.endswith("skip-script-tests") and args[:1] == ["diff"] and args[-3:] == ["4" * 40, commit, "--"]:
        sys.stdout.write(f":100644 100644 {'a' * 40} {'b' * 40} M\0app/Sources/cchouse/App.swift\0")
    else:
        sys.exit(99)
elif tool == "gh":
    if args[:2] == ["run", "list"]:
        assert args[2:14] == ["--repo", "github.com/nana-fox/cchouse", "--workflow", "ci.yml",
                              "--branch", "main", "--event", "push", "--commit", commit, "--limit", "1"]
        assert args[14:17] == ["--json", "databaseId,headSha,headBranch,event,status,conclusion", "--jq"]
        status = "in_progress" if case == "ci-pending" else "completed"
        failure = case == "ci-failure"
        # Return malformed fields despite correct request filters.
        sha = "3" * 40 if case == "ci-wrong-sha" else commit
        branch = "feature" if case == "ci-wrong-branch" else "main"
        event = "pull_request" if case == "ci-wrong-event" else "push"
        extra = " trailing" if case == "ci-extra-field" else ""
        print(f"12345 {sha} {branch} {event} {status} {'failure' if failure else 'success'}{extra}")
    elif args[:2] == ["api", "--hostname"]:
        assert args[2] == "github.com"
        if "--paginate" in args:
            if not state["remote"]:
                save(checked_release_rows=True)
            if state["draft"] or state["public"]:
                assert state["notes"].strip().splitlines()[-1].strip("<!--> ") in args[-1]
                owned = during_wait != "promotion-wait-marker"
                print(f'42\t{str(state["draft"]).lower()}\t{str(owned).lower()}')
        elif args[3] == "repos/nana-fox/cchouse/releases/latest":
            if case == "promotion-wait-read" and state.get("fault --method PATCH") and not state.get("lost_latest"):
                save(lost_latest=True)
                print("unexpected EOF", file=sys.stderr)
                sys.exit(1)
            promoted_tag = (case == "newer-latest" or (case == "latest-moved-before-promotion" and state["draft"])
                            or (case == "latest-moved-after-lost-promotion" and state.get("fault --method PATCH")))
            print(tag if case == "equal-latest" else
                  "v0.1.10" if promoted_tag or state.get("latest_during_notes") else "v0.1.6")
        elif args[3:] == ["repos/nana-fox/cchouse/releases/42", "--jq", ".body"]:
            body = state["notes"]
            if case == "latest-during-notes":
                save(latest_during_notes=True)
            print(body.replace("Release fixture", "Altered fixture") if case == "notes-readback" or during_wait == "promotion-wait-notes" else body)
        elif args[3:6] == ["--method", "DELETE", "repos/nana-fox/cchouse/releases/42"]:
            assert state["draft"] and not state["public"]
            if case in ("recovery-interrupt", "abort-interrupt") and not state.get("resume"):
                sys.exit(1)
            shutil.rmtree(state_path.parent / "uploaded")
            save(draft=False)
        elif args[3:5] == ["repos/nana-fox/cchouse/releases/42/assets", "--jq"]:
            for path in (state_path.parent / "uploaded").iterdir():
                if during_wait in ("promotion-wait-asset", "promotion-wait-read") and path.name == "SHA256SUMS":
                    continue
                if args[-1] == ".[].name":
                    print(path.name)
                else:
                    data = path.read_bytes() + (b" corruption" if case in (f"bad-asset-{path.name}", f"bad-asset-{path.name}-lost") else b"")
                    print(f"{path.name}\tsha256:{hashlib.sha256(data).hexdigest()}\tuploaded")
        elif args[3:6] == ["--method", "PATCH", "repos/nana-fox/cchouse/releases/42"]:
            latest = "false" if "-" in tag else "true"
            assert args[6:10] == ["-F", "draft=false", "-f", f"make_latest={latest}"] and state["draft"]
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
                kill_release()
                sys.exit(1)
            if case in ("upload-fails", "light-missing-tests") or (case in ("recovery-interrupt", "abort-interrupt") and not state.get("resume")):
                sys.exit(1)
        else:
            sys.exit(97)
elif tool == "hdiutil":
    if args[0] == "create":
        shutil.copytree(Path(args[args.index("-srcfolder") + 1]) / "cchouse.app", "staged.app", dirs_exist_ok=True, symlinks=True)
        Path(args[-1]).write_bytes(b"dmg")
        save(created_image=True, image=args[-1])
    elif args[0] == "attach":
        assert "-readonly" in args
        mount = Path(args[args.index("-mountpoint") + 1])
        assert mount.parent.name.startswith("cch-release-build.") and mount.parent.parent == Path("/tmp"), mount
        if state.get("attached"):
            print("hdiutil: attach failed - Resource busy", file=sys.stderr)
            sys.exit(1)
        shutil.copytree("staged.app", mount / "cchouse.app", symlinks=True)
        if case == "killed-while-mounted":
            save(attached=[args[1], str(mount)])
            kill_release()
    elif args == ["info", "-plist"]:
        images = [{"image-path": "/fixture/other.dmg", "system-entities": [{"dev-entry": "/dev/disk8", "mount-point": "/Volumes/other"}]}]
        if state.get("attached"):
            image, mount = state["attached"]
            images.append({"image-path": image, "system-entities": [{"dev-entry": "/dev/disk9"},
                                                                    {"dev-entry": "/dev/disk9s1", "mount-point": mount}]})
        sys.stdout.buffer.write(plistlib.dumps({"images": images}))
    elif args[0] == "detach":
        if case == "detach-busy-forever" or (case == "detach-busy-once" and not state.get("detach_tried")):
            save(detach_tried=state.get("detach_tried", 0) + 1)
            sys.exit(16)
        shutil.rmtree(Path(args[1]) / "cchouse.app")
        if case == "changed-before-acceptance":
            Path(state["image"]).chmod(0o600)
            with open(state["image"], "ab") as image:
                image.write(b" changed")
    else:
        assert args[0] == "verify"
elif tool == "codesign":
    if args[0] == "--force":
        assert "--deep" not in args, f"forbidden --deep signing: {args}"
        if args[-1].endswith(".dmg"):
            assert args[args.index("--identifier") + 1] == "com.cchouse.app"
            save(signed_image=True)
    elif args[0] == "-dv":
        is_release = os.environ.get("TEST_PUBLISH") == "1"
        if is_release:
            if case == "bad-nested-no-runtime" and args[-1].endswith("/Sparkle"):
                print("CodeDirectory v=20400 size=512 flags=0x0(none) hashes=10+2 location=embedded", file=sys.stderr)
            else:
                print("CodeDirectory v=20500 size=512 flags=0x10000(runtime) hashes=10+2 location=embedded", file=sys.stderr)
            if not (case == "bad-nested-timestamp" and args[-1].endswith("/Autoupdate")):
                print("Timestamp=13 Dec 2026 at 2:44:05 PM", file=sys.stderr)
            team = "WRONGTEAM1" if (case == "bad-nested-team" and args[-1].endswith("/Updater")) else "LTLULSL8A2"
            print(f"TeamIdentifier={team}", file=sys.stderr)
        else:
            print("CodeDirectory v=20400 size=512 flags=0x2(adhoc) hashes=10+2 location=embedded", file=sys.stderr)
            print("Signature=adhoc", file=sys.stderr)
            print("TeamIdentifier=not set", file=sys.stderr)
    for arg in args:
        if arg.startswith("-R="):
            assert all(item in arg for item in ('anchor apple generic', 'identifier "com.cchouse.app"',
                                                '1.2.840.113635.100.6.1.13', 'subject.OU] = "LTLULSL8A2"'))
            if case == "bad-chain":
                sys.exit(1)
elif tool == "xcrun":
    missing = "Error: No Keychain password item found for profile: fixture-notary"
    if args[:2] == ["notarytool", "history"]:
        assert args[2:] == ["--keychain-profile", "fixture-notary", "--output-format", "json"]
        if case == "preflight-locked":
            sys.exit(missing)
        if case == "preflight-offline":
            sys.exit("connection lost")
        print('{"history":[]}')
    elif args[:2] == ["notarytool", "submit"]:
        assert args[3:] == ["--keychain-profile", "fixture-notary", "--output-format", "json"]
        assert Path(args[2]).read_bytes() == b"dmg"
        if case.startswith("notary-locked"):
            sys.exit(missing + "\n\nRun 'notarytool store-credentials' to create another credential profile.")
        if case == "notary-lost":
            sys.exit("connection lost")
        identifier = "12345678-1234-1234-1234-123456789abc"
        if case == "notary-resubmit":
            identifier = "87654321-1234-1234-1234-123456789abc"
        print(json.dumps({"id": identifier}))
    elif args[:2] == ["notarytool", "info"]:
        status = "Accepted"
        if case.startswith("notary-timeout") or (case == "notary-resubmit" and args[2].startswith("12345678")):
            status = "In Progress"
        if case == "notary-reject":
            status = "Invalid"
        print(json.dumps({"id": args[2], "status": status}))
    elif args[:2] == ["stapler", "staple"]:
        if case == "notary-staple-fails":
            sys.exit(68)
        with open(args[2], "ab") as image:
            image.write(b" stapled")
    else:
        assert args[:2] == ["stapler", "validate"]
        if case in ("no-ticket", "resume-appcast"):
            sys.exit(65)
elif tool == "spctl":
    assert args[:5] == ["--assess", "--type", "open", "--context", "context:primary-signature"]
    if case == "gatekeeper-fails":
        sys.exit(1)
elif tool == "ditto":
    shutil.copytree(*args, symlinks=True)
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
if lost:
    print(lost[0], file=sys.stderr)
    sys.exit(lost[1])
'''

pool = ThreadPoolExecutor(min(4, os.cpu_count() or 2))
pending = []


@contextlib.contextmanager
def workers():
    try:
        yield
    finally:
        pool.shutdown(cancel_futures=True)


def later(label, check, *args, **kwargs):
    """Check an independent case on a worker thread. settle() waits for it."""
    pending.append((label, pool.submit(check, *args, **kwargs)))


def passed(message):
    """Print once every case queued before it has passed."""
    pending.append((message, None))


def settle():
    """Finish all queued cases. Cases with time limits or signals call this first, so they run alone."""
    for label, check in pending:
        if check is None:
            print(label)
            continue
        try:
            check.result()
        except BaseException:
            print(f"FAIL {label}", file=sys.stderr)
            raise
    pending.clear()


with tempfile.TemporaryDirectory() as temp, workers():
    root = Path(temp)
    for directory in ("tools", "scripts/tests", "app/Resources", "app/scripts", "guest-image/tests", "rust", "docs/releases"):
        (root / directory).mkdir(parents=True)
    for name_ in ("release.sh", "release-acceptance.py", "release-test-stage.sh", "run-shell-tests.py",
                  "dmg-package.sh", "release-network.py", "release-github.sh", "sparkle-tools.sh", "sparkle-appcast.py"):
        shutil.copy2(source / "scripts" / name_, root / "scripts")
    # Obtain the real pinned Sparkle 2.10.1 archive once for all test cases in this run.
    archive_path = "app/.cache/sparkle/2.10.1/Sparkle-2.10.1.tar.xz"
    sparkle_env = dict(os.environ, ROOT=str(root))
    if not sparkle_env.get("CCH_SPARKLE_ARCHIVE") and (source / archive_path).is_file():
        sparkle_env["CCH_SPARKLE_ARCHIVE"] = str(source / archive_path)
    sign_update_bin = Path(subprocess.check_output(
        ["bash", str(source / "scripts/sparkle-tools.sh")],
        env=sparkle_env,
        text=True,
        timeout=120,
    ).strip())
    sparkle_archive = Path(sparkle_env.get("CCH_SPARKLE_ARCHIVE") or root / archive_path).absolute()
    assert sparkle_archive.is_file() and sign_update_bin.is_file()

    def ed25519_keypair():
        p = (1 << 255) - 19
        d = (-121665 * pow(121666, p - 2, p)) % p
        by = (4 * pow(5, p - 2, p)) % p
        xx = (by * by - 1) * pow(d * by * by + 1, p - 2, p) % p
        bx = pow(xx, (p + 3) // 8, p)
        if (bx * bx - xx) % p != 0:
            bx = (bx * pow(2, (p - 1) // 4, p)) % p
        if bx % 2:
            bx = p - bx
        base = (bx % p, by % p, 1, (bx * by) % p)

        def add(p1, p2):
            x1, y1, z1, t1 = p1
            x2, y2, z2, t2 = p2
            a = (y1 - x1) * (y2 - x2) % p
            b = (y1 + x1) * (y2 + x2) % p
            c = 2 * d * t1 * t2 % p
            dd = 2 * z1 * z2 % p
            e, f, g, h = (b - a) % p, (dd - c) % p, (dd + c) % p, (b + a) % p
            return (e * f % p, g * h % p, f * g % p, e * h % p)

        seed = os.urandom(32)
        digest_bytes = bytearray(hashlib.sha512(seed).digest())
        digest_bytes[0] &= 248
        digest_bytes[31] &= 63
        digest_bytes[31] |= 64
        scalar = int.from_bytes(digest_bytes[:32], "little")
        res, cur = (0, 1, 1, 0), base
        while scalar > 0:
            if scalar & 1:
                res = add(res, cur)
            cur = add(cur, cur)
            scalar >>= 1
        zi = pow(res[2], p - 2, p)
        x, y = (res[0] * zi) % p, (res[1] * zi) % p
        pub = (y | ((x & 1) << 255)).to_bytes(32, "little")
        return base64.b64encode(seed).decode("ascii"), base64.b64encode(pub).decode("ascii")

    ed_seed_b64, ed_pub_b64 = ed25519_keypair()
    other_ed_seed_b64, other_ed_pub_b64 = ed25519_keypair()
    ed_key = root / "sparkle-ed.key"
    ed_key.write_text(ed_seed_b64 + "\n")
    ed_key.chmod(0o600)
    other_ed_key = root / "sparkle-other.key"
    other_ed_key.write_text(other_ed_seed_b64 + "\n")
    other_ed_key.chmod(0o600)
    wide_key = root / "sparkle-wide.key"
    wide_key.write_text(ed_seed_b64 + "\n")
    wide_key.chmod(0o644)
    sym_key = root / "sparkle-sym.key"
    sym_key.symlink_to(ed_key)
    bad_sparkle_archive = root / "bad-sparkle.tar.xz"
    bad_sparkle_archive.write_bytes(b"corrupted sparkle archive")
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
        "CFBundleIdentifier": "com.cchouse.app", "CFBundleShortVersionString": tag[1:], "CFBundleVersion": "8",
        "CCHGitCommit": commit, "CCHXrayVersion": "v1.2.3", "CCHXraySHA256": "a" * 64,
        "CCHGuestdCommit": commit, "CCHGuestBinChecksums": {"cch-guestd": hashlib.sha256(guest_fixture).hexdigest()},
    }
    (root / "app/Resources/Info.plist").write_bytes(plistlib.dumps(info))

    def script(name, contents):
        path = root / name
        path.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + contents + "\n")
        path.chmod(0o755)

    # python3 -I ignores the variable that points Apple's Python at its bytecode cache, so every call
    # would recompile the standard library.
    python = root / "tools/python3"
    python.write_text(f'#!/bin/bash\nexec "{sys.executable}" -X pycache_prefix="{root}/pycache" "$@"\n')
    python.chmod(0o755)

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
[ "$1 $2 $3 $4" = 'swift test --package-path app' ]
[ "$(umask)" = 0022 ]
export APFS_FIXTURE=1
exec "$@"
''')
    script("tools/swift", '''
[ "$CCH_NETHELPER" = "$CCH_GATEWAY_LIB_DIR/cch-nethelper" ] && [ -x "$CCH_NETHELPER" ]
[[ "$CCHOUSE_HOME" == /tmp/cch-release-build.*/test-home ]]
if [ "$1" = package ]; then
  [ "$4" = clean ]
  echo "cleaned-swift-products $3"
elif [ "$1" = build ]; then
  # Compilation finishes before the script tests start, so it cannot starve their time limits.
  [ "$2 $3" = '--build-tests --package-path' ]
  [ ! -e .shell-started ] || { echo 'script tests started during the Swift build' >&2; exit 1; }
  if [ "$4" = app ]; then [ "$(umask)" = 0022 ]; else [ "$(umask)" = 0077 ]; fi
  echo "built-tests $4"
else
  [ "$1" = test ]
  [[ " $* " == *' --skip-build '* ]] || { echo 'tests were not compiled first' >&2; exit 1; }
  if [ "$3" = app ]; then
    [ "$APFS_FIXTURE" = 1 ]
    ps -o nice= -p $$ | tr -d ' ' >.swift-nice
    case "$CASE" in
      light-shell-test-fails|tests-term)
        sleep 60 &
        echo "$!" >>"$TESTS_PID_FILE"
        wait
        ;;
      swift-test-fails)
        until [ -s "$TESTS_PID_FILE" ]; do sleep 0.05; done
        echo "app test failed" >&2
        exit 1
        ;;
    esac
    # The script tests run alongside the App tests, not after them.
    for _ in $(seq 100); do [ -e .shell-started ] && break; sleep 0.1; done
    [ -e .shell-started ] || { echo 'script tests did not start alongside the App tests' >&2; exit 1; }
    rm .shell-started
  fi
  if [ "$3" = cli ]; then [ "$(umask)" = 0077 ]; fi
  echo "reached-tests $3"
fi
''')
    script("tools/cargo", '''
if [ "$1" = clippy ] || [ "$1" = test ]; then
  [ -x "$CCH_NETHELPER" ]
  [ "$CCH_NETHELPER" = "$CCH_GATEWAY_LIB_DIR/cch-nethelper" ]
  [ -d "$CARGO_TARGET_DIR" ] && [ "$(stat -f %Lp "$CARGO_TARGET_DIR")" = 700 ] || exit 1
  [ "$CARGO_TARGET_DIR/release" != "$CCH_GATEWAY_LIB_DIR" ]
  common="--manifest-path rust/Cargo.toml --workspace --exclude cch-guestd --locked"
  if [ "$1" = clippy ]; then
    [ "$*" = "clippy $common --all-targets -- -D warnings" ]
    rm -f .shell-started
  else
    [ "$*" = "test $common --release" ]
    if [ "$CASE" = light-rust-test-fails ]; then echo "host test failed" >&2; exit 1; fi
  fi
  echo "checked-rust $1"
  exit 0
fi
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
    trap 'touch .host-terminated; exit 143' TERM
    echo "$$" >.host-pid
    sleep 10
    exit 0
  fi
  touch "$artifacts/libcch_gateway.a" "$artifacts/cch-nethelper"
  chmod +x "$artifacts/cch-nethelper"
  echo built-rust
else
  if [ "$CASE" = guest-rust-fails ] || [ "$CASE" = host-slow-guest-fail ]; then
    if [ "$CASE" = host-slow-guest-fail ]; then
      # A SIGTERM between bash forking and running sleep is lost, and the host would then live until SIGKILL.
      # The limit is this build's own: it outlives the release script if the outer time limit kills that.
      until [ -s .host-pid ] && pgrep -x -P "$(cat .host-pid)" sleep >/dev/null; do
        if [ "$SECONDS" -ge 20 ] || { [ -s .host-pid ] && ! kill -0 "$(cat .host-pid)" 2>/dev/null; }; then
          echo "guest never saw a live host build sleeping" >&2
          exit 1
        fi
        sleep 0.05
      done
      touch .guest-failed
    fi
    echo "guest-rust-build-failed" >&2
    exit 1
  fi
  [ "$CCH_GUESTD_BUILD" = "$EXPECTED_GUEST_BUILD" ]
  [[ "$CARGO_ENCODED_RUSTFLAGS" == *"-Clinker=rust-lld"* && "$CARGO_ENCODED_RUSTFLAGS" == *"=/src"* ]] || exit 1
  [[ "$*" == *"--package cch-guestd --bins"* ]] || exit 1
  for guest in cch-guestd cch-open-url; do install -m 0755 fixture-aarch64-elf "$artifacts/$guest"; done
  # A fixture build can finish in the same timestamp tick as the release marker.
  python3 -c 'import os, sys, time; fresh = time.time() + 2; [os.utime(path, (fresh, fresh)) for path in sys.argv[1:]]' \
    "$artifacts/cch-guestd" "$artifacts/cch-open-url"
fi
''')
    shell_tests = [str(p.relative_to(source)) for folder in ("guest-image/tests", "scripts/tests")
                   for p in (source / folder).glob("test-*.sh")]
    for test in shell_tests:
        # Any first script marks the start; waiting for one late in the queue would depend on the CPU load.
        script(test, ': >.shell-started\n[ "$(umask)" = 0077 ]\n[ "$CCH_HOSTILE" = 1 ]\necho "ran $0"')
    with (root / "scripts/tests/test-run-shell-tests.sh").open("a") as stub:
        stub.write("python3 -I -c 'import sys; assert sys.dont_write_bytecode'\n")
        stub.write("ps -o nice= -p $$ | tr -d ' ' >.shell-nice\n")
        stub.write('case "${CASE:-}" in swift-test-fails|tests-term) sleep 60 & echo "$!" >>"$TESTS_PID_FILE"; wait ;; '
                   'light-shell-test-fails) until [ -s "$TESTS_PID_FILE" ]; do sleep 0.05; done ;; esac\n')
        stub.write('if [ "${CASE:-}" = light-shell-test-fails ]; then echo "shell test failed" >&2; exit 7; fi\n')
    script("scripts/privacy-audit.sh", '''
if [ "${1:-}" = --text ]; then
  exec python3 -I "$TEST_PRIVACY_AUDIT" "$@"
fi
echo "ran-privacy-audit"
''')
    script("app/scripts/build-app.sh", r'''
echo reached-app-build
[ "$1" = --release ]
[ -z "$CCH_RELEASE_VERSION" ]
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
sparkle="$app/Frameworks/Sparkle.framework"
mkdir -p "$sparkle/Versions/B/Updater.app/Contents/MacOS"
ln -s B "$sparkle/Versions/Current"
ln -s Versions/Current/Sparkle "$sparkle/Sparkle"
python3 -I -c '
import sys
from pathlib import Path
magic = bytes.fromhex("cffaedfe") + b"\0" * 12
for p in sys.argv[1:]:
    Path(p).write_bytes(magic)
' "$app/MacOS/cchouse" "$app/Resources/bin/"{cch,cch-nethelper,xray} \
  "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Sparkle" \
  "$sparkle/Versions/B/Updater.app/Contents/MacOS/Updater"
if [ "$CASE" = stale-commit ]; then
  /usr/libexec/PlistBuddy -c 'Set :CCHGitCommit 1111111' "$app/Info.plist"
fi
if [ "$CASE" = wrong-bundle ]; then
  /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.other.app' "$app/Info.plist"
fi
''')
    script("scripts/release-smoke.sh", '''
echo "$*" >>"$STATE.smoke-args"
[ "$1" = --mode ] && [ "$2" = "$EXPECTED_SMOKE_MODE" ]
if [ "$2" = full ]; then
  [ "$3" = --component-cache ] && [ "$4" = "$HOME/Library/Caches/cchouse-gate/smoke-components" ]
  shift 2
  if [ "$3" = --cached-components ]; then shift; fi
fi
[ "$3" = --dmg ] && [ -f "$4" ] && [ "$5" = --receipt ]
echo run >>"$STATE.smokes"
case "$CASE" in
  smoke-fails|light-smoke-fails) exit 1 ;;
  smoke-download-down) exit 75 ;;
  smoke-download-once) [ "$(wc -l <"$STATE.smokes")" -gt 1 ] || exit 75 ;;
esac
if [ "$CASE" = light-duplicate ]; then
  printf '{"app_commit":"synthetic private data",%s\n' "${MOCK_SMOKE_RECEIPT:1}" >"$6"
else
  printf '%s\n' "$MOCK_SMOKE_RECEIPT" >"$6"
fi
echo "PASS packaged runtime smoke"
''')
    # Whole-second retry delays pass at once in the cases that ask for it; polling intervals stay real.
    script("tools/sleep", r'''
if [[ "${CASE:-}" == promotion-wait-* && "$1" = 5 ]]; then
    # The read case changes the remote only during the second wait, inside the Latest check.
    if [[ "$CASE" != promotion-wait-read ]] || grep -q lost_latest "$STATE"; then touch "$STATE.wait"; fi
fi
case "${SKIP_SLEEP:-}:$1" in 1:[0-9]|1:[0-9][0-9]) exit 0 ;; esac
exec /bin/sleep "$@"
''')
    script("scripts/m1-gate.sh", r'''
exec python3 -I - "$(cd "$(dirname "$0")" && pwd)/m1-gate-stub-config.json" "$@" <<'STUB_PY'
import hashlib, json, os, signal, subprocess, sys, time
from pathlib import Path

cfg = json.loads(Path(sys.argv[1]).read_text())
args = sys.argv[2:]
dmg_path = os.environ.get("CCH_GATE_DMG", "")
dmg_sha = hashlib.sha256(Path(dmg_path).read_bytes()).hexdigest() if dmg_path and Path(dmg_path).is_file() else ""
trace = {
    "argv": args,
    "env": dict(os.environ),
    "dmg_path": dmg_path,
    "dmg_sha256": dmg_sha,
    "pid": os.getpid(),
    "pgid": os.getpgrp(),
}
if cfg.get("trace"):
    trace_path = Path(cfg["trace"])
    existing = json.loads(trace_path.read_text()) if trace_path.exists() else []
    existing.append(trace)
    trace_path.write_text(json.dumps(existing))

mode = cfg["mode"]
if mode == "fail":
    print("stub-l2: running checks")
    print("stub-l2: diagnostic failure tail", file=sys.stderr)
    sys.exit(int(cfg.get("exit_code", 3)))
elif mode == "hang":
    print("stub-l2: hanging intentionally", flush=True)
    child = subprocess.Popen(["sleep", "60"])
    Path(cfg["pids"]).write_text(f"{os.getpid()}\n{child.pid}\n")
    Path(cfg["ready"]).write_text("ready\n")
    child.wait()
    sys.exit(0)
elif mode == "hang_trap":
    marker = Path(cfg["marker"])
    marker.write_text("active\n")
    detached = subprocess.Popen(
        ["python3", "-I", "-c", "import os, time; os.setpgid(0, 0); time.sleep(60)"],
    )
    pg_deadline = time.monotonic() + 5.0
    while time.monotonic() < pg_deadline:
        try:
            if os.getpgid(detached.pid) == detached.pid:
                break
        except ProcessLookupError:
            break
        time.sleep(0.02)
    assert os.getpgid(detached.pid) == detached.pid

    def handle_term(_signum, _frame):
        time.sleep(float(cfg.get("grace_sleep", 12)))
        try:
            os.killpg(detached.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            detached.wait(timeout=3)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(detached.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            detached.wait()
        marker.unlink(missing_ok=True)
        sys.exit(143)

    signal.signal(signal.SIGTERM, handle_term)
    Path(cfg["pids"]).write_text(f"{os.getpid()}\n{detached.pid}\n")
    Path(cfg["ready"]).write_text("ready\n")
    while True:
        time.sleep(0.2)
elif mode == "pass":
    print("stub-l2: running checks")
    report_dir = Path(os.environ["CCH_GATE_REPORT_DIR"])
    disk_sha = cfg["disk_sha"]
    report = (
        f"# M1 gate report stub\n- levels: L2\n- 候选 App 提交：{cfg['commit']}\n"
        f"- 公共盘 SHA-256：{disk_sha}\n- 结果：**PASS**\n"
    )
    report_path = report_dir / "m1-result.md"
    report_path.write_text(report)
    report_path.chmod(0o600)
    data = {
        "dmg_sha256": dmg_sha,
        "app_commit": cfg["commit"],
        "levels": "L2",
        "verdict": "PASS",
        "passes": 31,
        "fails": 0,
        "blocked": 0,
        "report_sha256": hashlib.sha256(report.encode()).hexdigest(),
        "disk_id": cfg["disk_id"],
        "guestd_commit": cfg["commit"],
        "base_version": cfg["base_version"],
        "base_disk_sha256": disk_sha,
    }
    tmp_path = report_dir / "result.tmp"
    tmp_path.write_text(json.dumps(data))
    tmp_path.chmod(0o600)
    tmp_path.rename(report_dir / "m1-result.json")
    print("m1-gate: PASS")
    sys.exit(0)
else:
    sys.exit(99)
STUB_PY
''')

    def checkout(area):
        """Give a case its own copy of the fixture checkout, so cases can run side by side."""
        tree = area / "tree"
        tree.mkdir()
        for item in ("LICENSE", "THIRD_PARTY_NOTICES.md", "app", "docs", "fixture-aarch64-elf", "guest-image", "rust", "scripts", "toolchain"):
            if (root / item).is_dir():
                shutil.copytree(root / item, tree / item, symlinks=True)
            else:
                shutil.copy2(root / item, tree)
        return tree

    def run(case, publish=False, evidence=True, m1_evidence=None, wait_for_m1=None, version_tag=tag,
            recovery_mode=None, extra_flags=(), receipt_mode=None, auto_writer=True,
            evidence_timeout=None, recovery_flags=(), **overrides):
        light = case.startswith("light-")
        # Light publication needs no M1 options; heavy publication passes both by default.
        m1_evidence = (not light) if m1_evidence is None else m1_evidence
        wait_for_m1 = (not light) if wait_for_m1 is None else wait_for_m1
        smoke_mode = "full" if not light or "--with-smoke" in extra_flags else "layout-only"
        area = root / case
        area.mkdir()
        tree = checkout(area)
        if case.startswith("notary-timeout"):
            # Keep the real retry loop, without half an hour of backoff in the fixture.
            network = tree / "scripts/release-network.py"
            network.write_text(network.read_text().replace("import time\n", "import time\ntime.sleep = lambda _: None\n"))
        state = area / "state.json"
        state.write_text(json.dumps(dict(local=case == "local", remote=case == "remote", draft=False, public=False)))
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
        receipt_mode = receipt_mode or smoke_mode
        scenarios = dict(layout_2_refusal="pass")
        if receipt_mode == "full":
            scenarios["fresh_install"] = "pass"
        smoke = dict(dmg_sha256=digest if publish else hashlib.sha256(b"dmg").hexdigest(), app_commit=commit, runtime=pin,
                     kind="packaged-runtime-smoke", mode=receipt_mode, scenarios=scenarios)
        if receipt_mode == "full":
            smoke["components"] = "cache" if "claims-cache" in case or case.endswith("same-components") else "download"
        if evidence:
            proof.mkdir(mode=0o700)
        report = data = None
        if evidence and not light:
            evidence_commit = "3" * 40 if case == "wrong-evidence-commit" else commit
            evidence_digest = "c" * 64 if case == "wrong-digest" else digest
            verdict = {"blocked-result": "BLOCKED", "failed-result": "FAIL"}.get(case, "PASS")
            evidence_base = "d" * 64 if case == "wrong-evidence-base" else runtime["disk_id"]
            base_version = runtime["manifest_version"]
            disk_sha = "e" * 64
            report = (f"# M1 gate report fixture\n- levels: L2\n- 候选 App 提交：{evidence_commit}\n"
                      f"- 公共盘 SHA-256：{disk_sha}\n- 结果：**{verdict}**\n")
            data = dict(dmg_sha256=evidence_digest, app_commit=evidence_commit, levels="L2", verdict=verdict,
                        passes=31, fails=int(verdict == "FAIL"), blocked=int(verdict == "BLOCKED"),
                        report_sha256=hashlib.sha256(report.encode()).hexdigest(),
                        disk_id=evidence_base, guestd_commit=commit, base_version=base_version, base_disk_sha256=disk_sha)
            if case == "incomplete-evidence":
                del data["verdict"]
            if case == "tampered-report":
                report += "changed\n"
            if case == "wrong-disk-sha":
                data["base_disk_sha256"] = "a" * 64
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
        source_version = "0.1.6" if case == "light-stale-version" else version_tag[1:]
        source_build = {
            "build-equal": "7",
            "build-regressed": "6",
            "build-non-int": "8.1",
            "build-zero": "0",
            "dry-run-with-sparkle-ok": "9",
        }.get(case, "8")
        plist_data = dict(info, CFBundleShortVersionString=source_version, CFBundleVersion=source_build)
        if case == "wrong-bundle-pub-key":
            plist_data["SUPublicEDKey"] = other_ed_pub_b64
        elif case == "missing-bundle-pub-key":
            plist_data.pop("SUPublicEDKey", None)
        elif case == "empty-bundle-pub-key":
            plist_data["SUPublicEDKey"] = ""
        elif publish or case in ("dry-run-with-sparkle", "dry-run-with-sparkle-ok"):
            plist_data["SUPublicEDKey"] = ed_pub_b64
        (tree / "app/Resources/Info.plist").write_bytes(plistlib.dumps(plist_data))
        env = dict(os.environ, PATH=f"{root}/tools:{os.environ['PATH']}", CASE=case, FINAL_OUT=str(output),
                   CODESIGN_IDENTITY="Developer ID Application: Fixture", NOTARY_PROFILE="fixture-notary",
                   CCH_SPARKLE_ARCHIVE=str(sparkle_archive),
                   STATE=str(state), EVENTS=str(events), TEST_TAG=version_tag, TEST_PUBLISH="1" if publish else "0",
                   TEST_PRIVACY_AUDIT=str(source / "scripts/privacy-audit.py"), MOCK_SMOKE_RECEIPT=json.dumps(smoke),
                   EXPECTED_SMOKE_MODE=smoke_mode, EXPECTED_GUEST_BUILD=commit)
        if publish:
            env["SPARKLE_ED_KEY_FILE"] = str(ed_key)
        else:
            env.pop("SPARKLE_ED_KEY_FILE", None)
        env.pop("CCH_ALLOW_ADHOC", None)
        env.pop("CCH_RELEASE_VERSION", None)
        env.pop("CCH_HOSTILE", None)
        env.update(overrides)
        flags = ["--publish"] if publish else (["--dry-run"] if case in ("explicit", "light-dry-run", "dry-run-with-sparkle", "dry-run-with-sparkle-ok") else [])
        if publish and m1_evidence:
            flags += ["--m1-evidence", proof]
        if (publish and case != "missing-notes") or case in ("dry-run-with-sparkle", "dry-run-with-sparkle-ok"):
            flags += ["--notes-file", notes]
        command = ["bash", tree / "scripts/release.sh", version_tag, "--out", output, *flags, *extra_flags]
        if publish and wait_for_m1:
            timeout_arg = evidence_timeout if evidence_timeout is not None else ("8" if case == "late-evidence" else "1")
            command += ["--wait-for-m1", "--evidence-timeout", str(timeout_arg)]
        stop = threading.Event()

        def write_evidence():
            while not stop.is_set():
                rounds = [path for path in proof.glob("cch-proof.*") if path.is_dir()]
                if not rounds:
                    stop.wait(0.02)
                    continue
                if case in ("missing-l2", "resume-evidence", "resume-wrong-tests", "resume-legacy"):
                    return
                if case == "late-evidence" and stop.wait(0.5):
                    return
                save_evidence(rounds[0])
                return

        def save_evidence(round_dir):
            if case != "missing-report":
                report_path = round_dir / "m1-result.md"
                report_path.write_text(report)
                report_path.chmod(0o644 if case == "public-report" else 0o600)
            temporary = round_dir / "result.tmp"
            temporary.write_text(json.dumps(data))
            temporary.chmod(0o644 if case == "public-l2" else 0o600)
            temporary.rename(round_dir / "m1-result.json")

        writer = None
        if publish and report is not None and auto_writer:
            writer = threading.Thread(target=write_evidence, daemon=True)
            writer.start()
        # Only a hang guard: a whole dry run took 24s under full CPU load, and the limits below must fire first.
        result = subprocess.run(command, stdin=subprocess.DEVNULL, env=env,
                                text=True, capture_output=True, timeout=70)
        stop.set()
        if writer:
            writer.join()
        if recovery_mode:
            assert result.returncode != 0 and (output / name).read_bytes() == b"dmg stapled", result
            prior_events = events.read_text().splitlines()
            before = json.loads(state.read_text())
            if case in ("resume-wrong-tests", "resume-legacy"):
                round_dir, = proof.glob("cch-proof.*")
                save_evidence(round_dir)
            checkpoint = output / "release-state"
            tests = output / "release-tests.json"
            if case == "resume-evidence":
                # A later release tool may append fields and reattach the L2 directory while we wait.
                checkpoint.write_text(checkpoint.read_text() + "future-field=value\n")
                round_dir, = proof.glob("cch-proof.*")
                round_dir.rmdir()
                stop.clear()

                def reattach():
                    while not stop.wait(0.05):
                        if any("START acceptance" in log.read_text() for log in area.glob("output.release.*")):
                            round_dir.mkdir(mode=0o700)
                            save_evidence(round_dir)
                            return

                writer = threading.Thread(target=reattach, daemon=True)
                writer.start()
            if case in ("resume-legacy", "abort-interrupt"):
                checkpoint.write_text("\n".join(checkpoint.read_text().splitlines()[:10]) + "\n")
                tests.unlink()
            if case == "light-missing-tests":
                tests.unlink()
            if case == "resume-wrong-tests":
                tests.write_text(json.dumps(dict(json.loads(tests.read_bytes()), dmg_sha256="0" * 64)))
                lines = checkpoint.read_text().splitlines()
                lines[10] = hashlib.sha256(tests.read_bytes()).hexdigest()
                checkpoint.write_text("\n".join(lines) + "\n")
            if case in ("recovery-interrupt", "recovery-kill", "abort-interrupt"):
                assert before["draft"] and before["local"] and before["remote"], before
            state.write_text(json.dumps(dict(before, resume=True)))
            result = subprocess.run(["bash", tree / "scripts/release.sh", version_tag, recovery_mode, "--out", output,
                                     "--run-tests", "--evidence-timeout", "5", *recovery_flags], stdin=subprocess.DEVNULL, env=env,
                                    text=True, capture_output=True, timeout=30)
            if case == "resume-evidence":
                stop.set()
                writer.join()
                assert "Waiting for heavy evidence" in result.stderr, result
            assert "reached-tests" not in result.stdout, result
            recovery_events = [json.loads(line) for line in events.read_text().splitlines()[len(prior_events):]]
            assert not any(e[:3] == ["xcrun", "notarytool", "submit"] for e in recovery_events), recovery_events
            assert not any(e[:2] == ["hdiutil", "create"] for e in recovery_events), recovery_events
            if case in ("light-missing-tests", "resume-wrong-tests", "resume-legacy"):
                assert result.returncode != 0 and "release-tests" in result.stderr, (case, result)
                assert not git_mutations(recovery_events), recovery_events
                assert not any(e[0] == "gh" for e in recovery_events), recovery_events
            else:
                assert result.returncode == 0, (case, result)
        activity = [json.loads(line) for line in events.read_text().splitlines()]
        # Single-maintainer publishing: no cross-host lock ref, no asset download readback.
        assert not any("refs/notes" in " ".join(e) for e in activity), activity
        assert not any(e[:3] == ["gh", "release", "download"] for e in activity), activity
        return result, output, activity, json.loads(state.read_text())

    def git_mutations(events):
        return [event for event in events if event[:2] in [["git", "tag"], ["git", "push"], ["git", "update-ref"]]]

    script_tests = ["scripts/tests/test-install-sh.sh", "scripts/tests/test-release.sh"]

    def assert_local_tests(result, output, tier, mode, skipped=None):
        lines = result.stdout.splitlines()
        start = lines.index("reached-app-build")
        ran = [test for test in shell_tests if not skipped or test not in script_tests]
        for step in ("checked-rust clippy", "checked-rust test", "built-tests app", "built-tests cli",
                     "reached-tests app", "reached-tests cli", *(f"ran {test}" for test in ran)):
            assert lines.count(step) == 1 and lines.index(step) < start, (step, lines)
        assert all(f"ran {test}" not in lines for test in shell_tests if test not in ran), lines
        # Script tests yield the CPU to the time-limited App and CLI tests.
        tree = output.parent / "tree"
        swift_nice = int((tree / ".swift-nice").read_text())
        assert int((tree / ".shell-nice").read_text()) >= min(20, swift_nice + 10), swift_nice
        cli_idx = lines.index("reached-tests cli")
        last_shell_idx = max(lines.index(f"ran {test}") for test in ran)
        stage_audits = [i for i, line in enumerate(lines) if line == "ran-privacy-audit" and cli_idx < i < start]
        assert len(stage_audits) == 1 and last_shell_idx < stage_audits[0] < start, (stage_audits, last_shell_idx, start, lines)
        for package in ("app", "cli"):
            assert lines.count(f"cleaned-swift-products {package}") == int(mode == "clean"), result
        record = json.loads((output / "release-acceptance.json").read_bytes())
        receipt = output / "release-tests.json"
        assert receipt.stat().st_mode & 0o777 == 0o600
        expected = dict(result="pass", app_commit=commit, dmg_sha256=record["dmg_sha256"], tier=tier, swift_mode=mode)
        if skipped:
            expected["skipped"] = skipped
        assert record["local_tests"] == json.loads(receipt.read_bytes()) == expected
        if record["result"] == "accepted":
            assert (output / "release-state").read_text().splitlines()[10] == hashlib.sha256(receipt.read_bytes()).hexdigest()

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
        print(f"PASS phase guard {case}\n", end="")

    specific_guard = os.environ.get("TEST_RELEASE_GUARD")
    if specific_guard:
        assert_guard(specific_guard)
        sys.exit(0)

    ci_field_cases = ("ci-wrong-sha", "ci-wrong-branch", "ci-wrong-event", "ci-extra-field")

    def assert_ci_field(case):
        result, output, events, state = run(case, publish=True)
        assert result.returncode != 0 and "no matching ci.yml push run" in result.stderr, (case, result)
        assert state["fetches"] == 1 and not git_mutations(events) and not output.exists(), events
        print(f"PASS CI field guard {case}\n", end="")

    specific_ci_field = os.environ.get("TEST_RELEASE_CI_FIELD")
    if specific_ci_field:
        assert specific_ci_field in ci_field_cases
        assert_ci_field(specific_ci_field)
        sys.exit(0)

    review = os.environ.get("TEST_RELEASE_REVIEW")
    if review == "resume-evidence":
        assert run("resume-evidence", publish=True, recovery_mode="--resume")[3]["public"]
        print("PASS resume waits for the original L2 directory to return")
        sys.exit(0)
    if review == "recovery-kill":
        _, output, _, state = run("recovery-kill", publish=True, recovery_mode="--resume")
        assert state["public"] and (output / name).read_bytes() == b"dmg stapled"
        print("PASS SIGKILL after draft creation leaves the same image resumable")
        sys.exit(0)
    if review == "latest":
        result, _, events, state = run("latest-during-notes", publish=True)
        assert result.returncode != 0 and not state["public"], result
        assert not any("PATCH" in event for event in events), events
        print("PASS later Latest published during draft verification is never replaced")
        sys.exit(0)
    if review == "private":
        result, output, events, state = run("success", publish=True)
        assert result.returncode == 0 and state["public"], result
        assert set(p.name for p in (output.parent / "uploaded").iterdir()) == {name, "SHA256SUMS"}
        print("PASS uploaded draft contains only DMG and checksum")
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
        assert "reached-tests app" in result.stdout, result
        record = json.loads((output / "release-acceptance.json").read_text())
        assert record["real_mac"] == dict(fresh_install="not-covered", layout_2_refusal="pass", m1_l2="not-covered")
        assert record["release_smoke"]["mode"] == "layout-only"
        print("PASS light receipt states layout-only refusal scope")
        sys.exit(0)

    def check_dry_run(case):
        result, output, events, state = run(case)
        assert result.returncode == 0, result
        assert "built-rust" in result.stdout and "reached-tests" in result.stdout
        assert not git_mutations(events) and all(e[0] not in ("gh", "xcrun", "spctl") for e in events), events
        dry_signs = [e for e in events if e[:2] == ["codesign", "--force"]]
        assert len(dry_signs) == 8 and all("--options" not in e and "runtime" not in e for e in dry_signs), dry_signs
        assert not any(state[k] for k in ("local", "remote", "draft", "public")), state
        dev = name.replace(".dmg", "-dev.dmg")
        assert (output / dev).read_bytes() == b"dmg"
        assert not (output / "appcast.xml").exists()
        record = json.loads((output / "release-acceptance.json").read_text())
        assert record["result"] == "dry-run" and record["signing_team"] is None
        light = case == "light-dry-run"
        assert_local_tests(result, output, "light" if light else "heavy", "incremental" if light else "clean")
        assert record["real_mac"]["m1_l2"] == ("not-covered" if light else "pending")
        assert record["release_smoke"]["mode"] == ("layout-only" if light else "full")
        assert record["real_mac"]["fresh_install"] == ("not-covered" if light else "pass")
    for case in ("default", "explicit", "light-dry-run"):
        later(case, check_dry_run, case)
    passed("PASS default and explicit dry-run avoid remote writes and notarization; smoke mode follows the tier")

    def check_preflight(case, message, kwargs):
        result, output, events, _ = run(case, publish=True, **kwargs)
        assert result.returncode != 0 and message in result.stderr, (case, result)
        assert not output.exists() and not git_mutations(events) and "built-rust" not in result.stdout, result

    for case, message, kwargs in [
        ("local", "local tag already exists", {}),
        ("remote", "remote tag already exists", {}),
        ("unavailable", "unable to check remote tags", {}),
        ("wrong-origin", "origin must point", {}),
        ("adhoc", "CCH_ALLOW_ADHOC is forbidden", {"CCH_ALLOW_ADHOC": "1"}),
        ("no-identity", "must select a Developer ID", {"CODESIGN_IDENTITY": "-"}),
        ("no-profile", "NOTARY_PROFILE is required", {"NOTARY_PROFILE": ""}),
        ("preflight-locked", "notary preflight failed", {}),
        ("preflight-offline", "notary preflight failed", {}),
        ("missing-sparkle-key", "SPARKLE_ED_KEY_FILE is required for --publish", {"SPARKLE_ED_KEY_FILE": ""}),
        ("wide-sparkle-key", "SPARKLE_ED_KEY_FILE must have mode 0600", {"SPARKLE_ED_KEY_FILE": str(wide_key)}),
        ("symlink-sparkle-key", "SPARKLE_ED_KEY_FILE must be an existing regular file", {"SPARKLE_ED_KEY_FILE": str(sym_key)}),
        ("fetch-latest-tag-fails", "unable to fetch current Latest tag", {}),
        ("absent-proof", "--m1-evidence requires a private directory", {"evidence": False}),
        ("heavy-no-proof", "heavy --publish requires a private M1 evidence directory", {"m1_evidence": False}),
        ("no-wait", "heavy --publish requires --wait-for-m1", {"wait_for_m1": False}),
        ("not-main", "candidate must equal origin/main", {}),
        ("ci-failure", "CI conclusion is not success", {}),
        ("ci-pending", "CI run has not completed", {}),
        ("newer-latest", "must be strictly newer than current Latest", {}),
        ("equal-latest", "must be strictly newer than current Latest", {}),
        ("build-equal", "must be strictly greater than current Latest", {}),
        ("build-regressed", "must be strictly greater than current Latest", {}),
        ("build-non-int", "CFBundleVersion must be a positive integer", {}),
        ("build-zero", "CFBundleVersion must be a positive integer", {}),
        ("prev-build-non-int", "CFBundleVersion must be a positive integer", {}),
        ("missing-notes", "requires --notes-file", {}),
        ("empty-notes", "must be a non-empty text file", {}),
        ("private-notes", "release notes privacy audit failed", {}),
        ("light-stale-version", "Info.plist version must be 0.1.7", {}),
    ]:
        later(case, check_preflight, case, message, kwargs)
    passed("PASS publish preflight refuses wrong main, CI, versions, missing heavy proof options and signing configuration")
    failed, _, events, _ = run("light-rust-test-fails", publish=True)
    assert failed.returncode != 0 and "host test failed" in failed.stderr, failed
    assert "reached-app-build" not in failed.stdout and not git_mutations(events)
    def gone(pids):
        for pid in pids:
            for _ in range(40):
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    break
                time.sleep(0.05)
            else:
                return False
        return True

    settle()
    # Either side failing stops the other at once; the other side here would sleep for 60 seconds.
    for case, message in (("light-shell-test-fails", "FAILED: scripts/tests/test-run-shell-tests.sh (exit 7,"),
                          ("swift-test-fails", "app test failed")):
        pid_file = root / f"{case}.pids"
        t0 = time.monotonic()
        failed_side, _, events, state = run(case, publish=True, TESTS_PID_FILE=str(pid_file))
        assert failed_side.returncode != 0 and time.monotonic() - t0 < 45, (case, failed_side)
        assert message in failed_side.stdout + failed_side.stderr, (case, failed_side)
        if case == "light-shell-test-fails":
            assert "shell test failed" in failed_side.stdout, failed_side
        assert "reached-app-build" not in failed_side.stdout and not git_mutations(events), (case, failed_side, events)
        assert not any(state[k] for k in ("local", "remote", "draft", "public")), state
        side_pids = [int(line) for line in pid_file.read_text().split()]
        assert side_pids and gone(side_pids), (case, side_pids)
        fail_lines = failed_side.stdout.splitlines()
        assert "ran-privacy-audit" not in fail_lines[fail_lines.index("checked-rust test") + 1:], fail_lines
    print("PASS a failing script or App test stops the other side at once and nothing is published")

    # SIGTERM while both sides run reaps every test process and publishes nothing.
    term_pids = root / "tests-term.pids"
    (root / "app/Resources/Info.plist").write_bytes(plistlib.dumps(dict(info, CFBundleShortVersionString=tag[1:])))
    tests_term_out = root / "tests-term-out"
    tests_term_env = dict(os.environ, PATH=f"{root}/tools:{os.environ['PATH']}", CASE="tests-term", FINAL_OUT=str(tests_term_out),
                          STATE=str(root / "tests-term-state.json"), EVENTS=str(root / "tests-term-events.jsonl"),
                          TEST_TAG=tag, TEST_PRIVACY_AUDIT=str(source / "scripts/privacy-audit.py"),
                          EXPECTED_GUEST_BUILD=commit, TESTS_PID_FILE=str(term_pids))
    (root / "tests-term-state.json").write_text(json.dumps(dict(local=False, remote=False, draft=False, public=False, fetches=0)))
    (root / "tests-term-events.jsonl").write_text("")
    tests_term = subprocess.Popen(["bash", root / "scripts/release.sh", tag, "--dry-run", "--out", tests_term_out],
                                  stdin=subprocess.DEVNULL, env=tests_term_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline and not (term_pids.exists() and len(term_pids.read_text().split()) >= 2):
        time.sleep(0.05)
    side_pids = [int(line) for line in term_pids.read_text().split()]
    assert len(side_pids) == 2, side_pids
    t_kill = time.monotonic()
    tests_term.terminate()
    term_stdout, _ = tests_term.communicate(timeout=30)
    assert tests_term.returncode != 0 and time.monotonic() - t_kill < 10, (tests_term.returncode, time.monotonic() - t_kill)
    assert gone(side_pids) and not tests_term_out.exists() and "reached-app-build" not in term_stdout, side_pids
    print("PASS SIGTERM during the parallel tests reaps both sides and leaves no candidate")
    for missing_dir in ("guest-image/tests", "scripts/tests"):
        stage_root = root / f"empty-{missing_dir.replace('/', '-')}"
        for sub in ("scripts/tests", "guest-image/tests", "app", "cli"):
            (stage_root / sub).mkdir(parents=True)
        for name_ in ("release-test-stage.sh", "run-shell-tests.py", "with-case-sensitive-apfs.sh", "privacy-audit.sh"):
            shutil.copy2(root / "scripts" / name_, stage_root / "scripts")
        other_dir = "scripts/tests" if missing_dir == "guest-image/tests" else "guest-image/tests"
        stub_file = stage_root / other_dir / "test-only.sh"
        stub_file.write_text("#!/usr/bin/env bash\necho ok\n")
        stub_file.chmod(0o755)
        stage_lib = stage_root / "lib"
        stage_lib.mkdir()
        stage_helper = stage_lib / "cch-nethelper"
        stage_helper.write_text("#!/usr/bin/env bash\nexit 0\n")
        stage_helper.chmod(0o755)
        stage_home = Path(tempfile.mkdtemp(prefix="cch-release-build.", dir="/tmp")) / "test-home"
        stage_home.mkdir(mode=0o700)
        try:
            stage_env = dict(os.environ, PATH=f"{root}/tools:{os.environ['PATH']}", CASE="empty-shell-dir",
                             CCH_GATEWAY_LIB_DIR=str(stage_lib), CCHOUSE_HOME=str(stage_home))
            stage_env.pop("CCH_HOSTILE", None)
            stage_res = subprocess.run(["bash", stage_root / "scripts/release-test-stage.sh", "--incremental"],
                                       stdin=subprocess.DEVNULL, env=stage_env, text=True, capture_output=True, timeout=15)
        finally:
            shutil.rmtree(stage_home.parent, ignore_errors=True)
        assert stage_res.returncode != 0 and f"no shell tests found in {missing_dir}" in stage_res.stderr, (missing_dir, stage_res)
        assert "ran-privacy-audit" not in stage_res.stdout, stage_res

    # The script tests' temporary files live under the stage's own short directory. It is removed and the
    # exit status kept even when nobody reads the replayed log any more.
    (stage_root / "scripts/tests/test-fails.sh").write_text(
        '#!/usr/bin/env bash\nprintf "%s\\n" "$TMPDIR" >tmpdir.tmp\ntouch "$TMPDIR/left-behind"\nmv tmpdir.tmp shell-tmpdir\n'
        'until [ -e reader-closed ]; do sleep 0.05; done\nhead -c 200000 /dev/zero | tr "\\0" x\nexit 5\n')
    stage_home.mkdir(mode=0o700, parents=True)
    stage_proc = subprocess.Popen(["bash", stage_root / "scripts/release-test-stage.sh", "--incremental"], stdin=subprocess.DEVNULL,
                                  env=dict(stage_env, CASE="closed-stdout"), text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        for line in stage_proc.stdout:
            if line == "built-tests cli\n":
                break
        stage_proc.stdout.close()
        (stage_root / "reader-closed").touch()
        stage_proc.stderr.read()
        assert stage_proc.wait(timeout=60) == 1, stage_proc.returncode
    finally:
        if stage_proc.poll() is None:
            stage_proc.terminate()
            stage_proc.wait(timeout=60)
        shutil.rmtree(stage_home.parent, ignore_errors=True)
    shell_tmp = Path((stage_root / "shell-tmpdir").read_text().strip())
    assert shell_tmp.parent.name.startswith("cch-release-tests.") and shell_tmp.parent.parent == Path("/tmp"), shell_tmp
    # Unix socket paths allow 103 bytes; stay below the default macOS per-user TMPDIR.
    assert len(str(shell_tmp)) <= 40 and not shell_tmp.parent.exists(), shell_tmp
    print("PASS the stage keeps script-test temporary files short and removes them when its output is closed")

    evidence_refusals = {
        "blocked-result": "M1 L2 must be PASS",
        "failed-result": "M1 L2 must be PASS",
        "wrong-evidence-commit": "M1 result does not match",
        "wrong-digest": "M1 result does not match",
        "wrong-evidence-base": "M1 runtime disk ID, version or guestd commit does not match",
        "missing-l2": "missing regular evidence file: m1-result.json",
        "public-l2": "M1 result must have mode 0600",
        "missing-report": "missing regular evidence file: m1-result.md",
        "public-report": "M1 report must have mode 0600",
        "tampered-report": "report_sha256",
        "wrong-disk-sha": "base_disk_sha256",
        "incomplete-evidence": "M1 L2 must be PASS",
        "heavy-layout-only-smoke": "heavy release requires a full smoke",
    }
    specific_refusals = {
        **evidence_refusals,
        "bad-nested-no-runtime": "app signature gate: missing hardened runtime flag: Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle",
        "bad-nested-timestamp": "app signature gate: missing secure timestamp: Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate",
        "bad-nested-team": "app signature gate: unexpected TeamIdentifier (got 'WRONGTEAM1', expected 'LTLULSL8A2'): Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app/Contents/MacOS/Updater",
        "bad-sparkle-archive": "Sparkle archive SHA-256 mismatch",
        "wrong-bundle-pub-key": "EdDSA signature does not match --dmg and --public-key",
        "missing-bundle-pub-key": "DMG Info.plist is missing SUPublicEDKey",
        "empty-bundle-pub-key": "DMG Info.plist is missing SUPublicEDKey",
    }
    for case in ci_field_cases:
        later(case, assert_ci_field, case)

    def check_refusal(case):
        kwargs = {"receipt_mode": "layout-only"} if case == "heavy-layout-only-smoke" else {}
        if case == "bad-sparkle-archive":
            kwargs["CCH_SPARKLE_ARCHIVE"] = str(bad_sparkle_archive)
        result, output, events, _ = run(case, publish=True, **kwargs)
        assert result.returncode != 0 and not git_mutations(events), (case, result)
        if case in specific_refusals:
            assert specific_refusals[case] in result.stderr, (case, result)
        if case in ("dirty-before-sign", "head-before-sign"):
            assert not any(e[:2] == ["codesign", "--force"] for e in events), events

    for case in ("dirty-before-sign", "head-before-sign", "bad-chain", "bad-nested-no-runtime", "bad-nested-timestamp", "bad-nested-team",
                 "bad-sparkle-archive", "wrong-bundle-pub-key", "missing-bundle-pub-key", "empty-bundle-pub-key",
                 "no-ticket", "gatekeeper-fails",
                 "stale-commit", "wrong-bundle", "invalid-runtime", "missing-musl", *evidence_refusals):
        later(case, check_refusal, case)
    passed("PASS changed checkout, signer, bundle, commit, runtime, smoke mode and digest-bound M1 gates")

    for case in guards:
        later(case, assert_guard, case)

    def check_rollback(case):
        result, output, events, state = run(case, publish=True)
        assert result.returncode != 0 and output.exists() and git_mutations(events), (case, result)
        assert not any(state[k] for k in ("local", "remote", "draft", "public")), (case, state, result)
        assert any(e[:2] == ["git", "update-ref"] for e in events), events
        if case not in ("tag-response-lost", "push-response-lost"):
            assert any("DELETE" in e for e in events), events
        if case.startswith("bad-asset-"):
            assert "draft assets must be exactly the verified DMG and SHA256SUMS digests" in result.stderr, result
    for case in ("tag-response-lost", "push-response-lost", "upload-fails", "promotion-fails", "latest-moved-before-promotion",
                 "notes-readback", "latest-during-notes", *(f"bad-asset-{a}" for a in assets)):
        later(case, check_rollback, case)
    passed("PASS failed push, upload, asset digest of each file, notes readback and promotion roll back")

    result, output, events, state = run("success", publish=True)
    assert result.returncode == 0 and state["local"] and state["remote"] and state["public"] and not state["draft"], (result, state)
    publish_app_signs = [e for e in events if e[:2] == ["codesign", "--force"] and not e[-1].endswith(".dmg")]
    assert len(publish_app_signs) == 7 and all("--options" in e and "runtime" in e for e in publish_app_signs), publish_app_signs
    assert {p.name for p in output.iterdir()} >= {*assets, "appcast.xml", "release.log", "release-acceptance.json", "release-smoke.json"}
    assert {p.name for p in (output.parent / "uploaded").iterdir()} == set(assets)
    log = (output / "release.log").read_text()
    assert "Release tier" in log and "START appcast" in log and "END appcast" in log and "START draft-verify" in log and "END promotion" in log and "TOTAL " in log
    assert "refs/tags/v0.1.6" in state.get("fetched_tags", []), state
    appcast_path = output / "appcast.xml"
    appcast_text = appcast_path.read_text()
    assert "<!-- sparkle-signatures:" in appcast_text, appcast_text
    assert ed_seed_b64 not in log and ed_seed_b64 not in result.stdout and ed_seed_b64 not in result.stderr
    subprocess.check_call([str(sign_update_bin), "--verify", "--ed-key-file", str(ed_key), str(appcast_path)],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
    sparkle_ns = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
    appcast_root = ET.fromstring(appcast_text.split("<!-- sparkle-signatures:", 1)[0])
    appcast_item = appcast_root.find("channel/item")
    assert appcast_item is not None
    assert appcast_item.findtext(f"{sparkle_ns}version") == "8"
    assert appcast_item.findtext(f"{sparkle_ns}shortVersionString") == "0.1.7"
    assert appcast_item.findtext(f"{sparkle_ns}phasedRolloutInterval") == "86400"
    enc = appcast_item.find("enclosure")
    assert enc is not None and enc.attrib["length"] == str(len(b"dmg stapled"))
    assert enc.attrib["url"] == "https://cchouse.app/downloads/releases/v0.1.7/cchouse-v0.1.7-arm64.dmg", enc.attrib
    subprocess.check_call(
        [str(sign_update_bin), "--verify", "--ed-key-file", str(ed_key), str(output / name), enc.attrib[f"{sparkle_ns}edSignature"]],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30,
    )

    # Dry-run with SPARKLE_ED_KEY_FILE + --prev-appcast + --phased-rollout 0 generates and signs appcast.xml without publishing.
    dry_sparkle, dry_out, dry_events, dry_state = run(
        "dry-run-with-sparkle",
        publish=False,
        version_tag="v0.1.8",
        extra_flags=("--prev-appcast", str(appcast_path), "--phased-rollout", "0"),
        SPARKLE_ED_KEY_FILE=str(ed_key),
    )
    # version_tag v0.1.8 keeps default build 8 which equals existing 8; re-run with higher build via info bump:
    assert dry_sparkle.returncode != 0 and "strictly greater than existing maximum (8)" in dry_sparkle.stderr, dry_sparkle
    dry_sparkle_ok, dry_out_ok, dry_events_ok, dry_state_ok = run(
        "dry-run-with-sparkle-ok",
        publish=False,
        version_tag="v0.1.8",
        extra_flags=("--prev-appcast", str(appcast_path), "--phased-rollout", "0"),
        SPARKLE_ED_KEY_FILE=str(ed_key),
    )
    assert dry_sparkle_ok.returncode == 0 and not git_mutations(dry_events_ok), dry_sparkle_ok
    dry_appcast = dry_out_ok / "appcast.xml"
    assert dry_appcast.is_file()
    dry_text = dry_appcast.read_text()
    assert dry_text.count("<!-- sparkle-signatures:") == 1, dry_text
    subprocess.check_call([str(sign_update_bin), "--verify", "--ed-key-file", str(ed_key), str(dry_appcast)],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
    dry_items = ET.fromstring(dry_text.split("<!-- sparkle-signatures:", 1)[0]).findall("channel/item")
    assert [it.findtext(f"{sparkle_ns}version") for it in dry_items] == ["9", "8"]
    assert dry_items[0].find("enclosure").attrib["url"] == "https://cchouse.app/downloads/releases/v0.1.8/cchouse-v0.1.8-arm64.dmg"
    assert dry_items[1].find("enclosure").attrib["url"] == "https://cchouse.app/downloads/releases/v0.1.7/cchouse-v0.1.7-arm64.dmg"
    assert dry_items[0].find(f"{sparkle_ns}phasedRolloutInterval") is None
    assert dry_items[1].findtext(f"{sparkle_ns}phasedRolloutInterval") == "86400"
    assert_local_tests(result, output, "heavy", "clean")
    assert log.index("END tests") < log.index("START app-build")
    assert not list((output.parent / "tree/docs/releases").iterdir())
    steps = [["git", "tag"], ["git", "push"], ["gh", "release", "create"],
             ["gh", "api", "--hostname", "github.com", "repos/nana-fox/cchouse/releases/42/assets"],
             ["gh", "api", "--hostname", "github.com", "--method", "PATCH"]]
    positions = [next(i for i, event in enumerate(events) if event[:len(step)] == step) for step in steps]
    assert positions == sorted(positions), events
    record = json.loads((output / "release-acceptance.json").read_text())
    assert record["commit"] == commit and record["dmg_sha256"] == digest
    assert record["ci_run_id"] == 12345 and state["fetches"] == 1
    assert record["m1_gate"]["verdict"] == "PASS" and record["m1_gate"]["disk_id"] == runtime["disk_id"]
    assert record["m1_gate"]["report_sha256"]
    assert record["release_smoke"] == json.loads((output / "release-smoke.json").read_text())
    assert record["release_smoke"]["mode"] == "full"
    assert record["real_mac"] == dict(fresh_install="pass", layout_2_refusal="pass", m1_l2="pass")
    assert record["signing_team"] == "LTLULSL8A2" and record["bundle_identifier"] == info["CFBundleIdentifier"]
    assert record["pins"]["cargo_lock_sha256"] == hashlib.sha256(lock.read_bytes()).hexdigest()
    assert record["pins"]["xray_sha256"] == info["CCHXraySHA256"] and record["pins"]["runtime"]["disk_id"] == runtime["disk_id"]
    assert (output / "SHA256SUMS").read_text() == f"{digest}  {name}\n"
    assert (output / "release-smoke.log").read_text().splitlines()[-1] == "PASS packaged runtime smoke"
    forced, _, _, remote = run("requested-tests", publish=True, extra_flags=("--run-tests",))
    assert forced.returncode == 0 and remote["public"] and forced.stdout.count("reached-tests app") == 1, forced
    reviewed, _, _, remote = run("review", publish=True)
    assert reviewed.returncode == 0 and remote["public"] and "Waiting for heavy evidence" in reviewed.stderr, (reviewed, remote)
    assert "Evidence dir " in reviewed.stdout and "SHA-256 " in reviewed.stdout, reviewed.stdout
    late, _, _, remote = run("late-evidence", publish=True)
    assert late.returncode == 0 and remote["public"], late
    def check_light_evidence(case):
        result, _, events, state = run(case, publish=True)
        assert not state["public"] and not git_mutations(events)
        assert result.returncode != 0 and "release evidence:" in result.stderr, result

    for case in ("light-wrong-pin", "light-missing-scenario", "light-wrong-dmg", "light-duplicate"):
        later(case, check_light_evidence, case)
    light, output, events, remote = run("light-success", publish=True, version_tag="v0.1.8")
    assert light.returncode == 0 and remote["public"], light
    assert_local_tests(light, output, "light", "incremental")
    assert "Evidence dir " not in light.stdout and "Waiting for heavy evidence" not in light.stderr, light
    record = json.loads((output / "release-acceptance.json").read_text())
    assert record["tier"] == "light" and record["m1_gate"] is None
    assert record["real_mac"] == dict(fresh_install="not-covered", layout_2_refusal="pass", m1_l2="not-covered")
    assert record["release_smoke"] == json.loads((output / "release-smoke.json").read_text())
    assert record["release_smoke"]["mode"] == "layout-only"
    assert not (output / "m1-gate.md").exists()
    # Unchanged release-script inputs since the verified baseline skip only those two tests, on the receipt.
    skip, output, _, remote = run("light-skip-script-tests", publish=True, version_tag="v0.1.8")
    assert skip.returncode == 0 and remote["public"], skip
    skip_record = dict(tests=script_tests, baseline_tag="v0.1.6", baseline_commit="4" * 40,
                       reason="release script test inputs unchanged since baseline")
    assert_local_tests(skip, output, "light", "incremental", skipped=skip_record)
    assert f"Skipping unchanged release script tests {json.dumps(skip_record)}" in skip.stdout, skip.stdout
    assert "Skipping unchanged release script tests" in (output / "release.log").read_text()
    print("PASS unchanged release-script inputs skip test-release.sh and test-install-sh.sh on the receipt")
    full, output, _, remote = run("light-with-smoke", publish=True, version_tag="v0.1.8",
                                  extra_flags=("--with-smoke", "--clean"))
    assert full.returncode == 0 and remote["public"] and "cleaned-swift-products" in full.stdout, full
    assert_local_tests(full, output, "light", "clean")
    record = json.loads((output / "release-acceptance.json").read_text())
    assert record["release_smoke"]["mode"] == "full"
    assert record["real_mac"] == dict(fresh_install="pass", layout_2_refusal="pass", m1_l2="not-covered")
    override, output, _, _ = run("light-override", extra_flags=("--tier", "light", "--reason", "display-only change"))
    assert override.returncode == 0, override
    assert json.loads((output / "release-acceptance.json").read_text())["tier_reason"] == "display-only change"
    assert run("guest-rust-fails", publish=True)[0].returncode != 0
    settle()
    fast_guest = run("host-slow-guest-fail", publish=True)[0]
    fast_tree = root / "host-slow-guest-fail/tree"
    assert (fast_tree / ".guest-failed").exists(), fast_guest
    # From the guest failure, not from the start: the checks before the build are slow under full CPU load.
    stop_elapsed = time.time() - (fast_tree / ".guest-failed").stat().st_mtime
    # Time alone proves nothing if the guest fails late in the host's sleep: the host may just have finished.
    assert (fast_tree / ".host-terminated").exists(), (stop_elapsed, fast_guest)
    assert fast_guest.returncode != 0 and stop_elapsed < 5.0, (stop_elapsed, fast_guest)
    assert "guest-rust-build-failed" in fast_guest.stdout, fast_guest
    # SIGTERM during the parallel Rust build reaps grandchild cargo descendants promptly.
    term_pid_file = root / "cargo-children.pids"
    term_out = root / "cargo-term-out"
    (root / "app/Resources/Info.plist").write_bytes(plistlib.dumps(dict(info, CFBundleShortVersionString=tag[1:])))
    term_env = dict(os.environ, PATH=f"{root}/tools:{os.environ['PATH']}", CASE="cargo-term", FINAL_OUT=str(term_out),
                    STATE=str(root / "cargo-term-state.json"), EVENTS=str(root / "cargo-term-events.jsonl"),
                    TEST_TAG=tag, TEST_PRIVACY_AUDIT=str(source / "scripts/privacy-audit.py"),
                    EXPECTED_GUEST_BUILD=commit, CARGO_CHILD_PID_FILE=str(term_pid_file))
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
    t_kill = time.monotonic()
    term_proc.terminate()
    term_proc.wait(timeout=12)
    assert term_proc.returncode != 0 and time.monotonic() - t_kill < 4.0, (term_proc.returncode, time.monotonic() - t_kill)
    for cpid in child_pids:
        for _ in range(20):
            try:
                os.kill(cpid, 0)
            except ProcessLookupError:
                break
            time.sleep(0.1)
        else:
            raise AssertionError(f"grandchild cargo PID {cpid} survived SIGTERM")
    print("PASS automatic smoke, L2 polling and timeout, light scope and flags, fail-fast Rust and local timing log")
    def check_promotion_answer():
        recovered, _, _, remote = run("promotion-response-lost", publish=True)
        assert recovered.returncode == 0 and remote["public"] and remote["local"] and remote["remote"], (recovered, remote)

    def check_preview():
        preview, preview_out, _, remote = run("preview", publish=True, version_tag="v0.1.7-rc.1")
        assert preview.returncode == 0 and remote["public"], (preview, remote)
        preview_appcast = (preview_out / "appcast.xml").read_text()
        assert "phasedRolloutInterval" not in preview_appcast and "<!-- sparkle-signatures:" in preview_appcast
        subprocess.check_call([str(sign_update_bin), "--verify", "--ed-key-file", str(ed_key), str(preview_out / "appcast.xml")],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)

    def check_recovery(case, public):
        assert run(case, publish=True, recovery_mode="--resume")[3]["public"] == public

    def check_resume_evidence():
        # A kill before upload leaves no tag; the same signed image accepts delayed heavy evidence.
        result, output, _, state = run("resume-evidence", publish=True, recovery_mode="--resume")
        assert state["public"] and (output / name).read_bytes() == b"dmg stapled", result

    def check_abort():
        _, output, _, state = run("abort-interrupt", publish=True, recovery_mode="--abort")
        assert not any(state[k] for k in ("local", "remote", "draft", "public")) and (output / "release-aborted").exists()

    later("promotion-response-lost", check_promotion_answer)
    later("preview", check_preview)
    for case in ("recovery-interrupt", "recovery-kill"):
        later(case, check_recovery, case, True)
    for case in ("light-missing-tests", "resume-wrong-tests", "resume-legacy"):
        later(case, check_recovery, case, False)
    later("resume-evidence", check_resume_evidence)
    later("abort-interrupt", check_abort)
    passed("PASS interrupted uploads and timed-out evidence reconcile or resume without rebuilding")
    passed("PASS annotated tag, CI provenance, private receipts, and stable/prerelease promotion")

    # Every failure after notarization keeps the candidate. A resume runs what has no result yet and builds nothing.
    def resume(origin, case, version_tag=tag, flags=(), action="--resume", first_upload=False, **overrides):
        area = root / origin
        light = origin.startswith("light-")
        prior = len((area / "events.jsonl").read_text().splitlines())
        smokes = area / "state.json.smokes"
        smokes.unlink(missing_ok=True)
        smoke_mode = overrides.pop("smoke_mode", "layout-only" if light else "full")
        scenarios = dict(layout_2_refusal="pass", **(dict(fresh_install="pass") if smoke_mode == "full" else {}))
        smoke = dict(dmg_sha256=digest, app_commit=commit, runtime=dict(disk_id=runtime["disk_id"],
                     version=runtime["manifest_version"], guestd_commit=commit),
                     kind="packaged-runtime-smoke", mode=smoke_mode, scenarios=scenarios)
        if smoke_mode == "full":
            smoke["components"] = "download"
        env = dict(os.environ, PATH=f"{root}/tools:{os.environ['PATH']}", CASE=("light-" if light else "") + case,
                   STATE=str(area / "state.json"), EVENTS=str(area / "events.jsonl"), TEST_TAG=version_tag, TEST_PUBLISH="1",
                   TEST_PRIVACY_AUDIT=str(source / "scripts/privacy-audit.py"), CCH_SPARKLE_ARCHIVE=str(sparkle_archive),
                   MOCK_SMOKE_RECEIPT=json.dumps(smoke), EXPECTED_SMOKE_MODE=smoke_mode, SKIP_SLEEP="1", **overrides)
        # A formal release runs this test with its own signing key in the environment.
        if "SPARKLE_ED_KEY_FILE" not in overrides:
            env.pop("SPARKLE_ED_KEY_FILE", None)
        result = subprocess.run(["bash", area / "tree/scripts/release.sh", version_tag, action, *flags, "--out", area / "output",
                                 "--evidence-timeout", "5"], stdin=subprocess.DEVNULL, env=env, text=True,
                                capture_output=True, timeout=70)
        events = [json.loads(line) for line in (area / "events.jsonl").read_text().splitlines()[prior:]]
        assert "built-rust" not in result.stdout and "reached-tests" not in result.stdout, result
        assert "reached-app-build" not in result.stdout
        if "--resubmit-notary" not in flags:
            assert sum(e[:3] == ["xcrun", "notarytool", "submit"] for e in events) == int(first_upload), events
        assert not any(e[:2] == ["hdiutil", "create"]
                       or e[:2] == ["codesign", "--force"] for e in events), events
        count = len(smokes.read_text().splitlines()) if smokes.exists() else 0
        return result, events, json.loads((area / "state.json").read_text()), count

    def refused(outcome, message, smokes):
        result, events, state, count = outcome
        assert result.returncode != 0 and message in result.stdout + result.stderr, (message, result)
        assert not git_mutations(events) and not any("PATCH" in e or e[:3] == ["gh", "release", "create"] for e in events), events
        assert not any(state[k] for k in ("local", "remote", "draft", "public")) and count == smokes, (state, count)

    def published(outcome, smokes):
        result, _, state, count = outcome
        assert result.returncode == 0 and state["public"] and count == smokes, (result, state, count)

    def notary_timeout(origin):
        result, output, events, state = run(origin, publish=True)
        refused((result, events, state, 0), "notary status timed out", 0)
        assert (output / name).read_bytes() == b"dmg"
        assert not (output / "release-state").exists() and not (output / "release-tests.json").exists()
        assert sum(e[:3] == ["xcrun", "notarytool", "submit"] for e in events) == 1
        return output

    def check_notary_resume():
        origin = "notary-timeout"
        output = notary_timeout(origin)
        failed = resume(origin, "notary-staple-fails", **notary_env)
        refused(failed, "stapler staple failed", 0)
        assert "Candidate retained" in failed[0].stderr and (output / name).read_bytes() == b"dmg"
        outcome = resume(origin, "notary-accepted", **notary_env)
        published(outcome, 1)
        events = outcome[1]
        assert [e[3] for e in events if e[:3] == ["xcrun", "notarytool", "info"]] == ["12345678-1234-1234-1234-123456789abc"]
        for prefix in (["xcrun", "stapler", "staple"], ["xcrun", "stapler", "validate"], ["spctl"], ["codesign", "--verify"],
                       ["gh", "run", "list"], ["gh", "release", "create"]):
            assert any(e[:len(prefix)] == prefix for e in events), prefix
        assert (output / "appcast.xml").is_file() and (output / name).read_bytes() == b"dmg stapled"
        assert (output / "release-state").read_text().splitlines()[2] == digest
        assert json.loads((output / "release-tests.json").read_bytes())["dmg_sha256"] == digest
        assert json.loads((output / "release-acceptance.json").read_bytes())["m1_gate"]["verdict"] == "PASS"
        print("PASS notary timeout resumes the original submission and completes final gates")

    notary_env = dict(NOTARY_PROFILE="fixture-notary", SPARKLE_ED_KEY_FILE=str(ed_key))

    def check_notary_locked():
        origin = "notary-locked"
        result, output, events, state = run(origin, publish=True)
        refused((result, events, state, 0), "Candidate retained", 0)
        assert [e[2] for e in events if e[:2] == ["xcrun", "notarytool"]] == ["history", "submit"]
        for path in (output / name, output / "release-notes.md", output / "notary/release-tests.json",
                     output / "notary/inputs", output / "notary/submission"):
            saved = path.read_bytes()
            path.write_bytes(saved + b"\n")
            refused(resume(origin, "notary-accepted", **notary_env), "", 0)
            path.write_bytes(saved)
        refused(resume(origin, "resume-other-commit", **notary_env), "original version and commit", 0)
        refused(resume(origin, "notary-accepted", flags=("--resubmit-notary",), **notary_env), "--resume", 0)
        refused(resume(origin, "notary-locked", first_upload=True, **notary_env), "Candidate retained", 0)
        published(resume(origin, "notary-accepted", first_upload=True, **notary_env), 1)
        assert (output / name).read_bytes() == b"dmg stapled"
        assert (output / "release-state").read_text().splitlines()[2] == digest
        print("PASS unreadable credentials allow one verified first upload without rebuilding")

    def check_notary_lost():
        origin = "notary-locked-lost"
        result, output, events, state = run(origin, publish=True)
        refused((result, events, state, 0), "Candidate retained", 0)
        lost = resume(origin, "notary-lost", first_upload=True, **notary_env)
        refused(lost, "Submission unknown", 0)
        assert [e[2] for e in lost[1] if e[0] == "xcrun"] == ["submit", "history", "history", "history"]
        assert not (output / "notary/submission").exists()
        for flags in ((), ("--resubmit-notary",)):
            refused(resume(origin, "notary-accepted", flags=flags, **notary_env), "notary checkpoint", 0)
        print("PASS lost first upload consumes retry permission before contacting Apple")

    def check_notary_guards():
        origin = "notary-timeout-guards"
        output = notary_timeout(origin)
        pending = output / "notary"
        inputs, receipt, submission = (pending / n for n in ("inputs", "release-tests.json", "submission"))
        assert stat.S_IMODE(pending.stat().st_mode) == 0o700
        assert json.loads(receipt.read_bytes())["dmg_sha256"] == hashlib.sha256(b"dmg").hexdigest()

        def blocked(case="notary-accepted"):
            outcome = resume(origin, case, flags=("--resubmit-notary",), **notary_env)
            refused(outcome, "", 0)
            assert "Candidate retained" not in outcome[0].stderr
            assert not any(e[0] == "xcrun" for e in outcome[1]), outcome

        blocked("resume-other-commit")
        for path in (inputs, receipt, submission):
            assert stat.S_IMODE(path.stat().st_mode) == 0o600
            path.chmod(0o644)
            blocked()
            path.chmod(0o600)
            real = path.rename(pending / "real")
            path.symlink_to(real)
            blocked()
            path.unlink()
            real.rename(path)
        original = inputs.read_bytes()
        for path, bad in (
            (output / name, b"dmX"),
            (output / "release-notes.md", b"edited\n" + (output / "release-notes.md").read_bytes()),
            (inputs, original.replace(tag.encode(), b"v0.1.8")),
            (inputs, original.replace(commit.encode(), b"3" * 40)),
            (inputs, original.replace(b"heavy", b"light")),
            (inputs, b"\n".join(original.splitlines()[:-1]) + b"\n"),
            (receipt, receipt.read_bytes().replace(b"pass", b"fail")),
            (submission, submission.read_bytes().replace(b"12345678-", b"87654321-", 1)),
            (submission, submission.read_bytes().splitlines()[0] + b"\n"),
        ):
            saved = path.read_bytes()
            assert saved != bad
            path.write_bytes(bad)
            blocked()
            path.write_bytes(saved)
        outcome = resume(origin, "notary-abort", action="--abort")
        assert outcome[0].returncode == 0 and not git_mutations(outcome[1]), outcome
        assert not any(e[0] in ("xcrun", "gh") for e in outcome[1])
        assert (output / "release-aborted").exists() and not submission.exists() and (output / name).read_bytes() == b"dmg"
        blocked()
        print("PASS notary inputs, ID, permissions, test receipt, DMG and abort guards")

    def check_notary_resubmit():
        origin = "notary-timeout-resubmit"
        notary_timeout(origin)
        outcome = resume(origin, "notary-resubmit", flags=("--resubmit-notary",), **notary_env)
        published(outcome, 1)
        calls = [e for e in outcome[1] if e[:2] == ["xcrun", "notarytool"]]
        assert [e[2] for e in calls] == ["info", "submit", "info"], calls
        assert calls[0][3].startswith("12345678") and calls[2][3].startswith("87654321")
        print("PASS explicit resubmission sends the same signed bytes once and polls the new ID")

    def check_notary_rejected():
        origin = "notary-timeout-reject"
        output = notary_timeout(origin)
        outcome = resume(origin, "notary-reject", flags=("--resubmit-notary",), **notary_env)
        refused(outcome, "notary status Invalid", 0)
        assert [e[2] for e in outcome[1] if e[0] == "xcrun"] == ["info"]
        assert not (output / "notary/submission").exists()
        outcome = resume(origin, "notary-accepted", **notary_env)
        refused(outcome, "notary checkpoint", 0)
        assert not any(e[0] == "xcrun" for e in outcome[1])
        print("PASS rejected notarization cannot be resumed or resubmitted")

    notary_checks = (check_notary_resume, check_notary_guards, check_notary_resubmit, check_notary_rejected,
                     check_notary_locked, check_notary_lost)
    for check in notary_checks:
        later(check.__name__, check)

    def stopped(case, smokes, **kwargs):
        result, output, events, state = run(case, publish=True, SKIP_SLEEP="1", **kwargs)
        path = root / case / "state.json.smokes"
        count = len(path.read_text().splitlines()) if path.exists() else 0
        refused((result, events, state, count), "Candidate retained. Resume with", smokes)
        assert not (output / "release-smoke.json").exists() and (output / "release-state").is_file()
        return output

    def check_download_once():
        result, output, _, state = run("smoke-download-once", publish=True, SKIP_SLEEP="1")
        log = (output / "release.log").read_text()
        assert result.returncode == 0 and state["public"], result
        assert "attempt 1/3 rc=75" in log and "starting over in 20s" in log and "attempt 2/3 rc=0" in log, log

    later("smoke-download-once", check_download_once)

    # Cached components are allowed only while the shipped manifest equals the previous release's, and acceptance checks it again.
    def check_components(case, cached):
        result, output, _, state = run(case, publish=True)
        assert result.returncode == 0 and state["public"], result
        assert ("--cached-components" in (root / case / "state.json.smoke-args").read_text()) == cached, case
        record = json.loads((output / "release-acceptance.json").read_text())
        assert record["release_smoke"]["components"] == ("cache" if cached else "download"), record
        assert f"Runtime components {'unchanged' if cached else 'changed or unknown'}" in (output / "release.log").read_text()

    for case, cached in (("same-components", True), ("changed-components", False), ("previous-manifest-unreadable", False)):
        later(case, check_components, case, cached)

    def check_claims_cache():
        result, _, events, state = run("claims-cache", publish=True)
        assert result.returncode != 0 and "cached components although the runtime manifest changed" in result.stderr, result
        assert not git_mutations(events) and not state["public"], events

    later("claims-cache", check_claims_cache)

    # A download that never recovers stops after three attempts, again on resume, and passes only by really running.
    def check_smoke_download_down():
        output = stopped("smoke-download-down", 3)
        refused(resume("smoke-download-down", "smoke-download-down"), "Candidate retained", 3)
        refused(resume("smoke-download-down", "not-main"), "candidate must equal origin/main", 0)
        refused(resume("smoke-download-down", "resume-other-commit"), "checkpoint requires its original version and commit", 0)
        published(resume("smoke-download-down", "resumed"), 1)
        assert json.loads((output / "release-acceptance.json").read_text())["release_smoke"]["mode"] == "full"

    later("smoke-download-down", check_smoke_download_down)

    # A real smoke failure is never retried. A planted receipt or a changed image is refused without running it.
    def check_smoke_fails():
        output = stopped("smoke-fails", 1)
        refused(resume("smoke-fails", "smoke-fails"), "Candidate retained", 1)
        planted = output / "release-smoke.json"
        planted.write_text(json.dumps(dict(dmg_sha256="0" * 64, app_commit=commit, mode="full", components="download")))
        planted.chmod(0o600)
        refused(resume("smoke-fails", "resumed"), "release smoke result does not match", 0)
        planted.unlink()

        # A saved appcast must still carry our signature and describe this version, build and image.
        saved_appcast = output / "appcast.xml"
        good_appcast = saved_appcast.read_text()
        unsigned = good_appcast.split("<!-- sparkle-signatures:", 1)[0]

        def signed(text, key=ed_key):
            path = root / "resigned-appcast.xml"
            path.write_text(text)
            subprocess.check_call([str(sign_update_bin), "--ed-key-file", str(key), "--disable-signing-warning", str(path)],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
            return path.read_text()

        other_image = root / "other.dmg"
        other_image.write_bytes(b"dmg_stapled")
        other_sig = subprocess.check_output([str(sign_update_bin), "--ed-key-file", str(ed_key), "-p", str(other_image)],
                                            text=True, timeout=30).strip()
        enclosure_sig = unsigned.split('sparkle:edSignature="', 1)[1].split('"', 1)[0]
        for changed, message in [
            (good_appcast.replace("Tested candidate", "Edited candidate"), "appcast signature does not match"),
            (signed(unsigned, other_ed_key), "appcast signature does not match"),
            (good_appcast + "<!-- appended -->\n", "exactly one signature block at its end"),
            (unsigned + "<!-- sparkle-signatures: -->\n", "exactly one signature block at its end"),
            (unsigned, "exactly one signature block at its end"),
            (signed(unsigned.replace("0.1.7", "0.1.6")), "newest appcast item is not"),
            (signed(unsigned.replace("<sparkle:version>8<", "<sparkle:version>9<")), "newest appcast item is not"),
            (signed(unsigned.replace('length="11"', 'length="12"')), "newest appcast item is not"),
            (signed(unsigned.replace(enclosure_sig, other_sig)), "appcast item signature does not match"),
        ]:
            assert changed != good_appcast
            saved_appcast.write_text(changed)
            refused(resume("smoke-fails", "resumed"), message, 0)
        saved_appcast.write_text(good_appcast)
        print("PASS resume verifies the signature, version and image of an existing appcast\n", end="")
        (output / name).chmod(0o600)
        with (output / name).open("ab") as image:
            image.write(b" changed")
        refused(resume("smoke-fails", "resumed"), "candidate DMG changed during acceptance", 0)

    later("smoke-fails", check_smoke_fails)

    # The smoke mode chosen for the build is the one a resume runs.
    def check_light_smoke_fails():
        stopped("light-smoke-fails", 1, extra_flags=("--with-smoke",))
        planted = root / "light-smoke-fails/output/release-smoke.json"
        planted.write_text(json.dumps(dict(dmg_sha256=digest, app_commit=commit, runtime=dict(disk_id=runtime["disk_id"],
            version=runtime["manifest_version"], guestd_commit=commit), kind="packaged-runtime-smoke", mode="layout-only",
            scenarios=dict(layout_2_refusal="pass"))))
        planted.chmod(0o600)
        refused(resume("light-smoke-fails", "resumed", smoke_mode="full"), "this release requires a full smoke, not 'layout-only'", 0)
        planted.unlink()
        published(resume("light-smoke-fails", "resumed", smoke_mode="full"), 1)

    later("light-smoke-fails", check_light_smoke_fails)

    def check_detach_busy_once():
        result, output, _, state = run("detach-busy-once", publish=True, SKIP_SLEEP="1")
        assert result.returncode == 0 and state["public"], result
        assert "Volume is busy, retrying the detach" in (output / "release.log").read_text()

    later("detach-busy-once", check_detach_busy_once)
    def check_detach_busy_forever():
        stopped("detach-busy-forever", 0)
        state_file = root / "detach-busy-forever/state.json"
        assert json.loads(state_file.read_text())["detach_tried"] == 20  # ten tries in the check, ten in cleanup
        published(resume("detach-busy-forever", "resumed", SPARKLE_ED_KEY_FILE=str(ed_key)), 1)

    later("detach-busy-forever", check_detach_busy_forever)

    # The appcast is finished on resume from the inputs saved with the checkpoint.
    def check_resume_appcast():
        previous = root / "previous-appcast.xml"
        previous.write_text(appcast_text.replace("<sparkle:version>8<", "<sparkle:version>7<").replace("0.1.7", "0.1.6"))
        output = stopped("resume-appcast", 0, extra_flags=("--prev-appcast", str(previous), "--phased-rollout", "3600"))
        assert not (output / "appcast.xml").exists()
        refused(resume("resume-appcast", "resumed"), "SPARKLE_ED_KEY_FILE is required", 0)
        saved = (output / "previous-appcast.xml").read_text()
        (output / "previous-appcast.xml").write_text(saved + "\n")
        refused(resume("resume-appcast", "resumed", SPARKLE_ED_KEY_FILE=str(ed_key)), "previous appcast changed", 0)
        (output / "previous-appcast.xml").write_text(saved)
        published(resume("resume-appcast", "resumed", SPARKLE_ED_KEY_FILE=str(ed_key)), 1)
        resumed_text = (output / "appcast.xml").read_text()
        subprocess.check_call([str(sign_update_bin), "--verify", "--ed-key-file", str(ed_key), str(output / "appcast.xml")],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
        resumed_items = ET.fromstring(resumed_text.split("<!-- sparkle-signatures:", 1)[0]).findall("channel/item")
        assert [item.findtext(f"{sparkle_ns}version") for item in resumed_items] == ["8", "7"], resumed_text
        assert resumed_items[0].findtext(f"{sparkle_ns}phasedRolloutInterval") == "3600"
        assert "Tested candidate" in resumed_text and "cchouse-release-" not in resumed_text

    later("resume-appcast", check_resume_appcast)
    passed("PASS failures after notarization keep the candidate; resume runs every missing check and refuses real failures")

    # A killed run leaves the image attached; the next one says where it is and how to detach it.
    def check_killed_while_mounted():
        result, output, events, state = run("killed-while-mounted", publish=True)
        assert result.returncode == -signal.SIGKILL and (output / "release-state").is_file(), result
        volume = state["attached"][1]
        outcome = resume("killed-while-mounted", "resumed", SPARKLE_ED_KEY_FILE=str(ed_key))
        refused(outcome, f"still mounted at {volume}", 0)
        assert f"hdiutil detach {volume}" in outcome[0].stderr and "/Volumes/other" not in outcome[0].stderr, outcome[0]
        state_file = root / "killed-while-mounted/state.json"
        state_file.write_text(json.dumps(dict(json.loads(state_file.read_text()), attached=None)))
        shutil.rmtree(Path(volume).parent)
        published(resume("killed-while-mounted", "resumed", SPARKLE_ED_KEY_FILE=str(ed_key)), 1)

    later("killed-while-mounted", check_killed_while_mounted)
    passed("PASS resume names the volume left mounted by a killed run and the command to detach it")

    # Short GitHub outages. Reads retry a few times; writes are reconciled with the remote first.
    tls = "fatal: unable to access 'https://github.com/nana-fox/cchouse.git/': LibreSSL SSL_connect: SSL_ERROR_SYSCALL in connection to github.com:443"
    eof = 'Get "https://api.github.com/repos/nana-fox/cchouse/releases": EOF'
    create_tag = f"git push --no-follow-tags --force-with-lease=refs/tags/{tag}: origin"

    def outage(case, *faults, **kwargs):
        result, output, events, state = run(case, publish=True, SKIP_SLEEP="1", FAULTS=json.dumps(faults), **kwargs)
        logs = [output / "release.log"] if output.exists() else (root / case).glob("output.release.*")
        return result, events, state, "".join(log.read_text() for log in logs)

    def count(events, text):
        return sum(text in " ".join(event) for event in events)

    def rolled_back(state):
        return not any(state[k] for k in ("local", "remote", "draft", "public"))

    reads = [("git ls-remote", tls, 128), ("+refs/heads/main:", tls, 128), ("+refs/tags/v0.1.6:", "fatal: early EOF", 128),
             ("gh run list", "error connecting to api.github.com", 1), ("releases/latest", eof, 1), ("--paginate", eof, 1),
             ("releases/42/assets", "gh: Bad Gateway (HTTP 502)", 1), ("releases/42 --jq .body", eof, 1)]
    def check_outage_reads():
        result, events, state, log = outage("outage-reads", *([text, 2, error, status, "before"] for text, error, status in reads))
        assert result.returncode == 0 and state["public"], result
        assert log.count("retrying in 5s (attempt 2/4)") == log.count("retrying in 15s (attempt 3/4)") == len(reads), log
        assert "git ls-remote: network error (SSL_ERROR_SYSCALL)" in log and "gh api: network error (EOF)" in log, log
        assert count(events, create_tag) == count(events, "gh release create") == count(events, "--method PATCH") == 1, events

    later("outage-reads", check_outage_reads)

    # An outage that lasts stops after four tries, and nothing passes in its place.
    def check_lasting_outage(case, text, message):
        result, events, state, log = outage(case, [text, 99, tls, 128, "before"])
        assert result.returncode != 0 and message in result.stderr and count(events, text) == 4, (text, result)
        assert "retrying in 30s (attempt 4/4)" in log and "gave up after 4 attempts" in log, log
        assert not git_mutations(events) and "built-rust" not in result.stdout, events

    for text, message in (("git ls-remote", "unable to check remote tags"), ("gh run list", "unable to query CI push run"),
                          ("releases/latest", "unable to determine current Latest release")):
        case = f"outage-lasts-{text.split()[-1].replace('/', '-')}"
        later(case, check_lasting_outage, case, text, message)

    # Anything but an explicit network error stops at the first try, even when the output also mentions a dropped connection.
    def check_refused_read(case, text, error, status):
        result, events, state, log = outage(case, [text, 99, error, status, "before"])
        assert result.returncode != 0 and count(events, text) == 1 and "retrying" not in log, (error, result)
        assert not git_mutations(events), events

    for number, (text, error, status) in enumerate((
        ("git ls-remote", "fatal: Authentication failed for 'https://github.com/nana-fox/cchouse.git/'", 128),
        ("git ls-remote", "remote: Repository not found.\nfatal: repository 'https://github.com/nana-fox/cchouse.git/' not found", 128),
        ("git ls-remote", "Permission denied (publickey).\nfatal: Could not read from remote repository.", 128),
        ("git ls-remote", "error: RPC failed; HTTP 403 curl 22 The requested URL returned error: 403\nfatal: early EOF", 128),
        ("git ls-remote", "fatal: unable to access 'https://github.com/': SSL certificate problem: unable to get local issuer certificate", 128),
        ("git ls-remote", "", 128),
        ("releases/latest", "gh: Not Found (HTTP 404)", 1),
        ("releases/latest", "gh: Bad credentials (HTTP 401)", 1),
        ("releases/latest", "gh: API rate limit exceeded (HTTP 403)", 1),
        ("releases/latest", 'Get "https://api.github.com/": tls: failed to verify certificate: x509: certificate signed by unknown authority', 1),
    )):
        later(f"refusal-{number}", check_refused_read, f"refusal-{number}", text, error, status)

    # Over SSH git blames access rights for a plain timeout as well.
    def check_outage_ssh():
        result, events, state, log = outage("outage-ssh", ["git ls-remote", 1, "ssh: connect to host github.com port 22: Operation timed out\n"
            "fatal: Could not read from remote repository.\n\nPlease make sure you have the correct access rights\nand the repository exists.", 128, "before"])
        assert result.returncode == 0 and state["public"], result

    later("outage-ssh", check_outage_ssh)
    passed("PASS reads survive short outages with logged, bounded retries; other failures stop at once")

    # Tag push: repeated only after the remote is seen without the tag, accepted when it already has ours.
    def check_outage_push():
        result, events, state, log = outage("outage-push", [create_tag, 1, tls, 128, "before"])
        assert result.returncode == 0 and state["public"] and count(events, create_tag) == 2, (result, events)
        pushes = [i for i, event in enumerate(events) if create_tag in " ".join(event)]
        assert any(event[:2] == ["git", "ls-remote"] for event in events[pushes[0]:pushes[1]]), events
        assert "tag push did not reach GitHub" in log, log

    later("outage-push", check_outage_push)
    def check_outage_push_answer():
        result, events, state, _ = outage("outage-push-answer", [create_tag, 1, tls, 128, "after"])
        assert result.returncode == 0 and state["public"] and count(events, create_tag) == 1, (result, events)

    later("outage-push-answer", check_outage_push_answer)
    def check_wrong_tag_after_push_lost():
        result, events, state, _ = outage("wrong-tag-after-push-lost", [create_tag, 1, tls, 128, "after"])
        assert result.returncode != 0 and count(events, create_tag) == 1 and not count(events, "gh release create"), (result, events)
        assert rolled_back(state), state

    later("wrong-tag-after-push-lost", check_wrong_tag_after_push_lost)
    def check_refused_push():
        result, events, state, _ = outage("refused-push", [create_tag, 1, "remote: error: GH013\nThe requested URL returned error: 403", 1, "before"])
        assert result.returncode != 0 and count(events, create_tag) == 1 and rolled_back(state), (result, events)

    later("refused-push", check_refused_push)
    def check_outage_push_lasts():
        result, events, state, _ = outage("outage-push-lasts", [create_tag, 99, tls, 128, "before"])
        assert result.returncode != 0 and count(events, create_tag) == 3 and rolled_back(state), (result, events)

    later("outage-push-lasts", check_outage_push_lasts)

    # Draft upload: never sent twice. A complete draft whose answer was lost passes the normal checks, anything else stops.
    def check_outage_create_answer():
        result, events, state, _ = outage("outage-create-answer", ["gh release create", 1, eof, 1, "after"])
        assert result.returncode == 0 and state["public"] and count(events, "gh release create") == 1, (result, events)

    later("outage-create-answer", check_outage_create_answer)
    def check_outage_create():
        result, events, state, _ = outage("outage-create", ["gh release create", 1, eof, 1, "before"])
        assert result.returncode != 0 and count(events, "gh release create") == 1 and rolled_back(state), (result, events)
        published(resume("outage-create", "resumed"), 0)

    later("outage-create", check_outage_create)
    def check_bad_asset_lost():
        result, events, state, _ = outage(f"bad-asset-{name}-lost", ["gh release create", 1, eof, 1, "after"])
        assert result.returncode != 0 and "draft assets must be exactly" in result.stderr and rolled_back(state), (result, state)

    later("bad-asset-lost", check_bad_asset_lost)

    # Promotion: repeated only while the draft is still a draft and still newer than Latest.
    def check_outage_promotion():
        result, events, state, log = outage("outage-promotion", ["--method PATCH", 1, eof, 1, "before"])
        assert result.returncode == 0 and state["public"] and count(events, "--method PATCH") == 2, (result, events)
        assert "promotion did not reach GitHub" in log, log

    later("outage-promotion", check_outage_promotion)
    def check_outage_promotion_answer():
        result, events, state, _ = outage("outage-promotion-answer", ["--method PATCH", 1, eof, 1, "after"])
        assert result.returncode == 0 and state["public"] and count(events, "--method PATCH") == 1, (result, events)

    later("outage-promotion-answer", check_outage_promotion_answer)
    def check_latest_moved_after_lost_promotion():
        result, events, state, _ = outage("latest-moved-after-lost-promotion", ["--method PATCH", 1, eof, 1, "before"])
        assert result.returncode != 0 and "strictly newer than current Latest" in result.stderr, result
        assert count(events, "--method PATCH") == 1 and rolled_back(state), (events, state)

    later("latest-moved-after-lost-promotion", check_latest_moved_after_lost_promotion)
    def check_change_while_waiting(change, message):
        case = "promotion-wait-" + change
        result, events, state, log = outage(case, ["--method PATCH", 1, eof, 1, "before"])
        assert "promotion did not reach GitHub" in log and (root / case / "state.json.wait").exists()
        assert count(events, "--method PATCH") == 1 and not state["public"], (case, events, state)
        assert result.returncode != 0 and message in result.stderr, (case, result)
        if change in ("tag", "marker"):
            assert state["draft"] and state["remote"] and count(events, "--method DELETE") == 0, state
        else:
            assert rolled_back(state), state
    for change, message in (
        ("asset", "draft assets must be exactly"),
        ("read", "draft assets must be exactly"),
        ("tag", "remote tag changed before promotion"),
        ("notes", "draft release notes changed on readback"),
        ("marker", "unable to identify owned release draft"),
    ):
        later(f"promotion-wait-{change}", check_change_while_waiting, change, message)
    passed("PASS asset, tag, notes and ownership changes during promotion backoff prevent a second PATCH")
    def check_outage_promotion_lasts():
        result, events, state, _ = outage("outage-promotion-lasts", ["--method PATCH", 99, eof, 1, "before"])
        assert result.returncode != 0 and count(events, "--method PATCH") == 3 and rolled_back(state), (result, events)

    later("outage-promotion-lasts", check_outage_promotion_lasts)

    # Deletions during rollback are not repeated. The candidate stays and a resume reconciles what is left.
    def check_outage_rollback():
        result, events, state, _ = outage("outage-rollback", ["--method PATCH", 99, eof, 1, "before"], ["--method DELETE", 1, eof, 1, "before"])
        assert result.returncode != 0 and "rollback could not finish" in result.stderr, result
        assert count(events, "--method DELETE") == 1 and state["draft"] and state["remote"], (events, state)
        published(resume("outage-rollback", "resumed"), 0)

    later("outage-rollback", check_outage_rollback)
    passed("PASS interrupted tag push, upload and promotion reconcile with GitHub and are never repeated blindly")

    settle()
    # --auto-l2 offline stub tests (6 groups).
    gate_nodes = root / "gate-nodes.conf"
    gate_nodes.write_text("exit=socks5://fixture_user:fixture_pass@192.0.2.55:1080\n")
    gate_nodes.chmod(0o600)
    gate_nodes_wide = root / "gate-nodes-wide.conf"
    gate_nodes_wide.write_text("exit=socks5://fixture_user:fixture_pass@192.0.2.55:1080\n")
    gate_nodes_wide.chmod(0o644)
    gate_nodes_sym = root / "gate-nodes-sym.conf"
    gate_nodes_sym.symlink_to(gate_nodes)
    gate_nodes_empty = root / "gate-nodes-empty.conf"
    gate_nodes_empty.write_text("")
    gate_nodes_empty.chmod(0o600)

    def set_l2_stub(mode, trace=None, tree=root, **extra):
        cfg = {
            "mode": mode,
            "trace": str(trace) if trace else None,
            "commit": commit,
            "disk_id": runtime["disk_id"],
            "base_version": runtime["manifest_version"],
            "disk_sha": "e" * 64,
            **extra,
        }
        (tree / "scripts/m1-gate-stub-config.json").write_text(json.dumps(cfg))

    # 1. Success path: stub writes 0600 m1-result.json + m1-result.md; strict env -i whitelist,
    #    cloned DMG digest match, and log isolation under $evidence (never $artifacts).
    l2_trace = root / "auto-l2-success-trace.json"
    set_l2_stub("pass", trace=l2_trace)
    l2_ok, l2_out, l2_events, l2_state = run(
        "auto-l2-success",
        publish=True,
        extra_flags=("--auto-l2",),
        auto_writer=False,
        evidence_timeout=10,  # Allow a cold Python start. The hung-stub case tests the deadline.
        CCH_GATE_NODES=str(gate_nodes),
        CCHOUSE_HOME=str(root / "leaked-home"),
        CCH_GATEWAY_LIB_DIR=str(root / "leaked-gw"),
        CCH_NETHELPER=str(root / "leaked-nethelper"),
    )
    assert l2_ok.returncode == 0 and l2_state["public"], (l2_ok, l2_state)
    traces = json.loads(l2_trace.read_text())
    assert len(traces) == 1, traces
    t = traces[0]
    assert t["argv"] == ["L2"], t
    assert t["env"].get("CCH_BACKGROUND") == "1", t["env"]
    assert t["env"].get("CCH_GATE_NODES") == str(gate_nodes), t["env"]
    for forbidden in ("SPARKLE_ED_KEY_FILE", "CCHOUSE_HOME", "CCH_GATEWAY_LIB_DIR",
                      "CCH_NETHELPER", "CCH_GUESTD_DIR", "CCH_RELEASE_BUILD_MARKER",
                      "CODESIGN_IDENTITY", "NOTARY_PROFILE", "CCH_SPARKLE_ARCHIVE",
                      "CASE", "STATE", "EVENTS"):
        assert forbidden not in t["env"], (forbidden, t["env"])
    assert t["dmg_sha256"] == digest, t
    assert Path(t["dmg_path"]) != (l2_out / name), t["dmg_path"]
    round_dir = Path(t["env"]["CCH_GATE_REPORT_DIR"])
    assert round_dir.parent == (root / "auto-l2-success/evidence"), round_dir
    l2_log_file = round_dir / "m1-gate-l2.log"
    assert l2_log_file.is_file() and stat.S_IMODE(l2_log_file.stat().st_mode) == 0o600
    assert "stub-l2: running checks" in l2_log_file.read_text()
    assert not (l2_out / "m1-gate-l2.log").exists()
    l2_release_log = (l2_out / "release.log").read_text()
    assert "START l2" in l2_release_log and "END l2 rc=0" in l2_release_log, l2_release_log
    assert l2_release_log.index("START l2") < l2_release_log.index("START runtime-smoke")
    assert l2_release_log.index("END l2 rc=0") < l2_release_log.index("START acceptance")
    l2_rec = json.loads((l2_out / "release-acceptance.json").read_text())
    assert l2_rec["m1_gate"]["verdict"] == "PASS" and l2_rec["real_mac"]["m1_l2"] == "pass"
    print("PASS --auto-l2 success path, env whitelist, cloned DMG digest, and log isolation")

    # 2. Fast-fail path: stub exits 3 -> fails promptly without waiting for --evidence-timeout,
    #    prints log path & tail, does not tag or create draft.
    l2_fail_trace = root / "auto-l2-fail-trace.json"
    set_l2_stub("fail", trace=l2_fail_trace, exit_code=3)
    t_ff = time.monotonic()
    l2_ff, l2_ff_out, l2_ff_events, l2_ff_state = run(
        "auto-l2-fast-fail",
        publish=True,
        extra_flags=("--auto-l2",),
        auto_writer=False,
        evidence_timeout=60,
        CCH_GATE_NODES=str(gate_nodes),
    )
    ff_elapsed = time.monotonic() - t_ff  # Waiting out --evidence-timeout would take over 60s.
    assert l2_ff.returncode != 0 and ff_elapsed < 45.0, (l2_ff, ff_elapsed)
    assert "m1-gate-l2.log" in l2_ff.stderr and "stub-l2: diagnostic failure tail" in l2_ff.stderr, l2_ff.stderr
    assert not git_mutations(l2_ff_events) and not any(l2_ff_state[k] for k in ("local", "remote", "draft", "public")), (l2_ff_events, l2_ff_state)
    assert "START l2" in (l2_ff_out / "release.log").read_text()
    assert "END l2 rc=3" in (l2_ff_out / "release.log").read_text()
    assert (l2_ff_out / "release-state").is_file()
    print("PASS --auto-l2 fast-fail exits immediately on non-zero L2 without tagging")

    # 3. SIGINT cleanup path: stub installs a TERM trap that sleeps 12s (> old 10s stop_jobs cap),
    #    reaps a detached-pgroup child (os.setpgid(0, 0)), removes its marker, and exits cleanly.
    sig_area = root / "auto-l2-sigint"
    sig_area.mkdir()
    sig_out = sig_area / "output"
    sig_proof = sig_area / "evidence"
    sig_proof.mkdir(mode=0o700)
    sig_notes = sig_area / "notes.md"
    sig_notes.write_text("## Release fixture\n\n- Tested candidate\n")
    sig_state = sig_area / "state.json"
    sig_state.write_text(json.dumps(dict(local=False, remote=False, draft=False, public=False)))
    sig_events = sig_area / "events.jsonl"
    sig_events.touch()
    sig_pids = sig_area / "l2.pids"
    sig_ready = sig_area / "l2.ready"
    sig_marker = sig_area / "l2.marker"
    set_l2_stub("hang_trap", pids=str(sig_pids), ready=str(sig_ready), marker=str(sig_marker), grace_sleep=12)
    sig_tree = checkout(sig_area)
    (sig_tree / "app/Resources/Info.plist").write_bytes(plistlib.dumps(dict(info, SUPublicEDKey=ed_pub_b64)))
    sig_smoke = json.dumps(dict(
        dmg_sha256=digest, app_commit=commit,
        runtime=dict(disk_id=runtime["disk_id"], version=runtime["manifest_version"], guestd_commit=commit),
        kind="packaged-runtime-smoke", mode="full",
        scenarios=dict(layout_2_refusal="pass", fresh_install="pass"),
    ))
    sig_env = dict(
        os.environ,
        PATH=f"{root}/tools:{os.environ['PATH']}",
        CASE="auto-l2-sigint",
        FINAL_OUT=str(sig_out),
        CODESIGN_IDENTITY="Developer ID Application: Fixture",
        NOTARY_PROFILE="fixture-notary",
        SPARKLE_ED_KEY_FILE=str(ed_key),
        CCH_SPARKLE_ARCHIVE=str(sparkle_archive),
        CCH_GATE_NODES=str(gate_nodes),
        STATE=str(sig_state),
        EVENTS=str(sig_events),
        TEST_TAG=tag,
        TEST_PUBLISH="1",
        TEST_PRIVACY_AUDIT=str(source / "scripts/privacy-audit.py"),
        MOCK_SMOKE_RECEIPT=sig_smoke,
        EXPECTED_SMOKE_MODE="full",
        EXPECTED_GUEST_BUILD=commit,
    )
    sig_env.pop("CCH_ALLOW_ADHOC", None)
    sig_proc = subprocess.Popen(
        ["bash", sig_tree / "scripts/release.sh", tag, "--publish", "--wait-for-m1",
         "--m1-evidence", sig_proof, "--notes-file", sig_notes, "--out", sig_out, "--auto-l2"],
        stdin=subprocess.DEVNULL, env=sig_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    # Only a hang guard, like run(): the whole build runs before L2 starts and is slow under full CPU load.
    sig_deadline = time.monotonic() + 70.0
    while time.monotonic() < sig_deadline and not sig_ready.exists():
        if sig_proc.poll() is not None:
            out_s, err_s = sig_proc.communicate()
            raise AssertionError(f"release.sh exited before L2 started: rc={sig_proc.returncode}\n{out_s}\n{err_s}")
        time.sleep(0.05)
    assert sig_ready.exists() and sig_marker.exists(), "L2 stub did not reach ready state"
    l2_pids_list = [int(line) for line in sig_pids.read_text().splitlines() if line.strip()]
    assert len(l2_pids_list) == 2, l2_pids_list
    t_sig = time.monotonic()
    sig_proc.send_signal(signal.SIGINT)
    sig_proc.wait(timeout=30)
    sig_elapsed = time.monotonic() - t_sig
    assert sig_proc.returncode != 0 and 11.0 <= sig_elapsed < 25.0, (sig_proc.returncode, sig_elapsed)
    assert not sig_marker.exists(), "L2 TERM cleanup was killed before finishing (marker still exists)"
    for pid in l2_pids_list:
        for _ in range(30):
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            time.sleep(0.05)
        else:
            raise AssertionError(f"L2 process {pid} survived SIGINT cleanup")
    print("PASS --auto-l2 SIGINT allows >10s L2 graceful cleanup and reaps detached-pgroup children")

    # 3b. Timeout path: hung L2 is stopped once --evidence-timeout elapses and logs END l2 rc=timeout.
    to_pids = root / "auto-l2-timeout.pids"
    to_ready = root / "auto-l2-timeout.ready"
    set_l2_stub("hang", pids=str(to_pids), ready=str(to_ready))
    t_to = time.monotonic()
    to_res, to_out, to_events, to_state = run(
        "auto-l2-timeout",
        publish=True,
        extra_flags=("--auto-l2",),
        auto_writer=False,
        evidence_timeout=3,
        CCH_GATE_NODES=str(gate_nodes),
    )
    to_elapsed = time.monotonic() - t_to
    assert to_res.returncode != 0 and "auto-l2 timed out" in to_res.stderr, (to_res, to_elapsed)
    assert to_elapsed < 45.0, to_elapsed  # Needing SIGKILL after the 60s grace would take over 63s.
    assert "m1-gate-l2.log" in to_res.stderr and "stub-l2: hanging intentionally" in to_res.stderr, to_res.stderr
    assert "END l2 rc=timeout" in (to_out / "release.log").read_text()
    assert not git_mutations(to_events) and not any(to_state[k] for k in ("local", "remote", "draft", "public"))
    assert to_pids.is_file()
    for pid in [int(line) for line in to_pids.read_text().splitlines() if line.strip()]:
        for _ in range(30):
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            time.sleep(0.05)
        else:
            raise AssertionError(f"Timed-out L2 process {pid} survived stop_l2_job")
    print("PASS --auto-l2 enforces --evidence-timeout, stops hung L2 cleanly, and logs END l2 rc=timeout")

    # 4. Argument boundary checks: light tier, --dry-run, --abort, or missing --wait-for-m1/--m1-evidence.
    for case, publish_flag, extra, msg, kw in [
        ("light-auto-l2", True, ("--auto-l2",), "--auto-l2", {"CCH_GATE_NODES": str(gate_nodes)}),
        ("auto-l2-light-override", True, ("--tier", "light", "--reason", "display-only change", "--auto-l2"), "--auto-l2", {"CCH_GATE_NODES": str(gate_nodes)}),
        ("auto-l2-dry-run", False, ("--dry-run", "--auto-l2"), "--auto-l2", {"CCH_GATE_NODES": str(gate_nodes)}),
        ("auto-l2-no-wait", True, ("--auto-l2",), "--wait-for-m1", {"wait_for_m1": False, "CCH_GATE_NODES": str(gate_nodes)}),
        ("auto-l2-no-evidence", True, ("--auto-l2",), "private M1 evidence", {"m1_evidence": False, "CCH_GATE_NODES": str(gate_nodes)}),
    ]:
        res, out_d, ev, _ = run(case, publish=publish_flag, extra_flags=extra, auto_writer=False, **kw)
        assert res.returncode != 0 and msg in res.stderr, (case, res)
        assert not out_d.exists() and not git_mutations(ev) and "built-rust" not in res.stdout, (case, res)
    # --abort with --auto-l2 must also be rejected.
    abort_res = subprocess.run(
        ["bash", root / "scripts/release.sh", tag, "--abort", "--out", l2_ff_out, "--auto-l2"],
        stdin=subprocess.DEVNULL, env=dict(os.environ, PATH=f"{root}/tools:{os.environ['PATH']}",
                                           CASE="auto-l2-abort", STATE=str(root / "auto-l2-fast-fail/state.json"),
                                           EVENTS=str(root / "auto-l2-fast-fail/events.jsonl"), TEST_TAG=tag,
                                           CCH_GATE_NODES=str(gate_nodes)),
        text=True, capture_output=True, timeout=15,
    )
    assert abort_res.returncode != 0 and "--auto-l2" in abort_res.stderr, abort_res
    print("PASS --auto-l2 rejects light tier, --dry-run, --abort and missing heavy proof options")

    # 5. Preflight CCH_GATE_NODES validation: missing, 0644, symlink, empty all fail before build.
    for case, nodes_val, msg in [
        ("auto-l2-nodes-unset", "", "CCH_GATE_NODES is required"),
        ("auto-l2-nodes-wide", str(gate_nodes_wide), "mode 0600"),
        ("auto-l2-nodes-sym", str(gate_nodes_sym), "regular file"),
        ("auto-l2-nodes-empty", str(gate_nodes_empty), "must not be empty"),
    ]:
        res, out_d, ev, _ = run(case, publish=True, extra_flags=("--auto-l2",), auto_writer=False, CCH_GATE_NODES=nodes_val)
        assert res.returncode != 0 and msg in res.stderr, (case, res)
        assert not out_d.exists() and not git_mutations(ev) and "built-rust" not in res.stdout, (case, res)
    print("PASS --auto-l2 preflight rejects missing, 0644, symlink, and empty CCH_GATE_NODES before build")

    # 6. --resume --auto-l2 path: relaunches L2 when evidence is missing/stale and skips relaunch when valid.
    # 6a. Resume from the fast-failed checkpoint (m1-result.json missing) -> auto-launches L2 and publishes.
    resume_trace = root / "auto-l2-resume-trace.json"
    set_l2_stub("pass", trace=resume_trace, tree=root / "auto-l2-fast-fail/tree")
    l2_ff_state_path = root / "auto-l2-fast-fail/state.json"
    l2_ff_events_path = root / "auto-l2-fast-fail/events.jsonl"
    prior_ff_events = len(l2_ff_events_path.read_text().splitlines())
    resume_env = dict(
        os.environ,
        PATH=f"{root}/tools:{os.environ['PATH']}",
        CASE="auto-l2-resume-missing",
        FINAL_OUT=str(l2_ff_out),
        CODESIGN_IDENTITY="Developer ID Application: Fixture",
        NOTARY_PROFILE="fixture-notary",
        SPARKLE_ED_KEY_FILE=str(ed_key),
        CCH_SPARKLE_ARCHIVE=str(sparkle_archive),
        CCH_GATE_NODES=str(gate_nodes),
        STATE=str(l2_ff_state_path),
        EVENTS=str(l2_ff_events_path),
        TEST_TAG=tag,
        TEST_PUBLISH="1",
        TEST_PRIVACY_AUDIT=str(source / "scripts/privacy-audit.py"),
        EXPECTED_GUEST_BUILD=commit,
    )
    resume_env.pop("CCH_ALLOW_ADHOC", None)
    resume_res = subprocess.run(
        ["bash", l2_ff_out.parent / "tree/scripts/release.sh", tag, "--resume", "--out", l2_ff_out, "--auto-l2", "--evidence-timeout", "5"],
        stdin=subprocess.DEVNULL, env=resume_env, text=True, capture_output=True, timeout=30,
    )
    assert resume_res.returncode == 0, resume_res
    assert "reached-tests" not in resume_res.stdout and "built-rust" not in resume_res.stdout, resume_res.stdout
    resume_ev = [json.loads(line) for line in l2_ff_events_path.read_text().splitlines()[prior_ff_events:]]
    assert not any(e[:3] == ["xcrun", "notarytool", "submit"] for e in resume_ev), resume_ev
    assert not any(e[:2] == ["hdiutil", "create"] for e in resume_ev), resume_ev
    assert json.loads(l2_ff_state_path.read_text())["public"] is True
    r_traces = json.loads(resume_trace.read_text())
    assert len(r_traces) == 1 and r_traces[0]["dmg_sha256"] == digest and r_traces[0]["env"].get("CCH_BACKGROUND") == "1", r_traces
    assert Path(r_traces[0]["dmg_path"]) != (l2_ff_out / name), r_traces[0]["dmg_path"]
    assert "END l2 rc=0" in (l2_ff_out / "release.log").read_text()

    # 6b. Resume when valid L2 evidence already exists -> does NOT relaunch L2.
    skip_trace = root / "auto-l2-resume-skip-trace.json"
    set_l2_stub("pass", trace=skip_trace, tree=root / "upload-fails/tree")
    upload_fail_out = root / "upload-fails/output"
    upload_fail_state = root / "upload-fails/state.json"
    upload_fail_events = root / "upload-fails/events.jsonl"
    assert (upload_fail_out / "release-state").is_file()
    skip_env = dict(
        resume_env,
        CASE="auto-l2-resume-skip",
        FINAL_OUT=str(upload_fail_out),
        STATE=str(upload_fail_state),
        EVENTS=str(upload_fail_events),
    )
    skip_res = subprocess.run(
        ["bash", upload_fail_out.parent / "tree/scripts/release.sh", tag, "--resume", "--out", upload_fail_out, "--auto-l2", "--evidence-timeout", "5"],
        stdin=subprocess.DEVNULL, env=skip_env, text=True, capture_output=True, timeout=30,
    )
    assert skip_res.returncode == 0, skip_res
    assert json.loads(upload_fail_state.read_text())["public"] is True
    assert not skip_trace.exists(), f"L2 should not have been relaunched when valid evidence already exists: {skip_trace.read_text()}"

    # 6c. Resume when existing m1-result.json has wrong DMG digest -> relaunches L2 and succeeds.
    stale_trace = root / "auto-l2-resume-stale-trace.json"
    set_l2_stub("pass", trace=stale_trace, tree=root / "promotion-fails/tree")
    stale_out = root / "promotion-fails/output"
    stale_state = root / "promotion-fails/state.json"
    stale_events = root / "promotion-fails/events.jsonl"
    stale_evidence = Path((stale_out / "release-state").read_text().splitlines()[8])
    bad_json = json.loads((stale_evidence / "m1-result.json").read_text())
    bad_json["dmg_sha256"] = "0" * 64
    (stale_evidence / "m1-result.json").write_text(json.dumps(bad_json))
    (stale_evidence / "m1-result.json").chmod(0o600)
    stale_env = dict(
        resume_env,
        CASE="auto-l2-resume-stale",
        FINAL_OUT=str(stale_out),
        STATE=str(stale_state),
        EVENTS=str(stale_events),
    )
    stale_res = subprocess.run(
        ["bash", stale_out.parent / "tree/scripts/release.sh", tag, "--resume", "--out", stale_out, "--auto-l2", "--evidence-timeout", "5"],
        stdin=subprocess.DEVNULL, env=stale_env, text=True, capture_output=True, timeout=30,
    )
    assert stale_res.returncode == 0, stale_res
    assert "existing L2 evidence rejected:" in stale_res.stderr, stale_res.stderr
    assert json.loads(stale_state.read_text())["public"] is True
    s_traces = json.loads(stale_trace.read_text())
    assert len(s_traces) == 1 and s_traces[0]["dmg_sha256"] == digest, s_traces

    # 6d. Resume when existing m1-result.json is corrupted non-JSON -> prints rejection reason, relaunches L2, succeeds.
    corrupt_trace = root / "auto-l2-resume-corrupt-trace.json"
    set_l2_stub("pass", trace=corrupt_trace, tree=root / "notes-readback/tree")
    corrupt_out = root / "notes-readback/output"
    corrupt_state = root / "notes-readback/state.json"
    corrupt_events = root / "notes-readback/events.jsonl"
    corrupt_evidence = Path((corrupt_out / "release-state").read_text().splitlines()[8])
    (corrupt_evidence / "m1-result.json").write_text("{corrupted non-json")
    (corrupt_evidence / "m1-result.json").chmod(0o600)
    corrupt_env = dict(
        resume_env,
        CASE="auto-l2-resume-corrupt",
        FINAL_OUT=str(corrupt_out),
        STATE=str(corrupt_state),
        EVENTS=str(corrupt_events),
    )
    corrupt_res = subprocess.run(
        ["bash", corrupt_out.parent / "tree/scripts/release.sh", tag, "--resume", "--out", corrupt_out, "--auto-l2", "--evidence-timeout", "5"],
        stdin=subprocess.DEVNULL, env=corrupt_env, text=True, capture_output=True, timeout=30,
    )
    assert corrupt_res.returncode == 0, corrupt_res
    assert "existing L2 evidence rejected:" in corrupt_res.stderr, corrupt_res.stderr
    assert json.loads(corrupt_state.read_text())["public"] is True
    c_traces = json.loads(corrupt_trace.read_text())
    assert len(c_traces) == 1 and c_traces[0]["dmg_sha256"] == digest, c_traces

    # 6e & 6f. Resume with 0755 or missing evidence directory -> fails closed without launching L2.
    bad_ev_trace = root / "auto-l2-resume-badev-trace.json"
    set_l2_stub("pass", trace=bad_ev_trace, tree=root / "tag-response-lost/tree")
    bad_ev_out = root / "tag-response-lost/output"
    bad_ev_state = root / "tag-response-lost/state.json"
    bad_ev_events = root / "tag-response-lost/events.jsonl"
    bad_ev_dir = Path((bad_ev_out / "release-state").read_text().splitlines()[8])
    bad_ev_env = dict(
        resume_env,
        CASE="auto-l2-resume-badev",
        FINAL_OUT=str(bad_ev_out),
        STATE=str(bad_ev_state),
        EVENTS=str(bad_ev_events),
    )
    bad_ev_dir.chmod(0o755)
    wide_ev_res = subprocess.run(
        ["bash", bad_ev_out.parent / "tree/scripts/release.sh", tag, "--resume", "--out", bad_ev_out, "--auto-l2", "--evidence-timeout", "5"],
        stdin=subprocess.DEVNULL, env=bad_ev_env, text=True, capture_output=True, timeout=30,
    )
    assert wide_ev_res.returncode != 0 and "resumed --auto-l2 requires the original private M1 evidence directory" in wide_ev_res.stderr, wide_ev_res
    assert not bad_ev_trace.exists()
    shutil.rmtree(bad_ev_dir)
    miss_ev_res = subprocess.run(
        ["bash", bad_ev_out.parent / "tree/scripts/release.sh", tag, "--resume", "--out", bad_ev_out, "--auto-l2", "--evidence-timeout", "5"],
        stdin=subprocess.DEVNULL, env=bad_ev_env, text=True, capture_output=True, timeout=30,
    )
    assert miss_ev_res.returncode != 0 and "resumed --auto-l2 requires the original private M1 evidence directory" in miss_ev_res.stderr, miss_ev_res
    assert not bad_ev_trace.exists()
    print("PASS --auto-l2 --resume handles missing, mismatched, corrupted JSON, valid skip, and bad evidence dir")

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

    # Exercise real build-app.sh signing policy across ad-hoc, local self-signed, bogus-OU self-signed,
    # and Apple-issued signing identities.
    import zipfile

    sign_repo = root / "build-app-sign"
    for d in (
        "app/scripts",
        "app/Resources",
        "app/Sources/CCHGatewayC/include",
        "cli",
        "guest-image/files",
        "guest-image/cchbin",
        "rust/cch-gateway/include",
        "scripts",
    ):
        (sign_repo / d).mkdir(parents=True)
    shutil.copy2(source / "app/scripts/build-app.sh", sign_repo / "app/scripts/build-app.sh")
    shutil.copy2(source / "app/Resources/Info.plist", sign_repo / "app/Resources/Info.plist")
    shutil.copy2(source / "app/Resources/cchouse.entitlements", sign_repo / "app/Resources/cchouse.entitlements")
    shutil.copy2(source / "app/Resources/Packages.gz", sign_repo / "app/Resources/Packages.gz")
    (sign_repo / "app/Resources/runtime-manifest.json").write_text("{}")
    (sign_repo / "app/Resources/legacy-runtime.json").write_text('{"fixture":"legacy"}')
    (sign_repo / "app/Resources/AppIcon.icns").write_bytes(b"icns")
    (sign_repo / "rust/cch-gateway/include/cch_gateway.h").write_text("/* h */\n")
    (sign_repo / "app/Sources/CCHGatewayC/include/cch_gateway.h").write_text("/* h */\n")
    for gf in ("cch-ime-bridge", "cch-ime-session"):
        p = sign_repo / "guest-image/files" / gf
        p.write_text("#!/bin/sh\n")
        p.chmod(0o755)
    for gc in ("cch-upgrade", "cch-set-color-scheme"):
        p = sign_repo / "guest-image/cchbin" / gc
        p.write_text("#!/bin/sh\n")
        p.chmod(0o755)
    hook_check = sign_repo / "scripts/check-release-test-hooks.sh"
    hook_check.write_text("#!/usr/bin/env bash\nexit 0\n")
    hook_check.chmod(0o755)

    stub_src = sign_repo / "stub.c"
    stub_bin = sign_repo / "stub-arm64"
    stub_src.write_text("int main(void) { return 0; }\n")
    subprocess.run(["/usr/bin/clang", "-arch", "arm64", str(stub_src), "-o", str(stub_bin)], check=True, capture_output=True)
    subprocess.run(["codesign", "--remove-signature", str(stub_bin)], capture_output=True)

    sign_lib = sign_repo / "lib"
    sign_lib.mkdir()
    (sign_lib / "libcch_gateway.a").write_bytes(b"!<arch>\n")
    nethelper = sign_lib / "cch-nethelper"
    shutil.copyfile(stub_bin, nethelper)
    nethelper.chmod(0o755)

    sign_guest = sign_repo / "guest"
    sign_guest.mkdir()
    for gb in ("cch-guestd", "cch-open-url"):
        p = sign_guest / gb
        p.write_bytes(guest_fixture)
        p.chmod(0o755)

    swift_bin = sign_repo / "swift-bin"
    sparkle_fw = swift_bin / "Sparkle.framework"
    (sparkle_fw / "Versions/B/Updater.app/Contents/MacOS").mkdir(parents=True)
    (sparkle_fw / "Versions/B/XPCServices").mkdir(parents=True)
    (sparkle_fw / "Versions/Current").symlink_to("B")
    (sparkle_fw / "Sparkle").symlink_to("Versions/Current/Sparkle")
    for bin_path in (
        swift_bin / "cchouse",
        swift_bin / "cch",
        sparkle_fw / "Versions/B/Autoupdate",
        sparkle_fw / "Versions/B/Sparkle",
        sparkle_fw / "Versions/B/Updater.app/Contents/MacOS/Updater",
    ):
        shutil.copyfile(stub_bin, bin_path)
        bin_path.chmod(0o755)

    xray_zip = sign_repo / "xray.zip"
    with zipfile.ZipFile(xray_zip, "w") as zf:
        zi = zipfile.ZipInfo("xray")
        zi.external_attr = 0o755 << 16
        zf.writestr(zi, "#!/bin/sh\necho 'Xray 26.11.9 (fixture)'\n")

    sign_tools = sign_repo / "tools"
    sign_tools.mkdir()
    sign_dispatch = sign_tools / "dispatch"
    sign_dispatch.write_text(r'''#!/usr/bin/env python3
import json, os, shutil, subprocess, sys
from pathlib import Path

tool, *args = [Path(sys.argv[0]).name, *sys.argv[1:]]
if tool == "curl":
    assert "--proto" in args and args[args.index("--proto") + 1] == "=https", args
    assert "--proto-redir" in args and args[args.index("--proto-redir") + 1] == "=https", args
    assert "--tlsv1.2" in args, args
    out_path = Path(args[args.index("-o") + 1])
    if os.environ.get("MOCK_XRAY_BAD_DOWNLOAD") == "1":
        out_path.write_bytes(b"corrupted xray archive")
    else:
        shutil.copyfile(os.environ["MOCK_XRAY_ZIP"], out_path)
    sys.exit(0)
elif tool == "shasum":
    if args[-1] == os.environ.get("MOCK_XRAY_ZIP") or (
        os.environ.get("MOCK_XRAY_BAD_DOWNLOAD") != "1" and Path(args[-1]).read_bytes() == Path(os.environ["MOCK_XRAY_ZIP"]).read_bytes()
    ):
        print("233f0c66681cd0726f81a6b2b6ed6a5710869e312047b522e46ed53035bebd26  " + args[-1])
        sys.exit(0)
    sys.exit(subprocess.call(["/usr/bin/shasum", *args]))
elif tool == "git":
    print("1" * 40)
elif tool == "swift":
    if "--show-bin-path" in args:
        print(os.environ["MOCK_SWIFT_BIN"])
elif tool == "xcrun":
    if args == ["--show-sdk-version"]:
        print("15.0")
elif tool == "otool":
    if args[:1] == ["-l"]:
        print("cmd LC_BUILD_VERSION\nsdk 15.0\nntools 0\ncmd LC_RPATH\npath @executable_path/../Frameworks (offset 12)")
    elif args[:1] == ["-L"]:
        print("\t@rpath/Sparkle.framework/Versions/B/Sparkle (compatibility version 1.0.0)")
elif tool == "install_name_tool":
    pass
elif tool == "security":
    print(os.environ.get("MOCK_SECURITY_IDENTITIES", ""))
elif tool == "codesign":
    with open(os.environ["MOCK_CS_LOG"], "a") as out:
        out.write(json.dumps(args) + "\n")
    if args[:1] == ["--display"]:
        sys.exit(1)
    if args[:1] == ["-d"]:
        print("com.apple.security.virtualization")
        sys.exit(0)
    if args[:1] == ["-dv"]:
        team = os.environ.get("MOCK_TEAM_ID", "not set")
        print(f"TeamIdentifier={team}", file=sys.stderr)
        sys.exit(0)
    if args[:2] == ["--verify", "-R=anchor apple generic"]:
        sys.exit(0 if os.environ.get("MOCK_APPLE_ANCHOR") == "1" else 1)
    sys.exit(0)
''')
    sign_dispatch.chmod(0o755)
    for t in ("curl", "shasum", "git", "swift", "xcrun", "otool", "install_name_tool", "security", "codesign"):
        (sign_tools / t).symlink_to(sign_dispatch)

    def run_build_app(label, cli_args, team_id="not set", apple_anchor="0", identities="", extra_env=None):
        cs_log = sign_repo / f"{label}.codesign.jsonl"
        if cs_log.exists():
            cs_log.unlink()
        b_env = dict(
            os.environ,
            PATH=f"{sign_tools}:{os.environ['PATH']}",
            CCH_GATEWAY_LIB_DIR=str(sign_lib),
            CCH_GUESTD_DIR=str(sign_guest),
            CCH_XRAY_ZIP=str(xray_zip),
            MOCK_XRAY_ZIP=str(xray_zip),
            MOCK_SWIFT_BIN=str(swift_bin),
            MOCK_CS_LOG=str(cs_log),
            MOCK_TEAM_ID=team_id,
            MOCK_APPLE_ANCHOR=apple_anchor,
            MOCK_SECURITY_IDENTITIES=identities,
        )
        b_env.pop("CCH_DEV_CODESIGN_IDENTITY", None)
        if extra_env:
            b_env.update(extra_env)
        res = subprocess.run(
            ["bash", str(sign_repo / "app/scripts/build-app.sh"), *cli_args],
            env=b_env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        assert res.returncode == 0, (label, res.stdout, res.stderr)
        calls = [json.loads(line) for line in cs_log.read_text().splitlines()]
        force_calls = [c for c in calls if c[:1] == ["--force"]]
        return force_calls

    # 1. Default build (ad-hoc): never passes --options runtime.
    adhoc_calls = run_build_app("adhoc", [])
    legacy = sign_repo / "app/build/cchouse.app/Contents/Resources/legacy-runtime.json"
    assert legacy.read_bytes() == (sign_repo / "app/Resources/legacy-runtime.json").read_bytes()
    assert len(adhoc_calls) == 7, adhoc_calls
    assert all("--options" not in c and "runtime" not in c for c in adhoc_calls), adhoc_calls

    # 2. --dev with local self-signed "cchouse Local Dev" (TeamIdentifier=not set): never passes --options runtime.
    local_sha = "A" * 40
    local_calls = run_build_app(
        "dev-local",
        ["--dev"],
        team_id="not set",
        apple_anchor="0",
        identities=f'  1) {local_sha} "cchouse Local Dev"\n',
    )
    assert all("--options" not in c and "runtime" not in c for c in local_calls), local_calls
    assert all(c[c.index("--sign") + 1] == local_sha for c in local_calls), local_calls

    # 3. --dev with non-Apple self-signed cert that has an OU/TeamIdentifier: still never passes --options runtime.
    bogus_calls = run_build_app(
        "dev-bogus-ou",
        ["--dev"],
        team_id="LOCALFAKE1",
        apple_anchor="0",
        extra_env={"CCH_DEV_CODESIGN_IDENTITY": "Custom Self Signed"},
    )
    assert all("--options" not in c and "runtime" not in c for c in bogus_calls), bogus_calls

    # 4. --dev with real Apple Development identity (TeamIdentifier + anchor apple generic): passes --options runtime
    #    on every final inside-out signing call.
    apple_sha = "B" * 40
    apple_calls = run_build_app(
        "dev-apple",
        ["--dev"],
        team_id="LTLULSL8A2",
        apple_anchor="1",
        identities=f'  1) {apple_sha} "Apple Development: Fixture (LTLULSL8A2)"\n',
    )
    final_seven = apple_calls[-7:]
    assert [Path(c[-1]).name for c in final_seven] == [
        "cch", "cch-nethelper", "xray", "Autoupdate", "Updater.app", "Sparkle.framework", "cchouse-dev.app"
    ], final_seven
    assert all("--options" in c and "runtime" in c for c in final_seven), final_seven
    print("PASS build-app signs with --options runtime only for Apple-issued identities with a Team ID")

    # 5. build-app.sh Xray download must enforce --proto-redir '=https' and verify SHA-256 BEFORE moving into cache.
    xray_cache_dir = sign_repo / "app/.cache/xray/v26.11.9"
    shutil.rmtree(sign_repo / "app/.cache", ignore_errors=True)
    bad_dl_env = dict(
        os.environ,
        PATH=f"{sign_tools}:{os.environ['PATH']}",
        CCH_GATEWAY_LIB_DIR=str(sign_lib),
        CCH_GUESTD_DIR=str(sign_guest),
        MOCK_XRAY_ZIP=str(xray_zip),
        MOCK_XRAY_BAD_DOWNLOAD="1",
        MOCK_SWIFT_BIN=str(swift_bin),
        MOCK_CS_LOG=str(sign_repo / "bad-xray.codesign.jsonl"),
        MOCK_TEAM_ID="not set",
        MOCK_APPLE_ANCHOR="0",
    )
    bad_dl_env.pop("CCH_XRAY_ZIP", None)
    bad_dl = subprocess.run(
        ["bash", str(sign_repo / "app/scripts/build-app.sh")],
        env=bad_dl_env,
        capture_output=True,
        text=True,
        timeout=20,
    )
    assert bad_dl.returncode != 0 and "xray archive SHA-256 mismatch" in bad_dl.stderr, (bad_dl.stdout, bad_dl.stderr)
    assert not (xray_cache_dir / "Xray-macos-arm64-v8a.zip").exists(), list(xray_cache_dir.glob("*")) if xray_cache_dir.exists() else []
    assert not list(xray_cache_dir.glob("*")), list(xray_cache_dir.glob("*"))

    good_dl_env = dict(bad_dl_env, MOCK_XRAY_BAD_DOWNLOAD="0")
    good_dl = subprocess.run(
        ["bash", str(sign_repo / "app/scripts/build-app.sh")],
        env=good_dl_env,
        capture_output=True,
        text=True,
        timeout=20,
    )
    assert good_dl.returncode == 0, (good_dl.stdout, good_dl.stderr)
    assert (xray_cache_dir / "Xray-macos-arm64-v8a.zip").is_file()
    print("PASS build-app enforces --proto-redir '=https' and verifies Xray SHA-256 before caching")
PY
