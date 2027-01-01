import hashlib
import json
import runpy
import subprocess
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

GUEST_IMAGE = Path(__file__).resolve().parents[1]
upgrade = runpy.run_path(str(GUEST_IMAGE / "cchbin/cch-upgrade"))

# Exact shipped bytes verified via `git show <ref>:guest-image/files/<name>`.
LEGACY_GUESTD_V019 = (
    b"[Unit]\n"
    b"Description=cchouse guest daemon (vsock 1024 control, 1025 PTY, 1026 SSH)\n"
    b"Wants=cch-ssh-hostkeys.service\n"
    b"After=systemd-user-sessions.service cch-ssh-hostkeys.service\n"
    b"# Development hosts can omit the share. Wait for the mount attempt before choosing the binary.\n"
    b"WantsMountsFor=/mnt/cchbin\n"
    b"StartLimitIntervalSec=0\n"
    b"\n"
    b"[Service]\n"
    b"# Root only for drop_caches; GUI commands and PTYs drop to CCH_GUEST_USER.\n"
    b"Environment=CCH_GUEST_USER=claude CCH_DISPLAY=:0 XAUTHORITY=/home/claude/.Xauthority\n"
    b"ExecStart=/usr/local/bin/cch-guestd-launch\n"
    b"Restart=always\n"
    b"RestartSec=1\n"
    b"\n"
    b"[Install]\n"
    b"WantedBy=multi-user.target\n"
)
LEGACY_GUESTD_V0116 = (
    b"[Unit]\n"
    b"Description=cchouse guest daemon (vsock 1024 control, 1025 PTY, 1026 SSH)\n"
    b"Wants=cch-ssh-hostkeys.service\n"
    b"After=systemd-user-sessions.service cch-ssh-hostkeys.service\n"
    b"# Development hosts can omit the share. Wait for the mount attempt before choosing the binary.\n"
    b"WantsMountsFor=/mnt/cchbin\n"
    b"StartLimitIntervalSec=0\n"
    b"\n"
    b"[Service]\n"
    b"# Root only for drop_caches; GUI commands and PTYs drop to CCH_GUEST_USER.\n"
    b"Environment=CCH_GUEST_USER=claude CCH_DISPLAY=:0 XAUTHORITY=/home/claude/.Xauthority\n"
    b"ExecStart=/usr/local/bin/cch-guestd-launch\n"
    b"Delegate=yes\n"
    b"Restart=always\n"
    b"RestartSec=1\n"
    b"\n"
    b"[Install]\n"
    b"WantedBy=multi-user.target\n"
)
# Unreleased commit (Requires=cch-ssh-hostkeys.service) and layout 1/2 unit: must stay rejected.
UNRELEASED_GUESTD_REQUIRES = (
    b"[Unit]\n"
    b"Description=cchouse guest daemon (vsock 1024 control, 1025 PTY, 1026 SSH)\n"
    b"Requires=cch-ssh-hostkeys.service\n"
    b"After=systemd-user-sessions.service cch-ssh-hostkeys.service\n"
    b"# Development hosts can omit the share. Wait for the mount attempt before choosing the binary.\n"
    b"WantsMountsFor=/mnt/cchbin\n"
    b"StartLimitIntervalSec=0\n"
    b"\n"
    b"[Service]\n"
    b"# Root only for drop_caches; GUI commands and PTYs drop to CCH_GUEST_USER.\n"
    b"Environment=CCH_GUEST_USER=claude CCH_DISPLAY=:0 XAUTHORITY=/home/claude/.Xauthority\n"
    b"ExecStart=/usr/local/bin/cch-guestd-launch\n"
    b"Restart=always\n"
    b"RestartSec=1\n"
    b"\n"
    b"[Install]\n"
    b"WantedBy=multi-user.target\n"
)
LAYOUT12_GUESTD = (
    b"[Unit]\n"
    b"Description=cchouse guest daemon (vsock 1024 control, 1025 PTY, 1026 SSH)\n"
    b"After=systemd-user-sessions.service\n"
    b"StartLimitIntervalSec=0\n"
    b"\n"
    b"[Service]\n"
    b"# Root only for drop_caches; GUI commands and PTYs drop to CCH_GUEST_USER.\n"
    b"Environment=CCH_GUEST_USER=claude CCH_DISPLAY=:0 XAUTHORITY=/home/claude/.Xauthority\n"
    b"ExecStart=/usr/local/bin/cch-guestd\n"
    b"Restart=always\n"
    b"RestartSec=1\n"
    b"\n"
    b"[Install]\n"
    b"WantedBy=multi-user.target\n"
)
LEGACY_SHARED_FILES = {
    "/usr/local/bin/cch-chromium": (
        b"#!/bin/sh\n"
        b"# Keep one maximized Chromium alive (\xe2\x8c\x98W on the last tab exits it). Profile stays on the local ext4 disk.\n"
        b"while true; do\n"
        b"  chromium --no-first-run --no-default-browser-check \\\n"
        b"    --password-store=basic --disable-session-crashed-bubble --start-maximized --enable-smooth-scrolling \\\n"
        b"    --disable-background-networking --disable-component-update --disable-domain-reliability --disable-sync \\\n"
        b"    --metrics-recording-only --no-pings --disable-breakpad --disable-client-side-phishing-detection \\\n"
        b"    --disable-features=Translate,MediaRouter --lang=zh-CN about:blank\n"
        b"  sleep 1\n"
        b"done\n"
    ),
    "/home/claude/.config/openbox/rc.xml": (
        b'<?xml version="1.0" encoding="UTF-8"?>\n'
        b'<openbox_config xmlns="http://openbox.org/3.4/rc">\n'
        b"  <desktops><number>1</number></desktops>\n"
        b"  <applications>\n"
        b'    <application class="*"><decor>no</decor><maximized>yes</maximized></application>\n'
        b"  </applications>\n"
        b"</openbox_config>\n"
    ),
    "/home/claude/.config/openbox/autostart": (
        b"# cchouse guest X session (user claude, display :0).\n"
        b"xset s off -dpms\n"
        b"# Host \xe2\x8c\x98 arrives as Super: make it Ctrl so \xe2\x8c\x98C/V/L/T/W/R hit Chromium's Ctrl shortcuts.\n"
        b"setxkbmap -option altwin:ctrl_win\n"
        b"/usr/local/bin/cch-resize-watch >/tmp/cch-resize.log 2>&1 &\n"
        b"/usr/local/bin/cch-set-display-scale --serve &\n"
        b"ime_session=/mnt/cchbin/cch-ime-session\n"
        b'if [ ! -x "$ime_session" ]; then\n'
        b"  ime_session=$(command -v cch-ime-session || true)\n"
        b"fi\n"
        b'if [ ! -x "$ime_session" ]; then\n'
        b"  ime_session=/usr/local/bin/cch-ime-session\n"
        b"fi\n"
        b'if [ -x "$ime_session" ]; then\n'
        b'  "$ime_session" /usr/local/bin/cch-chromium >/tmp/cch-chromium.log 2>&1 &\n'
        b"else\n"
        b"  /usr/local/bin/cch-chromium >/tmp/cch-chromium.log 2>&1 &\n"
        b"fi\n"
    ),
    "/home/claude/.bash_profile": (
        b"[ -f ~/.profile ] && . ~/.profile\n"
        b'if [ -z "$DISPLAY" ] && [ "$(tty)" = /dev/tty1 ]; then exec startx -- -nolisten tcp vt1 >/tmp/x.log 2>&1; fi\n'
    ),
    "/home/claude/.xinitrc": b"exec openbox-session\n",
}

