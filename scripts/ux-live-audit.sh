#!/usr/bin/env bash
# Captures real-window visual audit screens from cchouse-dev.app in a fresh private temp home.
# Self-contained synthetic seeding: never reads ~/Library/Application Support/cchouse or kills unrelated
# dev sessions. Enforces exact HEAD SHA match (even with --no-build) and fails closed on any missing shot.
# Runs in the background by default (CCH_BACKGROUND=1: accessory app, window ordered behind everything,
# captured by window ID) so the user's frontmost app never changes. The two native NSMenu shots need a
# frontmost app: they are only taken with --with-menus or --foreground (which activates for every shot).
# Usage: bash scripts/ux-live-audit.sh [OUT_DIR] [--keep-open] [--no-build] [--with-menus] [--foreground]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="/tmp/cchouse-ux-audit-shots"
KEEP_OPEN=0
NO_BUILD=0
FOREGROUND=0
WITH_MENUS=0

for arg in "$@"; do
  case "$arg" in
    --keep-open) KEEP_OPEN=1 ;;
    --no-build) NO_BUILD=1 ;;
    --foreground) FOREGROUND=1; WITH_MENUS=1 ;;
    --with-menus) WITH_MENUS=1 ;;
    -h|--help)
      echo "usage: ux-live-audit.sh [OUT_DIR] [--keep-open] [--no-build] [--with-menus] [--foreground]"
      exit 0
      ;;
    *) OUT_DIR="$arg" ;;
  esac
done

APP="$ROOT/app/build/cchouse-dev.app"
BIN="$APP/Contents/MacOS/cchouse"
OFFICIAL_HOME="$HOME/Library/Application Support/cchouse"

expected=(
  01-main-light.png
  02-toolbar-seam-2x.png
  04-sheet-new-account.png
  05-sheet-preferences.png
  06-stopped-browser.png
  07-stopped-terminal.png
  08-main-dark.png
  09-extensions-groups-light.png
  10-extensions-independent-failure-dark.png
  11-extensions-card-cached-light.png
  12-extensions-card-installed-narrow-dark.png
  13-application-workspace-narrow-light.png
  14-extensions-other-account-dark.png
  desktop-tabs-standard.png
  desktop-tabs-standard-dark.png
  desktop-tabs-installed.png
  desktop-tabs-installed-dark.png
)
if [ "$WITH_MENUS" -eq 1 ]; then
  expected+=(03-menu-open.png 15-workspace-view-menu.png)
fi

if [ "$NO_BUILD" -eq 0 ]; then
  target="$ROOT/rust/target/dev"
  if [ ! -f "$target/release/libcch_gateway.a" ] || [ ! -x "$target/release/cch-nethelper" ] ||
     [ ! -x "$target/linux/aarch64-unknown-linux-musl/release/cch-guestd" ] ||
     [ ! -x "$target/linux/aarch64-unknown-linux-musl/release/cch-open-url" ]; then
    command -v cargo >/dev/null || { echo "ux-live-audit: cargo is required" >&2; exit 1; }
    rust_env=(env -u RUSTFLAGS -u CCH_GUESTD_BUILD CARGO_TERM_COLOR=never MACOSX_DEPLOYMENT_TARGET=14.0 CARGO_PROFILE_RELEASE_STRIP=none)
    cargo_args=(--manifest-path "$ROOT/rust/Cargo.toml" --locked --release)
    "${rust_env[@]}" CARGO_ENCODED_RUSTFLAGS= cargo build "${cargo_args[@]}" --target-dir "$target" \
      --package cch-gateway --package cch-nethelper --lib --bins
    "${rust_env[@]}" CARGO_ENCODED_RUSTFLAGS=-Clinker=rust-lld cargo build "${cargo_args[@]}" \
      --target aarch64-unknown-linux-musl --target-dir "$target/linux" --package cch-guestd --bins
  fi
  CCH_GATEWAY_LIB_DIR="$target/release" \
  CCH_GUESTD_DIR="$target/linux/aarch64-unknown-linux-musl/release" \
  CCH_DEV_CONFIGURATION=debug \
  bash "$ROOT/app/scripts/build-app.sh" --dev
