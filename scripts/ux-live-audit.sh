#!/usr/bin/env bash
# Captures an 8-screen real-window visual audit pack from cchouse-dev.app in an isolated temp home
# (/tmp/cchouse-ux-audit-home). Never touches ~/Library/Application Support/cchouse or the release app.
# Usage: bash scripts/ux-live-audit.sh [OUT_DIR] [--keep-open] [--no-build]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="/tmp/cchouse-ux-audit-shots"
KEEP_OPEN=0
NO_BUILD=0

for arg in "$@"; do
  case "$arg" in
    --keep-open) KEEP_OPEN=1 ;;
    --no-build) NO_BUILD=1 ;;
    -h|--help)
      echo "usage: ux-live-audit.sh [OUT_DIR] [--keep-open] [--no-build]"
      exit 0
      ;;
    *) OUT_DIR="$arg" ;;
  esac
done

HOME_DIR="/tmp/cchouse-ux-audit-home"
APP="$ROOT/app/build/cchouse-dev.app"
BIN="$APP/Contents/MacOS/cchouse"

mkdir -p "$OUT_DIR"

if [ "$NO_BUILD" -eq 0 ]; then
  if [ ! -f "$ROOT/rust/target/dev/release/libcch_gateway.a" ] || [ ! -x "$ROOT/rust/target/dev/linux/aarch64-unknown-linux-musl/release/cch-guestd" ]; then
    bash "$ROOT/scripts/dev-run.sh" --home "$HOME_DIR" --no-launch
  else
    CCH_GATEWAY_LIB_DIR="$ROOT/rust/target/dev/release" \
    CCH_GUESTD_DIR="$ROOT/rust/target/dev/linux/aarch64-unknown-linux-musl/release" \
    CCH_DEV_CONFIGURATION=debug \
    bash "$ROOT/app/scripts/build-app.sh" --dev
  fi
fi

[ -x "$BIN" ] || { echo "ux-live-audit: missing $BIN" >&2; exit 1; }

if [ ! -f "$HOME_DIR/layout-version" ] || [ ! -d "$HOME_DIR/base" ]; then
  bash "$ROOT/scripts/dev-run.sh" --home "$HOME_DIR" --no-build --no-launch
fi

python3 - "$HOME_DIR" "$ROOT" <<'PY'
import json, os, sys
from pathlib import Path

home = Path(sys.argv[1])
sample_dir = Path(sys.argv[2])
st = os.stat(sample_dir)
now_iso = "2026-12-07T04:10:00Z"

accounts_dir = home / "accounts"
accounts_dir.mkdir(parents=True, exist_ok=True)
os.chmod(accounts_dir, 0o700)

accounts = [
    {
        "id": "local",
        "display_name": "本机",
        "mac_address": "02:11:22:33:44:01",
        "cpus": 4,
        "memory_mib": 4096,
        "network": {"mode": "host_direct"},
        "shared_folders": [],
        "clipboard_sync": True,
        "created_at": now_iso,
        "machine_id_b64": "AQIDBAUGBwgJCgsMDQ4PEA==",
    },
    {
        "id": "cc01",
        "display_name": "cc01",
        "mac_address": "02:11:22:33:44:02",
        "cpus": 4,
        "memory_mib": 4096,
        "network": {"mode": "fixed_node"},
        "proxy": {
            "mode": "two_hop",
            "protocol": "vless+socks5",
            "endpoint_label": "relay.example.net -> 192.0.2.235:443",
            "keychain_ref": "cchouse.proxy.cc01",
        },
        "last_probe": {
            "ip": "192.0.2.235",
            "location": "Sacramento, US",
            "isp": "AS64512 Example Net",
            "latency_ms": 118,
            "checked_at": now_iso,
        },
        "shared_folders": [
            {
                "id": "f1",
                "host_path": str(sample_dir),
                "guest_mount": "/home/claude/share/cchouse",
                "read_only": False,
                "host_dev": st.st_dev,
                "host_ino": st.st_ino,
            }
        ],
        "clipboard_sync": True,
        "created_at": now_iso,
        "machine_id_b64": "AQIDBAUGBwgJCgsMDQ4PEQ==",
    },
    {
        "id": "work-jp",
        "display_name": "work-jp",
        "mac_address": "02:11:22:33:44:03",
        "cpus": 4,
        "memory_mib": 4096,
        "network": {"mode": "fixed_node"},
        "proxy": {
            "mode": "single",
            "protocol": "vless",
            "endpoint_label": "198.51.100.42:443",
            "keychain_ref": "cchouse.proxy.work-jp",
        },
        "last_probe": {
            "ip": "198.51.100.42",
            "location": "Tokyo, JP",
            "isp": "AS64513 Example JP",
            "latency_ms": 54,
            "checked_at": now_iso,
        },
        "shared_folders": [],
        "clipboard_sync": True,
        "created_at": now_iso,
        "machine_id_b64": "AQIDBAUGBwgJCgsMDQ4PEg==",
    },
]

