#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
from pathlib import Path
import plistlib
import re
import sys

root = Path(sys.argv[1])
with (root / "app/Resources/Info.plist").open("rb") as stream:
    config = plistlib.load(stream)
version = tuple(map(int, config["CFBundleShortVersionString"].split(".")))
assert version >= (0, 1, 7) and int(config["CFBundleVersion"]) >= 8, "expected at least v0.1.7 build 8"
for name, phrases in {
    "README.md": ("自动下载", "只读缓存", "偏好设置", "子网", "互访"),
    "README.en.md": ("automatically downloads", "read-only cache", "Preferences", "subnet", "reach each other"),
}.items():
    content = (root / name).read_text()
    assert not re.search(r"cchouse-v\d+\.\d+\.\d+-arm64\.dmg", content)
    for phrase in (*phrases, ".git/hooks", ".envrc", ".vscode/tasks.json", "CCH_GATE_BASE_ARCHIVE=",
                   "--notes-file", "CCH_ALLOW_ADHOC=1", "23", "⌘Q"):
        assert phrase in content, (name, phrase)
print("PASS v0.1.7 build 8 and both first-launch/security guides")
PY
