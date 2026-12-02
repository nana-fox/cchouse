#!/usr/bin/env bash
# Select the highest installed Xcode on the scheduled runner without changing xcode-select globally.
set -euo pipefail
exec python3 -I - "${1:-/Applications}" <<'PY'
import os
from pathlib import Path
import plistlib
import re
import sys

choices = []
for application in sorted(Path(sys.argv[1]).glob("Xcode*.app")):
    contents = application.resolve() / "Contents"
    developer = contents / "Developer"
    if not os.access(developer / "usr/bin/xcodebuild", os.X_OK):
        continue
    with (contents / "Info.plist").open("rb") as stream:
        version = plistlib.load(stream).get("CFBundleShortVersionString", "")
    match = re.fullmatch(r"(\d+)\.(\d+)(?:\.(\d+))?", version)
    if match:
        choices.append((tuple(int(part or 0) for part in match.groups()), developer))
if not choices:
    sys.exit("select-latest-xcode: no installed Xcode found")
print(max(choices)[1])
PY
