#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import os
from pathlib import Path
import socket
import stat
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
helper = root / 'cchbin' / 'cch-set-color-scheme'
build_app = (root.parent / 'app' / 'scripts' / 'build-app.sh').read_text()
# Shipped to every disk through /mnt/cchbin, never baked into the disk recipe (#288).
assert 'cchbin/cch-set-color-scheme' in build_app
assert not (root / 'files' / 'cch-set-color-scheme').exists()
assert 'cch-set-color-scheme' not in (root / 'files' / 'cch-provision.sh').read_text()
assert os.access(helper, os.X_OK)

with tempfile.TemporaryDirectory(dir='/tmp') as directory:
    tmp = Path(directory)
    stubs = tmp / 'bin'
    stubs.mkdir()
    log = tmp / 'dconf.log'
    (stubs / 'dconf').write_text('''#!/bin/sh
printf '%s|%s\\n' "$DBUS_SESSION_BUS_ADDRESS" "$*" >> "$TEST_LOG"
exit "${TEST_DCONF_EXIT:-0}"
''')
    (stubs / 'timeout').write_text('#!/bin/sh\nshift\nexec "$@"\n')
    for stub in ('dconf', 'timeout'):
        (stubs / stub).chmod(0o755)
    home = tmp / 'home'
    runtime = tmp / 'run'
    home.mkdir()
    runtime.mkdir()
    ini = home / '.config/gtk-3.0/settings.ini'
    env = dict(os.environ, PATH=f'{stubs}:{os.environ["PATH"]}', HOME=str(home),
               XDG_RUNTIME_DIR=str(runtime), TEST_LOG=str(log))

    def run(*args, **overrides):
        return subprocess.run(['/bin/sh', helper, *args], env=dict(env, **overrides), timeout=10).returncode

    def calls():
        return log.read_text().splitlines() if log.exists() else []

    # Before the desktop session there is no bus: only settings.ini, which Chromium reads at start.
    assert run('dark') == 0
    assert ini.read_text() == '[Settings]\ngtk-application-prefer-dark-theme=1\n'
    assert stat.S_IMODE(ini.stat().st_mode) == 0o600
    assert calls() == []
    assert run('light') == 0
    assert ini.read_text() == '[Settings]\ngtk-application-prefer-dark-theme=0\n'
    assert list(ini.parent.glob('.settings.*')) == []

    # Every other line of the user's settings.ini stays as it was.
    ini.write_text('# kept\n[Other]\na=1\n[Settings]\ngtk-font-name=Noto Sans 10\n'
                   '  gtk-application-prefer-dark-theme = 0\ngtk-application-prefer-dark-theme=0\n[Tail]\nb=2\n')
    assert run('dark') == 0
    assert ini.read_text() == ('# kept\n[Other]\na=1\n[Settings]\ngtk-font-name=Noto Sans 10\n'
                               'gtk-application-prefer-dark-theme=1\n[Tail]\nb=2\n')
    ini.write_text('[Settings]\ngtk-font-name=Noto Sans 10\n')
    assert run('light') == 0
    assert ini.read_text() == '[Settings]\ngtk-font-name=Noto Sans 10\ngtk-application-prefer-dark-theme=0\n'
    ini.write_text('[Other]\na=1\n')
    assert run('dark') == 0
    assert ini.read_text() == '[Other]\na=1\n[Settings]\ngtk-application-prefer-dark-theme=1\n'

    # With the session bus up, dconf carries it to xdg-desktop-portal-gtk and a running Chromium.
    bus = socket.socket(socket.AF_UNIX)
    bus.bind(str(runtime / 'bus'))
    try:
        assert run('dark') == 0
        assert run('light') == 0
        address = f'unix:path={runtime}/bus'
        assert calls() == [
            f"{address}|write /org/gnome/desktop/interface/color-scheme 'prefer-dark'",
            f"{address}|write /org/gnome/desktop/interface/color-scheme 'default'",
        ]
        # A dconf failure (no dconf-service) never fails the helper: settings.ini still applies.
        assert run('dark', TEST_DCONF_EXIT='1') == 0
        assert ini.read_text().endswith('gtk-application-prefer-dark-theme=1\n')
    finally:
        bus.close()

    before = ini.read_text()
    for invalid in ('', 'Dark', 'auto', 'prefer-dark', '1'):
        assert run(invalid) == 2, invalid
    assert run() == 2
    assert ini.read_text() == before
print('guest color scheme: settings.ini merge, dconf over the session bus, cchbin-only delivery')
PY
