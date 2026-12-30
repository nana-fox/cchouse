#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import os
import fcntl
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
from unittest.mock import Mock, patch

files = Path(sys.argv[1]) / 'files'
with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    (root / 'xrandr').write_text('''#!/bin/sh
if [ "$1" = --query ]; then
  if [ ! -e "$TEST_RESIZE" ]; then
    printf '%s\\n' 'Virtual-1 disconnected' 'Virtual-2 connected primary 2560x1600+0+0 0mm x 0mm'
  else
    printf '%s\\n' 'Virtual-1 connected 1280x800+0+0 0mm x 0mm'
  fi
else
  printf '%s\\n' "$*" >> "$TEST_LOG"
fi
''')
    (root / 'udevadm').write_text('''#!/bin/sh
printf '%s\\n' 'UDEV add (drm)'
touch "$TEST_RESIZE"
printf '%s\\n' 'UDEV change (drm)'
''')
    (root / 'chromium').write_text('''#!/bin/sh
printf '%s\\n' "$@" > "$TEST_LOG"
kill -TERM "$PPID"
''')
    (root / 'flock').write_text('#!/bin/sh\nexit 0\n')
    (root / 'timeout').write_text('#!/bin/sh\nshift\nexec "$@"\n')
    (root / 'xrdb').write_text('''#!/bin/sh
test "$1" = -merge || exit 2
cat >> "$TEST_LOG"
test "${DISPLAY:-}" != :unavailable
''')
    (root / 'xsettingsd').write_text('''#!/bin/sh
test "$1" = -c || exit 2
cat "$2" >> "$TEST_LOG"
''')
    for program in ('xrandr', 'udevadm', 'chromium', 'flock', 'timeout', 'xrdb', 'xsettingsd'):
        (root / program).chmod(0o755)
    log = root / 'log'
    home = root / 'home'
    environment = dict(os.environ, PATH=f'{root}:{os.environ["PATH"]}', HOME=str(home), TEST_LOG=str(log), TEST_RESIZE=str(root / 'resize'))
    subprocess.run(['/bin/sh', files / 'cch-resize-watch'], env=environment, timeout=5, check=True)
    assert log.read_text().splitlines() == ['--output Virtual-2 --auto', '--output Virtual-1 --auto']
    cch_chromium_test = root / 'cch-chromium-test'
    cch_chromium_test.write_text(
        (files.parent.parent / 'rust/cch-guestd/src/linux/cch-chromium').read_text()
        .replace('/usr/lib/chromium/chromium', str(root / 'chromium'))
        .replace('/etc/chromium.d/apikeys', str(root / 'missing-apikeys'))
    )
    cch_chromium_test.chmod(0o755)
    subprocess.run(['/bin/sh', cch_chromium_test], env=environment, timeout=5)
    flags = log.read_text().splitlines()
    assert '--start-maximized' in flags and '--enable-smooth-scrolling' in flags
    assert all(not flag.startswith('--force-device-scale-factor') for flag in flags)
    autostart = (files / 'openbox-autostart').read_text()
    assert 'Xft.dpi' not in autostart
    assert 'cch-set-display-scale --serve' in autostart

    def scale(value, **overrides):
        return subprocess.run(['/bin/sh', files / 'cch-set-display-scale', value],
                              env=dict(environment, **overrides), timeout=5).returncode

    log.write_text('')
    config = home / '.local/state/cchouse/xsettingsd.conf'
    assert scale('--serve') == 0
    assert log.read_text().splitlines() == ['Xft.dpi: 96', 'Xft/DPI 98304']
    config.unlink()
    (config.parent / 'xsettingsd.pid').unlink()
    log.write_text('')
    assert scale('2', DISPLAY=':unavailable') == 0
    assert config.read_text() == 'Xft/DPI 196608\n'
    assert scale('--serve') == 0
    assert log.read_text().splitlines() == ['Xft.dpi: 192', 'Xft.dpi: 192', 'Xft/DPI 196608']
    assert scale('1') == 0
    assert config.read_text() == 'Xft/DPI 98304\n'
    assert log.read_text().splitlines()[-1] == 'Xft.dpi: 96'
    for invalid in ('', '0', '3', '1.0', '02'):
        assert scale(invalid) == 2
    assert config.read_text() == 'Xft/DPI 98304\n'

    # Host display_scale now goes through the App helper. Only --serve is baked in.
    helper = files.parent / 'cchbin/cch-set-color-scheme'
    with patch.dict(os.environ, environment):
        apply = runpy.run_path(str(helper))['main']
    scope = apply.__globals__
    # A previous boot left its PID file. Before X exists, --serve must still
    # consume the new DPI on its first start, without signalling that PID.
    pidfile = config.parent / 'xsettingsd.pid'
    pidfile.write_text('999999\n')
    reload = Mock()
    with patch.dict(scope, owner=Mock(side_effect=ProcessLookupError), reload_settings=reload):
        with patch.dict(os.environ, DISPLAY=''):
            assert apply(['dark', '2']) == 0
        log.write_text('')
        assert scale('--serve') == 0
        assert log.read_text().splitlines()[:2] == ['Xft.dpi: 192', 'Xft/DPI 196608']
        # Once X exists, a missing owner must not be acknowledged as live.
        with patch.dict(os.environ, DISPLAY=':0'), patch.object(Path, 'exists', return_value=True):
            try:
                apply(['-', '2'])
                raise AssertionError('acknowledged an unavailable daemon')
            except ValueError:
                pass
    reload.assert_not_called()
    observed = {}
    publications = []
    xft = []
    writes = []
    matched = b'Virtual-1 connected primary 2560x1600+0+0\n   2560x1600  60.00*+\n'
    stale = b'Virtual-1 connected primary 1280x800+0+0\n   2560x1600  60.00 +\n   1280x800  60.00*\n'
    modes = []
    resize = []

    def unlocked():
        with (config.parent / 'display-scale.lock').open('a') as fd:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def run(*args, data=None, **kwargs):
        unlocked()
        if args[0] == 'xrandr':
            if args[1] == '--query':
                return modes.pop(0) if modes else matched
            resize.append(args[1:])
            return b''
        if args[0] == 'dconf':
            assert args[2] == '/org/gnome/desktop/interface/color-scheme'
            if args[1] == 'read':
                return writes[-1].encode()
            assert args[1] == 'write'
            writes.append(args[3])
            return b''
        assert args[0] == 'xrdb'
        if args[1] == '-query':
            return xft[-1] if xft else b''
        assert args[1] == '-merge'
        xft.append(data)

    def reload_settings(identity, expected):
        unlocked()
        publications.append(config.read_bytes())
        observed.update(expected)

    scope.update(run=run, owner=lambda: (42, 1, 1, 1), live=lambda: dict(observed),
                 reload_settings=reload_settings)
    os.environ['XDG_RUNTIME_DIR'] = str(root / 'no-bus')
    config.write_bytes(b'Xft/Antialias 1\nXft/DPI 196608\n')
    # Scheme first, with unknown scale. Preserve the existing 2x setting.
    assert apply(['dark']) == 10
    unlocked()
    assert apply(['dark', '--finish']) == 0
    assert b'Xft/DPI 196608\n' in config.read_bytes()
    for factor in [1, 2, 1]:
        assert apply(['dark', str(factor)]) == 0
        assert xft[-1] == f'Xft.dpi: {96 * factor}\n'.encode()
        assert config.read_text().splitlines() == [
            'Xft/Antialias 1', f'Xft/DPI {98304 * factor}', 'Net/ThemeName "cchouse-dark"']
    assert len(publications) == 5 and len(xft) == 3
    assert apply(['dark', '1']) == 0
    assert len(publications) == 5 and len(xft) == 3
    # A missed DRM update needs repair even with unchanged, already-confirmed DPI.
    assert not resize
    modes[:] = [stale, matched]
    assert apply(['dark', '1']) == 0
    assert resize == [('--output', 'Virtual-1', '--preferred')] and not modes
    assert apply(['dark', '1']) == 0 and len(resize) == 1
    modes[:] = [stale, stale]
    try:
        apply(['dark', '1'])
        raise AssertionError('acknowledged a mode change that never took effect')
    except ValueError:
        pass
    assert not modes and len(resize) == 2
    # Scale first. It must keep the theme, then publish the new scheme and DPI together.
    assert apply(['-', '2']) == 0
    assert 'Net/ThemeName "cchouse-dark"' in config.read_text()
    assert apply(['light', '2']) == 10
    assert apply(['light', '2', '--finish']) == 0
    assert config.read_text().endswith('Xft/DPI 196608\nNet/ThemeName "cchouse-light"\n')
    # Theme preparation can fail indefinitely. Keep the confirmed theme and
    # report partial success only after the scale itself has been applied.
    ini = home / '.config/gtk-3.0/settings.ini'
    css = home / '.local/share/themes/cchouse-dark/gtk-3.0/gtk.css'
    for conflict, factor in [(ini, 1), (css, 2)]:
        saved = conflict.with_suffix('.saved')
        conflict.rename(saved)
        if conflict == css:
            conflict.write_bytes(b'/* user */')
        else:
            conflict.mkdir()
        with patch.object(Path, 'is_socket', return_value=True), patch.object(scope['shutil'], 'which', return_value='dconf'):
            writes[:] = ["'default'"]
            before = dict(observed)
            assert apply(['dark']) == 11
            assert observed == before and writes == ["'default'", "'prefer-dark'"]
            writes[:] = ["'default'"]
            with patch.dict(scope, reload_settings=Mock(side_effect=OSError)):
                try:
                    apply(['dark', str(factor)])
                    raise AssertionError('acknowledged a failed scale reload')
                except OSError:
                    pass
            assert apply(['dark', str(factor)]) == 11
            count = len(publications)
            assert apply(['dark', str(factor)]) == 11 and len(publications) == count
            assert writes == ["'default'", "'prefer-dark'"]
        assert observed[b'Xft/DPI'] == str(98304 * factor).encode()
        assert observed[b'Net/ThemeName'] == b'"cchouse-light"'
        assert xft[-1] == f'Xft.dpi: {96 * factor}\n'.encode()
        if conflict == css:
            assert conflict.read_bytes() == b'/* user */'
            conflict.unlink()
        else:
            conflict.rmdir()
        saved.rename(conflict)
    with patch.object(Path, 'is_socket', return_value=True), patch.object(scope['shutil'], 'which', return_value='dconf'):
        writes[:] = ["'default'"]
        assert apply(['dark', '2']) == 10
        assert writes == ["'default'"]
        with patch.dict(scope, theme_files=Mock(side_effect=ValueError)):
            try:
                apply(['dark', '2', '--finish'])
                raise AssertionError('accepted a failed second phase')
            except ValueError:
                pass
        assert writes == ["'default'"]
        assert apply(['dark', '2', '--finish']) == 0
        assert writes == ["'default'", "'prefer-dark'"]
        assert observed[b'Net/ThemeName'] == b'"cchouse-dark"'
        # A failed modeset must still publish the final theme to the portal.
        assert apply(['light', '2']) == 10
        assert writes[-1] == "'prefer-dark'"
        modes[:] = [stale, stale]
        try:
            apply(['light', '2', '--finish'])
            raise AssertionError('acknowledged an uncorrected resolution')
        except ValueError:
            pass
        assert writes[-1] == "'default'", 'mode failure skipped dconf'
        assert not modes and observed[b'Net/ThemeName'] == b'"cchouse-light"'
        assert apply(['light', '2']) == 0
        assert writes == ["'default'", "'prefer-dark'", "'default'"]
    for invalid in ('0', '02', '3'):
        assert apply(['light', invalid]) == 2

    # Real concurrent execution with kernel flock: baked-in `cch-set-display-scale --serve`
    # holding display-scale.lock across startup xrdb vs live `cch-set-color-scheme` updates,
    # plus concurrent scheme-only & scale-only helper invocations preserving both keys.
    real_flock_dir = root / 'real-flock-bin'
    real_flock_dir.mkdir()
    (real_flock_dir / 'flock').write_text(f'''#!{sys.executable} -I
import fcntl, sys, time
args = sys.argv[1:]
timeout = None
i = 0
while i < len(args):
    if args[i] == '-w':
        timeout = float(args[i + 1])
        i += 2
    else:
        fd = int(args[i])
        i += 1
deadline = None if timeout is None else time.monotonic() + timeout
while True:
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        sys.exit(0)
    except BlockingIOError:
        if deadline is not None and time.monotonic() >= deadline:
            sys.exit(1)
        time.sleep(0.005)
''')
    (real_flock_dir / 'flock').chmod(0o755)
    serve_locked = root / 'serve-locked'
    (real_flock_dir / 'xrdb').write_text('''#!/bin/sh
test "$1" = -merge || exit 2
cat >/dev/null
: > "$TEST_SERVE_LOCKED"
sleep 0.2
''')
    (real_flock_dir / 'xrdb').chmod(0o755)
    concurrent_env = dict(environment, PATH=f'{real_flock_dir}:{environment["PATH"]}', DISPLAY='',
                          TEST_SERVE_LOCKED=str(serve_locked))
    (config.parent / 'xsettingsd.pid').unlink(missing_ok=True)
    # 1. --serve holds display-scale.lock during xrdb while cch-set-color-scheme arrives concurrently.
    config.unlink(missing_ok=True)
    serve_locked.unlink(missing_ok=True)
    p_serve = subprocess.Popen(['/bin/sh', files / 'cch-set-display-scale', '--serve'], env=concurrent_env)
    import time as _time
    deadline = _time.monotonic() + 3.0
    while not serve_locked.exists():
        assert _time.monotonic() < deadline, 'cch-set-display-scale --serve never reached xrdb under lock'
        _time.sleep(0.01)
    p_scheme = subprocess.Popen([sys.executable, '-I', helper, 'dark', '2'], env=concurrent_env)
    assert p_serve.wait(timeout=5) == 0, 'cch-set-display-scale --serve failed'
    assert p_scheme.wait(timeout=5) == 0, 'cch-set-color-scheme failed under --serve lock contention'
    final_lines = config.read_text().splitlines()
    assert 'Xft/DPI 196608' in final_lines, final_lines
    assert 'Net/ThemeName "cchouse-dark"' in final_lines, final_lines
    # 2. Concurrent scheme-only and scale-only cch-set-color-scheme calls preserve both keys.
    (config.parent / 'xsettingsd.pid').unlink(missing_ok=True)
    for idx in range(6):
        scheme_arg = 'dark' if idx % 2 == 0 else 'light'
        scale_arg = '2' if idx % 2 == 0 else '1'
        p_a = subprocess.Popen([sys.executable, '-I', helper, scheme_arg], env=concurrent_env)
        p_b = subprocess.Popen([sys.executable, '-I', helper, '-', scale_arg], env=concurrent_env)
        assert p_a.wait(timeout=5) == 0, f'cch-set-color-scheme scheme failed on iter {idx}'
        assert p_b.wait(timeout=5) == 0, f'cch-set-color-scheme scale failed on iter {idx}'
        lines = config.read_text().splitlines()
        assert f'Xft/DPI {98304 * int(scale_arg)}' in lines, lines
        assert f'Net/ThemeName "cchouse-{scheme_arg}"' in lines, lines
print('guest display: DRM updates, native scale, startup, merged Xft and XSettings in either order')
PY
