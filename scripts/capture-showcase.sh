#!/usr/bin/env bash
# Capture 2240px-wide showcase PNGs (docs/screenshots/{overview,terminal}.png) from the real
# cchouse-dev.app window inside an isolated synthetic preview home (zero real accounts or secrets).
# Usage: bash scripts/capture-showcase.sh [--no-build] [--overview-only]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NO_BUILD=0
OVERVIEW_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --no-build) NO_BUILD=1 ;;
    --overview-only) OVERVIEW_ONLY=1 ;;
    -h|--help) echo "usage: capture-showcase.sh [--no-build] [--overview-only]"; exit 0 ;;
    *) echo "capture-showcase: unknown argument: $arg" >&2; exit 2 ;;
  esac
done

APP="$ROOT/app/build/cchouse-dev.app"
BIN="$APP/Contents/MacOS/cchouse"
OFFICIAL_HOME="$HOME/Library/Application Support/cchouse"

if [ "$NO_BUILD" -eq 0 ]; then
  target="$ROOT/rust/target/dev"
  gateway_dir="${CCH_GATEWAY_LIB_DIR:-$target/release}"
  guestd_dir="${CCH_GUESTD_DIR:-$target/linux/aarch64-unknown-linux-musl/release}"
  if [ ! -f "$gateway_dir/libcch_gateway.a" ] || [ ! -x "$gateway_dir/cch-nethelper" ] ||
     [ ! -x "$guestd_dir/cch-guestd" ] ||
     [ ! -x "$guestd_dir/cch-open-url" ]; then
    command -v cargo >/dev/null || { echo "capture-showcase: cargo is required" >&2; exit 1; }
    rust_env=(env -u RUSTFLAGS -u CCH_GUESTD_BUILD CARGO_TERM_COLOR=never MACOSX_DEPLOYMENT_TARGET=14.0 CARGO_PROFILE_RELEASE_STRIP=none)
    cargo_args=(--manifest-path "$ROOT/rust/Cargo.toml" --locked --release)
    "${rust_env[@]}" CARGO_ENCODED_RUSTFLAGS= cargo build "${cargo_args[@]}" --target-dir "$target" \
      --package cch-gateway --package cch-nethelper --lib --bins
    "${rust_env[@]}" CARGO_ENCODED_RUSTFLAGS=-Clinker=rust-lld cargo build "${cargo_args[@]}" \
      --target aarch64-unknown-linux-musl --target-dir "$target/linux" --package cch-guestd --bins
    gateway_dir="$target/release"
    guestd_dir="$target/linux/aarch64-unknown-linux-musl/release"
  fi
  CCH_GATEWAY_LIB_DIR="$gateway_dir" \
  CCH_GUESTD_DIR="$guestd_dir" \
  CCH_DEV_CONFIGURATION=debug \
  bash "$ROOT/app/scripts/build-app.sh" --dev
fi

[ -x "$BIN" ] || { echo "capture-showcase: missing $BIN" >&2; exit 1; }
want_sha="$(git -C "$ROOT" rev-parse --verify HEAD)"
got_sha="$(/usr/bin/plutil -extract CCHGitCommit raw "$APP/Contents/Info.plist" 2>/dev/null || true)"
[ "$got_sha" = "$want_sha" ] || {
  echo "capture-showcase: stale app bundle ($got_sha != $want_sha); rerun without --no-build" >&2
  exit 1
}
python3 -I -c 'import sys; sys.exit(0 if b"cch-ui-preview-fixture" in open(sys.argv[1], "rb").read() else 1)' "$BIN" || {
  echo "capture-showcase: $BIN lacks Debug UI preview support; rerun without --no-build" >&2
  exit 1
}

raw_home="$(mktemp -d "${TMPDIR:-/tmp}/cchouse-showcase.XXXXXX")"
chmod 0700 "$raw_home"
HOME_DIR="$(python3 -I "$ROOT/scripts/dev-run-guard.py" guard "$raw_home" "$OFFICIAL_HOME")"
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cchouse-showcase-stage.XXXXXX")"
chmod 0700 "$STAGE_DIR"
LAUNCHED_PID=""

