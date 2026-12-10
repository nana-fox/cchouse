"""Run only in a disposable, privileged Debian 13 ARM64 container with no network."""

import hashlib
import json
import os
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
subprocess.run(["install", str(seed / "cch-desktop-package"), helper], check=True)
subprocess.run(["install", str(seed / "cch-policy-rc-placeholder"), "/usr/sbin/policy-rc.d"], check=True)
key = b"cchouse synthetic keyring bytes\n"

with tempfile.TemporaryDirectory(dir="/var/lib") as temp:
    root = Path(temp)
    (root / "jobs").mkdir()
    stage = root / "stage"
    stage.mkdir()
    admission = root / "admission"
    admission.mkdir()
    permit = admission / "permit"
    (admission / "admission.lock").touch()

    def deb(name, version, arch, dependency="", fail_once=False):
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
                           "touch /var/lib/cch-fixture-configured; exit 1; fi\n" if fail_once else "")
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
        bundle = root / "fixture.deb"
        subprocess.run(["dpkg-deb", "--build", source, bundle], check=True, stdout=subprocess.DEVNULL)
        data = bundle.read_bytes()
        sha = hashlib.sha256(data).hexdigest()
        bundle.rename(stage / (sha + ".deb"))
        return {"name": name, "version": version, "architecture": arch, "size": len(data), "sha256": sha}

    def perform(job, manifest=None, old=None):
        plan = {"job_id": job * 32, "work": temp, "stage": str(stage), "manifest": manifest,
                "old_version": old, "expires": int(time.time()) + 240, "permit": str(permit)}
        start = int(Path("/proc/self/stat").read_text().rsplit(") ", 1)[1].split()[19])
        permit.write_text(json.dumps({"job_id": job * 32, "pid": os.getpid(), "start": start}))
        return json.loads(subprocess.check_output([helper], input=json.dumps(plan).encode()))

    dependency = deb("cch-fixture-common", "1.0", "all")
    app = deb("claude-desktop", "1.0", "arm64", "Depends: cch-fixture-common (>= 1.0)\n")
    manifest = {"packages": [app, dependency], "base_packages": [],
                "keyring_sha256": hashlib.sha256(key).hexdigest()}
    assert len(perform("1", manifest)["identities"]) == 2
    app = deb("claude-desktop", "1.1", "arm64", "Depends: cch-fixture-common (>= 1.0)\n", fail_once=True)
    manifest["packages"] = [app]
    manifest["base_packages"] = [dependency]
    try:
        perform("2", manifest, "1.0")
    except subprocess.CalledProcessError:
        assert (root / "jobs" / ("2" * 32 + ".writing")).is_file()
    else:
        raise AssertionError("expected an interrupted package configuration")
    assert len(perform("2", manifest, "1.0")["identities"]) == 2
    assert perform("3", old="1.1") is None
    assert not Path("/usr/bin/claude-desktop").exists()
    assert subprocess.check_output(["dpkg-query", "-W", "-f=${Version}", "cch-fixture-common"]) == b"1.0"