fi

[ -x "$BIN" ] || { echo "ux-live-audit: missing $BIN" >&2; exit 1; }
want_sha="$(git -C "$ROOT" rev-parse --verify HEAD)"
got_sha="$(/usr/bin/plutil -extract CCHGitCommit raw "$APP/Contents/Info.plist" 2>/dev/null || true)"
[ "$got_sha" = "$want_sha" ] || {
  echo "ux-live-audit: stale app bundle ($got_sha != $want_sha); rerun without --no-build" >&2
  exit 1
}

raw_home=""
STAGE_DIR=""
LAUNCHED_PID=""
KEPT_OPEN_READY=0

kill_tracked_app() {
  if [ -n "${LAUNCHED_PID:-}" ]; then
    kill -KILL "$LAUNCHED_PID" 2>/dev/null || true
    wait "$LAUNCHED_PID" 2>/dev/null || true
    LAUNCHED_PID=""
  fi
}

cleanup() {
  if [ "$KEPT_OPEN_READY" -eq 0 ]; then
    kill_tracked_app
    [ -z "$raw_home" ] || rm -rf -- "$raw_home"
  fi
  [ -z "$STAGE_DIR" ] || rm -rf -- "$STAGE_DIR"
}
trap cleanup EXIT

raw_home="$(mktemp -d "${TMPDIR:-/tmp}/cchouse-ux-audit.XXXXXX")"
chmod 0700 "$raw_home"
HOME_DIR="$(python3 -I "$ROOT/scripts/dev-run-guard.py" guard "$raw_home" "$OFFICIAL_HOME")"
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cchouse-ux-audit-stage.XXXXXX")"
chmod 0700 "$STAGE_DIR"

python3 - "$HOME_DIR" "$ROOT" <<'PY'
import hashlib, json, os, sys
from pathlib import Path

home = Path(sys.argv[1])
root = Path(sys.argv[2])
project = home / "demo-projects" / "cchouse"
project.mkdir(parents=True)
st = project.stat()
now_iso = "2026-12-07T04:10:00Z"

# 1. Explicit opt-in preview fixture marker + synthetic self-contained layout (never reads real home).
marker = home / ".cch-ui-preview-fixture"
marker.write_text("cch-ui-preview-fixture\n")
os.chmod(marker, 0o600)

layout = home / "layout-version"
layout.write_text("3\n")
os.chmod(layout, 0o600)

runtime_manifest = json.loads((root / "app" / "Resources" / "runtime-manifest.json").read_text())
media_bytes = b"ux-live-audit-fixture"
media_hash = hashlib.sha256(media_bytes).hexdigest()

base_dir = home / "base"
base_dir.mkdir(parents=True, exist_ok=True)
os.chmod(base_dir, 0o700)
(base_dir / "debian13-arm64.raw").write_bytes(media_bytes)
(base_dir / "debian13-arm64.efi").write_bytes(media_bytes)
base_manifest = {
    "version": runtime_manifest["manifest_version"],
    "built_at": now_iso,
    "disk_id": runtime_manifest["disk_id"],
    "disk": {"sha256": media_hash, "size_bytes": len(media_bytes)},
    "efi": {"sha256": media_hash},
}
(base_dir / "manifest.json").write_text(json.dumps(base_manifest, indent=2) + "\n")

claude_ver = "2.1.334"
claude_bin_dir = home / "claude-bin" / "versions" / claude_ver
claude_bin_dir.mkdir(parents=True, exist_ok=True)
claude_exe = claude_bin_dir / "claude"
claude_exe.write_bytes(b"#!/bin/sh\nexit 0\n")
os.chmod(claude_exe, 0o700)
(home / "claude-bin" / "current").write_text(claude_ver + "\n")

