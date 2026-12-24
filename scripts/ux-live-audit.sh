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
CHECK_AX=1

for arg in "$@"; do
  case "$arg" in
    --keep-open) KEEP_OPEN=1 ;;
    --no-build) NO_BUILD=1 ;;
    --foreground) FOREGROUND=1; WITH_MENUS=1 ;;
    --with-menus) WITH_MENUS=1 ;;
    --skip-ax-check) CHECK_AX=0 ;;
    -h|--help)
      echo "usage: ux-live-audit.sh [OUT_DIR] [--keep-open] [--no-build] [--with-menus] [--foreground] [--skip-ax-check]"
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
  16-welcome-empty-light.png
  17-sheet-guide-light.png
  18-main-minsize-940x600-light.png
  19-folder-warning-light.png
  20-folder-warning-dark.png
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
welcome_raw="$STAGE_DIR/welcome-home"
mkdir -p "$welcome_raw"
chmod 0700 "$welcome_raw"
WELCOME_HOME_DIR="$(python3 -I "$ROOT/scripts/dev-run-guard.py" guard "$welcome_raw" "$OFFICIAL_HOME")"

python3 - "$HOME_DIR" "$WELCOME_HOME_DIR" "$ROOT" <<'PY'
import hashlib, json, os, sys
from pathlib import Path

home = Path(sys.argv[1])
welcome_home = Path(sys.argv[2])
root = Path(sys.argv[3])
now_iso = "2026-12-07T04:10:00Z"

runtime_manifest = json.loads((root / "app" / "Resources" / "runtime-manifest.json").read_text())
media_bytes = b"ux-live-audit-fixture"
media_hash = hashlib.sha256(media_bytes).hexdigest()
disk_id = runtime_manifest["disk_id"]
base_version = runtime_manifest["manifest_version"]

def seed_common(target_home: Path) -> None:
    # 1. Explicit opt-in preview fixture marker + synthetic self-contained layout (never reads real home).
    marker = target_home / ".cch-ui-preview-fixture"
    marker.write_text("cch-ui-preview-fixture\n")
    os.chmod(marker, 0o600)

    layout = target_home / "layout-version"
    layout.write_text("3\n")
    os.chmod(layout, 0o600)

    base_dir = target_home / "base"
    base_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(base_dir, 0o700)
    (base_dir / "debian13-arm64.raw").write_bytes(media_bytes)
    (base_dir / "debian13-arm64.efi").write_bytes(media_bytes)
    base_manifest = {
        "version": base_version,
        "built_at": now_iso,
        "disk_id": disk_id,
        "disk": {"sha256": media_hash, "size_bytes": len(media_bytes)},
        "efi": {"sha256": media_hash},
    }
    (base_dir / "manifest.json").write_text(json.dumps(base_manifest, indent=2) + "\n")

    claude_ver = "2.1.334"
    claude_bin_dir = target_home / "claude-bin" / "versions" / claude_ver
    claude_bin_dir.mkdir(parents=True, exist_ok=True)
    claude_exe = claude_bin_dir / "claude"
    claude_exe.write_bytes(b"#!/bin/sh\nexit 0\n")
    os.chmod(claude_exe, 0o700)
    (target_home / "claude-bin" / "current").write_text(claude_ver + "\n")

    # Offline extension libraries (deterministic local state without reading real user home).
    plugins_dir = target_home / "plugins"
    plugins_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(plugins_dir, 0o700)
    plugins_lib = plugins_dir / "library.json"
    plugins_lib.write_text(json.dumps({"version": 1, "plugins": []}, indent=2) + "\n")
    os.chmod(plugins_lib, 0o600)

    apps_dir = target_home / "apps"
    apps_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(apps_dir, 0o700)
    apps_lib = apps_dir / "library.json"
    apps_lib.write_text(json.dumps({"version": 1, "entries": []}, indent=2) + "\n")
    os.chmod(apps_lib, 0o600)

    accounts_dir = target_home / "accounts"
    accounts_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(accounts_dir, 0o700)

seed_common(home)
seed_common(welcome_home)

welcome_state = welcome_home / "state.json"
welcome_state.write_text(json.dumps({"clipboard_sync": True}, ensure_ascii=False, indent=2) + "\n")
os.chmod(welcome_state, 0o600)

project = home / "demo-projects" / "cchouse"
project.mkdir(parents=True)
st = project.stat()

