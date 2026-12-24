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
        "kind": "packaged-runtime-smoke", "mode": "full", "components": "download",
        "scenarios": {"fresh_install": "pass", "layout_2_refusal": "pass"}}
layout_only = dict(full, mode="layout-only", scenarios={"layout_2_refusal": "pass"})
del layout_only["components"]
cached = dict(full, components="cache")


def rejects(directory, payload, tier, needle, mode="full"):
    receipt = directory / "release-smoke.json"
    receipt.write_text(payload if isinstance(payload, str) else json.dumps(payload))
    receipt.chmod(0o600)
    try:
        verify(directory, commit, digest, info, tier, mode, False)
    except ValueError as error:
        assert needle in str(error), error
    else:
        sys.exit(f"RED: {tier} accepted {payload!r}")


with tempfile.TemporaryDirectory() as work:
    directory = Path(work)
    receipt = directory / "release-smoke.json"
    for tier, payload in (("heavy", full), ("light", full), ("light", layout_only), ("heavy", cached)):
        receipt.write_text(json.dumps(payload))
        receipt.chmod(0o600)
        assert verify(directory, commit, digest, info, tier, payload["mode"], payload is cached) == payload, (tier, payload)
    rejects(directory, layout_only, "heavy", "heavy release requires a full smoke")
    rejects(directory, dict(full, mode=None), "light", "not None")
    rejects(directory, dict(full, mode="quick"), "light", "not 'quick'")
    # A layout-only run cannot claim the cold-start scenario, nor can a full run drop it.
    rejects(directory, dict(layout_only, scenarios=full["scenarios"]), "light", "does not match", "layout-only")
    rejects(directory, dict(full, scenarios=layout_only["scenarios"]), "heavy", "does not match")
    # The receipt says where the components came from; cached ones need an unchanged runtime manifest.
    rejects(directory, cached, "heavy", "runtime manifest changed")
    rejects(directory, dict(full, components=None), "heavy", "invalid smoke components")
    rejects(directory, dict(layout_only, components="download"), "light", "invalid smoke components", "layout-only")
    # A light release that asked for the full smoke cannot settle for the short one.
    rejects(directory, layout_only, "light", "requires a full smoke, not 'layout-only'")
    rejects(directory, layout_only, "light", "requires a None smoke", None)
    rejects(directory, '{"app_commit":"synthetic private data",' + json.dumps(full)[1:], "heavy", "duplicate")
    receipt.write_text(json.dumps(full))
    receipt.chmod(0o644)
    try:
        verify(directory, commit, digest, info, "heavy", "full", False)
    except ValueError as error:
        assert "0600" in str(error), error
    else:
        sys.exit("RED: world-readable smoke receipt accepted")
print("PASS smoke receipt binds its mode to the tier and rejects duplicate JSON keys")
PY