kill_tracked_app() {
  if [ -n "${LAUNCHED_PID:-}" ]; then
    kill -KILL "$LAUNCHED_PID" 2>/dev/null || true
    wait "$LAUNCHED_PID" 2>/dev/null || true
    LAUNCHED_PID=""
  fi
}

cleanup() {
  rm -rf "${STAGE_DIR:-}"
  kill_tracked_app
  rm -rf "$HOME_DIR"
}
trap cleanup EXIT

python3 - "$HOME_DIR" "$ROOT" <<'PY'
import hashlib, json, os, sys
from pathlib import Path

home = Path(sys.argv[1])
root = Path(sys.argv[2])
now_iso = "2026-12-07T09:10:00Z"

marker = home / ".cch-ui-preview-fixture"
marker.write_text("cch-ui-preview-fixture\n")
os.chmod(marker, 0o600)

layout = home / "layout-version"
layout.write_text("3\n")
os.chmod(layout, 0o600)

runtime_manifest = json.loads((root / "app" / "Resources" / "runtime-manifest.json").read_text())
media_bytes = b"showcase-fixture"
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

accounts_dir = home / "accounts"
accounts_dir.mkdir(parents=True, exist_ok=True)
os.chmod(accounts_dir, 0o700)

# Real temporary directories under HOME_DIR (Tabs maps demo-projects/<name> to ~/projects/<name> in preview).
demo_web = home / "demo-projects" / "web-app"
demo_api = home / "demo-projects" / "api-server"
demo_web.mkdir(parents=True, exist_ok=True)
demo_api.mkdir(parents=True, exist_ok=True)
st_web = os.stat(demo_web)
st_api = os.stat(demo_api)

accounts = [
    {
        "id": "work",
        "display_name": "work",
        "mac_address": "02:11:22:33:44:01",
        "cpus": 4,
        "memory_mib": 4096,
        "network": {"mode": "fixed_node"},
        "proxy": {
            "mode": "two_hop",
            "protocol": "vless+socks5",
            "endpoint_label": "relay.example.net -> 203.0.113.19:443",
            "keychain_ref": "cchouse.proxy.work",
        },
        "last_probe": {
            "ip": "203.0.113.19",
            "location": "Tokyo, JP",
            "isp": "AS64512 Example Net",
            "latency_ms": 64,
            "checked_at": now_iso,
        },
        "shared_folders": [
            {
                "id": "f1",
                "host_path": str(demo_web),
                "guest_mount": "/home/claude/share/web-app",
                "read_only": False,
                "host_dev": st_web.st_dev,
                "host_ino": st_web.st_ino,
            },
            {
                "id": "f2",
                "host_path": str(demo_api),
                "guest_mount": "/home/claude/share/api-server",
                "read_only": False,
                "host_dev": st_api.st_dev,
                "host_ino": st_api.st_ino,
            },
        ],
        # Preview mode has no guest mounts, so same-path rows would show a pending warning.
        "same_path": False,
        "clipboard_sync": True,
        "created_at": now_iso,
        "machine_id_b64": "AQIDBAUGBwgJCgsMDQ4PEA==",
    },
    {
        "id": "sandbox",
        "display_name": "sandbox",
        "mac_address": "02:11:22:33:44:02",
        "cpus": 4,
        "memory_mib": 4096,
        "network": {"mode": "host_direct"},
        "shared_folders": [],
        "clipboard_sync": True,
        "created_at": now_iso,
        "machine_id_b64": "AQIDBAUGBwgJCgsMDQ4PEQ==",
    },
    {
        "id": "offline",
        "display_name": "offline",
        "mac_address": "02:11:22:33:44:03",
        "cpus": 4,
        "memory_mib": 4096,
        "network": {"mode": "offline"},
        "shared_folders": [],
        "clipboard_sync": True,
        "created_at": now_iso,
        "machine_id_b64": "AQIDBAUGBwgJCgsMDQ4PEg==",
    },
    {
        "id": "personal",
        "display_name": "personal",
        "mac_address": "02:11:22:33:44:04",
        "cpus": 4,
        "memory_mib": 4096,
        "network": {"mode": "fixed_node"},
        "proxy": {
            "mode": "single",
            "protocol": "vless",
            "endpoint_label": "198.51.100.42:443",
            "keychain_ref": "cchouse.proxy.personal",
        },
        "last_probe": {
            "ip": "198.51.100.42",
            "location": "Sacramento, US",
            "isp": "AS64513 Example US",
            "latency_ms": 118,
            "checked_at": now_iso,
        },
        "shared_folders": [],
        "clipboard_sync": True,
        "created_at": now_iso,
        "machine_id_b64": "AQIDBAUGBwgJCgsMDQ4PEw==",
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
    "default_account": "work",
    "selected_account": "work",
    "clipboard_sync": True,
}
state_file = home / "state.json"
state_file.write_text(json.dumps(state, ensure_ascii=False, indent=2) + "\n")
os.chmod(state_file, 0o600)
PY

capture_and_frame() {
  local tab="$1"
  local out_file="$2"
  local raw_png="$STAGE_DIR/${tab}-raw.png"

  local background="${CCH_BACKGROUND:-0}"
  kill_tracked_app
  env -u CCH_XRAY -u CCH_NETHELPER -u CCH_SECRET_STORE \
    CCHOUSE_HOME="$HOME_DIR" \
    CCH_BACKGROUND="$background" \
    CCH_UI_PREVIEW=1 \
    CCH_PREVIEW_SHOWCASE=1 \
    CCH_PREVIEW_APPEARANCE=light \
    CCH_PREVIEW_ACCOUNT=work \
    CCH_PREVIEW_TAB="$tab" \
    "$BIN" >/dev/null 2>&1 &
  LAUNCHED_PID="$!"
  sleep 1.4

  kill -0 "$LAUNCHED_PID" 2>/dev/null || {
    echo "capture-showcase: app exited before capturing $tab" >&2
    exit 1
  }

  swift - "$LAUNCHED_PID" "$raw_png" "$out_file" "$tab" "$background" <<'SWIFT'
import ApplicationServices
import Cocoa
import CoreGraphics
import Quartz

guard CommandLine.arguments.count == 6, let pid = Int32(CommandLine.arguments[1]) else { exit(1) }
let rawPath = CommandLine.arguments[2]
let outPath = CommandLine.arguments[3]
let overview = CommandLine.arguments[4] == "overview"
let background = CommandLine.arguments[5] == "1"

if !background {
    NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])
}
let listOptions: CGWindowListOption = background ? [.optionAll, .excludeDesktopElements] : [.optionOnScreenOnly, .excludeDesktopElements]
func isOnScreen(_ w: [String: Any]) -> Bool { (w[kCGWindowIsOnscreen as String] as? Bool) == true }

