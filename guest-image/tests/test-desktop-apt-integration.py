"""Run only in a disposable, privileged Debian 13 ARM64 container with no network."""

import hashlib
import json
import os
import runpy
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

assert os.getenv("CCH_TEST_DESKTOP_APT") == "1"
assert sorted(os.listdir("/sys/class/net")) == ["lo"]
assert subprocess.check_output(["dpkg", "--print-architecture"]).strip() == b"arm64"
assert not Path("/usr/bin/claude-desktop").exists()
helper = "/usr/local/bin/cch-desktop-package"
seed = Path(__file__).resolve().parents[1] / "files"
upgrade = runpy.run_path(str(seed.parent / "cchbin/cch-upgrade"))
Path(helper).write_bytes(upgrade["desktop_package"]((seed / "cch-desktop-package").read_bytes()))
Path(helper).chmod(0o755)
subprocess.run(["install", str(seed / "cch-policy-rc-placeholder"), "/usr/sbin/policy-rc.d"], check=True)
key = b"cchouse synthetic keyring bytes\n"
keyring = Path("/usr/share/keyrings/claude-desktop-archive-keyring.asc")

with tempfile.TemporaryDirectory() as temp:
    root = Path("/var/lib/cch-desktop")
    root.mkdir(mode=0o700)
    (root / "jobs").mkdir()
    stage = root / "stage"
    stage.mkdir()
    admission = root / "admission"
    admission.mkdir()
    permit = admission / "permit"
    (admission / "admission.lock").touch()

    def deb(name, version, arch, dependency="", fail_once=False, fail_unpack=False):
        source = root / f"{name}-{version}"
        meta = source / "DEBIAN"
        meta.mkdir(parents=True)
        (meta / "control").write_text(
            f"Package: {name}\nVersion: {version}\nArchitecture: {arch}\n{dependency}"
            "Maintainer: Example <fixture@example.invalid>\nDescription: synthetic desktop fixture\n")
        if name == "claude-desktop":
            binary = source / "usr/lib/claude-desktop"
            binary.mkdir(parents=True)
            shutil.copyfile("/bin/true", binary / "app")
            shutil.copyfile("/bin/true", binary / "chrome-sandbox")
            (binary / "app").chmod(0o755)
            (binary / "chrome-sandbox").chmod(0o4755)
            commands = source / "usr/bin"
            commands.mkdir(parents=True)
            (commands / name).symlink_to("/usr/lib/claude-desktop/app")
            interrupted = ("if [ ! -e /var/lib/cch-fixture-configured ]; then "
                           "touch /var/lib/cch-fixture-configured; kill -KILL \"$PPID\"; exit 1; fi\n" if fail_once else "")
            (meta / "postinst").write_text("#!/bin/sh\nset -eu\n" + interrupted +
                "rc=0; /usr/sbin/policy-rc.d || rc=$?; test \"$rc\" = 101\n"
                "test \"$(ls /sys/class/net)\" = lo\n"
                "test ! -S /run/dbus/system_bus_socket\n"
                ". /etc/default/claude-desktop\n"
                "test \"$CLAUDE_DESKTOP_ADD_REPO\" = false\n"
                "mkdir -p /usr/share/keyrings\n"
                "printf 'cchouse synthetic keyring bytes\\n' > "
                "/usr/share/keyrings/claude-desktop-archive-keyring.asc\n")
            (meta / "postinst").chmod(0o755)
            if fail_unpack:
                (meta / "preinst").write_text("#!/bin/sh\nset -eu\n"
                    "if [ ! -e /var/lib/cch-fixture-unpacked ]; then\n"
                    "  touch /var/lib/cch-fixture-unpacked; kill -KILL \"$PPID\"; exit 1\nfi\n")
                (meta / "preinst").chmod(0o755)
            (meta / "postrm").write_text("#!/bin/sh\nset -eu\n"
                "if [ \"$1\" = remove ] && [ ! -e /var/lib/cch-fixture-removed ]; then\n"
                "  touch /var/lib/cch-fixture-removed; kill -KILL \"$PPID\"; exit 1\nfi\n"
                "if [ \"$1\" = remove ]; then rm -f /usr/share/keyrings/claude-desktop-archive-keyring.asc; fi\n")
            (meta / "postrm").chmod(0o755)
        bundle = root / "fixture.deb"
        subprocess.run(["dpkg-deb", "--build", source, bundle], check=True, stdout=subprocess.DEVNULL)
        data = bundle.read_bytes()
        sha = hashlib.sha256(data).hexdigest()
        bundle.rename(stage / (sha + ".deb"))
        return {"name": name, "version": version, "architecture": arch, "size": len(data), "sha256": sha}

    def invoke(job, flag, check=True):
        return subprocess.run([helper, flag, job * 32], check=check)

    def perform(job, manifest=None, old=None):
        id = job * 32
        local = root / "staging" / id
        plan = {"job_id": id, "work": str(root), "stage": str(local) if manifest else None, "manifest": manifest,
                "old_version": old, "expires": int(time.time()) + 240, "permit": str(permit)}
        plan["commit"] = None
        if manifest:
            local.mkdir(mode=0o700, parents=True)
            manifest_bytes = json.dumps(manifest).encode()
            (local / "manifest.json").write_bytes(manifest_bytes)
            (local / "manifest.json").chmod(0o600)
            for package in manifest["packages"]:
                name = package["sha256"] + ".deb"
                shutil.copyfile(stage / name, local / name)
            plan["commit"] = {"manifest_sha256": hashlib.sha256(manifest_bytes).hexdigest(),
                              "version": next(p["version"] for p in manifest["packages"] if p["name"] == "claude-desktop")}
        path = root / "jobs" / (id + ".plan")
        path.write_text(json.dumps(plan))
        path.chmod(0o600)
        start = int(Path("/proc/self/stat").read_text().rsplit(") ", 1)[1].split()[19])
        permit.write_text(json.dumps({"job_id": id, "pid": os.getpid(), "start": start}))
        assert invoke(job, "--recover", check=False).returncode == 1
        invoke(job, "--job")
        return result(job)

    def result(job):
        return json.loads((root / "jobs" / (job * 32 + ".result")).read_bytes())["installed"]

    def recover(job):
        permit.unlink(missing_ok=True)
        invoke(job, "--recover")
        return result(job)

    dependency = deb("cch-fixture-common", "1.0", "all")
    app = deb("claude-desktop", "1.0", "arm64", "Depends: cch-fixture-common (>= 1.0)\n")
    manifest = {"packages": [app, dependency], "base_packages": [],
                "keyring_sha256": hashlib.sha256(key).hexdigest()}
    installed = perform("1", manifest)
    assert len(installed["identities"]) == 2
    assert installed["keyring_sha256"] == manifest["keyring_sha256"]
    app = deb("claude-desktop", "1.1", "arm64", "Depends: cch-fixture-common (>= 1.0)\n", fail_once=True)
    manifest["packages"] = [app]
    manifest["base_packages"] = [dependency]
    try:
        perform("2", manifest, "1.0")
    except subprocess.CalledProcessError:
        assert (root / "jobs" / ("2" * 32 + ".writing")).is_file()
        listing = subprocess.check_output(["dpkg-query", "-L", "claude-desktop"], env={"LC_ALL": "C"})
        assert b"locally diverted to: /usr/bin/claude-desktop.cch-real\n" in listing
        assert subprocess.check_output(
            ["dpkg-divert", "--list", "/usr/bin/claude-desktop"], env={"LC_ALL": "C"}
        ) == b"local diversion of /usr/bin/claude-desktop to /usr/bin/claude-desktop.cch-real\n"
    else:
        raise AssertionError("expected an interrupted package configuration")
    staged_manifest = root / "staging" / ("2" * 32) / "manifest.json"
    original_manifest = staged_manifest.read_bytes()
    staged_manifest.write_bytes(original_manifest + b" ")
    assert invoke("2", "--recover", check=False).returncode == 1
    staged_manifest.write_bytes(original_manifest)

    assert len(recover("2")["identities"]) == 2
    # dpkg and the wrapper can already be complete when the result is lost.
    (root / "jobs" / ("2" * 32 + ".result")).unlink()
    assert len(recover("2")["identities"]) == 2
    app = deb("claude-desktop", "1.2", "arm64", "Depends: cch-fixture-common (>= 1.0)\n", fail_unpack=True)
    manifest["packages"] = [app]
    try:
        perform("3", manifest, "1.1")
    except subprocess.CalledProcessError:
        assert (root / "jobs" / ("3" * 32 + ".writing")).is_file()
    else:
        raise AssertionError("expected an interrupted package unpack")
    installed = recover("3")
    assert len(installed["identities"]) == 2

    # A legacy record can still recover the digest from the verified install plan.
    installed.pop("keyring_sha256")
    legacy = root / "installed.json"
    legacy.write_text(json.dumps(installed))
    legacy.chmod(0o600)
    try:
        perform("4", old="1.2")
    except subprocess.CalledProcessError:
        assert (root / "jobs" / ("4" * 32 + ".writing")).is_file()
    else:
        raise AssertionError("expected an interrupted package removal")
    assert recover("4") is None
    assert not keyring.exists()
    (root / "jobs" / ("4" * 32 + ".result")).unlink()
    assert recover("4") is None
    assert not Path("/usr/bin/claude-desktop").exists()
    assert subprocess.check_output(["dpkg-divert", "--listpackage", "/usr/bin/claude-desktop"]) == b""
    assert subprocess.check_output(["dpkg", "--audit"]) == b""
    assert subprocess.check_output(["dpkg-query", "-W", "-f=${Version}", "cch-fixture-common"]) == b"1.0"
