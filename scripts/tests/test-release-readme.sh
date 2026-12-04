#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])
for name, patterns in {
    "README.md": (
        r"本机网络[^\n]*VZNAT[^\n]*不隔离出口 IP",
        r"\.git/hooks[^\n]*\.envrc[^\n]*\.vscode/tasks\.json[^\n]*被执行",
        r"静默[^\n]*最长约 23 秒",
    ),
    "README.en.md": (
        r"Local Network[^\n]*VZNAT[^\n]*does not isolate your exit IP",
        r"\.git/hooks[^\n]*\.envrc[^\n]*\.vscode/tasks\.json[^\n]*may run on the host",
        r"silent upstream stall[^\n]*up to about 23 seconds",
    ),
}.items():
    content = (root / name).read_text()
    for pattern in patterns:
        assert re.search(pattern, content), (name, pattern)
print("PASS VZNAT, writable shares and silent loss disclosures in both user guides")
PY
