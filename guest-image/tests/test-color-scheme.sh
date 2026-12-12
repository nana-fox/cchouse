#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import os
import shutil
from pathlib import Path
import socket
import stat
import subprocess
import sys
import tempfile
import time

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
        (runtime / 'bus').unlink()

    # The user's own symlinked settings.ini (dotfiles) stays a link; its target gets the scheme.
    dotfiles = home / 'dotfiles'
    dotfiles.mkdir()
    (dotfiles / 'gtk.ini').write_text('[Settings]\ngtk-font-name=Noto Sans 10\n')
    ini.unlink()
    ini.symlink_to('../../dotfiles/gtk.ini')
    assert run('light') == 0
    assert ini.is_symlink() and os.readlink(ini) == '../../dotfiles/gtk.ini'
    assert (dotfiles / 'gtk.ini').read_text() == '[Settings]\ngtk-font-name=Noto Sans 10\ngtk-application-prefer-dark-theme=0\n'
    assert list(ini.parent.glob('.settings.*')) == [] and list(dotfiles.glob('.settings.*')) == []
    # A link to a directory or to nothing (even beside an existing file) is refused and nothing written.
    (dotfiles / 'gtk-dir').mkdir()
    for dangling in (dotfiles / 'gtk-dir', dotfiles / 'missing' / 'gtk.ini', dotfiles / 'new.ini'):
        ini.unlink()
        ini.symlink_to(dangling)
        assert run('dark') != 0, dangling
        assert ini.is_symlink() and os.readlink(ini) == str(dangling)
    assert list((dotfiles / 'gtk-dir').iterdir()) == []
    assert not (dotfiles / 'missing').exists() and not (dotfiles / 'new.ini').exists()
    ini.unlink()
    # So is a directory in the file's place: mv would move the new file into it.
    ini.mkdir()
    assert run('dark') != 0
    assert list(ini.iterdir()) == []
    ini.rmdir()
    assert list(ini.parent.glob('.settings.*')) == [] and list(dotfiles.glob('.settings.*')) == []

    # A dconf that never answers (dconf-service stuck) is cut off by a real, enforcing timeout.
    hang = tmp / 'hang'
    hang.mkdir()
    (hang / 'dconf').write_text('#!/bin/sh\nexec sleep 30\n')
    real_timeout = shutil.which('timeout', path=os.environ['PATH']) or shutil.which('gtimeout', path=os.environ['PATH'])
    if real_timeout:
        (hang / 'timeout').symlink_to(real_timeout)
    else:
        # macOS has no coreutils timeout: one that really kills the command after its limit.
        (hang / 'timeout').write_text(f'''#!{sys.executable}
import subprocess, sys
try:
    sys.exit(subprocess.run(sys.argv[2:], timeout=float(sys.argv[1])).returncode)
except subprocess.TimeoutExpired:
    sys.exit(124)
''')
    for stub in ('dconf', 'timeout'):
        if not (hang / stub).is_symlink():
            (hang / stub).chmod(0o755)
    bus = socket.socket(socket.AF_UNIX)
    bus.bind(str(runtime / 'bus'))
    try:
        started = time.monotonic()
        assert run('light', PATH=f'{hang}:{stubs}:{os.environ["PATH"]}') == 0
        assert time.monotonic() - started < 6
        assert ini.read_text().endswith('gtk-application-prefer-dark-theme=0\n')
    finally:
        bus.close()
        (runtime / 'bus').unlink()

    before = ini.read_text()
    for invalid in ('', 'Dark', 'auto', 'prefer-dark', '1'):
        assert run(invalid) == 2, invalid
    assert run() == 2
    assert ini.read_text() == before

    # Model the disk's xsettingsd on macOS too. Record what each HUP would load, without
    # ever signalling a host process. Chromium 156 samples the preceding GTK theme.
    state = home / '.local/state/cchouse'
    state.mkdir(parents=True)
    conf = state / 'xsettingsd.conf'
    pid = state / 'xsettingsd.pid'
    pid.write_text('42\n')
    proc = tmp / 'proc/42'
    proc.mkdir(parents=True)
    daemon = stubs / 'xsettingsd'
    daemon.write_text('#!/bin/sh\nexit 1\n')
    daemon.chmod(0o755)
    (proc / 'cmdline').write_bytes(f'{daemon}\0-c\0{conf}\0'.encode())
    (proc / 'status').write_text('SigCgt:\t0000000000000001\n')
    (stubs / 'flock').write_text('#!/bin/sh\nexit 0\n')
    (stubs / 'flock').chmod(0o755)
    reloads = tmp / 'reloads'
    probe = tmp / 'probe'
    probe.write_text(f'''kill() {{
    [ "$*" = "-HUP 42" ] || exit 1
    cat "{conf}" >> "{reloads}"
}}
''' + helper.read_text().replace('/proc/', f'{tmp}/proc/'))
    helper = probe
    for mode, dpi in [('dark', 196608), ('light', 98304)]:
        other = f'Xft/DPI {dpi}\nXft/Antialias 1\n'
        conf.write_text(other + 'Net/ThemeName "old"\n')
        reloads.write_text('')
        assert run(mode) == 0
        theme = f'cchouse-{mode}'
        final = other + f'Net/ThemeName "{theme}"\n'
        assert conf.read_text() == final
        assert reloads.read_text() == other + f'Net/ThemeName "{theme}-sync"\n' + final
        for name in (theme, theme + '-sync'):
            css = home / '.local/share/themes' / name / 'gtk-3.0/gtk.css'
            variant = '-dark' if mode == 'dark' else ''
            assert css.read_text() == f'@import url("resource:///org/gtk/libgtk/theme/Adwaita/gtk{variant}.css");\n'
        reloads.write_text('')
        assert run(mode) == 0 and not reloads.read_text()

    # A stale PID, or a daemon still starting without its HUP handler, must not be signalled.
    (proc / 'status').write_text('SigCgt:\t0000000000000000\n')
    assert run('dark') == 0 and not reloads.read_text()
    (proc / 'status').write_text('SigCgt:\t0000000000000001\n')
    (proc / 'cmdline').write_bytes(b'unrelated\0')
    assert run('light') == 0 and not reloads.read_text()
print('guest color scheme: settings.ini merge, bounded dconf, GTK themes, live XSettings reload and DPI preservation')
PY
