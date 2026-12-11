# cchouse

[Website (cchouse.app)](https://cchouse.app) · [Chinese](README.md)

**Run multiple Claude accounts side-by-side on your Mac — each in its own clean, isolated room with its own browser, terminal, and IP.**

Built natively for Apple Silicon Macs (macOS 14+). 100% local — no cloud account, no sign-up, no tracking.

<p align="center">
  <img src="docs/screenshots/overview.png" alt="cchouse overview with macOS Liquid Glass sidebar, Claude account & quotas, isolated exit IP, and shared project folders" width="900">
</p>

---

## Install in Seconds

Requires an **Apple Silicon Mac (M1 / M2 / M3 / M4)** running **macOS 14+**.

| Option 1: Download `.dmg` (Easiest) | Option 2: One-Line Command |
| :--- | :--- |
| **[Download latest `.dmg` from Releases →](https://github.com/nana-fox/cchouse/releases/latest)**<br><br>Open the `.dmg` and drag **cchouse** into **Applications**. Signed and Apple-notarized — no "unidentified developer" warning. | Run in Terminal (downloads the app, verifies SHA-256, and installs the app and both CLI links in `~/.local/bin`):<br><br>`curl -fsSL https://raw.githubusercontent.com/nana-fox/cchouse/main/install.sh \| bash` |

Quit cchouse with `⌘Q` before replacing the App or running the one-line installer to upgrade.

---

## Why cchouse?

1. **One account, one clean room.** Every account gets its own isolated Linux environment, its own built-in browser, and its own terminal. Switching accounts never mixes cookies, logins, or history.
2. **Zero IP leaks when using a dedicated proxy.** Bind an account to its own residential or proxy link and all traffic stays locked inside it. An explicit disconnect, proxy process exit, or proxy switch tears down flows within one second. A silent upstream stall can take up to about 23 seconds for the health check to cut connectivity. Traffic never falls back to your Mac’s direct connection.
3. **100% local & portable.** Everything runs on your Mac with zero cloud tracking. Export an encrypted backup anytime (proxy credentials are automatically encrypted with it) and restore on another Mac via **+** or `⌘⇧R`.

---

## Get Started in 3 Steps

### Step 1 — Prepare the runtime environment (one-time)
On first launch, **Preparing cchouse** automatically downloads and verifies the locked components while showing a compact 3-slide quick guide (also accessible anytime via **Help → cchouse Guide**), then provisions the system disk offline. Claude Code is prepared in parallel. Each account clones the shared system disk and uses the host’s read-only cache for Claude Code. If a download is interrupted, resume from the same screen.

### Step 2 — Create or restore an account
Click **+ New Account** at the bottom of the sidebar (or **Restore from Backup…** / `⌘⇧R`), name your account (English or Chinese), and pick how it connects:
- **Have a proxy link?** Choose **Dedicated Proxy** (default) — paste a single `socks5://`, `http://`, `vless://`, `trojan://`, or `ss://` proxy link (or common residential `IP:port:user:pass` shorthand for one-click conversion; note that provider `https://` subscription URLs must first be copied as a single proxy link from your proxy client; optional relay hops live under **Advanced: Connect via Relay**) and let cchouse verify connectivity and fixed exit IP. Exporting a backup automatically packs its encrypted proxy credentials too.
- **No proxy yet?** Choose **Local Network** to use this Mac’s connection right away (multiple accounts share the same IP), and bind a proxy anytime later.
- **Need an air-gapped workspace?** Choose **Offline** — no network connectivity until you bind a proxy later.

### Step 3 — Sign in to Claude & start coding
1. Open the **Terminal** tab and run `claude` (starts Claude Code from the host’s read-only cache and opens the isolated browser for OAuth sign-in). If only the built-in browser is signed in so far, Overview automatically shows that browser session state until CLI sign-in completes. If the host cache is missing, open **Preferences (`⌘,`)** and click **Download** in the **Claude Code** row.
2. Add project folders on the **Overview** tab (`~/projects` → `~/share/projects`) to code directly inside your isolated environment. Even when the VM has focus, `⌘1`/`⌘2`/`⌘3` tab switching, `⌘V` paste, and CJK IME work seamlessly.

<p align="center">
  <img src="docs/screenshots/terminal.png" alt="cchouse built-in terminal running Claude Code inside an isolated account" width="900">
</p>

### Run Claude Code from your Mac terminal

Install the CLI in **Preferences (`⌘,`)** to link `cch` and `cch-claude` in `/usr/local/bin` or `~/.local/bin`. From a shared project folder, run any of the following.

```bash
cch use work                                  # Set your default account
cch claude                                    # Start an interactive session
cch claude -p "Summarize this project"          # Run a single prompt
git diff | cch-claude -p "Review these changes" # Read from a pipe
cch -T claude -p "Summarize this project" --output-format json
```

Use pipe mode with `--output-format json` or `stream-json` to keep stdout and stderr separate and avoid PTY line endings (`\r\n`) and escape sequences. Use `cch -t` or `cch -T` to force terminal or pipe mode, or set `CCH_TTY=0` (pipe) or `CCH_TTY=1` (terminal) for either command. Non-interactive sessions require a shared working directory and exit with code `3` if it is unshared.

In Ghostty, iTerm2, WezTerm, or kitty, press `Ctrl-V` in an interactive `cch claude` or `cch-claude` session to paste a screenshot or image from the Mac clipboard. cchouse names the target account and asks for confirmation, with an option to approve future pastes for that session. Images are sent as PNG up to 3 MiB, subject to the account’s clipboard sync setting.

### CLI commands

| Command | Purpose |
|---|---|
| `cch help` / `cch --help` | Show usage |
| `cch list` / `cch ls` | List accounts and their status |
| `cch start <account>` / `cch stop <account>` | Start or shut down an account |
| `cch <account> [-- command args…]` / `cch attach <account> [-- command args…]` | Open the account terminal or run a command. Use `attach` if its name matches a subcommand |
| `cch use [<account>]` | Show or set the default account |
| `cch claude [args…]` / `cch-claude [args…]` | Run Claude Code in the selected account |
| `cch ssh-proxy <account>` | Provide the byte stream for SSH `ProxyCommand` |
| `cch plugin ls` | List installed extensions and their status |
| `cch plugin on <extension> [-a <account>]` / `cch plugin off <extension> [-a <account>]` | Start or stop an extension |
| `cch plugin use <extension> [-a <account>] [--force]` / `cch plugin unuse` | Connect host Claude Code to an extension or restore its settings |
| `cch plugin add <archive.tar.gz>` / `cch plugin rm <extension>` | Install a local extension package or remove an extension |

`cch p` is shorthand for `cch plugin`.

### Connect a host AI client

Set the custom Claude executable in Orca, Paseo, or T3 Code to `~/.local/bin/cch-claude` or `/usr/local/bin/cch-claude`. Set `CCH_ACCOUNT=<account-id>` per workspace or agent to run multiple isolated accounts concurrently. The host CLI consumes the override for that invocation and leaves the global default and guest environment unchanged.

```bash
CCH_ACCOUNT=work ~/.local/bin/cch-claude --version
```

When the app or target guest is stopped, `cch-claude --version` reads the verified local Claude Code cache without starting either. A missing or invalid cache returns exit code `125`.

Enable **Mac Same-Path** in the account’s Project Folders card to use matching `/Users/<user>/…` or `/Volumes/…` absolute paths inside the guest. For external Git worktrees in Orca, Paseo, or T3 Code, share both the worktree and the main repository with the selected account. Shares must be disjoint, and a single parent share can cover both locations.

### Desktop apps and extensions

Download the official Claude Desktop package from **Manage Extensions…** and choose **Open** from the account’s Overview. Once the app is installed in that account, the **Apps** tab appears and is available via `⌘4`. The app runs inside the selected account environment.

Open **Manage Extensions…** to install or update an official service extension, then turn on its switch in a Dedicated Proxy account’s Overview. For compatible extensions, select **Connect Claude Code on this Mac**. While the extension is running, you can copy its local address and token from the **···** menu for manual setup.
See the [user guide](docs/plugins-user-guide.md) and [developer guide](docs/plugins-dev-guide.md) (both in Chinese).

---

## How cchouse Compares

| | **cchouse** | Browser Profiles + System Proxy | Docker Containers | Cloud VMs |
| :--- | :---: | :---: | :---: | :---: |
| True per-account isolation (browser + CLI) | **Yes** | Partial (CLI shares host) | No built-in browser | Yes |
| Automatic kill-switch on proxy failure | **Yes** | No (easy to leak IP) | Manual setup | Manual setup |
| Ready in <5 min with native Mac UI | **Yes** | Manual | High setup effort | Slow & monthly fee |
| 100% local & free (no cloud subscription) | **Yes** | Yes | Yes | No |

---

## Disk Usage & Clean Uninstall

- **Disk usage**: Setup shows the combined download size. Preferences show the disk and cache usage. Each additional account uses Apple APFS copy-on-write cloning, so it only takes space for files you actually change inside that account. You can check disk usage anytime in **Preferences (`⌘,`)**.
- **Clean uninstall**:
  1. Quit **cchouse** (`⌘Q`).
  2. Drag `/Applications/cchouse.app` (or `~/Applications/cchouse.app`) to the Trash.
  3. To also delete all accounts and runtime data, remove `~/Library/Application Support/cchouse` and `~/.cchouse`. If you installed the CLI, remove the `cch` and `cch-claude` links that cchouse installed in `~/.local/bin` or `/usr/local/bin`.
  - Your Mac project folders (`~/projects/...`) are **never deleted or modified** when uninstalling.

---

<details>
<summary><strong>Technical Architecture, Security Boundaries & Building from Source</strong></summary>

### Architecture Overview

| Layer | Technology | Role |
| :--- | :--- | :--- |
| **macOS App** | SwiftUI / AppKit + `Virtualization.framework` | macOS native Liquid Glass single-window UI (`Overview \| Browser \| Terminal \| Apps when installed`), VM lifecycle, VirtioFS folder sharing, clipboard & IME bridge |
| **Zero-Direct Gateway** | Rust `libcch_gateway.a` (in-process C ABI) + `cch-nethelper` | User-space TCP/DNS stack (adapted from Apache-2.0 `cm-netstack`), single `VZFileHandleNetworkDeviceAttachment` NIC, controlled flow teardown |
| **Proxy Engine** | Pinned `Xray-core` (MPL-2.0 subprocess) | SOCKS5, HTTP, VLESS, Trojan, Shadowsocks, and two-hop encrypted chains |
| **Guest OS** | Debian 13 ARM64 + Chromium | Per-account APFS `clonefile` VM; public base image contains zero proprietary binaries |
| **Host CLI** | Swift `cch` / `cch-claude` | Local Unix-socket client (`cch use`, `cch claude`, `cch ssh-proxy`). Both command names link to the same executable. |

### Security & Isolation Boundaries

- **Local Secret Storage (`0600`)**: Proxy URIs and credentials are written atomically with `0600` permissions to `$CCHOUSE_HOME/secrets/<account-id>.json`. They are never written to `config.json`, logs, `argv`, diagnostic bundles, or guest disks.
- **Dedicated Proxy and Local Network (`VZNAT`)**:
  - **Dedicated Proxy** enforces zero direct egress via `libcch_gateway.a` and pins domain `dial_ip` at setup (zero host DNS at runtime). Guest DNS and health checks use the bound node, with standard DNS over TCP 443 available when TCP 53 is blocked. Explicit disconnect, proxy process exit, or node switch tears down flows within one second. While traffic is awaiting a response, the gateway detects silent loss within 20 seconds and tears down flows within one second of confirmation.
  - **Local Network** explicitly uses macOS `VZNAT` and **does not isolate your exit IP** (clearly shown on the Overview Network card; upgradeable to Dedicated Proxy at any time). Accounts using Local Network share the same macOS NAT subnet and can reach each other’s listening services.
- **Writable Shared Folders** let the guest change files on the Mac. Files written by the guest, such as `.git/hooks`, `.envrc`, and `.vscode/tasks.json`, may run on the host when you use Git, load the directory environment, or run IDE tasks there.
- **External terminal escapes**. TTY sessions strip guest-emitted `OSC 52`, kitty clipboard sequences (`OSC 5522` / `?5522`), `OSC 1337`, and `DCS` passthrough sequences. Non-TTY pipe mode forwards stdout and stderr bytes untouched.
- **Live SQLite Databases**: Keep live SQLite databases on the guest's local disk (`~`) rather than a VirtioFS shared mount (`~/share/`) to avoid cross-VM file-locking issues.
- **SSH Access**: The public base image ships with no build-host SSH public keys. Add your own public key to `~/.ssh/authorized_keys` inside the guest before using `cch ssh-proxy`.
- **Data Directory Guard**: `~/Library/Application Support/cchouse/` uses `layout-version=3`. Layout 1, layout 2, unmarked non-empty directories and legacy `cchouse-cli` data are refused and preserved.

### Building from Source

Requires Apple Silicon **macOS 14+**, **Xcode 15+ / Swift 5.9+**, and **Rust (stable)**.

```bash
bash scripts/ci-native.sh test
bash app/scripts/build-app.sh
```

### Release Acceptance

For maintainers, see the [release runbook](docs/releases/README.md).

### License & Third-Party Notices

- `cchouse` is licensed under the **MIT License** — see [LICENSE](LICENSE).
- `rust/cch-gateway/` retains its upstream **Apache License 2.0** — see [rust/cch-gateway/LICENSE](rust/cch-gateway/LICENSE) and [rust/cch-gateway/MODIFICATIONS.md](rust/cch-gateway/MODIFICATIONS.md).
- Full third-party attributions and Debian GPL/LGPL source pointers are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

</details>