LEGACY_V0136_CHROMIUM = (
    b"#!/bin/sh\n"
    b"# Keep one maximized Chromium alive (\xe2\x8c\x98W on the last tab exits it). Profile stays on the local ext4 disk.\n"
    b"# Launch /usr/lib/chromium/chromium directly (sourcing only apikeys) so /dev/shm is used without Debian wrapper flags.\n"
    b"# Preserve Debian wrapper desktop identity so WM_CLASS stays chromium/Chromium for X11 and Openbox rules.\n"
    b"export CHROME_DESKTOP=chromium.desktop\n"
    b"export CHROME_WRAPPER=/usr/bin/chromium\n"
    b"if [ -r /etc/chromium.d/apikeys ]; then\n"
    b"  . /etc/chromium.d/apikeys\n"
    b"fi\n"
    b"while true; do\n"
    b'  if [ -n "${CCH_X_SESSION_TOKEN:-}" ] &&\n'
    b'    [ "$(cat "$CCH_IME_DIR/session-token" 2>/dev/null)" != "$CCH_X_SESSION_TOKEN" ]; then\n'
    b"    exit 0\n"
    b"  fi\n"
    b"  /usr/lib/chromium/chromium --no-first-run --no-default-browser-check \\\n"
    b"    --password-store=basic --disable-session-crashed-bubble --start-maximized --enable-smooth-scrolling \\\n"
    b"    --disable-domain-reliability --disable-sync \\\n"
    b"    --metrics-recording-only --no-pings --disable-breakpad --disable-client-side-phishing-detection \\\n"
    b"    --disable-features=Translate,MediaRouter about:blank\n"
    b"  sleep 1\n"
    b"done\n"
)