func findMainWindow() -> (id: Int, size: CGSize)? {
    let list = CGWindowListCopyWindowInfo(listOptions, kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list {
        guard (w[kCGWindowOwnerPID as String] as? Int32) == pid, isOnScreen(w),
              let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
              let wid = w[kCGWindowNumber as String] as? Int else { continue }
        let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let width = (b["Width"] as? Double) ?? 0
        let height = (b["Height"] as? Double) ?? 0
        if width > 800, height > 500 { return (wid, CGSize(width: width, height: height)) }
    }
    return nil
}

func findAXMainWindow(pid: Int32) -> AXUIElement? {
    let app = AXUIElementCreateApplication(pid)
    var mainWindow: CFTypeRef?
    if AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &mainWindow) == .success,
       let mainWindow, CFGetTypeID(mainWindow) == AXUIElementGetTypeID() {
        return (mainWindow as! AXUIElement)
    }
    var windowsRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
          let windows = windowsRef as? [AXUIElement] else { return nil }
    for axWin in windows {
        var sizeVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWin, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let axSize = sizeVal, CFGetTypeID(axSize) == AXValueGetTypeID() else { continue }
        var cur = CGSize.zero
        AXValueGetValue(axSize as! AXValue, .cgSize, &cur)
        if cur.width > 800, cur.height > 500 { return axWin }
    }
    return nil
}

var window: (id: Int, size: CGSize)?
for _ in 0..<25 {
    Thread.sleep(forTimeInterval: 0.2)
    if let candidate = findMainWindow() {
        Thread.sleep(forTimeInterval: 0.35)
        window = findMainWindow() ?? candidate
        break
    }
}
guard let window else {
    fputs("capture-showcase: main window not found\n", stderr)
    exit(1)
}

