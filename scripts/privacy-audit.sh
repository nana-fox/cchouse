#!/usr/bin/env bash
# Audit worktree source and, optionally, all commits reachable from local refs.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
exec python3 -I "$HERE/privacy-audit.py" "$@"
