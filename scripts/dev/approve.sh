#!/usr/bin/env bash
# Print (or with --post, publish) a `## 批准` comment bound to the current design and its review.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ "$#" -lt 1 ]; then
  echo "usage: approve.sh <issue> --review <comment id> --review-dispatch <id> --review-model <model> --scope <text> [--post]" >&2
  exit 2
fi
exec python3 -I "$HERE/devflow.py" approve "$@"
