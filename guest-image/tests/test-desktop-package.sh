#!/usr/bin/env bash
set -euo pipefail

here="$(dirname "$0")"
python3 -IB "$here/test-desktop-package.py"
python3 -IB "$here/test-desktop-seed.py"
python3 -IB "$here/test-account-upgrade.py"
python3 -IB "$here/test-desktop-shutdown.py"
if [[ "${CCH_TEST_DESKTOP_APT:-}" == 1 ]]; then
    python3 -IB "$here/test-desktop-apt-integration.py"
fi
if [[ "${CCH_TEST_DESKTOP_KEYRING:-}" == 1 ]]; then
    python3 -IB "$here/test-desktop-keyring.py"
fi
