#!/usr/bin/env bash
# Authorize on the live snapshot, merge pinned to the authorized head, then run post-merge.
# A PR that is already merged skips straight to the idempotent post-merge step.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ "$#" -lt 1 ]; then
  echo "usage: merge.sh <pr> [--dry-run]" >&2
  exit 2
fi
pr="$1"
shift
exec python3 -I "$HERE/devflow.py" merge "$pr" "$@"