# 2. Sample accounts (RFC 5737 IPs / RFC 2606 example domains only), all pinned to base_disk_id.
accounts_dir = home / "accounts"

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
        "base_version": base_version,
        "base_disk_sha256": media_hash,
        "base_disk_id": disk_id,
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
        "base_version": base_version,
        "base_disk_sha256": media_hash,
        "base_disk_id": disk_id,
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
        "base_version": base_version,
        "base_disk_sha256": media_hash,
        "base_disk_id": disk_id,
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
    "clipboard_sync": True,
}
state_file = home / "state.json"
state_file.write_text(json.dumps(state, ensure_ascii=False, indent=2) + "\n")
os.chmod(state_file, 0o600)
PY

assert_clean_stderr() {
  local stderr_log="$1"
  local label="$2"
  [ -f "$stderr_log" ] || return 0
  python3 -I - "$stderr_log" "$label" <<'PY'
import re, sys
from pathlib import Path

log = Path(sys.argv[1])
label = sys.argv[2]
text = log.read_text(encoding="utf-8", errors="replace")
patterns = [
    re.compile(r"Unable to simultaneously satisfy constraints", re.I),
    re.compile(r"\bNSLayoutConstraint\b|LayoutConstraints|Break on _NSLayoutConstraint", re.I),
    re.compile(r"Layout still needs update", re.I),
    re.compile(r"Publishing changes from within view updates", re.I),
    re.compile(r"AttributeGraph:\s*cycle detected", re.I),
    re.compile(r"Main Thread Checker:", re.I),
    re.compile(r"CGBitmapContext|CGContext.*invalid", re.I),
    re.compile(r"NSInternalInconsistencyException|NSInvalidArgumentException|NSGenericException"),
    re.compile(r"\*\*\* Terminating app|Fatal error:|Assertion failed:", re.I),
]
hits = [line for line in text.splitlines() if any(p.search(line) for p in patterns)]
if hits:
    print(f"ux-live-audit: AppKit/AutoLayout stderr warning(s) during {label}:", file=sys.stderr)
    for line in hits:
        print(f"  {line}", file=sys.stderr)
    sys.exit(1)
PY
}

app_env=(
  env -u CCH_XRAY -u CCH_NETHELPER -u CCH_SECRET_STORE -u CCH_PREVIEW_SHOWCASE -u CCH_PREVIEW_MENU -u CCH_PREVIEW_MINHEIGHT
  "CCHOUSE_HOME=$HOME_DIR"
  CCH_UI_PREVIEW=1
)

wait_and_capture() {
  local out_file="$1"
  local capture_mode="$2" # main | sheet | alert | menu | workspace-menu
  local appearance="$3"   # light | dark | auto
  local acct="${4:-}"
  local tab="${5:-}"
  local sheet="${6:-}"
  local desktop="${7:-}" # cached | installed (windowless) | window
  local narrow="${8:-0}"
  local min_height="${9:-0}"
  local check_ax="${10:-0}"
  local home_override="${11:-}"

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
  if [ -n "$home_override" ]; then
    launch_env+=("CCHOUSE_HOME=$home_override")
  fi
  if [ "$min_height" -gt 0 ]; then
    launch_env+=("CCH_PREVIEW_MINHEIGHT=$min_height")
  fi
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

  local stderr_log="$STAGE_DIR/$(basename "$out_file" .png).stderr.log"
  "${launch_env[@]}" "$BIN" >/dev/null 2>"$stderr_log" &
  LAUNCHED_PID="$!"
  sleep 1.2

  if ! kill -0 "$LAUNCHED_PID" 2>/dev/null; then
    echo "ux-live-audit: launched process exited unexpectedly before capturing $out_file" >&2
    if [ -s "$stderr_log" ]; then
      sed 's/^/  /' "$stderr_log" >&2
    fi
    exit 1
  fi

  swift - "$LAUNCHED_PID" "$out_file" "$capture_mode" "$narrow" "$background" "$min_height" "$check_ax" <<'SWIFT'
import ApplicationServices
import Cocoa
import Quartz

guard CommandLine.arguments.count >= 8, let pid = Int32(CommandLine.arguments[1]) else { exit(1) }
let outFile = CommandLine.arguments[2]
let mode = CommandLine.arguments[3]
let background = CommandLine.arguments[5] == "1"
let minHeight = Double(CommandLine.arguments[6]) ?? 0
let checkAX = CommandLine.arguments[7] == "1"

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
        // A two-button native alert can be just 260 x 154 pt.
        if mode == "alert", width > 240, width < 650, height > 135 { return wid }
        if width > 300, width < 650, height > 180 {
            return wid
        }
    }
    return nil
}

func axString(_ elem: AXUIElement, _ attr: String) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(elem, attr as CFString, &value) == .success else { return nil }
    return value as? String
}

