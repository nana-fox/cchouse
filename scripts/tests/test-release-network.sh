#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
cd "$work"
export PATH="$work:$PATH" EVENTS="$work/events" SUB_ID=12345678-1234-1234-1234-123456789abc
cat > dispatch <<'PY'
#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
tool = Path(sys.argv[0]).name
case = os.environ["CASE"]
event = tool if tool != "xcrun" else sys.argv[2]
events = Path(os.environ["EVENTS"])
before = events.read_text().splitlines()
with events.open("a") as out:
    print(event, file=out)
count = before.count(event)
def fail(message):
    sys.exit(message)
if event == "codesign":
    if case == "bad-sign":
        fail("The specified item could not be found in the keychain.")
    if case == "always-ts" or (case == "timestamp" and count == 0):
        fail("The timestamp service is not available.")
elif event in {"staple", "validate"}:
    assert sys.argv[1:] == ["stapler", event, "candidate.dmg"], sys.argv
    if case == "ticket-missing":
        print("CloudKit query for candidate.dmg failed due to \"Record not found\".")
        sys.exit(65)
    if case == "ticket-down" or (case == "ticket-lost" and count < 2):
        print("The staple and validate action failed! Error 68.")
        sys.exit(68)
    if case in {"ticket-invalid", "ticket-revoked"}:
        sys.exit(65 if case == "ticket-invalid" else 77)
elif event == "submit":
    Path("upload-name").write_text(Path(sys.argv[3]).name)
    if case.startswith("locked"):
        error = "Error: No Keychain password item found for profile: fixture"
        if case == "locked-with-output":
            print("partial reply")
        if case == "locked-with-id":
            print(json.dumps({"id": os.environ["SUB_ID"]}))
        if case == "locked-mixed":
            fail(error + "\nconnection lost")
        fail(error)
    if case in {"lost", "missing", "delayed", "unknown", "bad-history", "ambiguous", "resubmit-lost"} and count == 0:
        fail("connection lost")
    if case in {"bad-auth", "resubmit-denied"}:
        fail("HTTP status code: 401. Invalid credentials.")
    print(json.dumps({"id": os.environ["SUB_ID"]}), flush=True)
    if case == "id-before-loss":
        fail("connection lost")
elif event == "history":
    if case in {"unknown", "locked-mixed"}:
        fail("connection timed out")
    if case == "bad-history":
        print("{}")
    else:
        history = [] if case == "missing" or (case == "delayed" and count < 2) else [{"name": Path("upload-name").read_text(), "id": os.environ["SUB_ID"]}]
        if case in {"ambiguous", "resubmit-lost"}:
            history.append(dict(history[0], id="87654321-1234-1234-1234-123456789abc"))
        print(json.dumps({"history": history}))
elif event == "info":
    assert sys.argv[3] == os.environ["SUB_ID"]
    if case == "wait-lost" and count == 0:
        fail("connection lost")
    status = "Invalid" if case == "rejected" else "In Progress" if case in {"pending", "resubmit-lost", "resubmit-denied"} else "Accepted"
    print(json.dumps({"id": sys.argv[3], "status": status}))
else:
    sys.exit(99)