for acc in accounts:
    d = accounts_dir / acc["id"]
    d.mkdir(parents=True, exist_ok=True)
    os.chmod(d, 0o700)
    cfg = d / "config.json"
    cfg.write_text(json.dumps(acc, ensure_ascii=False, indent=2) + "\n")
    os.chmod(cfg, 0o600)

state = {
    "default_account": "cc01",
    "selected_account": "cc01",
    "default_tier": "standard",
    "clipboard_sync": True,
}
state_file = home / "state.json"
state_file.write_text(json.dumps(state, ensure_ascii=False, indent=2) + "\n")
os.chmod(state_file, 0o600)
PY

kill_audit_app() {
  pkill -KILL -f "$BIN" || true
  for _ in $(seq 1 30); do
    pgrep -f "$BIN" >/dev/null 2>&1 || return 0
    sleep 0.1
  done
}

wait_and_capture() {
  local out_file="$1"
  local capture_mode="$2" # main | sheet | menu
  local appearance="$3"   # light | dark | auto
  local acct="${4:-}"
  local tab="${5:-}"
  local sheet="${6:-}"

  kill_audit_app

  local env_args=(--env "CCHOUSE_HOME=$HOME_DIR" --env "CCH_UI_PREVIEW=1")
  if [ "$appearance" != "auto" ]; then
    env_args+=(--env "CCH_PREVIEW_APPEARANCE=$appearance")
  fi
  if [ -n "$acct" ]; then
    env_args+=(--env "CCH_PREVIEW_ACCOUNT=$acct")
  fi
  if [ -n "$tab" ]; then
    env_args+=(--env "CCH_PREVIEW_TAB=$tab")
  fi
  if [ -n "$sheet" ]; then
    env_args+=(--env "CCH_PREVIEW_SHEET=$sheet")
  fi

  /usr/bin/open -n "${env_args[@]}" -a "$APP"
  sleep 1.4
  local pid
  pid="$(pgrep -n -f "$BIN")"
  swift - "$pid" "$out_file" "$capture_mode" <<'SWIFT'
import Cocoa
import Quartz

guard CommandLine.arguments.count >= 4, let pid = Int32(CommandLine.arguments[1]) else { exit(1) }
let outFile = CommandLine.arguments[2]
let mode = CommandLine.arguments[3]

NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])

func findMainWindow() -> (wid: Int, bounds: CGRect)? {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list {
        guard (w[kCGWindowOwnerPID as String] as? Int32) == pid,
              let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
              let wid = w[kCGWindowNumber as String] as? Int else { continue }
        let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let width = (b["Width"] as? Double) ?? 0
        let height = (b["Height"] as? Double) ?? 0
        if width > 800, height > 500 {
            return (wid, CGRect(x: (b["X"] as? Double) ?? 0, y: (b["Y"] as? Double) ?? 0, width: width, height: height))
        }
    }
    return nil
}

func findSheetWindow(excluding mainWid: Int) -> Int? {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list {
        guard (w[kCGWindowOwnerPID as String] as? Int32) == pid,
              let wid = w[kCGWindowNumber as String] as? Int, wid != mainWid else { continue }
        let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let width = (b["Width"] as? Double) ?? 0
        let height = (b["Height"] as? Double) ?? 0
        if width > 300, width < 650, height > 180 {
            return wid
        }
    }
    return nil
}

// Wait up to 4s for Stage Manager to settle full main window
var win: (wid: Int, bounds: CGRect)?
for _ in 0..<20 {
    Thread.sleep(forTimeInterval: 0.2)
    if let candidate = findMainWindow() {
        win = candidate
        Thread.sleep(forTimeInterval: 0.35)
        win = findMainWindow() ?? candidate
        break
    }
}

