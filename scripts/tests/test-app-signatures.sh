#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile

source = Path(sys.argv[1])

mock_codesign = r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

args = sys.argv[1:]
target = Path(args[-1])
cfg = json.loads(os.environ["MOCK_CODESIGN_CFG"])
rel = target.relative_to(Path(os.environ["MOCK_APP_ROOT"])).as_posix()
entry = cfg.get(rel, cfg["*"])

if args[:2] == ["--verify", "--strict"]:
    root_path = Path(os.environ["MOCK_APP_ROOT"])
    for item in args[2:]:
        item_rel = Path(item).relative_to(root_path).as_posix()
        item_entry = cfg.get(item_rel, cfg["*"])
        if not item_entry.get("verify_ok", True):
            sys.exit(1)
    sys.exit(0)
if args[:1] == ["-dv"]:
    if not entry.get("dv_ok", True):
        print(f"{target}: code object is not signed at all", file=sys.stderr)
        sys.exit(1)
    for line in entry["lines"]:
        print(line, file=sys.stderr)
    sys.exit(0)
sys.exit(99)
'''

RELEASE_LINES = [
    "CodeDirectory v=20500 size=512 flags=0x10000(runtime) hashes=10+2 location=embedded",
    "Timestamp=13 Dec 2026 at 2:44:05 PM",
    "TeamIdentifier=LTLULSL8A2",
]
ADHOC_LINES = [
    "CodeDirectory v=20400 size=512 flags=0x2(adhoc) hashes=10+2 location=embedded",
    "Signature=adhoc",
    "TeamIdentifier=not set",
]
ADHOC_RUNTIME_LINES = [
    "CodeDirectory v=20500 size=512 flags=0x10002(adhoc,runtime) hashes=10+2 location=embedded",
    "Signature=adhoc",
    "TeamIdentifier=not set",
]

with tempfile.TemporaryDirectory() as directory:
    temp = Path(directory)
    tools = temp / "tools"
    tools.mkdir()
    cs = tools / "codesign"
    cs.write_text(mock_codesign)
    cs.chmod(0o755)

    app = temp / "cchouse.app"
    thin_macho = bytes.fromhex("cffaedfe") + b"\0" * 12
    fat_macho = bytes.fromhex("cafebabe") + struct.pack(">I", 2) + b"\0" * 16
    elf_stub = b"\x7fELF" + b"\0" * 16

    for rel, content in [
        ("Contents/MacOS/cchouse", thin_macho),
        ("Contents/Resources/bin/cch", thin_macho),
        ("Contents/Resources/bin/cch-nethelper", thin_macho),
        ("Contents/Resources/bin/xray", thin_macho),
        ("Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate", fat_macho),
        ("Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle", fat_macho),
        ("Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app/Contents/MacOS/Updater", fat_macho),
        ("Contents/Resources/guest/cch-guestd", elf_stub),
        ("Contents/Resources/guest/cch-open-url", elf_stub),
        ("Contents/Resources/readme.txt", b"plain text"),
    ]:
        path = app / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)

    sparkle = app / "Contents/Frameworks/Sparkle.framework"
    (sparkle / "Versions/Current").symlink_to("B")
    (sparkle / "Sparkle").symlink_to("Versions/Current/Sparkle")

    def run_gate(identity, cfg, target_app=app, use_mock=True):
        env = dict(os.environ, MOCK_APP_ROOT=str(target_app), MOCK_CODESIGN_CFG=json.dumps(cfg))
        if use_mock:
            env["PATH"] = f"{tools}:{os.environ['PATH']}"
        return subprocess.run(
            ["bash", "-c", '. "$1/scripts/dmg-package.sh" && verify_app_signatures "$2" "$3"',
             "_", str(source), str(target_app), identity],
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )

    # 1. Valid release bundle passes; guest ELFs are ignored.
    res = run_gate("Developer ID Application: Fixture", {"*": {"lines": RELEASE_LINES}})
    assert res.returncode == 0, res.stderr

    # 2. Valid ad-hoc bundle (with or without runtime) passes ad-hoc mode, rejected in release mode.
    for adhoc_lines in (ADHOC_LINES, ADHOC_RUNTIME_LINES):
        res = run_gate("-", {"*": {"lines": adhoc_lines}})
        assert res.returncode == 0, res.stderr
        res = run_gate("Developer ID Application: Fixture", {"*": {"lines": adhoc_lines}})
        assert res.returncode != 0 and "ad-hoc signature is forbidden" in res.stderr, res

    # 3. Missing signature on a nested Sparkle Mach-O rejected in both release and ad-hoc modes.
    target = "Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate"
    for identity, default_lines in (("Developer ID Application: Fixture", RELEASE_LINES), ("-", ADHOC_LINES)):
        res = run_gate(identity, {
            "*": {"lines": default_lines},
            target: {"verify_ok": False, "dv_ok": False, "lines": []},
        })
        assert res.returncode != 0 and target in res.stderr, (identity, res)

        res = run_gate(identity, {
            "*": {"lines": default_lines},
            target: {"verify_ok": True, "dv_ok": False, "lines": []},
        })
        assert res.returncode != 0 and "unsigned or invalid" in res.stderr and target in res.stderr, (identity, res)

    res = run_gate("-", {
        "*": {"lines": ADHOC_LINES},
        target: {"verify_ok": True, "dv_ok": True, "lines": ["Signature=adhoc", "TeamIdentifier=not set"]},
    })
    assert res.returncode != 0 and "unsigned or invalid" in res.stderr and target in res.stderr, res

    # 4. Wrong TeamIdentifier rejected in release mode.
    updater = "Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app/Contents/MacOS/Updater"
    res = run_gate("Developer ID Application: Fixture", {
        "*": {"lines": RELEASE_LINES},
        updater: {"lines": [
            "CodeDirectory v=20500 size=512 flags=0x10000(runtime) hashes=10+2 location=embedded",
            "Timestamp=13 Dec 2026 at 2:44:05 PM",
            "TeamIdentifier=WRONGTEAM1",
        ]},
    })
    assert res.returncode != 0 and "unexpected TeamIdentifier" in res.stderr and updater in res.stderr, res

    # 5. Missing hardened runtime flag is rejected in release mode, allowed in ad-hoc mode.
    no_runtime = [
        "CodeDirectory v=20400 size=512 flags=0x0(none) hashes=10+2 location=embedded",
        "Timestamp=13 Dec 2026 at 2:44:05 PM",
        "TeamIdentifier=LTLULSL8A2",
    ]
    res = run_gate("Developer ID Application: Fixture", {
        "*": {"lines": RELEASE_LINES},
        "Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle": {"lines": no_runtime},
    })
    assert res.returncode != 0 and "missing hardened runtime flag" in res.stderr, res
    res = run_gate("-", {
        "*": {"lines": ADHOC_LINES},
        "Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle": {"lines": ADHOC_LINES},
    })
    assert res.returncode == 0, res.stderr

    # 6. Missing secure Timestamp= (only local Signed Time=) rejected in release mode.
    no_timestamp = [
        "CodeDirectory v=20500 size=512 flags=0x10000(runtime) hashes=10+2 location=embedded",
        "Signed Time=13 Dec 2026 at 2:44:05 PM",
        "TeamIdentifier=LTLULSL8A2",
    ]
    res = run_gate("Developer ID Application: Fixture", {
        "*": {"lines": RELEASE_LINES},
        "Contents/Resources/bin/xray": {"lines": no_timestamp},
    })
    assert res.returncode != 0 and "missing secure timestamp" in res.stderr and "xray" in res.stderr, res

    # 7. Residual XPCServices directory rejected in both release and ad-hoc modes.
    xpc_dir = sparkle / "Versions/B/XPCServices"
    xpc_dir.mkdir()
    for identity, default_lines in (("Developer ID Application: Fixture", RELEASE_LINES), ("-", ADHOC_LINES)):
        res = run_gate(identity, {"*": {"lines": default_lines}})
        assert res.returncode != 0 and "unexpected XPCServices" in res.stderr, (identity, res)
    xpc_dir.rmdir()

    # 8. Residual dangling XPCServices symlink rejected in both release and ad-hoc modes.
    xpc_link = sparkle / "XPCServices"
    xpc_link.symlink_to("Versions/Current/XPCServices")
    for identity, default_lines in (("Developer ID Application: Fixture", RELEASE_LINES), ("-", ADHOC_LINES)):
        res = run_gate(identity, {"*": {"lines": default_lines}})
        assert res.returncode != 0 and "unexpected XPCServices" in res.stderr, (identity, res)
    xpc_link.unlink()

    # 9. Real macOS codesign smoke check on a real Mach-O binary.
    real_app = temp / "real.app"
    real_bin = real_app / "Contents/MacOS/sample"
    real_bin.parent.mkdir(parents=True)
    shutil.copyfile("/usr/bin/true", real_bin)
    real_bin.chmod(0o755)
    subprocess.run(["codesign", "--remove-signature", str(real_bin)], check=True, capture_output=True)
    for identity in ("-", "Developer ID Application: Fixture"):
        res = run_gate(identity, {}, target_app=real_app, use_mock=False)
        assert res.returncode != 0 and "invalid code signature" in res.stderr, (identity, res)
    subprocess.run(["codesign", "--force", "--sign", "-", str(real_bin)], check=True, capture_output=True)
    res = run_gate("-", {}, target_app=real_app, use_mock=False)
    assert res.returncode == 0, res.stderr
    res = run_gate("Developer ID Application: Fixture", {}, target_app=real_app, use_mock=False)
    assert res.returncode != 0 and "ad-hoc signature is forbidden" in res.stderr, res
    subprocess.run(["codesign", "--force", "--sign", "-", "--options", "runtime", str(real_bin)],
                   check=True, capture_output=True)
    res = run_gate("-", {}, target_app=real_app, use_mock=False)
    assert res.returncode == 0, res.stderr
    res = run_gate("Developer ID Application: Fixture", {}, target_app=real_app, use_mock=False)
    assert res.returncode != 0 and "ad-hoc signature is forbidden" in res.stderr, res

print("PASS generic Mach-O signature gate (mock + real codesign)")
PY