LEGACY_V0121_FILES = {
    "/usr/local/bin/cch-chromium": (
        b"#!/bin/sh\n"
        b"# Keep one maximized Chromium alive (\xe2\x8c\x98W on the last tab exits it). Profile stays on the local ext4 disk.\n"
        b"while true; do\n"
        b'  if [ -n "${CCH_X_SESSION_TOKEN:-}" ] &&\n'
        b'    [ "$(cat "$CCH_IME_DIR/session-token" 2>/dev/null)" != "$CCH_X_SESSION_TOKEN" ]; then\n'
        b"    exit 0\n"
        b"  fi\n"
        b"  chromium --no-first-run --no-default-browser-check \\\n"
        b"    --password-store=basic --disable-session-crashed-bubble --start-maximized --enable-smooth-scrolling \\\n"
        b"    --disable-background-networking --disable-component-update --disable-domain-reliability --disable-sync \\\n"
        b"    --metrics-recording-only --no-pings --disable-breakpad --disable-client-side-phishing-detection \\\n"
        b"    --disable-features=Translate,MediaRouter --lang=zh-CN about:blank\n"
        b"  sleep 1\n"
        b"done\n"
    ),
    "/home/claude/.config/openbox/rc.xml": (
        b'<?xml version="1.0" encoding="UTF-8"?>\n'
        b'<openbox_config xmlns="http://openbox.org/3.4/rc">\n'
        b"  <desktops><number>1</number></desktops>\n"
        b"  <applications>\n"
        b'    <application class="Chromium" type="normal"><decor>no</decor><maximized>yes</maximized></application>\n'
        b'    <application class="com.anthropic.Claude" type="normal"><decor>no</decor><maximized>yes</maximized></application>\n'
        b'    <application type="dialog"><decor>yes</decor><position><x>center</x><y>center</y></position></application>\n'
        b'    <application type="utility"><decor>yes</decor><position><x>center</x><y>center</y></position></application>\n'
        b"  </applications>\n"
        b"</openbox_config>\n"
    ),
    "/usr/local/bin/cch-desktop-session-probe": (
        b"#!/usr/bin/python3 -I\n"
        b'"""Use Secret Service directly so a locked collection cannot show a prompt."""\n'
        b"\n"
        b"import json\n"
        b"import fcntl\n"
        b"import os\n"
        b"import secrets\n"
        b"import stat\n"
        b"import socket\n"
        b"import struct\n"
        b"import subprocess\n"
        b"import tempfile\n"
        b"import time\n"
        b"from pathlib import Path\n"
        b"\n"
        b"from gi.repository import Gio, GLib\n"
        b"\n"
        b'BUS = "org.freedesktop.secrets"\n'
        b'SERVICE = "org.freedesktop.Secret.Service"\n'
        b'INTERNAL = "org.gnome.keyring.InternalUnsupportedGuiltRiddenInterface"\n'
        b'ROOT = "/org/freedesktop/secrets"\n'
        b"\n"
        b"\n"
        b"def keyring(connection):\n"
        b"    def call(path, interface, method, signature, args):\n"
        b"        return connection.call_sync(BUS, path, interface, method, GLib.Variant(signature, args),\n"
        b"                                    None, Gio.DBusCallFlags.NONE, 1500, None).unpack()\n"
        b"\n"
        b'    _, session = call(ROOT, SERVICE, "OpenSession", "(sv)", ("plain", GLib.Variant("s", "")))\n'
        b"    try:\n"
        b'        collection = call(ROOT, SERVICE, "ReadAlias", "(s)", ("default",))[0]\n'
        b'        store = Path(os.environ["HOME"]) / ".local/share/keyrings"\n'
        b"        if store.is_symlink():\n"
        b"            return False\n"
        b'        master = session, b"", b"", "text/plain"\n'
        b'        if collection == "/":\n'
        b"            # Only the empty seed creates a collection, and the GNOME-specific\n"
        b"            # method supplies the empty password without invoking a prompt.\n"
        b"            if store.exists() and any(store.iterdir()):\n"
        b"                return False\n"
        b'            properties = {"org.freedesktop.Secret.Collection.Label": GLib.Variant("s", "Default")}\n'
        b'            collection = call(ROOT, INTERNAL, "CreateWithMasterPassword",\n'
        b'                              "(a{sv}(oayays))", (properties, master))[0]\n'
        b'            if collection == "/":\n'
        b"                return False\n"
        b'            call(ROOT, SERVICE, "SetAlias", "(so)", ("default", collection))\n'
        b'        locked = call(collection, "org.freedesktop.DBus.Properties", "Get",\n'
        b'                      "(ss)", ("org.freedesktop.Secret.Collection", "Locked"))[0]\n'
        b"        if locked:\n"
        b'            call(ROOT, INTERNAL, "UnlockWithMasterPassword", "(o(oayays))", (collection, master))\n'
        b'        material = list(store.glob("*.keyring"))\n'
        b"        if not material or not all(\n"
        b"            stat.S_ISREG((info := path.lstat()).st_mode)\n"
        b"            and info.st_uid == os.getuid() and stat.S_IMODE(info.st_mode) == 0o600\n"
        b"            for path in material\n"
        b"        ):\n"
        b"            return False\n"
        b"        nonce = secrets.token_hex(24)\n"
        b"        secret = secrets.token_bytes(32)\n"
        b"        properties = {\n"
        b'            "org.freedesktop.Secret.Item.Label": GLib.Variant("s", "cchouse readiness probe"),\n'
        b'            "org.freedesktop.Secret.Item.Attributes": GLib.Variant("a{ss}", {"cchouse-probe": nonce}),\n'
        b"        }\n"
        b'        item, prompt = call(collection, "org.freedesktop.Secret.Collection", "CreateItem",\n'
        b'                            "(a{sv}(oayays)b)", (properties, (session, b"", secret, "application/octet-stream"), False))\n'
        b'        if prompt != "/" or item == "/":\n'
        b"            return False\n"
        b"        try:\n"
        b'            observed = call(item, "org.freedesktop.Secret.Item", "GetSecret", "(o)", (session,))[0]\n'
        b"        finally:\n"
        b'            if call(item, "org.freedesktop.Secret.Item", "Delete", "()", ())[0] != "/":\n'
        b"                return False\n"
        b"        return bytes(observed[2]) == secret\n"
        b"    finally:\n"
        b'        call(session, "org.freedesktop.Secret.Session", "Close", "()", ())\n'
        b"\n"
        b"\n"
        b"def main():\n"
        b"    if subprocess.check_output(\n"
        b'        ["/usr/bin/xdg-mime", "query", "default", "x-scheme-handler/claude"],\n'
        b"        timeout=2\n"
        b'    ).strip() != b"cch-desktop.desktop":\n'
        b"        return\n"
        b'    runtime = Path(os.environ["XDG_RUNTIME_DIR"]) / "cch-desktop"\n'
        b'    token = (runtime / "session-token").read_text().strip()\n'
        b'    lock = (runtime / "probe.lock").open("a")\n'
        b"    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
        b'    address = f"unix:path={runtime.parent}/bus"\n'
        b'    if os.environ["DBUS_SESSION_BUS_ADDRESS"] != address:\n'
        b"        return\n"
        b"    for _ in range(40):\n"
        b'        if (runtime / "ready").is_file() and (runtime / "ime.sock").is_socket():\n'
        b"            break\n"
        b"        time.sleep(0.1)\n"
        b"    else:\n"
        b"        return\n"
        b"    connection = Gio.DBusConnection.new_for_address_sync(\n"
        b"        address, Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT |\n"
        b"        Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION, None, None)\n"
        b'    if not Path("/usr/bin/gnome-keyring-daemon").is_file():\n'
        b"        return\n"
        b'    subprocess.run(["/usr/bin/systemctl", "--user", "daemon-reload"], timeout=2, check=True)\n'
        b'    subprocess.run(["/usr/bin/systemctl", "--user", "start", "gnome-keyring-daemon.service"],\n'
        b"                   timeout=3, check=True)\n"
        b"    with socket.socket(socket.AF_UNIX) as ibus_socket:\n"
        b'        ibus_socket.connect(str(runtime / "ibus.sock"))\n'
        b'        raw = ibus_socket.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))\n'
        b'        ibus, uid, _ = struct.unpack("3i", raw)\n'
        b"        if uid != os.getuid():\n"
        b"            return\n"
        b"\n"
        b"    def owner(name):\n"
        b"        return connection.call_sync(\n"
        b'            "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",\n'
        b'            "GetConnectionUnixProcessID", GLib.Variant("(s)", (name,)), None,\n'
        b"            Gio.DBusCallFlags.NONE, 1500, None).unpack()[0]\n"
        b"\n"
        b'    for name in ("org.freedesktop.portal.Desktop", "org.freedesktop.impl.portal.desktop.gtk"):\n'
        b"        connection.call_sync(\n"
        b'            "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",\n'
        b'            "StartServiceByName", GLib.Variant("(su)", (name, 0)), None,\n'
        b"            Gio.DBusCallFlags.NONE, 1600, None)\n"
        b"    try:\n"
        b"        ready = keyring(connection)\n"
        b"    except (GLib.Error, OSError, subprocess.SubprocessError):\n"
        b"        ready = False\n"
        b"    record = {\n"
        b'        "token": token,\n'
        b'        "keyring": ready,\n'
        b'        "portal": owner("org.freedesktop.portal.Desktop"),\n'
        b'        "gtk": owner("org.freedesktop.impl.portal.desktop.gtk"),\n'
        b'        "secret": owner(BUS) if ready else 0,\n'
        b'        "dbus": owner("org.freedesktop.DBus"),\n'
        b'        "ibus": ibus,\n'
        b"    }\n"
        b'    fd, name = tempfile.mkstemp(dir=runtime, prefix=".session.")\n'
        b"    try:\n"
        b'        with os.fdopen(fd, "w") as file:\n'
        b"            json.dump(record, file)\n"
        b'        if (runtime / "session-token").read_text().strip() == token:\n'
        b'            os.replace(name, runtime / "session.json")\n'
        b"    finally:\n"
        b"        Path(name).unlink(missing_ok=True)\n"
        b"\n"
        b"\n"
        b'if __name__ == "__main__":\n'
        b"    main()\n"
    ),
}