PY
chmod +x dispatch
ln -s dispatch codesign
ln -s dispatch xcrun
touch candidate.dmg
run() {
  local case="$1" expected="$2" events="$3"; shift 3
  : > "$EVENTS"
  local rc=0
  CASE="$case" python3 -I -c '
import runpy, sys, time
sys.argv = sys.argv[1:]
time.sleep = lambda seconds: None
runpy.run_path(sys.argv[0], run_name="__main__")
' "$ROOT/scripts/release-network.py" "$@" >log 2>&1 || rc=$?
  if [ "$rc" != "$expected" ] || [ "$(paste -sd ' ' "$EVENTS")" != "$events" ]; then
    cat log "$EVENTS" >&2
    printf 'FAIL %s rc=%s expected=%s\n' "$case" "$rc" "$expected" >&2
    exit 1
  fi
}
run timestamp 0 'codesign codesign' sign --timestamp candidate.dmg
run always-ts 1 'codesign codesign codesign' sign --timestamp candidate.dmg
run bad-sign 1 'codesign' sign --timestamp candidate.dmg
run lost 0 'submit history info' notarize candidate.dmg fixture
run missing 1 'submit history history history' notarize candidate.dmg fixture
run delayed 0 'submit history history history info' notarize candidate.dmg fixture
run unknown 1 'submit history history history' notarize candidate.dmg fixture
run bad-history 1 'submit history' notarize candidate.dmg fixture
run ambiguous 1 'submit history' notarize candidate.dmg fixture
grep -Fq 'ambiguous notary history' log
run bad-auth 1 'submit' notarize candidate.dmg fixture
run id-before-loss 0 'submit info' notarize candidate.dmg fixture
run wait-lost 0 'submit info info' notarize candidate.dmg fixture
run rejected 1 'submit info' notarize candidate.dmg fixture
run pending 1 "submit$(printf ' info%.0s' {1..60})" notarize candidate.dmg fixture
# A lost resubmission can still wait on the original ID, but must not allow another upload.
mkdir -m 700 notary
printf 'fixture\n' >notary/inputs
digest="$(shasum -a 256 <candidate.dmg | awk '{print $1}')"
run pending 1 "submit$(printf ' info%.0s' {1..60})" notarize candidate.dmg fixture new "$digest"
run resubmit-lost 1 'info submit history' notarize candidate.dmg fixture resubmit "$digest"
grep -Fq 'Submission unknown' log
run resubmit-lost 1 '' notarize candidate.dmg fixture resubmit "$digest"
run ok 0 'info' notarize candidate.dmg fixture wait "$digest"
# An explicit authorization refusal did not start a second submission.
mv notary accepted
mkdir -m 700 notary
cp accepted/inputs notary/inputs
run pending 1 "submit$(printf ' info%.0s' {1..60})" notarize candidate.dmg fixture new "$digest"
run resubmit-denied 1 'info submit' notarize candidate.dmg fixture resubmit "$digest"
grep -Fq 'notary upload denied' log
run ok 0 'info' notarize candidate.dmg fixture wait "$digest"
# Even an explicit request cannot resubmit an already accepted image.
run ok 0 'info' notarize candidate.dmg fixture resubmit "$digest"
# Only an unambiguous local error can permit the first upload. Partial output, a
# conflicting transport error, or a missing record must never grant permission.
mv notary previous
mkdir -m 700 notary
cp previous/inputs notary/inputs
run locked-with-output 1 'submit' notarize candidate.dmg fixture new "$digest"
run locked-mixed 1 'submit history history history' notarize candidate.dmg fixture new "$digest"
run ok 1 '' notarize candidate.dmg fixture wait "$digest"
run locked 1 'submit' notarize candidate.dmg fixture new "$digest"
run locked-with-id 0 'submit info' notarize candidate.dmg fixture wait "$digest"
run ok 0 'info' notarize candidate.dmg fixture wait "$digest"
echo 'PASS local credential failure permits first upload only without conflicting evidence'
for action in staple validate; do
  run ok 0 "$action" "$action" candidate.dmg
  run ticket-lost 0 "$action $action $action" "$action" candidate.dmg
  run ticket-down 1 "$action $action $action $action $action $action" "$action" candidate.dmg
  grep -Fq 'transient error (exit 68), retrying' log
  run ticket-invalid 1 "$action" "$action" candidate.dmg
  run ticket-revoked 1 "$action" "$action" candidate.dmg
done
# A ticket can lag behind Accepted, but a stapled image whose ticket is gone is a real failure.
run ticket-missing 1 'staple staple staple staple staple staple' staple candidate.dmg
run ticket-missing 1 'validate' validate candidate.dmg
echo 'PASS stapling and ticket validation retry only ticket service failures, within bounds'
echo 'PASS timestamp retries, history recovery, ID polling, rejection and retry bounds'
