#!/usr/bin/env bash
# Release an Orca dispatch only when docs/dev-process.md allows it.
# On release, prints one JSON release record for the coordinator to store in the task metadata.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ "$#" -lt 4 ]; then
  echo "usage: dispatch.sh <issue> <design|review|implement|verify> --model <model> [--author-model <model>] [--impl-model <model>]" >&2
  exit 2
fi
exec python3 -I "$HERE/devflow.py" dispatch "$@"
