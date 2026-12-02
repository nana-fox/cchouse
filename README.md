# cchouse

[简体中文](README.zh-CN.md)

**Native Apple Silicon macOS client for isolated multi-account Claude workspaces.**

Run multiple Claude accounts side-by-side on macOS 14+ with per-account Linux VMs, an embedded browser and terminal, and a zero-direct-egress Rust gateway—completely local, with no cloud account, no forced login, and no telemetry.

---

## Why cchouse?

- **100% Local & Native**: Built with SwiftUI/AppKit and Apple `Virtualization.framework` for Apple Silicon (macOS 14+). Zero cloud backend, zero telemetry, zero forced login.
- **One Account, One Isolated VM**: Each account runs its own lightweight Debian 13 ARM64 VM with instant APFS `clonefile` provisioning and one-click environment reset.
- **Zero-Direct-Egress Rust Gateway**: In Fixed Node mode, the guest VM has a single `VZFileHandleNetworkDeviceAttachment` NIC wired directly into the in-process `libcch_gateway.a` user-space stack (plus bundled Xray-core for VLESS/Trojan/SS and two-hop chains). If the upstream node drops or changes, active flows are torn down in **≤1 second**—never falling back to your Mac's direct connection.
- **Three Explicit Network Modes**:
  - **Fixed Node (Recommended)**: Strict zero-direct-egress isolation with domain `dial_ip` pinning (zero host DNS at runtime) and 3-step exit/DNS verification.
  - **Offline**: Create an isolated environment with no internet access; configure a fixed node later whenever you are ready.
  - **Local Network (Unisolated IP)**: Explicitly uses Apple `VZNATNetworkDeviceAttachment` to isolate files and environment while sharing your Mac's network—upgradeable to a Fixed Node at any time.
- **Seamless Host CLI (`cch`)**: Switch default accounts with `cch use <account>` and run `cch claude` directly from your Mac terminal inside authorized project folders.
- **Side-by-Side Folder Sharing (`~/share/`)**: Map specific Mac directories to `~/share/<alias>` inside the guest with explicit per-folder authorization, one-click path copy, and instant undo.

---

## Quick Start (`v0.1.0-beta`)

### 1. Install `cchouse.app`

Download the latest `.dmg` from [GitHub Releases](../../releases) and drag `cchouse.app` into `/Applications`.

> **Unsigned Beta Note (`v0.1.0-beta`)**: The beta release is ad-hoc signed and not yet Apple-notarized. Before launching for the first time, clear the macOS quarantine attribute:
>
> ```bash
> xattr -cr /Applications/cchouse.app
> ```

### 2. Get the Guest Base Image

On first launch, open **Preferences (`⌘,`)** or follow the onboarding prompt to **download the official Debian 13 ARM64 base image** (or import a local `.tar.zst` archive created by running `guest-image/build.sh` followed by `guest-image/export-release.sh`).

- The public base image contains **no proprietary software and no Claude Code binary**—only open-source Debian 13 ARM64 and Chromium packages.
- Claude Code is downloaded and installed automatically from Anthropic's official distribution **the first time you run `claude` inside an account VM** (not in the background on boot).

### 3. Install the `cch` CLI

Open **Preferences (`⌘,`)** inside `cchouse.app` and click **Install `cch` CLI** (avoids macOS `/usr/bin/cc`). It symlinks `/usr/local/bin/cch` when writable, and otherwise falls back automatically to `~/.local/bin/cch` with a `PATH` reminder.

Once installed:

```bash
# Set your default account
cch use work

# Launch Claude Code inside the current project folder (prompts for folder access once)
cch claude

# Or open an interactive shell in a specific account VM (e.g., sandbox)
cch sandbox
```

> **SSH Access Note**: The public base image contains **no pre-installed SSH public keys** from the build host. Before using `cch ssh-proxy`, add your own SSH public key to `~/.ssh/authorized_keys` inside the guest VM (via the built-in Terminal tab or `cch <account>`).

---

## Security & Isolation Boundaries

`cchouse` is designed to be transparent about what it isolates and what it does not:

- **Local Secret Storage (`0600`)**: Proxy URIs and credentials are written atomically with `0600` permissions to `$CCHOUSE_HOME/secrets/<account-id>.json`. They are never stored in `config.json`, application logs, command-line `argv`, or inside the guest VM.
- **Fixed Node vs. Local Network (VZNAT)**:
  - **Fixed Node** enforces zero direct egress via `libcch_gateway.a` and tears down connections within ≤1 second on disconnect.
  - **Local Network** intentionally uses macOS `VZNAT` and **does not isolate your exit IP**—it is clearly marked with an amber indicator and banner, and can be upgraded to a Fixed Node at any time.
- **Live SQLite Databases**: VirtioFS (`~/share/`) is ideal for source code and project files, but live SQLite databases should stay on the guest's local disk (`~`) rather than a shared host mount to avoid cross-VM file-locking corruption.
- **Data Directory Guard**: Default state lives in `~/Library/Application Support/cchouse/` with a `layout-version` marker. If `cchouse` detects an unmarked non-empty directory or a legacy `cchouse-cli` layout, it refuses to start rather than overwriting existing data.

---

## Architecture Overview

| Layer | Technology | Role |
| :--- | :--- | :--- |
| **macOS App** | SwiftUI / AppKit + `Virtualization.framework` | Single-window UI (`Overview \| Browser \| Terminal`), VM lifecycle, VirtioFS sharing, clipboard & IME bridge |
| **Gateway** | Rust `libcch_gateway.a` (in-process C ABI) + `cch-nethelper` | User-space TCP/DNS stack (adapted from Apache-2.0 `cm-netstack`), zero-direct-egress policy, ≤1s teardown |
| **Proxy Engine** | Pinned `Xray-core` (MPL-2.0 subprocess) | VLESS, Trojan, Shadowsocks, and two-hop encrypted chains |
| **Guest OS** | Debian 13 ARM64 + Chromium | Per-account APFS-cloned VM running Claude web & Claude Code CLI |
| **Host CLI** | Swift `cch` | Local Unix-socket control client (`cch use`, `cch claude`, `cch ssh-proxy`) |

---

## Building from Source

Requires an Apple Silicon Mac running **macOS 14+**, **Xcode 15+ / Swift 5.9+**, and **Rust (stable)**.

```bash
# 1. Build the Rust gateway static library and nethelper
cd rust && cargo build --release && cd ..

# 2. Run Swift tests
cd app && swift test && cd ..

# 3. Build and ad-hoc sign app/build/cchouse.app
./app/scripts/build-app.sh
```

---

## License

- `cchouse` is licensed under the **MIT License** — see [LICENSE](LICENSE).
- `rust/cch-gateway/` retains its upstream **Apache License 2.0** — see [rust/cch-gateway/LICENSE](rust/cch-gateway/LICENSE) and [rust/cch-gateway/MODIFICATIONS.md](rust/cch-gateway/MODIFICATIONS.md).
- Full third-party attributions are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