guard let mainWin = win else {
    fputs("ux-live-audit: main window not found for \(outFile)\n", stderr)
    exit(1)
}

func runCapture(_ args: [String]) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-x"] + args
    try? p.run()
    p.waitUntilExit()
}

if mode == "main" {
    runCapture(["-l", "\(mainWin.wid)", outFile])
} else if mode == "sheet" {
    var swid: Int?
    for _ in 0..<15 {
        if let s = findSheetWindow(excluding: mainWin.wid) {
            swid = s
            break
        }
        Thread.sleep(forTimeInterval: 0.15)
    }
    guard let s = swid else {
        fputs("ux-live-audit: sheet window not found for \(outFile)\n", stderr)
        exit(1)
    }
    runCapture(["-l", "\(s)", outFile])
} else if mode == "menu" {
    let pt = CGPoint(x: mainWin.bounds.maxX - 30, y: mainWin.bounds.minY + 26)
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
    Thread.sleep(forTimeInterval: 0.6)
    // Capture the popup NSMenu window directly if visible, else fallback to top-right region.
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    var menuWid: Int?
    for w in list {
        guard let owner = w[kCGWindowOwnerName as String] as? String,
              owner == "cchouse Dev",
              let layer = w[kCGWindowLayer as String] as? Int, layer > 0,
              let wid = w[kCGWindowNumber as String] as? Int else { continue }
        let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let width = (b["Width"] as? Double) ?? 0
        let height = (b["Height"] as? Double) ?? 0
        if width > 80, width < 380, height > 80 {
            menuWid = wid
            break
        }
    }
    if let mw = menuWid {
        runCapture(["-l", "\(mw)", outFile])
    } else {
        runCapture(["-R", "\(Int(mainWin.bounds.maxX - 300)),\(Int(mainWin.bounds.minY)),320,300", outFile])
    }
}
SWIFT
}

# 1. Light mode main (cc01, 2+1 equal-height Bento grid)
wait_and_capture "$OUT_DIR/01-main-light.png" main light cc01 overview

# 2. Zoomed top-left seam & full top toolbar strip
swift - "$OUT_DIR/01-main-light.png" "$OUT_DIR/02-toolbar-seam-2x.png" <<'SWIFT'
import Cocoa
let src = CommandLine.arguments[1], dst = CommandLine.arguments[2]
guard let img = NSImage(contentsOfFile: src),
      let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil),
      let sub = cg.cropping(to: CGRect(x: 110, y: 70, width: cg.width - 220, height: 240)) else { exit(1) }
let rep = NSBitmapImageRep(cgImage: sub)
try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dst))
SWIFT

# 3. Native ... Menu open
wait_and_capture "$OUT_DIR/03-menu-open.png" menu light cc01 overview

# 4. New Account sheet
wait_and_capture "$OUT_DIR/04-sheet-new-account.png" sheet light cc01 overview newAccount

# 5. Preferences sheet
wait_and_capture "$OUT_DIR/05-sheet-preferences.png" sheet light cc01 overview preferences

# 6. Stopped Browser state
wait_and_capture "$OUT_DIR/06-stopped-browser.png" main light work-jp browser

# 7. Stopped Terminal state
wait_and_capture "$OUT_DIR/07-stopped-terminal.png" main light work-jp terminal

# 8. Dark mode main (cc01, 2+1 equal-height Bento grid)
wait_and_capture "$OUT_DIR/08-main-dark.png" main dark cc01 overview

if [ "$KEEP_OPEN" -eq 1 ]; then
  kill_audit_app
  CCHOUSE_HOME="$HOME_DIR" CCH_UI_PREVIEW=1 \
    /usr/bin/open -n --env CCHOUSE_HOME="$HOME_DIR" --env CCH_UI_PREVIEW=1 -a "$APP"
  sleep 1.4
  PID="$(pgrep -n -f "$BIN")"
  swift -e "import Cocoa; NSRunningApplication(processIdentifier: $PID)?.activate(options: [.activateAllWindows])"
else
  kill_audit_app
fi

ls -lh "$OUT_DIR"/*.png
