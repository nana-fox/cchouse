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
        r"本机网络[^\n]*不隔离出口 IP[^\n]*没有断线保护",
        r"断线就暂停联网，不会改走 Mac 的网络",
        r"读写你共享的项目文件夹[^\n]*可能被 Mac 上的工具执行",
    ),
    "README.en.md": (
        r"Local Network[^\n]*does not isolate your exit IP[^\n]*no disconnect protection",
        r"goes offline instead of switching to your Mac’s network",
        r"read and write the project folders you share[^\n]*may be run by tools on your Mac",
    ),
}.items():
    content = (root / name).read_text()
    assert not re.search(r"(?<!\d)23\s*(?:秒|seconds)", content), name
    for pattern in patterns:
        assert re.search(pattern, content), (name, pattern)
print("PASS network and writable-share disclosures in both READMEs")
PY