CLAUDE_USER = SimpleNamespace(pw_uid=1000, pw_gid=1000)


def remap_managed_state(base):
    managed_files = upgrade["managed_files"]
    with patch.dict(managed_files.__globals__, ROOT=GUEST_IMAGE):
        raw_files = managed_files(CLAUDE_USER)
    files = {base / path.relative_to("/"): spec for path, spec in raw_files.items()}
    directories = tuple(base / path.relative_to("/") for path in upgrade["DIRECTORIES"])
    links = {base / path.relative_to("/"): target for path, target in upgrade["LINKS"].items()}
    return files, directories, links


def populate_rootfs(base, files, directories, links, *, generation):
    if generation == "v0.1.21":
        for directory in directories:
            directory.mkdir(parents=True, exist_ok=True)
            directory.chmod(0o755)
        for path, (data, mode, _uid, _gid, _legacy) in files.items():
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
            path.chmod(mode)
        for link, target in links.items():
            link.parent.mkdir(parents=True, exist_ok=True)
            link.symlink_to(target)
        return

    guestd_bytes = {"v0.1.9": LEGACY_GUESTD_V019, "v0.1.16": LEGACY_GUESTD_V0116}[generation]
    seed = dict(LEGACY_SHARED_FILES)
    seed["/etc/systemd/system/cch-guestd.service"] = guestd_bytes
    for rel, content in seed.items():
        target = base / Path(rel).relative_to("/")
        mode = files[target][1]
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(content)
        target.chmod(mode)


def emulated_lstat(base):
    home = base / "home/claude"
    real_lstat = Path.lstat

    def fake_lstat(path):
        info = real_lstat(path)
        uid, gid = (CLAUDE_USER.pw_uid, CLAUDE_USER.pw_gid) if path.is_relative_to(home) else (0, 0)
        return SimpleNamespace(
            st_mode=info.st_mode,
            st_nlink=info.st_nlink,
            st_size=info.st_size,
            st_uid=uid,
            st_gid=gid,
        )

    return fake_lstat


def run_update_through_paths(base, files, directories, links):
    update = upgrade["update"]
    steps = []
    with patch.dict(
        update.__globals__,
        isolation=lambda: None,
        step=steps.append,
        managed_files=lambda _user: files,
        DIRECTORIES=directories,
        LINKS=links,
    ), patch("shutil.disk_usage", return_value=SimpleNamespace(free=2 << 30)), \
            patch("pwd.getpwnam", return_value=CLAUDE_USER), \
            patch.object(Path, "lstat", emulated_lstat(base)), \
            patch("subprocess.run", side_effect=AssertionError("packages should not run")):
        return update({}), steps