if overview {
    guard AXIsProcessTrusted() else {
        fputs("capture-showcase: Accessibility access is required to resize the preview window\n", stderr)
        exit(1)
    }
    var size = CGSize(width: window.size.width, height: 640)
    guard let mainWindow = findAXMainWindow(pid: pid),
          let axSize = AXValueCreate(.cgSize, &size),
          AXUIElementSetAttributeValue(mainWindow, kAXSizeAttribute as CFString, axSize) == .success else {
        fputs("capture-showcase: could not resize the overview window\n", stderr)
        exit(1)
    }
    Thread.sleep(forTimeInterval: 0.35)
    let updated = findMainWindow()
    // The native toolbar can raise the minimum frame height a little above the requested size.
    guard let resized = updated, resized.id == window.id, resized.size.width == size.width,
          abs(resized.size.height - size.height) <= 16 else {
        let actualSize = updated.map { String(describing: $0.size) } ?? "no window"
        fputs("capture-showcase: overview resize to \(size) returned \(actualSize)\n", stderr)
        exit(1)
    }
    print("capture-showcase: overview window \(Int(resized.size.width))×\(Int(resized.size.height))pt")
}

let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
p.arguments = ["-x", "-o", "-l", "\(window.id)", rawPath]
try p.run()
p.waitUntilExit()
guard p.terminationStatus == 0,
      let srcImg = NSImage(contentsOfFile: rawPath),
      let cgWin = srcImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("capture-showcase: screencapture failed\n", stderr)
    exit(1)
}

// Keep the studio margins around each window's aspect ratio.
let canvasW = 2240
let canvasH = overview ? 1280 : 1460
let padX = 96.0
let padY = 82.0
let maxW = Double(canvasW) - padX * 2.0
let maxH = Double(canvasH) - padY * 2.0
let srcW = Double(cgWin.width)
let srcH = Double(cgWin.height)
let scale = min(maxW / srcW, maxH / srcH)
let drawW = (srcW * scale).rounded()
let drawH = (srcH * scale).rounded()
let drawX = ((Double(canvasW) - drawW) / 2.0).rounded()
let drawY = ((Double(canvasH) - drawH) / 2.0).rounded()
let drawRect = CGRect(x: drawX, y: drawY, width: drawW, height: drawH)

guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
      let ctx = CGContext(data: nil, width: canvasW, height: canvasH, bitsPerComponent: 8, bytesPerRow: 0,
                          space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
    exit(1)
}
ctx.interpolationQuality = .high

// Subtle cool-sky gradient backdrop.
let gradColors = [
    CGColor(colorSpace: cs, components: [0.895, 0.922, 0.976, 1.0])!,
    CGColor(colorSpace: cs, components: [0.945, 0.958, 0.985, 1.0])!,
] as CFArray
if let grad = CGGradient(colorsSpace: cs, colors: gradColors, locations: [0.0, 1.0]) {
    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: canvasH), end: CGPoint(x: canvasW, y: 0), options: [])
}

let radius = 18.0
let clipPath = CGPath(roundedRect: drawRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 48,
              color: CGColor(colorSpace: cs, components: [0.06, 0.11, 0.22, 0.18])!)
ctx.addPath(clipPath)
ctx.setFillColor(CGColor(colorSpace: cs, components: [1, 1, 1, 1])!)
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(clipPath)
ctx.clip()
ctx.draw(cgWin, in: drawRect)
ctx.restoreGState()

guard let framed = ctx.makeImage() else { exit(1) }
let rep = NSBitmapImageRep(cgImage: framed)
guard let pngData = rep.representation(using: .png, properties: [:]) else { exit(1) }
try pngData.write(to: URL(fileURLWithPath: outPath))
SWIFT
}

shots=("$ROOT/docs/screenshots/overview.png")
capture_and_frame overview "${shots[0]}"
if [ "$OVERVIEW_ONLY" -eq 0 ]; then
  shots+=("$ROOT/docs/screenshots/terminal.png")
  capture_and_frame terminal "${shots[1]}"
fi
sips -g pixelWidth -g pixelHeight "${shots[@]}"
ls -lh "${shots[@]}"