func axChildren(_ elem: AXUIElement) -> [AXUIElement] {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(elem, kAXChildrenAttribute as CFString, &value) == .success,
          let array = value as? [AXUIElement] else { return [] }
    return array
}

func axWindows(for pid: Int32) -> [AXUIElement] {
    let app = AXUIElementCreateApplication(pid)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
          let array = value as? [AXUIElement] else { return [] }
    return array
}

func resizeBackgroundWindow(pid: Int32, width: CGFloat, height: CGFloat) -> Bool {
    guard AXIsProcessTrusted() else {
        fputs("ux-live-audit: Accessibility permission required to resize window to \(Int(width))x\(Int(height))\n", stderr)
        return false
    }
    for axWin in axWindows(for: pid) {
        var sizeVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWin, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let axSize = sizeVal, CFGetTypeID(axSize) == AXValueGetTypeID() else { continue }
        var cur = CGSize.zero
        AXValueGetValue(axSize as! AXValue, .cgSize, &cur)
        if cur.width > 800, cur.height > 500 {
            var target = CGSize(width: width, height: height)
            guard let nextVal = AXValueCreate(.cgSize, &target) else { return false }
            let err = AXUIElementSetAttributeValue(axWin, kAXSizeAttribute as CFString, nextVal)
            return err == .success
        }
    }
    return false
}

