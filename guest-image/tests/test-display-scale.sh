#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import os
from pathlib import Path
import subprocess
import sys
import tempfile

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
    subprocess.run(['/bin/sh', files / 'cch-chromium'], env=environment, timeout=5)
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
print('guest display: DRM updates, Chromium native scale, 96/192 DPI, and scale received before X11')
PY
