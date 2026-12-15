#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import os
import shutil
import fcntl
import runpy
from unittest.mock import patch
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
[ "$1" != read ] || exit 0
printf '%s|%s\\n' "$DBUS_SESSION_BUS_ADDRESS" "$*" >> "$TEST_LOG"
exit "${TEST_DCONF_EXIT:-0}"
''')
    (stubs / 'dconf').chmod(0o755)
    home = tmp / 'home'
    runtime = tmp / 'run'
    home.mkdir()
    runtime.mkdir()
    ini = home / '.config/gtk-3.0/settings.ini'
    env = dict(os.environ, PATH=f'{stubs}:{os.environ["PATH"]}', HOME=str(home),
               XDG_RUNTIME_DIR=str(runtime), TEST_LOG=str(log))

    def run(*args, **overrides):
        return subprocess.run([sys.executable, '-I', helper, *args], env=dict(env, **overrides), timeout=10).returncode

    def calls():
        return log.read_text().splitlines() if log.exists() else []

    # Before the desktop session we can prepare GTK without a bus or a known scale.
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
        # Failed writes reach the retry worker even after the GTK file has been updated.
        assert run('dark', TEST_DCONF_EXIT='1') == 11
        assert run('dark', PATH=str(home)) == 0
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
    (hang / 'dconf').chmod(0o755)
    bus = socket.socket(socket.AF_UNIX)
    bus.bind(str(runtime / 'bus'))
    try:
        started = time.monotonic()
        assert run('light', PATH=f'{hang}:{stubs}:{os.environ["PATH"]}') != 0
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

    # Exercise the actual merge and receipt code, with only Linux/X11 operations
    # replaced. Never use a real PID or send a signal from the test runner.
    with patch.dict(os.environ, env):
        app = runpy.run_path(str(helper))['main']
    scope = app.__globals__
    state = scope['STATE']
    conf = scope['CONFIG']
    (state / 'xsettingsd.pid').write_text('42\n')
    identity = [42, b'1', 127, b'boot']
    # The baked --serve writes the PID before exec, and xsettingsd catches
    # HUP only after loading its config. Neither intermediate state is safe.
    proc = tmp / 'proc/42'
    proc.mkdir(parents=True)
    boot = tmp / 'proc/sys/kernel/random/boot_id'
    boot.parent.mkdir(parents=True)
    boot.write_bytes(b'boot\n')
    (proc / 'stat').write_bytes(b'42 (xsettingsd) ' + b'0 ' * 19 + b'1\n')
    (proc / 'exe').symlink_to('/usr/bin/xsettingsd')
    args = b'/usr/bin/xsettingsd\0-c\0' + bytes(conf) + b'\0'
    with patch.dict(scope, Path=lambda name: tmp / name.lstrip('/'), selection=lambda: 127):
        for cmd, mask in [(b'sh\0--serve\0', 1), (args + b'other\0', 1), (args, 0), (args, 1)]:
            (proc / 'cmdline').write_bytes(cmd)
            (proc / 'status').write_text(f'SigCgt:\t{mask:016x}\n')
            try:
                assert scope['owner']() == tuple(identity)
                assert cmd == args and mask == 1
            except ValueError:
                assert cmd != args or mask != 1
    published = {}
    signals = []

    def unlocked():
        with (state / 'display-scale.lock').open('a') as fd:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def hup(fd, sig):
        unlocked()
        signals.append(conf.read_text())
        published.clear()
        published.update(line.split(None, 1) for line in conf.read_bytes().splitlines())

    scope.update(owner=lambda: tuple(identity), live=lambda: dict(published))
    def apply(*args):
        code = app(list(args))
        unlocked()
        if code == 10:
            code = app([*args, '--finish'])
        return code

    with patch.object(os, 'pidfd_open', lambda pid: os.open(os.devnull, os.O_RDONLY), create=True), \
         patch.object(scope['signal'], 'pidfd_send_signal', hup, create=True), \
         patch.object(scope['time'], 'sleep', lambda _: unlocked()):
        for mode, dpi in [('dark', 196608), ('light', 98304)]:
            other = f'Xft/DPI {dpi}\nXft/Antialias 1\n'
            conf.write_text(other + 'Net/ThemeName "old"\n')
            signals.clear()
            assert apply(mode) == 0
            theme = f'cchouse-{mode}'
            final = other + f'Net/ThemeName "{theme}"\n'
            assert conf.read_text() == final
            assert signals == [other + f'Net/ThemeName "{theme}-sync"\n', final]
            for name in (theme, theme + '-sync'):
                css = home / '.local/share/themes' / name / 'gtk-3.0/gtk.css'
                variant = '-dark' if mode == 'dark' else ''
                assert css.read_text() == f'@import url("resource:///org/gtk/libgtk/theme/Adwaita/gtk{variant}.css");\n'
            signals.clear()
            before = conf.stat().st_mtime_ns
            assert apply(mode) == 0 and not signals and conf.stat().st_mtime_ns == before
            published[b'Net/ThemeName'] = b'"stale"'
            assert apply(mode) == 0 and len(signals) == 2
            signals.clear()
            identity[2] += 1
            assert apply(mode) == 0 and len(signals) == 2

        signals.clear()
        with patch.dict(os.environ, env), socket.socket(socket.AF_UNIX) as bus:
            bus.bind(str(runtime / 'bus'))
            with patch.dict(scope, run=lambda *args, **kwargs: (unlocked(), b'')[1]):
                assert apply('light') == 0 and not signals
        (runtime / 'bus').unlink()
        css.write_text('damaged')
        assert apply('light') == 0 and len(signals) == 2
        assert 'Adwaita/gtk.css' in css.read_text()
        css.unlink()
        assert apply('light') == 0 and css.is_file() and len(signals) == 4
        css.unlink()
        css.symlink_to(ini)
        before = ini.read_bytes()
        assert run('light') != 0 and ini.read_bytes() == before and css.is_symlink()
        css.unlink()
        css.mkdir()
        assert run('light') != 0 and not list(css.iterdir())
        css.rmdir()

        assert app(['dark']) == 10
        with patch.object(scope['signal'], 'pidfd_send_signal', side_effect=OSError):
            try:
                app(['dark', '--finish'])
                raise AssertionError('final HUP failure was ignored')
            except OSError:
                pass
        signals.clear()
        assert apply('dark') == 0 and len(signals) == 2
        assert app(['light']) == 10
        identity[2] += 1
        try:
            app(['light', '--finish'])
            raise AssertionError('second phase accepted another X owner')
        except ValueError:
            pass
        with patch.object(scope['signal'], 'pidfd_send_signal', lambda *_: None):
            published.clear()
            try:
                apply('light')
                raise AssertionError('failed readback was acknowledged')
            except ValueError:
                pass

    # A same-name user directory or link is never adopted as an empty theme.
    directory = css.parent.parent
    shutil.rmtree(directory)
    directory.mkdir()
    assert run('light') != 0 and not list(directory.iterdir())
    directory.rmdir()
    directory.symlink_to(dotfiles)
    assert run('light') != 0 and not (dotfiles / 'gtk-3.0').exists()

    # Contention on display-scale.lock must block up to ~1s instead of failing immediately (LOCK_NB).
    lock_path = state / 'display-scale.lock'
    conf.write_text('Xft/DPI 196608\n')
    holder = subprocess.Popen(
        [sys.executable, '-I', '-c',
         'import fcntl, os, sys, time\n'
         'fd = os.open(sys.argv[1], os.O_CREAT | os.O_WRONLY, 0o600)\n'
         'fcntl.flock(fd, fcntl.LOCK_EX)\n'
         'sys.stdout.write("locked\\n"); sys.stdout.flush()\n'
         'time.sleep(float(sys.argv[2]))\n',
         str(lock_path), '0.2'],
        stdout=subprocess.PIPE, text=True)
    try:
        assert holder.stdout.readline().strip() == 'locked'
        started = time.monotonic()
        scope['merge']({b'Net/ThemeName': b'"cchouse-dark"'})
        elapsed = time.monotonic() - started
        assert elapsed >= 0.15, f'merge did not wait for lock ({elapsed:.3f}s)'
        assert conf.read_text() == 'Xft/DPI 196608\nNet/ThemeName "cchouse-dark"\n'
    finally:
        holder.wait(timeout=5)

    # A permanently held lock must time out around 1s rather than failing immediately or hanging.
    holder = subprocess.Popen(
        [sys.executable, '-I', '-c',
         'import fcntl, os, sys, time\n'
         'fd = os.open(sys.argv[1], os.O_CREAT | os.O_WRONLY, 0o600)\n'
         'fcntl.flock(fd, fcntl.LOCK_EX)\n'
         'sys.stdout.write("locked\\n"); sys.stdout.flush()\n'
         'time.sleep(3)\n',
         str(lock_path)],
        stdout=subprocess.PIPE, text=True)
    try:
        assert holder.stdout.readline().strip() == 'locked'
        started = time.monotonic()
        try:
            scope['merge']({b'Net/ThemeName': b'"cchouse-light"'})
            raise AssertionError('merge succeeded while lock was held')
        except OSError:
            elapsed = time.monotonic() - started
            assert 0.8 <= elapsed < 2.5, f'unexpected lock timeout duration: {elapsed:.3f}s'
        assert conf.read_text() == 'Xft/DPI 196608\nNet/ThemeName "cchouse-dark"\n'
    finally:
        holder.terminate()
        holder.wait(timeout=5)
print('guest color scheme: GTK merge, CSS ownership, bounded dconf, verified XSettings reload and repair')
PY