# 2. Sample accounts (RFC 5737 IPs / RFC 2606 example domains only).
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
                "host_path": str(project),
                "guest_mount": "/home/claude/share/cchouse",
                "read_only": False,
                "host_dev": st.st_dev,
                "host_ino": st.st_ino,
            }
        ],
        "same_path": True,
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

app_env=(
  env -u CCH_XRAY -u CCH_NETHELPER -u CCH_SECRET_STORE -u CCH_PREVIEW_SHOWCASE -u CCH_PREVIEW_MENU
  "CCHOUSE_HOME=$HOME_DIR"
  CCH_UI_PREVIEW=1
)

wait_and_capture() {
  local out_file="$1"
  local capture_mode="$2" # main | sheet | menu | workspace-menu
  local appearance="$3"   # light | dark | auto
  local acct="${4:-}"
  local tab="${5:-}"
  local sheet="${6:-}"
  local desktop="${7:-}" # cached | installed (windowless) | window
  local narrow="${8:-0}"

  kill_tracked_app

  # Native menus only open for a frontmost app: those shots always run in the foreground.
  local background=1
  if [ "$FOREGROUND" -eq 1 ] || [ "$capture_mode" = "menu" ] || [ "$capture_mode" = "workspace-menu" ]; then
    background=0
  fi
  local launch_env=(
    "${app_env[@]}"
    "CCH_BACKGROUND=$background"
    "CCH_PREVIEW_DESKTOP=$desktop"
    "CCH_PREVIEW_NARROW=$narrow"
  )
  if [ "$appearance" != "auto" ]; then
    launch_env+=("CCH_PREVIEW_APPEARANCE=$appearance")
  fi
  if [ -n "$acct" ]; then
    launch_env+=("CCH_PREVIEW_ACCOUNT=$acct")
  fi
  if [ -n "$tab" ]; then
    launch_env+=("CCH_PREVIEW_TAB=$tab")
  fi
  if [ -n "$sheet" ]; then
    launch_env+=("CCH_PREVIEW_SHEET=$sheet")
  fi
  if [ "$capture_mode" = "menu" ]; then
    launch_env+=("CCH_PREVIEW_MENU=1")
  elif [ "$capture_mode" = "workspace-menu" ]; then
    launch_env+=("CCH_PREVIEW_MENU=workspace")
  fi

  "${launch_env[@]}" "$BIN" >/dev/null 2>&1 &
  LAUNCHED_PID="$!"
  sleep 1.2

  if ! kill -0 "$LAUNCHED_PID" 2>/dev/null; then
    echo "ux-live-audit: launched process exited unexpectedly before capturing $out_file" >&2
    exit 1
  fi

  swift - "$LAUNCHED_PID" "$out_file" "$capture_mode" "$narrow" "$background" <<'SWIFT'
import Cocoa
import Quartz

guard CommandLine.arguments.count >= 6, let pid = Int32(CommandLine.arguments[1]) else { exit(1) }
let outFile = CommandLine.arguments[2]
let mode = CommandLine.arguments[3]
let background = CommandLine.arguments[5] == "1"

// Background: the window sits behind other apps; screencapture -l still reads its own backing store.
// .optionAll also lists never-shown cache windows (e.g. a 312x237 layer-101 one): only take on-screen ones.
if !background {
    NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])
}
let listOptions: CGWindowListOption = background ? [.optionAll, .excludeDesktopElements] : [.optionOnScreenOnly, .excludeDesktopElements]
func isOnScreen(_ w: [String: Any]) -> Bool { (w[kCGWindowIsOnscreen as String] as? Bool) == true }

