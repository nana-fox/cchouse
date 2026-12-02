#!/usr/bin/env bash
# Export a public base to a sparse tar.zst and SHA256SUMS.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
exec python3 -I "$HERE/scripts/release-base.py" export "$@"
