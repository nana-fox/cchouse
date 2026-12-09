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
full = {"app_commit": commit, "dmg_sha256": digest, "runtime": info,
        "kind": "packaged-runtime-smoke", "mode": "full",
        "scenarios": {"fresh_install": "pass", "layout_2_refusal": "pass"}}
layout_only = dict(full, mode="layout-only", scenarios={"layout_2_refusal": "pass"})


def rejects(directory, payload, tier, needle):
    receipt = directory / "release-smoke.json"
    receipt.write_text(payload if isinstance(payload, str) else json.dumps(payload))
    receipt.chmod(0o600)
    try:
        verify(directory, commit, digest, info, tier)
    except ValueError as error:
        assert needle in str(error), error
    else:
        sys.exit(f"RED: {tier} accepted {payload!r}")


with tempfile.TemporaryDirectory() as work:
    directory = Path(work)
    receipt = directory / "release-smoke.json"
    for tier, payload in (("heavy", full), ("light", full), ("light", layout_only)):
        receipt.write_text(json.dumps(payload))
        receipt.chmod(0o600)
        assert verify(directory, commit, digest, info, tier) == payload, (tier, payload)
    rejects(directory, layout_only, "heavy", "heavy release requires a full smoke")
    rejects(directory, dict(full, mode=None), "light", "not None")
    rejects(directory, dict(full, mode="quick"), "light", "not 'quick'")
    # A layout-only run cannot claim the cold-start scenario, nor can a full run drop it.
    rejects(directory, dict(layout_only, scenarios=full["scenarios"]), "light", "does not match")
    rejects(directory, dict(full, scenarios=layout_only["scenarios"]), "heavy", "does not match")
    rejects(directory, '{"app_commit":"synthetic private data",' + json.dumps(full)[1:], "heavy", "duplicate")
    receipt.write_text(json.dumps(full))
    receipt.chmod(0o644)
    try:
        verify(directory, commit, digest, info, "heavy")
    except ValueError as error:
        assert "0600" in str(error), error
    else:
        sys.exit("RED: world-readable smoke receipt accepted")
print("PASS smoke receipt binds its mode to the tier and rejects duplicate JSON keys")
PY