func assertNoDuplicateSidebarAXButtons(pid: Int32) {
    guard AXIsProcessTrusted() else {
        fputs("ux-live-audit: Accessibility permission required for AX tree audit\n", stderr)
        exit(21)
    }
    let windows = axWindows(for: pid)
    guard !windows.isEmpty else {
        fputs("ux-live-audit: no AX windows found for AX tree audit\n", stderr)
        exit(21)
    }
    var sidebarButtonCounts: [String: Int] = [:]
    var duplicateRows: [String] = []

    func collectButtons(in root: AXUIElement, into out: inout [(id: String, desc: String)]) {
        if axString(root, kAXRoleAttribute) == kAXButtonRole as String {
            let ident = axString(root, kAXIdentifierAttribute) ?? ""
            let desc = axString(root, kAXDescriptionAttribute) ?? axString(root, kAXTitleAttribute) ?? ""
            out.append((ident, desc))
        }
        for child in axChildren(root) {
            collectButtons(in: child, into: &out)
        }
    }

    func walk(_ elem: AXUIElement) {
        let role = axString(elem, kAXRoleAttribute) ?? ""
        let ident = axString(elem, kAXIdentifierAttribute) ?? ""
        if role == kAXButtonRole as String && ident.hasPrefix("sidebar.account.") {
            sidebarButtonCounts[ident, default: 0] += 1
        }
        if role == kAXRowRole as String {
            var buttons: [(id: String, desc: String)] = []
            collectButtons(in: elem, into: &buttons)
            let sidebarButtons = buttons.filter { $0.id.hasPrefix("sidebar.account.") }
            if sidebarButtons.count > 1 {
                let ids = sidebarButtons.map(\.id).joined(separator: ", ")
                duplicateRows.append("AXRow has \(sidebarButtons.count) sidebar AXButtons (\(ids))")
            }
        }
        for child in axChildren(elem) {
            walk(child)
        }
    }

    for win in windows {
        walk(win)
    }

    let dupIDs = sidebarButtonCounts.filter { $0.value > 1 }.sorted { $0.key < $1.key }
    if !dupIDs.isEmpty || !duplicateRows.isEmpty {
        fputs("ux-live-audit: duplicate AXButton detected in sidebar AX tree:\n", stderr)
        for (ident, count) in dupIDs {
            fputs("  identifier \(ident): \(count) AXButton elements\n", stderr)
        }
        for msg in duplicateRows {
            fputs("  \(msg)\n", stderr)
        }
        exit(21)
    }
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

guard var mainWin = win else {
    fputs("ux-live-audit: main window not found for \(outFile)\n", stderr)
    exit(1)
}
let expectedWidth: CGFloat = CommandLine.arguments[4] == "1" ? 940 : 1180
if minHeight > 0 {
    guard resizeBackgroundWindow(pid: pid, width: expectedWidth, height: CGFloat(minHeight)) else {
        fputs("ux-live-audit: failed to resize window to \(Int(expectedWidth))x\(Int(minHeight)) for \(outFile)\n", stderr)
        exit(1)
    }
    Thread.sleep(forTimeInterval: 0.35)
    guard let resized = findMainWindow() else {
        fputs("ux-live-audit: main window disappeared after resize for \(outFile)\n", stderr)
        exit(1)
    }
    mainWin = resized
    if mainWin.bounds.height < CGFloat(minHeight) - 1 || mainWin.bounds.height > CGFloat(minHeight) + 60 {
        fputs("ux-live-audit: expected a ~\(Int(minHeight))pt min-height window (frame <= \(Int(minHeight) + 60)pt), got \(mainWin.bounds.height)pt for \(outFile)\n", stderr)
        exit(1)
    }
}
if abs(mainWin.bounds.width - expectedWidth) > 1 {
    fputs("ux-live-audit: expected a \(expectedWidth)pt window, got \(mainWin.bounds.width)pt for \(outFile)\n", stderr)
    exit(1)
}
if checkAX {
    assertNoDuplicateSidebarAXButtons(pid: pid)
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
} else if mode == "sheet" || mode == "alert" {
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
  assert_clean_stderr "$stderr_log" "$(basename "$out_file")"
}

# 1. Light mode main (cc01, 2+1 equal-height Bento grid) + AX tree sidebar duplicate-button assertion
wait_and_capture "$STAGE_DIR/01-main-light.png" main light cc01 overview "" "" 0 0 "$CHECK_AX"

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

# #217 / #223 / #463: captures the actual host window using render-only application state.
# - 09/10: account-scoped Extensions sheet with「安装到「...」」subtitle (groups & independent failure)
# - 11: cc01 cached-only (no account install key/record) -> overview hides「扩展」card
# - 12: cc01 installed (narrow dark) -> overview shows「扩展」card with service & desktop rows
# - 14: local account without installed extensions -> overview hides「扩展」card
# The window fixture persists a service install in this temporary home. Capture cached-only states first.
wait_and_capture "$STAGE_DIR/10-extensions-independent-failure-dark.png" sheet dark cc01 overview extensions cached 1
wait_and_capture "$STAGE_DIR/11-extensions-card-cached-light.png" main light cc01 overview "" cached
wait_and_capture "$STAGE_DIR/09-extensions-groups-light.png" sheet light cc01 overview extensions window
wait_and_capture "$STAGE_DIR/12-extensions-card-installed-narrow-dark.png" main dark cc01 overview "" installed 1
wait_and_capture "$STAGE_DIR/13-application-workspace-narrow-light.png" main light cc01 application "" installed 1
wait_and_capture "$STAGE_DIR/14-extensions-other-account-dark.png" main dark local overview "" installed
if [ "$WITH_MENUS" -eq 1 ]; then
  wait_and_capture "$STAGE_DIR/15-workspace-view-menu.png" workspace-menu light cc01 application "" installed
fi

# 16. 0-account Welcome page
wait_and_capture "$STAGE_DIR/16-welcome-empty-light.png" main light "" "" "" "" 0 0 0 "$WELCOME_HOME_DIR"

# 17. Onboarding Guide sheet
wait_and_capture "$STAGE_DIR/17-sheet-guide-light.png" sheet light cc01 overview guide

# 18. Minimum-size 940x600 window
wait_and_capture "$STAGE_DIR/18-main-minsize-940x600-light.png" main light cc01 overview "" "" 1 600 0

# 19/20. Native warning before adding a folder while another terminal is connected.
wait_and_capture "$STAGE_DIR/19-folder-warning-light.png" alert light cc01 overview folderWarning
wait_and_capture "$STAGE_DIR/20-folder-warning-dark.png" alert dark cc01 overview folderWarning

# Keep the audit filenames stable. Capture the actual workspace navigation
# and extension rows, now in the sidebar rather than the title bar.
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
    guard let strip = cg.cropping(to: CGRect(x: 0, y: 0, width: Int(200 * scale), height: Int(410 * scale))),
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
  keep_stderr="$HOME_DIR/keep-open.stderr.log"
  "${app_env[@]}" CCH_BACKGROUND="$keep_background" "$BIN" >/dev/null 2>"$keep_stderr" &
  LAUNCHED_PID="$!"
  sleep 1.4
  if ! kill -0 "$LAUNCHED_PID" 2>/dev/null; then
    echo "ux-live-audit: kept-open process exited during launch" >&2
    if [ -s "$keep_stderr" ]; then
      sed 's/^/  /' "$keep_stderr" >&2
    fi
    exit 1
  fi
  assert_clean_stderr "$keep_stderr" "keep-open"
  if [ "$FOREGROUND" -eq 1 ]; then
    swift -e "import Cocoa; NSRunningApplication(processIdentifier: $LAUNCHED_PID)?.activate(options: [.activateAllWindows])"
  fi
  echo "ux-live-audit: kept open PID=$LAUNCHED_PID HOME=$HOME_DIR"
  KEPT_OPEN_READY=1
fi