class UpgradeTests(unittest.TestCase):
    def test_only_known_defaults_are_replaceable(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root).resolve() / "default"
            path.write_bytes(b"old")
            path.chmod(0o644)
            info = path.stat()
            files = {path: (b"new", 0o644, info.st_uid, info.st_gid, (hashlib.sha256(b"old").hexdigest(),))}
            self.assertEqual(upgrade["pending_files"](files), [path])
            path.write_bytes(b"new")
            self.assertEqual(upgrade["pending_files"](files), [])
            path.chmod(0o600)
            with self.assertRaises(ValueError):
                upgrade["pending_files"](files)
            path.unlink()
            with self.assertRaises(ValueError):
                upgrade["pending_files"](files)

    def test_only_gtk_portal_uses_statx_fallback_and_accepts_its_old_dropin(self):
        with tempfile.TemporaryDirectory() as root:
            base = Path(root).resolve()
            files, _, _ = remap_managed_state(base)
            gtk = base / "etc/systemd/user/xdg-desktop-portal-gtk.service.d/90-cch-desktop.conf"
            stock = b"[Service]\nSlice=session.slice\n"
            self.assertEqual([p for p, spec in files.items() if b"SystemCallFilter=" in spec[0]], [gtk])
            data, mode, _, _, hashes = files[gtk]
            guestd_conf = GUEST_IMAGE.parent / "rust/cch-guestd/src/linux/cch-portal-gtk.conf"
            self.assertEqual(data, guestd_conf.read_bytes())
            self.assertIn(b"SystemCallFilter=~statx:ENOSYS", data.splitlines())
            self.assertEqual(hashes, (hashlib.sha256(stock).hexdigest(),))
            gtk.parent.mkdir(parents=True)
            with patch.object(Path, "lstat", emulated_lstat(base)):
                pending = upgrade["pending_files"]
                self.assertEqual(pending({gtk: files[gtk]}), [gtk])
                gtk.write_bytes(stock)
                gtk.chmod(mode)
                self.assertEqual(pending({gtk: files[gtk]}), [gtk])
                gtk.write_bytes(data)
                self.assertEqual(pending({gtk: files[gtk]}), [])
                for path, spec in files.items():
                    if path != gtk and spec[0] == stock:
                        path.parent.mkdir(parents=True, exist_ok=True)
                        path.write_bytes(data)
                        path.chmod(mode)
                        with self.assertRaises(ValueError):
                            pending({path: spec})
                gtk.write_bytes(stock + b"# custom\n")
                with self.assertRaises(ValueError):
                    pending({gtk: files[gtk]})

    def test_maintenance_preserves_guestd_chromium_wrapper_but_rejects_custom_versions(self):
        with tempfile.TemporaryDirectory() as root:
            base = Path(root).resolve()
            files, _, _ = remap_managed_state(base)
            path = base / "usr/local/bin/cch-chromium"
            path.parent.mkdir(parents=True)
            wrapper = (GUEST_IMAGE.parent / "rust/cch-guestd/src/linux/cch-chromium").read_bytes()
            path.write_bytes(wrapper)
            path.chmod(files[path][1])
            with patch.object(Path, "lstat", emulated_lstat(base)):
                self.assertEqual(upgrade["pending_files"]({path: files[path]}), [])
                path.write_bytes(wrapper + b"# custom\n")
                with self.assertRaises(ValueError):
                    upgrade["pending_files"]({path: files[path]})

    def test_desktop_package_refresh_and_maintenance_accept_only_stock(self):
        with tempfile.TemporaryDirectory() as root:
            base = Path(root).resolve()
            files, _, _ = remap_managed_state(base)
            path = base / "usr/local/bin/cch-desktop-package"
            seed = (GUEST_IMAGE / "files" / path.name).read_bytes()
            data, mode, _, _, legacy = files[path]
            previous = upgrade["previous_desktop_package"](seed)
            self.assertEqual(legacy, (hashlib.sha256(seed).hexdigest(), hashlib.sha256(previous).hexdigest()))
            with self.assertRaises(ValueError):
                upgrade["desktop_package"](previous)
            self.assertNotEqual(data, previous)
            self.assertNotEqual(data, seed)
            path.parent.mkdir(parents=True)
            with patch.object(Path, "lstat", emulated_lstat(base)):
                pending = upgrade["pending_files"]
                # Pre-desktop images still receive the helper at maintenance time.
                self.assertEqual(pending({path: files[path]}), [path])
                for stock in (seed, previous):
                    path.write_bytes(stock)
                    path.chmod(mode)
                    self.assertEqual(pending({path: files[path]}), [path])
                path.write_bytes(data)
                self.assertEqual(pending({path: files[path]}), [])
                path.write_bytes(seed + b"# custom\n")
                with self.assertRaises(ValueError):
                    pending({path: files[path]})

    def test_legacy_whitelist_shape_and_exclusions(self):
        legacy = upgrade["LEGACY"]
        self.assertEqual(
            set(legacy),
            {
                "cch-chromium",
                "cch-desktop-package",
                "cch-desktop-session-probe",
                "cch-portal-gtk.conf",
                "cch-guestd.service",
                "openbox-rc.xml",
                "openbox-autostart",
                "bash_profile",
                "xinitrc",
            },
        )
        for name, hashes in legacy.items():
            self.assertIsInstance(hashes, (tuple, frozenset), name)
            self.assertGreaterEqual(len(hashes), 1, name)
        self.assertEqual(
            set(legacy["cch-guestd.service"]),
            {
                hashlib.sha256(LEGACY_GUESTD_V019).hexdigest(),
                hashlib.sha256(LEGACY_GUESTD_V0116).hexdigest(),
            },
        )
        self.assertEqual(
            hashlib.sha256(LEGACY_GUESTD_V019).hexdigest(),
            "e31ee62ed6010d14603746009e42730b7c353d89dbddad39586a28baf937799d",
        )
        self.assertEqual(
            hashlib.sha256(LEGACY_GUESTD_V0116).hexdigest(),
            "53f7c23f726ee66ae62c426864c376a132e8ecb5bc3bc813794f1adafc65ec94",
        )
        self.assertEqual(
            hashlib.sha256(UNRELEASED_GUESTD_REQUIRES).hexdigest(),
            "aceba045b079be2567ff329f6ee5a4c6ec4455cdac410e7b15319e881dde6610",
        )
        self.assertEqual(
            hashlib.sha256(LAYOUT12_GUESTD).hexdigest(),
            "4cd58cb5fd6097111e6a9784769b510728af7c2d410c804349e048bb0609bd11",
        )
        self.assertNotIn(hashlib.sha256(UNRELEASED_GUESTD_REQUIRES).hexdigest(), legacy["cch-guestd.service"])
        self.assertNotIn(hashlib.sha256(LAYOUT12_GUESTD).hexdigest(), legacy["cch-guestd.service"])
        # v0.1.21-v0.1.35 stock hashes must stay registered alongside v0.1.9-v0.1.20 legacy hashes.
        self.assertEqual(
            hashlib.sha256(LEGACY_V0121_FILES["/usr/local/bin/cch-chromium"]).hexdigest(),
            "5c0f796263415e89905df3cec0b581a8ac17342b7308a129b214d30647d2bbee",
        )
        self.assertEqual(
            hashlib.sha256(LEGACY_V0121_FILES["/home/claude/.config/openbox/rc.xml"]).hexdigest(),
            "01b499ba32efe861a85b64be6471bee8960a5d1ccc4dd9b96746126d5f7ed1a8",
        )
        self.assertEqual(
            hashlib.sha256(LEGACY_V0121_FILES["/usr/local/bin/cch-desktop-session-probe"]).hexdigest(),
            "a5f74e12de248e02f47b47147a990503f4dc97cfef543c81ca0bf15221c31780",
        )
        self.assertIn(
            "5c0f796263415e89905df3cec0b581a8ac17342b7308a129b214d30647d2bbee",
            legacy["cch-chromium"],
        )
        self.assertIn(
            "01b499ba32efe861a85b64be6471bee8960a5d1ccc4dd9b96746126d5f7ed1a8",
            legacy["openbox-rc.xml"],
        )
        self.assertIn(
            "a5f74e12de248e02f47b47147a990503f4dc97cfef543c81ca0bf15221c31780",
            legacy["cch-desktop-session-probe"],
        )

    def test_v0121_historical_stock_files_pass_pending_paths_and_reject_user_edits(self):
        pending_paths = upgrade["pending_paths"]
        with tempfile.TemporaryDirectory() as root:
            base = Path(root).resolve()
            files, directories, links = remap_managed_state(base)
            populate_rootfs(base, files, directories, links, generation="v0.1.21")
            for rel, historical_bytes in LEGACY_V0121_FILES.items():
                target = base / Path(rel).relative_to("/")
                target.write_bytes(historical_bytes)
                target.chmod(files[target][1])
            with patch.dict(pending_paths.__globals__, DIRECTORIES=directories, LINKS=links), \
                    patch.object(Path, "lstat", emulated_lstat(base)):
                result = pending_paths(files)
            expected = [
                base / "usr/local/bin/cch-chromium",
                base / "usr/local/bin/cch-desktop-session-probe",
                base / "home/claude/.config/openbox/rc.xml",
            ]
            self.assertEqual(result, expected)

            # A user-edited session probe must still fail closed with exit 78.
            probe_path = base / "usr/local/bin/cch-desktop-session-probe"
            probe_path.write_bytes(LEGACY_V0121_FILES["/usr/local/bin/cch-desktop-session-probe"] + b"# custom\n")
            with patch.dict(pending_paths.__globals__, DIRECTORIES=directories, LINKS=links), \
                    patch.object(Path, "lstat", emulated_lstat(base)):
                with self.assertRaises(ValueError):
                    pending_paths(files)
            verified, _steps = run_update_through_paths(base, files, directories, links)
            self.assertFalse(verified)

    def test_v0136_stock_chromium_wrapper_is_upgraded_and_user_edits_skip(self):
        # v0.1.36-v0.1.41 shipped an about:blank-only wrapper; #543 replaces it with session restore.
        digest = hashlib.sha256(LEGACY_V0136_CHROMIUM).hexdigest()
        self.assertEqual(digest, "2f6d4dd5cc57300fbaaa982990a6bda914a1275d2f55f9302ff95537bfede650")
        self.assertIn(digest, upgrade["LEGACY"]["cch-chromium"])
        pending_paths = upgrade["pending_paths"]
        for content, upgraded in ((LEGACY_V0136_CHROMIUM, True), (LEGACY_V0136_CHROMIUM + b"# custom\n", False)):
            with self.subTest(upgraded=upgraded), tempfile.TemporaryDirectory() as root:
                base = Path(root).resolve()
                files, directories, links = remap_managed_state(base)
                populate_rootfs(base, files, directories, links, generation="v0.1.21")
                target = base / "usr/local/bin/cch-chromium"
                target.write_bytes(content)
                target.chmod(0o755)
                with patch.dict(pending_paths.__globals__, DIRECTORIES=directories, LINKS=links), \
                        patch.object(Path, "lstat", emulated_lstat(base)):
                    if upgraded:
                        self.assertEqual(pending_paths(files), [target])
                        self.assertIn(b"--restore-last-session", files[target][0])
                    else:
                        with self.assertRaises(ValueError):
                            pending_paths(files)

    def test_three_generation_rootfs_pass_pending_paths(self):
        pending_paths = upgrade["pending_paths"]
        for generation in ("v0.1.9", "v0.1.16", "v0.1.21"):
            with self.subTest(generation=generation), tempfile.TemporaryDirectory() as root:
                base = Path(root).resolve()
                files, directories, links = remap_managed_state(base)
                populate_rootfs(base, files, directories, links, generation=generation)
                with patch.dict(pending_paths.__globals__, DIRECTORIES=directories, LINKS=links), \
                        patch.object(Path, "lstat", emulated_lstat(base)):
                    result = pending_paths(files)
                expected = [] if generation == "v0.1.21" else [*files, *directories, *links]
                self.assertEqual(result, expected)

    def test_unapproved_guestd_and_modified_files_skip_with_exit_78(self):
        cases = (
            ("layout-1-2-guestd", "/etc/systemd/system/cch-guestd.service", LAYOUT12_GUESTD),
            ("unreleased-requires-guestd", "/etc/systemd/system/cch-guestd.service", UNRELEASED_GUESTD_REQUIRES),
            ("user-edited-guestd", "/etc/systemd/system/cch-guestd.service", LEGACY_GUESTD_V019 + b"# user edit\n"),
            ("user-edited-bash-profile", "/home/claude/.bash_profile", b"# custom profile\n"),
        )
        pending_paths = upgrade["pending_paths"]
        for label, rel, content in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as root:
                base = Path(root).resolve()
                files, directories, links = remap_managed_state(base)
                populate_rootfs(base, files, directories, links, generation="v0.1.16")
                (base / Path(rel).relative_to("/")).write_bytes(content)
                with patch.dict(pending_paths.__globals__, DIRECTORIES=directories, LINKS=links), \
                        patch.object(Path, "lstat", emulated_lstat(base)):
                    with self.assertRaises(ValueError):
                        pending_paths(files)
                verified, _steps = run_update_through_paths(base, files, directories, links)
                self.assertFalse(verified)

    def test_missing_legacy_file_skips_with_exit_78(self):
        pending_paths = upgrade["pending_paths"]
        legacy_paths = (
            "/usr/local/bin/cch-chromium",
            "/etc/systemd/system/cch-guestd.service",
            "/home/claude/.config/openbox/rc.xml",
            "/home/claude/.config/openbox/autostart",
            "/home/claude/.bash_profile",
            "/home/claude/.xinitrc",
        )
        for rel in legacy_paths:
            with self.subTest(missing=rel), tempfile.TemporaryDirectory() as root:
                base = Path(root).resolve()
                files, directories, links = remap_managed_state(base)
                populate_rootfs(base, files, directories, links, generation="v0.1.9")
                (base / Path(rel).relative_to("/")).unlink()
                with patch.dict(pending_paths.__globals__, DIRECTORIES=directories, LINKS=links), \
                        patch.object(Path, "lstat", emulated_lstat(base)):
                    with self.assertRaises(ValueError):
                        pending_paths(files)
                verified, _steps = run_update_through_paths(base, files, directories, links)
                self.assertFalse(verified)

    def test_modified_file_skips_entire_plan(self):
        with tempfile.TemporaryDirectory() as root:
            first, second = Path(root).resolve() / "missing", Path(root).resolve() / "preferences"
            second.write_bytes(b"user edit")
            second.chmod(0o644)
            files = {first: (b"default", 0o644, 0, 0, None),
                     second: (b"default", 0o644, second.stat().st_uid, second.stat().st_gid, None)}
            with self.assertRaises(ValueError):
                upgrade["pending_files"](files)
            self.assertEqual(second.read_bytes(), b"user edit")
            self.assertFalse(first.exists())

    def test_pending_paths_checks_directory_and_link(self):
        with tempfile.TemporaryDirectory() as root:
            directory = Path(root).resolve() / "managed"
            link = directory / "link"
            pending = upgrade["pending_paths"]
            with patch.dict(pending.__globals__, DIRECTORIES=(directory,), LINKS={link: "expected"}):
                self.assertEqual(pending({}), [directory, link])
                directory.mkdir(mode=0o755)
                directory.chmod(0o755)
                link.symlink_to("expected")
                # Emulate guest root ownership on an unprivileged test host.
                lstat = Path.lstat

                def owned(path):
                    info = lstat(path)
                    return SimpleNamespace(st_mode=info.st_mode, st_uid=0, st_gid=0)

                with patch.object(Path, "lstat", owned):
                    self.assertEqual(pending({}), [])
                    directory.chmod(0o700)
                    with self.assertRaises(ValueError):
                        pending({})
                    directory.chmod(0o755)
                    link.unlink()
                    link.symlink_to("changed")
                    with self.assertRaises(ValueError):
                        pending({})
                    link.unlink()
                    link.write_bytes(b"file")
                    with self.assertRaises(ValueError):
                        pending({})

    def test_pending_paths_rejects_symlink_parent(self):
        with tempfile.TemporaryDirectory() as root:
            base = Path(root).resolve()
            parent = base / "alias"
            parent.symlink_to(base)
            pending = upgrade["pending_paths"]
            with patch.dict(pending.__globals__, DIRECTORIES=(parent / "missing",), LINKS={}):
                with self.assertRaises(ValueError):
                    pending({})

    def test_browser_only_skips_managed_files_and_requires_isolation(self):
        update = upgrade["update"]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "browser-update.json").write_text("{}")
            with patch.dict(update.__globals__, ROOT=root, step=lambda _: None,
                            managed_files=lambda _: self.fail("browser update touched managed files")), \
                    patch("shutil.disk_usage", return_value=SimpleNamespace(free=2 << 30)), \
                    patch("os.sync") as sync, patch.dict(update.__globals__, isolation=lambda: None), \
                    patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0)) as run:
                with patch.dict(update.__globals__, isolation=lambda: upgrade["require"](False)), self.assertRaises(ValueError):
                    update({})
                run.assert_not_called()
                checks = []
                with patch.dict(update.__globals__, isolation=lambda: checks.append(True)):
                    self.assertTrue(update({}))
                self.assertEqual(checks, [True, True])
                self.assertEqual(run.call_args.args[0][:3], ["/usr/bin/unshare", "--net", "--"])
                sync.assert_called_once()
                run.return_value = subprocess.CompletedProcess([], 78)
                self.assertFalse(update({}))

    def test_browser_only_exact_pair_plan_and_whole_disk_diff(self):
        packages = upgrade["packages"]
        helper = runpy.run_path(str(GUEST_IMAGE / "files/cch-desktop-package"))
        names = ["chromium", "chromium-common"]
        target = "156.0.8078.159-1~deb13u1"
        source = "156.0.8078.149-1~deb13u1"
        first = "156.0.8078.114-1~deb13u1"
        items = [dict(name=name, arch="arm64", version=target, size_bytes=4, sha256=str(i) * 64)
                 for i, name in enumerate(names)]
        manifest = dict(deb_packages=items + [dict(name="unrelated", arch="arm64", version="old")])
        for mode in ("ok", "old", "mixed", "higher", "stale", "dirty", "audit", "edited", "config", "fake", "overwrite", "restore", "third",
                     "bad-plan", "no-proof", "post-drift", "bad-hash"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                (root / "runtime-manifest.json").write_text(json.dumps(manifest))
                start = first if mode == "old" else source
                (root / "browser-update.json").write_text(json.dumps(dict(source=start, target=target)))
                db = {(name, "arm64"): (start, "install ok installed") for name in names}
                db["unrelated", "arm64"] = ("custom", "install ok installed")
                if mode == "mixed":
                    db["chromium", "arm64"] = (first, "install ok installed")
                if mode in ("higher", "stale"):
                    db.update({(name, "arm64"): ("200" if mode == "higher" else first, "install ok installed") for name in names})
                if mode == "dirty":
                    db["chromium", "arm64"] = (start, "install ok unpacked")
                for item in items:
                    (root / (item["sha256"] + ".deb")).write_bytes(b"test")
                events = []

                edited, deleted = root / "edited", root / "deleted"
                edited.write_bytes(b"user")

                def command(args, *, capture=False, env=None):
                    if "-s" in args:
                        events.append("plan")
                        plan = "".join(f"Inst {name} ({target} local [arm64])\n" for name in names)
                        if mode == "bad-plan":
                            plan += "Inst unrelated (2 local [arm64])\n"
                        return SimpleNamespace(stdout=plan.encode())
                    if "-y" in args:
                        events.append("install")
                        if mode in ("config", "overwrite", "restore"):
                            self.assertIn("Dpkg::Options::=--force-confold", args)
                        if mode == "overwrite":
                            edited.write_bytes(b"default")
                        if mode == "restore":
                            deleted.touch()
                        self.assertEqual(args[-2:], [f"{name}:arm64={target}" for name in names])
                        if mode != "no-proof":
                            (Path(env["CCH_SYSTEM_PLAN"]) / "verified").touch()
                        if mode != "post-drift":
                            db.update({(name, "arm64"): (target, "install ok installed") for name in names})
                        if mode == "third":
                            db["unrelated", "arm64"] = ("new", "install ok installed")

                def repository(_stage, changes, _work):
                    events.append("verify")
                    self.assertEqual([p["name"] for p in changes], names)
                    if mode == "bad-hash":
                        raise helper["Unverified"]()

                def output(*args):
                    if mode in ("config", "fake", "overwrite", "restore"):
                        if args[0] == "dpkg-query":
                            return f" {edited} {'0' * 32}\n {deleted} {'0' * 32}"
                        if "--verify" in args:
                            if mode == "fake":
                                return f"??5?????? c {root / 'unregistered'}"
                            return f"??5?????? c {edited}\nmissing   c {deleted}"
                    return "dirty" if ("--audit" in args and mode == "audit") or ("--verify" in args and mode == "edited") else ""

                api = dict(helper, installed=lambda: dict(db), command=command, make_repository=repository)
                with patch.dict(packages.__globals__, ROOT=root, output=output, step=lambda _: None), \
                        patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0)):
                    if mode in ("ok", "old", "config"):
                        packages(api)
                        self.assertEqual(events, ["verify", "plan", "install"])
                    elif mode in ("third", "post-drift", "no-proof", "overwrite", "restore"):
                        with self.assertRaises(ValueError):
                            packages(api)
                        self.assertIn("install", events)
                    elif mode == "bad-hash":
                        with self.assertRaises(helper["Unverified"]):
                            packages(api)
                        self.assertNotIn("install", events)
                    else:
                        with self.assertRaises(SystemExit) as caught:
                            packages(api)
                        self.assertEqual(caught.exception.code, 78)
                        self.assertEqual(events, ["verify", "plan"] if mode == "bad-plan" else [])

    def test_packages_prewrite_drift_and_dirty_audit_exit_78(self):
        packages = upgrade["packages"]

        def exact(db, key):
            return db.get((key[0], key[2])) == (key[1], "install ok installed")

        cases = (
            (
                "non-chromium-mismatch",
                {"deb_packages": [{"name": "other", "version": "2", "arch": "arm64"}]},
                {("other", "arm64"): ("1", "install ok installed")},
                "",
            ),
            (
                "chromium-unexpected-version",
                {
                    "deb_packages": [
                        {
                            "name": "chromium",
                            "version": "156.0.8078.114-2~deb13u1",
                            "arch": "arm64",
                            "sha256": "0" * 64,
                            "size_bytes": 1,
                        }
                    ]
                },
                {("chromium", "arm64"): ("156.0.8078.113-1~deb13u1", "install ok installed")},
                "",
            ),
            (
                "chromium-common-unexpected-version",
                {
                    "deb_packages": [
                        {
                            "name": "chromium-common",
                            "version": "156.0.8078.114-2~deb13u1",
                            "arch": "arm64",
                            "sha256": "0" * 64,
                            "size_bytes": 1,
                        }
                    ]
                },
                {("chromium-common", "arm64"): ("156.0.8078.113-1~deb13u1", "install ok installed")},
                "",
            ),
            (
                "chromium-unexpected-arch",
                {
                    "deb_packages": [
                        {
                            "name": "chromium",
                            "version": "156.0.8078.114-2~deb13u1",
                            "arch": "amd64",
                            "sha256": "0" * 64,
                            "size_bytes": 1,
                        }
                    ]
                },
                {},
                "",
            ),
            (
                "dirty-dpkg-audit",
                {"deb_packages": [{"name": "other", "version": "2", "arch": "arm64"}]},
                {("other", "arm64"): ("2", "install ok installed")},
                "The following packages are in a mess due to serious problems",
            ),
        )

        for label, manifest, before, audit in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as root:
                (Path(root) / "runtime-manifest.json").write_text(json.dumps(manifest))
                api = {
                    "installed": lambda b=before: dict(b),
                    "exact": exact,
                    "configure_apt": lambda *_args: self.fail("must not configure apt on pre-write drift"),
                    "command": lambda *_args, **_kwargs: self.fail("must not run apt on pre-write drift"),
                }
                with patch.dict(
                    packages.__globals__,
                    ROOT=Path(root),
                    step=lambda _: None,
                    output=lambda *args, a=audit: a if args == ("dpkg", "--audit") else "",
                ), self.assertRaises(SystemExit) as caught:
                    packages(api)
                self.assertEqual(caught.exception.code, 78)

    def test_packages_post_install_failure_raises_instead_of_exit_78(self):
        packages = upgrade["packages"]

        def exact(db, key):
            return db.get((key[0], key[2])) == (key[1], "install ok installed")

        manifest = {
            "deb_packages": [
                {
                    "name": "chromium",
                    "version": "156.0.8078.114-2~deb13u1",
                    "arch": "arm64",
                    "sha256": "a" * 64,
                    "size_bytes": 4,
                }
            ]
        }

        for mode in ("apt-install-crash", "missing-verified-marker", "post-install-audit-dirty", "post-install-db-drift"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as root:
                root_path = Path(root)
                (root_path / "runtime-manifest.json").write_text(json.dumps(manifest))
                (root_path / ("a" * 64 + ".deb")).write_bytes(b"deb!")
                installed_state = {("chromium", "arm64"): ("156.0.8078.114-1~deb13u1", "install ok installed")}
                audit_calls = []

                def fake_output(*args):
                    if args == ("dpkg", "--audit"):
                        audit_calls.append(True)
                        if len(audit_calls) == 2 and mode == "post-install-audit-dirty":
                            return "broken package after install"
                    return ""

                def fake_configure_apt(work, _has_packages):
                    (work / "apt.conf").write_text("")
                    return {}

                def fake_command(args, *, capture=False, env=None):
                    if "-s" in args:
                        return SimpleNamespace(stdout=b"Inst chromium\n")
                    if "-y" in args:
                        if mode == "apt-install-crash":
                            raise subprocess.CalledProcessError(100, args)
                        if mode != "missing-verified-marker":
                            (Path(env["CCH_SYSTEM_PLAN"]) / "verified").touch()
                            if mode != "post-install-db-drift":
                                installed_state[("chromium", "arm64")] = (
                                    "156.0.8078.114-2~deb13u1",
                                    "install ok installed",
                                )
                    return SimpleNamespace(stdout=b"")

                api = {
                    "installed": lambda: dict(installed_state),
                    "exact": exact,
                    "configure_apt": fake_configure_apt,
                    "make_repository": lambda *_args: None,
                    "identity": lambda item: (item["name"], item["version"], item["architecture"]),
                    "verify_plan": lambda *_args: None,
                    "command": fake_command,
                }
                expected_exc = subprocess.CalledProcessError if mode == "apt-install-crash" else ValueError
                with patch.dict(
                    packages.__globals__,
                    ROOT=root_path,
                    step=lambda _: None,
                    output=fake_output,
                ), self.assertRaises(expected_exc):
                    packages(api)

    def test_update_returns_false_on_packages_exit_78_and_raises_on_other_errors(self):
        update = upgrade["update"]
        for returncode in (78, 1):
            with self.subTest(returncode=returncode):
                steps = []

                def fake_run(args, *, check=False, **_kwargs):
                    result = subprocess.CompletedProcess(args, returncode)
                    if check:
                        result.check_returncode()
                    return result

                with patch.dict(
                    update.__globals__,
                    isolation=lambda: None,
                    step=steps.append,
                    managed_files=lambda _user: {},
                    pending_paths=lambda _files, _report=None: [],
                ), patch("shutil.disk_usage", return_value=SimpleNamespace(free=2 << 30)), \
                        patch("pwd.getpwnam", return_value=CLAUDE_USER), \
                        patch("subprocess.run", side_effect=fake_run):
                    if returncode == 78:
                        self.assertFalse(update({}))
                        self.assertEqual(steps, ["paths", "packages"])
                    else:
                        with self.assertRaises(subprocess.CalledProcessError) as caught:
                            update({})
                        self.assertEqual(caught.exception.returncode, 1)
                        self.assertEqual(steps, ["paths", "packages"])

    def test_guest_space_reports_rounded_shortfall_before_writes(self):
        update = upgrade["update"]
        for missing, gb in ((1, 1), (1_000_000_000, 1), (1 << 30, 2)):
            with patch.dict(update.__globals__, isolation=lambda: None, step=lambda _: None), \
                    patch("shutil.disk_usage", return_value=SimpleNamespace(free=(1 << 30) - missing)), \
                    self.assertRaises(upgrade["DiskShortfall"]) as caught:
                update({})
            self.assertEqual(caught.exception.gb, gb)


if __name__ == "__main__":
    unittest.main()
