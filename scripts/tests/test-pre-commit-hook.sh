#!/usr/bin/env bash
# Test the local pre-commit hook guard against direct commits on main.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK_DIR="$ROOT/scripts/githooks"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/cchouse-pre-commit-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

REPO="$TMP/repo"
git init -q -b main "$REPO"
git -C "$REPO" config user.name "Test User"
git -C "$REPO" config user.email "test@example.com"
git -C "$REPO" config commit.gpgsign false
git -C "$REPO" config core.hooksPath "$HOOK_DIR"

echo "initial" > "$REPO/file.txt"
git -C "$REPO" add file.txt

set +e
output="$(git -C "$REPO" commit -m "should fail on main" 2>&1)"
status=$?
set -e

if [ "$status" -eq 0 ]; then
  echo "FAIL: commit on main unexpectedly succeeded" >&2
  exit 1
fi
if [[ "$output" != *"禁止直接在 main 分支提交"* ]]; then
  echo "FAIL: unexpected error output on main commit: $output" >&2
  exit 1
fi

git -C "$REPO" checkout -q -b fix/sample
git -C "$REPO" commit -q -m "allowed on feature branch"

base_sha="$(git -C "$REPO" rev-parse HEAD)"
git -C "$REPO" checkout -q --detach "$base_sha"
echo "detached" >> "$REPO/file.txt"
git -C "$REPO" add file.txt
git -C "$REPO" commit -q -m "allowed on detached HEAD"

echo "PASS: pre-commit hook blocks main and allows feature/detached commits"
