# cchouse

[中文](README.md)

**Run multiple Claude accounts side-by-side on your Mac — each in its own clean, isolated room with its own browser, terminal, and IP.**

Built natively for Apple Silicon Macs (macOS 14+). 100% local — no cloud account, no sign-up, no tracking.

<p align="center">
  <img src="docs/screenshots/overview.png" alt="cchouse overview showing multiple isolated Claude accounts, quotas, exit IP, and shared folders" width="900">
</p>

---

## Install in Seconds

Requires an **Apple Silicon Mac (M1 / M2 / M3 / M4)** running **macOS 14+**.

| Option 1: Download `.dmg` (Easiest) | Option 2: One-Line Command |
| :--- | :--- |
| **[Download latest `.dmg` from Releases →](https://github.com/nana-fox/cchouse/releases/latest)**<br><br>Open the `.dmg` and drag **cchouse** into **Applications**. Signed and Apple-notarized — no "unidentified developer" warning. | Run in Terminal (downloads, verifies SHA-256, installs the app, and optionally enables the `cch` CLI):<br><br>`curl -fsSL https://raw.githubusercontent.com/nana-fox/cchouse/main/install.sh \| bash` |

Quit cchouse with `⌘Q` before replacing the App or running the one-line installer to upgrade.

---

## Why cchouse?

1. **One account, one clean room.** Every account gets its own isolated Linux environment, its own built-in browser, and its own terminal. Switching accounts never mixes cookies, logins, or history.
2. **Zero IP leaks when using a fixed node.** Bind an account to a fixed residential or proxy node and all traffic stays locked inside it. An explicit disconnect, proxy process exit, or node switch tears down flows within one second. A silent upstream stall can take up to about 23 seconds for the health check to cut connectivity. Traffic never falls back to your Mac’s direct connection.
3. **100% local, zero cloud strings attached.** Everything runs on your Mac. Your credentials stay in local files on your disk, and each account can only see the exact project folders you choose to share.

---

## Get Started in 3 Steps

### Step 1 — Prepare the runtime environment (one-time, ~577 MB)
On first launch, **Preparing cchouse** automatically downloads and verifies the Linux + Chromium runtime (~577 MB), then prepares Claude Code over your Mac’s network. All accounts share the runtime image and the host’s read-only cache for Claude Code. Wait for setup to finish before adding an account. If a download is interrupted, retry from the same screen.

### Step 2 — Create your first account
Give your account a name (supports English or Chinese) and choose how it connects:
- **No proxy node yet?** Choose **Use Mac's Network** to try everything right away. You can bind a **Fixed Node** anytime later.
- **Have a proxy link?** Choose **Bind Fixed Node (Safer)** — paste your `socks5://`, `vless://`, `trojan://`, or `ss://` link and let cchouse verify it automatically.

### Step 3 — Sign in to Claude Code in Terminal & start coding
1. Open the **Terminal** tab (or click **Sign in via Terminal** on Overview) and run `claude` — Claude Code starts from the host’s read-only cache and opens the isolated browser for sign-in. If the guest says the host cache is missing, open **Preferences (`⌘,`) → Runtime Environment**, download Claude Code, then retry in the terminal.
2. Add a project folder on the **Overview** tab (`~/projects` → `~/share/projects`) to code directly inside your isolated environment.

<p align="center">
  <img src="docs/screenshots/terminal.png" alt="cchouse built-in terminal running Claude Code inside an isolated account" width="900">
</p>

Want to launch from your own Mac terminal (iTerm2, Ghostty, Warp, Terminal.app)? Install the `cch` command in **Preferences (`⌘,`)**, then run:

```bash
cch use work     # Set your default account
cch claude       # Run Claude Code in the current project folder
```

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

- **Disk usage**: The shared base image is a ~577 MB download (~1.5–2 GB unpacked). Each additional account uses Apple APFS copy-on-write cloning, so it only takes space for files you actually change inside that account. You can check disk usage anytime in **Preferences (`⌘,`)**.
- **Clean uninstall**:
  1. Quit **cchouse** (`⌘Q`).
  2. Drag `/Applications/cchouse.app` (or `~/Applications/cchouse.app`) to the Trash.
  3. To also delete all accounts and runtime data, remove `~/Library/Application Support/cchouse`, `~/.cchouse`, and `~/.local/bin/cch` (or `/usr/local/bin/cch`).
  - Your Mac project folders (`~/projects/...`) are **never deleted or modified** when uninstalling.

---

<details>
<summary><strong>Technical Architecture, Security Boundaries & Building from Source</strong></summary>

### Architecture Overview

| Layer | Technology | Role |
| :--- | :--- | :--- |
| **macOS App** | SwiftUI / AppKit + `Virtualization.framework` | Single-window UI (`Overview \| Browser \| Terminal`), VM lifecycle, VirtioFS folder sharing, clipboard & IME bridge |
| **Zero-Direct Gateway** | Rust `libcch_gateway.a` (in-process C ABI) + `cch-nethelper` | User-space TCP/DNS stack (adapted from Apache-2.0 `cm-netstack`), single `VZFileHandleNetworkDeviceAttachment` NIC, controlled flow teardown |
| **Proxy Engine** | Pinned `Xray-core` (MPL-2.0 subprocess) | VLESS, Trojan, Shadowsocks, and two-hop encrypted chains |
| **Guest OS** | Debian 13 ARM64 + Chromium | Per-account APFS `clonefile` VM; public base image contains zero proprietary binaries |
| **Host CLI** | Swift `cch` | Local Unix-socket client (`cch use`, `cch claude`, `cch ssh-proxy`), symlinks to `/usr/local/bin/cch` or falls back to `~/.local/bin/cch` |

### Security & Isolation Boundaries

- **Local Secret Storage (`0600`)**: Proxy URIs and credentials are written atomically with `0600` permissions to `$CCHOUSE_HOME/secrets/<account-id>.json`. They are never written to `config.json`, logs, `argv`, diagnostic bundles, or guest disks.
- **Fixed Node vs. Local Network (`VZNAT`)**:
  - **Fixed Node** enforces zero direct egress via `libcch_gateway.a`, pins domain `dial_ip` at setup (zero host DNS at runtime), and tears down flows within one second on explicit disconnect, proxy process exit, or node switch. A silent upstream stall can take up to about 23 seconds for the health check to cut connectivity. Traffic never falls back to a direct connection.
  - **Local Network** explicitly uses macOS `VZNAT` and **does not isolate your exit IP** (clearly shown on the Overview Network card; upgradeable to Fixed Node at any time). Accounts using Local Network share the same macOS NAT subnet and can reach each other’s listening services.
- **Writable Shared Folders** let the guest change files on the Mac. Files written by the guest, such as `.git/hooks`, `.envrc`, and `.vscode/tasks.json`, may run on the host when you use Git, load the directory environment, or run IDE tasks there.
- **Live SQLite Databases**: Keep live SQLite databases on the guest's local disk (`~`) rather than a VirtioFS shared mount (`~/share/`) to avoid cross-VM file-locking issues.
- **SSH Access**: The public base image ships with no build-host SSH public keys. Add your own public key to `~/.ssh/authorized_keys` inside the guest before using `cch ssh-proxy`.
- **Data Directory Guard**: `~/Library/Application Support/cchouse/` is guarded by a `layout-version` marker; unmarked non-empty directories or legacy `cchouse-cli` layouts are refused rather than overwritten.

### Building from Source

Requires Apple Silicon **macOS 14+**, **Xcode 15+ / Swift 5.9+**, and **Rust (stable)**.

```bash
# 1. Build the Rust gateway static library and nethelper
cd rust && cargo build --release && cd ..

# 2. Run Swift unit tests
cd app && swift test && cd ..

# 3. Build and sign app/build/cchouse.app
./app/scripts/build-app.sh

# 4. (Optional) Build and export a local guest base image (.tar.zst)
./guest-image/build.sh && ./guest-image/export-release.sh
```

### Release Acceptance

Use `scripts/release.sh` to publish the App. Its default `--dry-run` builds from scratch and validates a local development image for the detected tier. For publication, start from the clean candidate commit and configure `CODESIGN_IDENTITY` and `NOTARY_PROFILE` for team `LTLULSL8A2`. Set `VERSION` to the candidate version and `NOTES` to the finalized release notes file. Use `CCH_ALLOW_ADHOC=1` exclusively for development testing. The installer skips notarization and publisher-team checks in that mode and still verifies the file digest and App signature integrity.

```bash
evidence="$(mktemp -d "${TMPDIR:-/tmp}/cchouse-release-evidence.XXXXXX")"
mkdir -m 700 "$evidence/fresh-install" "$evidence/previous-base-upgrade"
scripts/release.sh "$VERSION" --publish --wait-for-m1 --m1-evidence "$evidence" --notes-file "$NOTES"
```

Publication requires the exact current `origin/main` commit and a successful `ci.yml` push run for that commit. The script classifies the full diff from the most recent public release. Use `--tier heavy` to require the heavy tier. Light releases stamp the requested version before signing and generate `release-smoke.json` from clean install and previous official base checks on the final DMG. Heavy releases require the candidate version in the source plist, final-image L2, and screenshots.

The script prints the notarized DMG path and SHA-256 and polls the evidence directory. The default timeout is 3600 seconds. Set `--evidence-timeout` to change it. For heavy releases, run L2 from the same commit on a second Apple Silicon Mac and place the receipts and screenshots in the release terminal’s private evidence directory.

```bash
CCH_GATE_DMG="$DMG" CCH_GATE_BASE_ARCHIVE="$ARCHIVE" CCH_GATE_NODES="$NODES" \
  CCH_GATE_REPORT_DIR="$evidence" scripts/m1-gate.sh L2
```

Set `ARCHIVE` to the official runtime `.tar.zst` pinned by the candidate App and `NODES` to a private node file. L2 verifies the candidate’s archive pin, unpacks it, and checks the raw image, EFI, and manifest version. L2 writes `m1-result.json` and the scanned `m1-result.md`. In isolated data directories, verify a fresh install from this README and upgrade an existing account from the previous published runtime. Check that the upgraded account boots and preserves Claude Code sign-in. Save screenshots of the passing scenarios in `fresh-install/` and `previous-base-upgrade/`. Publication proceeds automatically when the evidence validates. The acceptance record includes the CI run ID, the L2 report digest, and the screenshot filenames and SHA-256 values. The L2 report is included as a release attachment.

The script saves privacy-checked release notes in the draft and reads back the notes and attachments before publishing. Versions with a suffix become prereleases. A stable version must be at least as high as the current Latest to replace it. On failure it deletes its draft first, then removes its remote and local tags by object ID. Locally accepted files remain available. If connectivity or permissions interrupt cleanup, check the release marker and tag object ID printed by the script. Delete the matching draft before removing tags with the matching object ID. If a response was lost after the release went public, keep the fully verified release.

### License & Third-Party Notices

- `cchouse` is licensed under the **MIT License** — see [LICENSE](LICENSE).
- `rust/cch-gateway/` retains its upstream **Apache License 2.0** — see [rust/cch-gateway/LICENSE](rust/cch-gateway/LICENSE) and [rust/cch-gateway/MODIFICATIONS.md](rust/cch-gateway/MODIFICATIONS.md).
- Full third-party attributions and Debian GPL/LGPL source pointers are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

</details>
