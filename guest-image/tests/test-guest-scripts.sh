#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import os
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
files = root / "files"

netmode = files / "cch-netmode"
chromium = files / "cch-chromium"
xsession = files / "cch-x-session"

for script in (netmode, chromium, xsession):
    assert script.is_file(), f"missing {script}"

# 1. Syntax checks on all three shipped scripts.
assert subprocess.run(["sh", "-n", str(netmode)], check=False).returncode == 0
assert subprocess.run(["sh", "-n", str(chromium)], check=False).returncode == 0
assert subprocess.run(["bash", "-n", str(xsession)], check=False).returncode == 0

with tempfile.TemporaryDirectory(dir="/tmp") as directory:
    tmp = Path(directory)

    # 2. cch-netmode: host_direct (cchnat tag present) vs gateway (tag absent)
    # Run an isolated copy rooted in tmp so we never touch host /run, /sys, or /etc.
    fake_root = tmp / "netroot"
    (fake_root / "run").mkdir(parents=True)
    (fake_root / "etc").mkdir(parents=True)
    (fake_root / "sys/fs/virtiofs/0").mkdir(parents=True)
    resolv = fake_root / "etc/resolv.conf"
    resolv.write_text("nameserver 1.1.1.1\n")

    net_src = netmode.read_text()
    net_isolated = (
        net_src
        .replace("/run/", f"{fake_root}/run/")
        .replace("/sys/fs/virtiofs/", f"{fake_root}/sys/fs/virtiofs/")
        .replace("/etc/resolv.conf", str(resolv))
    )
    net_copy = tmp / "cch-netmode-test"
    net_copy.write_text(net_isolated)
    net_copy.chmod(0o755)

    # Stub mount/umount so the fallback trial mount fails cleanly when tag is absent.
    stubs = tmp / "bin"
    stubs.mkdir()
    (stubs / "mount").write_text("#!/bin/sh\nexit 1\n")
    (stubs / "mount").chmod(0o755)
    (stubs / "umount").write_text("#!/bin/sh\nexit 0\n")
    (stubs / "umount").chmod(0o755)
    base_env = dict(os.environ, PATH=f"{stubs}:{os.environ['PATH']}")

    # Case A: cchnat tag present -> host_direct DHCP drop-in + 192.168.64.1 DNS
    (fake_root / "sys/fs/virtiofs/0/tag").write_text("cchnat\n")
    res = subprocess.run(["sh", str(net_copy)], env=base_env, capture_output=True, text=True, timeout=10)
    assert res.returncode == 0, res.stderr
    assert res.stdout.strip() == "cch-netmode: host_direct", res.stdout
    dropin = fake_root / "run/systemd/network/05-cch-nat.network"
    assert dropin.is_file()
    dropin_text = dropin.read_text()
    assert "DHCP=ipv4" in dropin_text and "UseDNS=yes" in dropin_text
    assert resolv.read_text() == "nameserver 192.168.64.1\n"

    # Case B: cchnat tag absent -> removes stale NAT drop-in + 10.98.0.1 gateway DNS
    (fake_root / "sys/fs/virtiofs/0/tag").write_text("cchshare\n")
    res = subprocess.run(["sh", str(net_copy)], env=base_env, capture_output=True, text=True, timeout=10)
    assert res.returncode == 0, res.stderr
    assert res.stdout.strip() == "cch-netmode: gateway", res.stdout
    assert not dropin.exists(), "stale 05-cch-nat.network must be removed in gateway mode"
    assert resolv.read_text() == "nameserver 10.98.0.1\n"

    # Case C: symlinked /etc/resolv.conf must NOT be overwritten
    resolv.unlink()
    target_resolv = fake_root / "etc/systemd-resolv.conf"
    target_resolv.write_text("nameserver 127.0.0.53\n")
    resolv.symlink_to(target_resolv)
    res = subprocess.run(["sh", str(net_copy)], env=base_env, capture_output=True, text=True, timeout=10)
    assert res.returncode == 0
    assert target_resolv.read_text() == "nameserver 127.0.0.53\n"

    # 3. cch-chromium: session token guard + privacy hardening flags
    ime_dir = tmp / "ime"
    ime_dir.mkdir()
    token_file = ime_dir / "session-token"
    chrome_log = tmp / "chromium.log"

    (stubs / "chromium").write_text(f"""#!/bin/sh
printf '%s\\n' "$*" >> "{chrome_log}"
# Rotate token after first launch so the restart loop terminates cleanly on iteration 2.
printf 'rotated-token\\n' > "{token_file}"
exit 0
""")
    (stubs / "chromium").chmod(0o755)
    (stubs / "sleep").write_text("#!/bin/sh\nexit 0\n")
    (stubs / "sleep").chmod(0o755)

    # Mismatched token exits 0 immediately without launching chromium.
    token_file.write_text("live-token\n")
    res = subprocess.run(
        ["sh", str(chromium)],
        env=dict(base_env, CCH_X_SESSION_TOKEN="stale-token", CCH_IME_DIR=str(ime_dir)),
        timeout=10,
    )
    assert res.returncode == 0
    assert not chrome_log.exists(), "chromium must not launch on mismatched session token"

    # Matching token launches chromium with hardening flags and stops once token rotates.
    res = subprocess.run(
        ["sh", str(chromium)],
        env=dict(base_env, CCH_X_SESSION_TOKEN="live-token", CCH_IME_DIR=str(ime_dir)),
        timeout=10,
    )
    assert res.returncode == 0
    lines = chrome_log.read_text().splitlines()
    assert len(lines) == 1, f"expected single launch before token rotation, got {lines}"
    for flag in (
        "--password-store=basic",
        "--disable-background-networking",
        "--disable-component-update",
        "--disable-sync",
        "--metrics-recording-only",
        "--no-pings",
        "--lang=zh-CN",
        "about:blank",
    ):
        assert flag in lines[0], f"missing flag {flag} in {lines[0]}"

    # 4. cch-x-session: fallback to openbox when D-Bus bus or Xauthority is missing
    openbox_log = tmp / "openbox.log"
    openbox_stub = tmp / "openbox-stub"
    openbox_stub.write_text(f"""#!/bin/sh
printf 'CCH_X_SESSION=%s ARGS=%s\\n' "${{CCH_X_SESSION:-}}" "$*" > "{openbox_log}"
exit 0
""")
    openbox_stub.chmod(0o755)

    xs_src = xsession.read_text()
    fake_runtime = tmp / "xdg-run"
    fake_runtime.mkdir(mode=0o700)
    xs_isolated = (
        xs_src
        .replace('export XDG_RUNTIME_DIR="/run/user/$(id -u)"', f'export XDG_RUNTIME_DIR="{fake_runtime}"')
        .replace("/usr/bin/openbox", str(openbox_stub))
    )
    xs_copy = tmp / "cch-x-session-test"
    xs_copy.write_text(xs_isolated)
    xs_copy.chmod(0o755)

    # Without $XDG_RUNTIME_DIR/bus and $XAUTHORITY, falls back cleanly to openbox with CCH_X_SESSION=1.
    res = subprocess.run(
        ["bash", str(xs_copy)],
        env=dict(base_env, HOME=str(tmp), XAUTHORITY=str(tmp / "missing-xauth")),
        timeout=10,
    )
    assert res.returncode == 0, res.stderr
    ob_out = openbox_log.read_text().strip()
    assert "CCH_X_SESSION=1" in ob_out and "--startup" in ob_out, ob_out

    # Structural invariants in shipped cch-x-session: umask 077, flock -n 9, cleanup trap.
    assert "umask 077" in xs_src
    assert "flock -n 9 || exit 1" in xs_src
    assert "trap cleanup EXIT" in xs_src

print("test-guest-scripts: PASS")
PY
