#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT/scripts/release-acceptance.py" <<'PY'
import json
from pathlib import Path
import runpy
import sys
import tempfile

verify = runpy.run_path(sys.argv[1])["verify_smoke_evidence"]
commit, digest, pin = "a" * 40, "b" * 64, "c" * 64
info = {"disk_id": pin, "version": "13.1.2", "guestd_commit": commit}
payload = {"app_commit": commit, "dmg_sha256": digest, "runtime": info,
           "kind": "packaged-runtime-smoke",
           "scenarios": {"fresh_install": "pass", "layout_2_refusal": "pass"}}
with tempfile.TemporaryDirectory() as work:
    directory = Path(work)
    receipt = directory / "release-smoke.json"
    valid = json.dumps(payload)
    receipt.write_text(valid)
    receipt.chmod(0o600)
    assert verify(directory, commit, digest, info)[0] == payload
    receipt.write_text('{"app_commit":"synthetic private data",' + valid[1:])
    try:
        verify(directory, commit, digest, info)
    except ValueError as error:
        assert "duplicate" in str(error), error
    else:
        sys.exit("RED: duplicate-key smoke receipt accepted")
print("PASS smoke receipt rejects duplicate JSON keys")
PY
