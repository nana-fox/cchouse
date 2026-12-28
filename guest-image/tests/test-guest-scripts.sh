#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import base64
from html.parser import HTMLParser
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
files = root / "files"

netmode = files / "cch-netmode"
chromium = root.parent / "rust/cch-guestd/src/linux/cch-chromium"
xsession = files / "cch-x-session"

for script in (netmode, chromium, xsession):
    assert script.is_file(), f"missing {script}"

# No external subresources or speculative navigation on the offline start page.
class StartPage(HTMLParser):
    def __init__(self):
        super().__init__()
        self.links = []
        self.icons = []
        self.meta = {}

    def handle_starttag(self, tag, attrs):
        assert tag in {"html", "head", "meta", "title", "style", "body", "main", "img", "h1", "nav", "a"}, tag
        attrs = dict(attrs)
        if tag == "a":
            self.links.append(attrs["href"])
        if tag == "img":
            self.icons.append(base64.b64decode(attrs["src"].split("data:image/png;base64,")[1], validate=True))
        if tag == "meta" and "http-equiv" in attrs:
            self.meta[attrs["http-equiv"].lower()] = attrs["content"]

html = chromium.with_name("start.html").read_text()
page_info = StartPage()
page_info.feed(html)
assert page_info.links == ["https://claude.ai/", "https://cchouse.app/docs/"]
assert len(page_info.icons) == 1 and page_info.icons[0].startswith(b"\x89PNG")
assert page_info.meta == {
    "content-security-policy": "default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'",
    "x-dns-prefetch-control": "off",
}
assert "prefers-color-scheme: dark" in html
assert "打开 Claude" in html and "使用教程" in html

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

    # 3. cch-chromium: direct /usr/lib/chromium/chromium launch, apikeys sourcing, session token guard, and flags
    ime_dir = tmp / "ime"
    ime_dir.mkdir()
    token_file = ime_dir / "session-token"
    chrome_log = tmp / "chromium.log"
    chrome_env_log = tmp / "chromium-env.log"
    fake_apikeys = tmp / "apikeys"
    fake_apikeys.write_text('export GOOGLE_API_KEY="test-sb-key"\n')
    fake_chromium_bin = tmp / "chromium-direct-stub"
    fake_chromium_bin.write_text(f"""#!/bin/sh
printf '%s\\n' "$*" >> "{chrome_log}"
printf 'CHROME_DESKTOP=%s CHROME_WRAPPER=%s GOOGLE_API_KEY=%s\\n' "${{CHROME_DESKTOP:-}}" "${{CHROME_WRAPPER:-}}" "${{GOOGLE_API_KEY:-}}" >> "{chrome_env_log}"
# Rotate token after first launch so the restart loop terminates cleanly on iteration 2.
printf 'rotated-token\\n' > "{token_file}"
exit 0
""")
    fake_chromium_bin.chmod(0o755)

    chromium_src = chromium.read_text()
    assert "/usr/lib/chromium/chromium" in chromium_src
    assert "/etc/chromium.d/apikeys" in chromium_src
    assert "export CHROME_DESKTOP=chromium.desktop" in chromium_src
    assert "export CHROME_WRAPPER=/usr/bin/chromium" in chromium_src
    assert "TMPDIR" not in chromium_src

    page = tmp / "start.html"
    start = "file://" + str(page)
    chromium_isolated = (
        chromium_src
        .replace("/etc/chromium/cchouse-start.html", str(page))
        .replace("/usr/lib/chromium/chromium", str(fake_chromium_bin))
        .replace("/etc/chromium.d/apikeys", str(fake_apikeys))
    )
    chromium_copy = tmp / "cch-chromium-test"
    chromium_copy.write_text(chromium_isolated)
    chromium_copy.chmod(0o755)

    (stubs / "sleep").write_text("#!/bin/sh\nexit 0\n")
    (stubs / "sleep").chmod(0o755)
    # Never read the developer's own Chromium profile.
    chromium_home = tmp / "chromium-home"
    chromium_home.mkdir()
    base_env["HOME"] = str(chromium_home)

    # Mismatched token exits 0 immediately without launching chromium.
    token_file.write_text("live-token\n")
    res = subprocess.run(
        ["sh", str(chromium_copy)],
        env=dict(base_env, CCH_X_SESSION_TOKEN="stale-token", CCH_IME_DIR=str(ime_dir)),
        timeout=10,
    )
    assert res.returncode == 0
    assert not chrome_log.exists(), "chromium must not launch on mismatched session token"

    # Matching token sources apikeys, launches direct binary with expected flags, and stops once token rotates.
    res = subprocess.run(
        ["sh", str(chromium_copy)],
        env=dict(base_env, CCH_X_SESSION_TOKEN="live-token", CCH_IME_DIR=str(ime_dir)),
        timeout=10,
    )
    assert res.returncode == 0
    lines = chrome_log.read_text().splitlines()
    assert len(lines) == 1, f"expected single launch before token rotation, got {lines}"
    assert (
        chrome_env_log.read_text().strip()
        == "CHROME_DESKTOP=chromium.desktop CHROME_WRAPPER=/usr/bin/chromium GOOGLE_API_KEY=test-sb-key"
    )
    for flag in (
        "--no-first-run",
        "--no-default-browser-check",
        "--password-store=basic",
        "--disable-session-crashed-bubble",
        "--start-maximized",
        "--enable-smooth-scrolling",
        "--disable-domain-reliability",
        "--disable-sync",
        "--metrics-recording-only",
        "--no-pings",
        "--disable-breakpad",
        "--disable-client-side-phishing-detection",
        "--disable-features=Translate,MediaRouter",
        "about:blank",
    ):
        assert flag in lines[0], f"missing flag {flag} in {lines[0]}"
    for forbidden in (
        "--disable-dev-shm-usage",
        "--disable-background-networking",
        "--disable-component-update",
        "--lang=zh-CN",
        "--use-gl=",
        "--use-angle=",
        "--enable-unsafe-swiftshader",
        "--disable-gpu-rasterization",
    ):
        assert forbidden not in lines[0], f"forbidden flag {forbidden} found in {lines[0]}"

    # Missing apikeys file must not prevent launching Chromium.
    fake_apikeys.unlink()
    chrome_log.unlink()
    chrome_env_log.unlink()
    token_file.write_text("live-token-2\n")
    env_no_key = {k: v for k, v in base_env.items() if k != "GOOGLE_API_KEY"}
    res = subprocess.run(
        ["sh", str(chromium_copy)],
        env=dict(env_no_key, CCH_X_SESSION_TOKEN="live-token-2", CCH_IME_DIR=str(ime_dir)),
        timeout=10,
    )
    assert res.returncode == 0
    assert len(chrome_log.read_text().splitlines()) == 1
    assert (
        chrome_env_log.read_text().strip()
        == "CHROME_DESKTOP=chromium.desktop CHROME_WRAPPER=/usr/bin/chromium GOOGLE_API_KEY="
    )

    # 3b. Session restore (#543): only after Chromium ended on a signal (exit_type SessionEnded) with a saved
    # session; never after closing the last tab (Normal) or a crash; an explicit startup choice is left to Chromium.
    profile_dir = chromium_home / ".config/chromium"
    prefs = profile_dir / "Default/Preferences"
    sessions = profile_dir / "Default/Sessions"
    plan = tmp / "exit-plan"
    sequence_stub = tmp / "chromium-sequence-stub"
    # Each launch logs its argv, then records the next planned exit type in Preferences (empty plan: rotate token).
    sequence_stub.write_text(f"""#!/bin/sh
printf '%s\\n' "$*" >> "{chrome_log}"
next=$(head -n 1 "{plan}")
tail -n +2 "{plan}" > "{plan}.rest" && mv "{plan}.rest" "{plan}"
if [ "$next" = startup-crash ]; then exit 139; fi
if [ "$next" = killed ]; then kill -KILL $$; fi
if [ "$next" = poweroff ]; then
  # No Preferences write. Kill the isolated wrapper and browser together.
  ls -d "$HOME"/.cch-restore-session* > "{tmp}/at-launch" 2>/dev/null
  kill -KILL 0
fi
if [ "$next" = new-marker ]; then
  # guestd can mark the next session while the wrapper is still suspended.
  mkdir "$HOME/.cch-restore-session" || exit 1
  next=
fi
if [ -n "$next" ]; then
  printf '{{"profile":{{"exit_type":"%s","exited_cleanly":true}}}}' "$next" > "{prefs}"
else
  printf 'rotated-token\\n' > "{token_file}"
fi
""")
    sequence_stub.chmod(0o755)
    sequence_copy = tmp / "cch-chromium-sequence"
    sequence_copy.write_text(
        chromium_src
        .replace("/etc/chromium/cchouse-start.html", str(page))
        .replace("/usr/lib/chromium/chromium", str(sequence_stub))
        .replace("/etc/chromium.d/apikeys", str(tmp / "missing-apikeys"))
    )
    sequence_copy.chmod(0o755)

    marker = chromium_home / ".cch-restore-session"

    def launches(preferences, session_files, exits=(), controlled=False, setup=None):
        if profile_dir.exists():
            shutil.rmtree(profile_dir)
        if controlled:
            marker.mkdir()
        if preferences is not None:
            prefs.parent.mkdir(parents=True)
            prefs.write_text(preferences)
            if controlled:
                os.utime(prefs, (1, 1))
        for name in session_files:
            sessions.mkdir(parents=True, exist_ok=True)
            (sessions / name).write_bytes(b"SNSS")
        if setup:
            setup()
        return run_sequence(exits)

    def run_sequence(exits=()):
        plan.write_text("".join(f"{value}\n" for value in exits))
        if chrome_log.exists():
            chrome_log.unlink()
        token_file.write_text("restore-token\n")
        res = subprocess.run(
            ["sh", str(sequence_copy)],
            env=dict(base_env, CCH_X_SESSION_TOKEN="restore-token", CCH_IME_DIR=str(ime_dir)),
            start_new_session=True,
            timeout=10,
        )
        assert res.returncode == (-signal.SIGKILL if "poweroff" in exits else 0)
        # Arguments after the fixed flag set: the restore/blank choice of each launch.
        tail_args = []
        for line in chrome_log.read_text().splitlines():
            tokens = line.split()
            tail_args.append(" ".join(tokens[tokens.index("--disable-features=Translate,MediaRouter") + 1:]))
        return tail_args

    ended = '{"profile":{"exit_type":"SessionEnded","exited_cleanly":true}}'
    # A missing or unusable page must never prevent launching the browser.
    assert launches(None, []) == ["about:blank"]
    page.touch()
    assert launches(None, []) == ["about:blank"]
    page.unlink()
    page.mkdir()
    assert launches(None, []) == ["about:blank"]
    page.rmdir()
    page.symlink_to(chromium)
    assert launches(None, []) == ["about:blank"]
    page.unlink()
    page.write_text("<!doctype html><title>cchouse</title>")
    if os.getuid() != 0:
        page.chmod(0)
        assert launches(None, []) == ["about:blank"]
        page.chmod(0o644)
    # Keep the page present throughout the restore and crash cases below.
    assert launches(None, []) == [start], "new profile must open the local page"
    assert launches(None, ["Session_1"]) == ["about:blank"]
    assert launches('{"profile":{"exit_type":"Normal"}', []) == ["about:blank"]
    assert launches('{}', []) == ["about:blank"]
    for choice, expected in [(1, "about:blank"), (4, ""), (5, "")]:
        custom = '{"profile":{"exit_type":"Normal"},"session":{"restore_on_startup":%d}}' % choice
        assert launches(custom, ["Session_1"]) == [expected]
        assert prefs.read_text() == custom
    assert launches(None, [], exits=("startup-crash",)) == [start, "about:blank"]
    # Upgraded environment with a saved session after poweroff/restart/app quit: native restore, no extra blank tab.
    assert launches(ended, ["Session_13370000000000000", "Tabs_13370000000000000"]) == ["--restore-last-session"]
    # Spaced JSON is accepted too.
    assert launches('{"profile": {"exit_type": "SessionEnded"}}', ["Session_1"]) == ["--restore-last-session"]
    # A crash must not replay a page. Only request native session cookies
    # once the browser has no old session it could possibly load.
    fresh = "--profile-directory=Default --hide-crash-restore-bubble --restore-last-session about:blank"
    assert launches('{"profile":{"exit_type":"Normal"}}', ["Session_1"]) == [start]
    assert launches('{"profile":{"exit_type":"Crashed"}}', ["Session_1"]) == [fresh]
    assert not list(sessions.glob("Session_*"))
    # A controlled exit is Normal, just like a user closing the last tab. Only restore once.
    normal = '{"profile":{"exit_type":"Normal"}}'
    assert launches(normal, ["Session_1"], exits=("Normal",), controlled=True) == ["--restore-last-session", start]
    assert not marker.exists()
    for failure in ("startup-crash", "killed"):
        assert launches(normal, ["Session_1"], exits=(failure,), controlled=True) == [
            "--restore-last-session", "about:blank"]
        assert run_sequence() == [start]
    assert launches(normal, ["Session_1"], exits=("poweroff",), controlled=True) == ["--restore-last-session"]
    assert (tmp / "at-launch").read_text().splitlines() == [str(marker) + ".pending"]
    assert prefs.read_text() == normal
    assert run_sequence(("poweroff",)) == ["--restore-last-session"]
    assert run_sequence() == ["--restore-last-session"]
    assert run_sequence() == [start]
    # A different browser updated Preferences after the interrupted launch.
    assert launches(normal, ["Session_1"], exits=("poweroff",), controlled=True) == ["--restore-last-session"]
    prefs.write_text(normal)
    assert run_sequence() == [start]
    assert launches(normal, ["Session_1"], exits=("new-marker",), controlled=True) == ["--restore-last-session"]
    assert marker.is_dir()
    assert run_sequence() == ["--restore-last-session"]
    # Poweroff while the wrapper is stopped: the new marker supersedes the stale pending one.
    assert launches(normal, ["Session_1"], exits=("poweroff",), controlled=True) == ["--restore-last-session"]
    prefs.write_text(normal)
    marker.mkdir()
    os.utime(marker, ns=(prefs.stat().st_mtime_ns,) * 2)
    assert run_sequence() == ["--restore-last-session"]
    assert run_sequence() == [start]
    assert launches(normal, [], controlled=True) == [start]
    assert launches('{"profile":{"exit_type":"Crashed"}}', ["Session_1"], controlled=True) == [fresh]
    assert not list(sessions.glob("Session_*"))
    assert launches('{"profile":{"exit_type":"Normal"},"session":{"restore_on_startup":4}}',
                    ["Session_1"], controlled=True) == [""]
    marker.mkdir()
    os.utime(marker, (1, 1))
    assert launches(normal, ["Session_1"]) == [start]
    assert not marker.exists()
    # Signal exit without any saved session file (e.g. only Tabs_ or nothing) uses the local page.
    assert launches(ended, []) == [start]
    assert launches(ended, ["Tabs_1"]) == [start]
    # Explicit startup choice in Chromium settings: no forced flag and no blank tab, Chromium follows the user.
    assert launches('{"profile":{"exit_type":"SessionEnded"},"session":{"restore_on_startup":4}}', ["Session_1"]) == [""]
    # A tracked-pref MAC string is not a user choice.
    assert launches('{"profile":{"exit_type":"SessionEnded"},"protection":{"macs":{"session":{"restore_on_startup":"AB"}}}}',
                    ["Session_1"]) == ["--restore-last-session"]
    # Restart loop: boot restore -> user closes last tab (Normal) -> start page -> backup pause SIGTERM (SessionEnded)
    # -> restore -> crash -> empty restore. No old page after Normal/Crashed, even with a saved session.
    assert launches(ended, ["Session_1"], exits=("Normal", "SessionEnded", "Crashed")) == [
        "--restore-last-session",
        start,
        "--restore-last-session",
        fresh,
    ]
    assert not list(sessions.glob("Session_*"))
    # A crash before Preferences was updated must not create a restore loop.
    assert launches(ended, ["Session_1"], exits=("startup-crash",)) == ["--restore-last-session", "about:blank"]
    # Session files are left to Chromium.
    assert sorted(p.name for p in sessions.iterdir()) == ["Session_1"]
    # A blank launch alone after a crash leaves Chromium waiting for the
    # restore prompt and suspends saving new tabs (#671).
    crashed = '{"profile":{"exit_type":"Crashed"},"other":[1.00,"Crashed"]}'
    encrypted = prefs.parent / "Sessions_Encrypted"
    history = prefs.parent / "History"

    def mixed_files():
        encrypted.mkdir()
        (encrypted / "Session_3").write_bytes(b"SNSS")
        history.write_bytes(b"history")

    # A controlled Normal exit with only encrypted snapshots is as
    # uncertain as a signal exit. Never overlay it with the start page.
    assert launches(ended, [], setup=mixed_files) == ["about:blank"]
    assert launches(normal, [], controlled=True, setup=mixed_files) == ["about:blank"]
    # The last active profile may have its own startup or crash state.
    for default in (normal, '{"profile":{"exit_type":"Normal"},"session":{"restore_on_startup":4}}'):
        assert launches(default, [], setup=lambda: (profile_dir / "Profile 1").mkdir()) == ["about:blank"]
    assert launches(crashed, ["Session_1", "Session_2", "Tabs_1"], controlled=True, setup=mixed_files) == [fresh]
    assert list(sessions.iterdir()) == [sessions / "Tabs_1"]
    assert not list(encrypted.iterdir())
    assert history.read_bytes() == b"history"
    assert prefs.read_text() == crashed
    assert not marker.exists()
    assert launches(ended, ["Session_1"], exits=("Crashed",)) == ["--restore-last-session", fresh]
    assert '"exit_type":"Crashed"' in prefs.read_text()
    assert launches(crashed, ["Session_1"], exits=("startup-crash",)) == [fresh, fresh]
    assert not list(sessions.glob("Session_*"))
    # Unexpected input must leave both the exit type and the session alone.
    for unsafe in (lambda: (profile_dir / "Profile 1").mkdir(),
                   lambda: encrypted.symlink_to(sessions),
                   lambda: (sessions / "Session_2").symlink_to(prefs),
                   lambda: os.link(prefs, prefs.parent / "link"),
                   lambda: (sessions / "Session_2").write_bytes(b"custom")):
        assert launches(crashed, ["Session_1"], setup=unsafe) == ["about:blank"]
        assert prefs.read_text() == crashed
        assert (sessions / "Session_1").read_bytes() == b"SNSS"
    for extra in ('"session":{"restore_on_startup":1}', '"session":{"restore_on_startup":4}',
                  '"session":{"restore_on_startup":5}'):
        custom = crashed[:-1] + ',' + extra + '}'
        assert launches(custom, ["Session_1"], controlled=True) == ["about:blank"]
        assert prefs.read_text() == custom
        assert (sessions / "Session_1").exists()
    for malformed in (crashed[:-1], '{"other":{"exit_type":"Crashed"}}'):
        assert launches(malformed, ["Session_1"]) == ["about:blank"]
        assert prefs.read_text() == malformed
    # Live profile owner (e.g. guestd cold-started an external link) is waited out, not handed our arguments.
    assert 'readlink "$profile/SingletonLock"' in chromium_src
    assert 'readlink "/proc/$pid/exe"' in chromium_src
    readlink = stubs / "readlink"
    readlink.write_text(f"""#!/bin/sh
case "$1" in
  */SingletonLock) test ! -e "{tmp}/waited" && echo guest-123 ;;
  /proc/123/exe) touch "{tmp}/waited"; echo "{sequence_stub} (deleted)" ;;
esac
""")
    readlink.chmod(0o755)
    assert launches(normal, ["Session_1"], controlled=True) == [start]
    assert (tmp / "waited").exists()
    readlink.unlink()

    # 4. openbox-rc.xml: Chromium browser windows fullscreen/undecorated, pop-ups decorated/floating/centered.
    import xml.etree.ElementTree as ET
    ob_root = ET.parse(files / "openbox-rc.xml").getroot()
    ns = {"ob": "http://openbox.org/3.4/rc"}
    apps = ob_root.findall("ob:applications/ob:application", ns)
    browser_rules = [a for a in apps if a.attrib.get("class") == "Chromium" and a.attrib.get("role") == "browser"]
    popup_rules = [a for a in apps if a.attrib.get("class") == "Chromium" and a.attrib.get("role") == "pop-up"]
    unscoped_chromium = [a for a in apps if a.attrib.get("class") == "Chromium" and "role" not in a.attrib]
    assert len(browser_rules) == 1, "expected exactly one Chromium role=browser rule"
    assert len(popup_rules) == 1, "expected exactly one Chromium role=pop-up rule"
    assert not unscoped_chromium, "Chromium rule without role would override pop-up windows"
    assert browser_rules[0].findtext("ob:decor", namespaces=ns) == "no"
    assert browser_rules[0].findtext("ob:maximized", namespaces=ns) == "yes"
    assert popup_rules[0].findtext("ob:decor", namespaces=ns) == "yes"
    assert popup_rules[0].findtext("ob:maximized", namespaces=ns) == "no"
    assert popup_rules[0].findtext("ob:position/ob:x", namespaces=ns) == "center"
    assert popup_rules[0].findtext("ob:position/ob:y", namespaces=ns) == "center"

    # 5. cch-desktop-session-probe: StartServiceByName catches GLib.Error with bounded retries and deadline.
    import importlib.machinery
    import importlib.util
    import py_compile
    import types

    probe_path = files / "cch-desktop-session-probe"
    py_compile.compile(str(probe_path), cfile=str(tmp / "probe.pyc"), doraise=True)

    class FakeGLibError(Exception):
        pass

    fake_glib = types.SimpleNamespace(Error=FakeGLibError, Variant=lambda sig, args: (sig, args))
    fake_gio = types.SimpleNamespace(DBusCallFlags=types.SimpleNamespace(NONE=0))
    fake_repo = types.SimpleNamespace(Gio=fake_gio, GLib=fake_glib)
    fake_gi = types.SimpleNamespace(repository=fake_repo)
    saved_modules = {name: sys.modules.get(name) for name in ("gi", "gi.repository")}
    sys.modules["gi"] = fake_gi
    sys.modules["gi.repository"] = fake_repo
    try:
        loader = importlib.machinery.SourceFileLoader("cch_probe_test", str(probe_path))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        probe_mod = importlib.util.module_from_spec(spec)
        loader.exec_module(probe_mod)
    finally:
        for name, mod in saved_modules.items():
            if mod is None:
                sys.modules.pop(name, None)
            else:
                sys.modules[name] = mod

    # Case 5a: transient GLib.Error succeeds on retry 2.
    calls = []
    sleeps = []
    class FlakyConn:
        def call_sync(self, bus, path, iface, method, variant, reply, flags, timeout_ms, cancellable):
            calls.append((method, variant, timeout_ms))
            if len(calls) < 2:
                raise FakeGLibError("timeout")
            return None

    now = [100.0]
    ok = probe_mod.start_service_with_retry(
        FlakyConn(),
        "org.freedesktop.portal.Desktop",
        deadline=107.0,
        sleep_fn=lambda d: (sleeps.append(d), now.__setitem__(0, now[0] + d)),
        monotonic_fn=lambda: now[0],
    )
    assert ok is True
    assert len(calls) == 2
    assert calls[0][0] == "StartServiceByName"
    assert sleeps == [probe_mod.START_SERVICE_RETRY_DELAYS[0]]

    # Case 5b: persistent GLib.Error exhausts bounded attempts and returns False without raising.
    calls.clear()
    sleeps.clear()
    class FailingConn:
        def call_sync(self, *args):
            calls.append(args[7])
            raise FakeGLibError("still starting")

    now = [200.0]
    ok = probe_mod.start_service_with_retry(
        FailingConn(),
        "org.freedesktop.impl.portal.desktop.gtk",
        deadline=207.0,
        sleep_fn=lambda d: (sleeps.append(d), now.__setitem__(0, now[0] + d)),
        monotonic_fn=lambda: now[0],
    )
    assert ok is False
    assert len(calls) == probe_mod.START_SERVICE_ATTEMPTS
    assert len(sleeps) == probe_mod.START_SERVICE_ATTEMPTS - 1

    # Case 5c: expired deadline stops immediately without issuing a D-Bus call.
    calls.clear()
    ok = probe_mod.start_service_with_retry(
        FailingConn(),
        "org.freedesktop.portal.Desktop",
        deadline=300.0,
        monotonic_fn=lambda: 300.1,
    )
    assert ok is False
    assert calls == []

    # Case 5d: total process deadline stays strictly <= 10s (below outer timeout -k 1 12).
    assert probe_mod.TOTAL_BUDGET_SECS <= 10.0
    assert probe_mod.remaining_budget(105.0, 2.0, monotonic_fn=lambda: 100.0) == 2.0
    assert abs(probe_mod.remaining_budget(100.4, 2.0, monotonic_fn=lambda: 100.0) - 0.4) < 1e-6
    assert probe_mod.remaining_budget(100.0, 2.0, monotonic_fn=lambda: 100.1) is None

    # 6. cch-x-session: fallback to openbox when D-Bus bus or Xauthority is missing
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
