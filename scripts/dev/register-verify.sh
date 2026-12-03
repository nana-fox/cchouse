#!/usr/bin/env bash
# Print (or with --post, publish) a `## 验证登记`; add --verify-comment once the verifier has posted.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ "$#" -lt 1 ]; then
  echo "usage: register-verify.sh <issue> --dispatch <id> --model <model> --impl-model <model> [--verify-comment <id>] [--post]" >&2
  exit 2
fi
exec python3 -I "$HERE/devflow.py" register-verify "$@"