func findMainWindow() -> (wid: Int, bounds: CGRect)? {
    let list = CGWindowListCopyWindowInfo(listOptions, kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list {
        guard (w[kCGWindowOwnerPID as String] as? Int32) == pid, isOnScreen(w),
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
    let list = CGWindowListCopyWindowInfo(listOptions, kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list {
        guard (w[kCGWindowOwnerPID as String] as? Int32) == pid, isOnScreen(w),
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

var win: (wid: Int, bounds: CGRect)?
for _ in 0..<25 {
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
let expectedWidth: CGFloat = CommandLine.arguments[4] == "1" ? 940 : 1180
if abs(mainWin.bounds.width - expectedWidth) > 1 {
    fputs("ux-live-audit: expected a \(expectedWidth)pt window, got \(mainWin.bounds.width)pt for \(outFile)\n", stderr)
    exit(1)
}

func runCapture(_ args: [String]) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    // -o: no shadow. Active and inactive (background) windows cast different shadows; without them the
    // window geometry, and the toolbar crops below, are identical in both modes.
    p.arguments = ["-x", "-o"] + args
    do {
        try p.run()
        p.waitUntilExit()
    } catch {
        fputs("ux-live-audit: screencapture launch failed: \(error)\n", stderr)
        exit(1)
    }
    guard p.terminationStatus == 0 else {
        fputs("ux-live-audit: screencapture failed (\(p.terminationStatus)) for \(outFile)\n", stderr)
        exit(1)
    }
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
} else if mode == "menu" || mode == "workspace-menu" {
    var menuWid: Int?
    for _ in 0..<25 {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? Int32) == pid,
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
        if menuWid != nil { break }
        Thread.sleep(forTimeInterval: 0.15)
    }
    guard let mw = menuWid else {
        fputs("ux-live-audit: native menu window did not open for \(outFile)\n", stderr)
        exit(1)
    }
    runCapture(["-l", "\(mw)", outFile])
}
SWIFT
}

# 1. Light mode main (cc01, 2+1 equal-height Bento grid)
wait_and_capture "$STAGE_DIR/01-main-light.png" main light cc01 overview

# 2. Zoomed top-left seam & full top toolbar strip
swift - "$STAGE_DIR/01-main-light.png" "$STAGE_DIR/02-toolbar-seam-2x.png" <<'SWIFT'
import Cocoa
let src = CommandLine.arguments[1], dst = CommandLine.arguments[2]
guard let img = NSImage(contentsOfFile: src),
      let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil),
      let sub = cg.cropping(to: CGRect(x: 0, y: 0, width: cg.width, height: 240)) else { exit(1) }
let rep = NSBitmapImageRep(cgImage: sub)
guard let data = rep.representation(using: .png, properties: [:]) else { exit(1) }
try data.write(to: URL(fileURLWithPath: dst))
SWIFT

# 3. Native ... Menu window (direct window capture, unclipped, zero desktop pixels)
if [ "$WITH_MENUS" -eq 1 ]; then
  wait_and_capture "$STAGE_DIR/03-menu-open.png" menu light cc01 overview
fi

# 4. New Account sheet
wait_and_capture "$STAGE_DIR/04-sheet-new-account.png" sheet light cc01 overview newAccount

# 5. Preferences sheet
wait_and_capture "$STAGE_DIR/05-sheet-preferences.png" sheet light cc01 overview preferences

# 6. Stopped Browser state
wait_and_capture "$STAGE_DIR/06-stopped-browser.png" main light work-jp browser

# 7. Stopped Terminal state
wait_and_capture "$STAGE_DIR/07-stopped-terminal.png" main light work-jp terminal

# 8. Dark mode main (cc01, 2+1 equal-height Bento grid)
wait_and_capture "$STAGE_DIR/08-main-dark.png" main dark cc01 overview

# #217 / #223: captures the actual host window using render-only application state.
wait_and_capture "$STAGE_DIR/09-extensions-groups-light.png" sheet light cc01 overview extensions window
wait_and_capture "$STAGE_DIR/10-extensions-independent-failure-dark.png" sheet dark cc01 overview extensions cached 1
wait_and_capture "$STAGE_DIR/11-extensions-card-cached-light.png" main light cc01 overview "" cached
wait_and_capture "$STAGE_DIR/12-extensions-card-installed-narrow-dark.png" main dark cc01 overview "" installed 1
wait_and_capture "$STAGE_DIR/13-application-workspace-narrow-light.png" main light cc01 application "" installed 1
wait_and_capture "$STAGE_DIR/14-extensions-other-account-dark.png" main dark local overview "" installed
if [ "$WITH_MENUS" -eq 1 ]; then
  wait_and_capture "$STAGE_DIR/15-workspace-view-menu.png" workspace-menu light cc01 application "" installed
fi

# The segmented Picker is drawn by the native window compositor. Crop the actual
# toolbar for L3 rather than asking the offscreen SwiftUI renderer to draw it.
swift - "$STAGE_DIR" <<'SWIFT'
import Cocoa
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let pairs = [
    ("01-main-light.png", "desktop-tabs-standard.png"),
    ("08-main-dark.png", "desktop-tabs-standard-dark.png"),
    ("13-application-workspace-narrow-light.png", "desktop-tabs-installed.png"),
    ("12-extensions-card-installed-narrow-dark.png", "desktop-tabs-installed-dark.png"),
]
for (source, destination) in pairs {
    guard let image = NSImage(contentsOf: directory.appendingPathComponent(source)),
          let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { exit(1) }
    let scale = Double(cg.width) / image.size.width
    guard let strip = cg.cropping(to: CGRect(x: 0, y: 0, width: cg.width, height: Int(60 * scale))),
          let data = NSBitmapImageRep(cgImage: strip).representation(using: .png, properties: [:]) else { exit(1) }
    try data.write(to: directory.appendingPathComponent(destination))
}
SWIFT

for f in "${expected[@]}"; do
  [ -s "$STAGE_DIR/$f" ] || { echo "ux-live-audit: missing or empty $STAGE_DIR/$f" >&2; exit 1; }
done

if [ -e "$OUT_DIR" ] && [ ! -d "$OUT_DIR" ]; then
  echo "ux-live-audit: output path $OUT_DIR is not a directory" >&2
  exit 1
fi
for f in "${expected[@]}"; do
  if [ -L "$OUT_DIR/$f" ] || { [ -e "$OUT_DIR/$f" ] && [ ! -f "$OUT_DIR/$f" ]; }; then
    echo "ux-live-audit: refusing to replace non-regular destination $OUT_DIR/$f" >&2
    exit 1
  fi
done

mkdir -p "$OUT_DIR"
artifacts=()
for f in "${expected[@]}"; do
  mv -f "$STAGE_DIR/$f" "$OUT_DIR/$f"
  [ ! -L "$OUT_DIR/$f" ] && [ -f "$OUT_DIR/$f" ] && [ -s "$OUT_DIR/$f" ] || {
    echo "ux-live-audit: failed to write regular file $OUT_DIR/$f" >&2
    exit 1
  }
  artifacts+=("$OUT_DIR/$f")
done
ls -lh -- "${artifacts[@]}"

if [ "$KEEP_OPEN" -eq 1 ]; then
  kill_tracked_app
  keep_background=$((1 - FOREGROUND))
  "${app_env[@]}" CCH_BACKGROUND="$keep_background" "$BIN" >/dev/null 2>&1 &
  LAUNCHED_PID="$!"
  sleep 1.4
  if ! kill -0 "$LAUNCHED_PID" 2>/dev/null; then
    echo "ux-live-audit: kept-open process exited during launch" >&2
    exit 1
  fi
  if [ "$FOREGROUND" -eq 1 ]; then
    swift -e "import Cocoa; NSRunningApplication(processIdentifier: $LAUNCHED_PID)?.activate(options: [.activateAllWindows])"
  fi
  echo "ux-live-audit: kept open PID=$LAUNCHED_PID HOME=$HOME_DIR"
  KEPT_OPEN_READY=1
fi
