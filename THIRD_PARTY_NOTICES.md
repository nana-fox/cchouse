# Third-Party Notices

`cchouse` incorporates or orchestrates the following third-party open-source software components. Each component remains subject to its respective license.

---

## 1. `cm-netstack` (from `zoefix/claude-manager`)

- **License**: Apache License, Version 2.0
- **Copyright**: Copyright 2026 Claude Manager contributors
- **Upstream Source**: <https://github.com/zoefix/claude-manager/tree/4e289320a5253d4514d3c65e2b959f4eb2060316/crates/cm-netstack>
- **Location in Repository**: `rust/cch-gateway/`
- **Details**: Adapted and narrowed for single-NIC in-process `VZFileHandleNetworkDeviceAttachment` zero-direct-egress isolation and deterministic flow teardown. The upstream [LICENSE](rust/cch-gateway/LICENSE), [NOTICE](rust/cch-gateway/NOTICE), and detailed [MODIFICATIONS.md](rust/cch-gateway/MODIFICATIONS.md) are preserved alongside the code.

---

## 2. Xray-core

- **License**: Mozilla Public License, Version 2.0 (MPL-2.0)
- **Upstream Source**: <https://github.com/XTLS/Xray-core>
- **Integration**: Bundled as a pinned, SHA-256-verified standalone runtime subprocess (`Contents/Resources/bin/xray`) to handle encrypted proxy protocols (VLESS, Trojan, Shadowsocks, and two-hop chains). It is not statically linked into the `cchouse` binary.

---

## 3. SwiftTerm (and Swift Package Dependencies)

- **Component**: `SwiftTerm`
- **License**: MIT License
- **Upstream Source**: <https://github.com/migueldeicaza/SwiftTerm>
- **Integration**: Provides the native embedded terminal view inside the macOS client.
- **Additional SwiftPM Dependencies**: Exact pinned versions and repositories (including `facebook/zstd` 1.5.7 under the BSD-3-Clause License for streaming `.tar.zst` base image extraction, `swift-argument-parser` under Apache-2.0, and `SwiftTerm` transitive dependencies) are recorded in `app/Package.resolved`.

---

## 4. Debian 13 (Trixie) ARM64 & Chromium

- **Components**: Debian 13 ARM64 Linux base system, Linux kernel, systemd, OpenSSH, Chromium browser, and standard open-source userland utilities.
- **Licenses**: Each package distributed in the guest base image is governed by its respective upstream open-source license (such as GPL-2.0, GPL-3.0, LGPL, BSD, MIT, and Apache-2.0) as documented under `/usr/share/doc/*/copyright` inside the guest image.
- **Corresponding Source (GPL / LGPL)**: Exact package names and pinned versions included in any published base image can be queried inside the guest via `dpkg-query -W` alongside `/usr/share/doc/*/copyright`. Corresponding source packages for all Debian-distributed GPL/LGPL components are archived by exact version on the Debian Snapshot Archive (<https://snapshot.debian.org/>) and via Debian's official source mirrors (`apt-get source <package>`).
- **Note on Proprietary Software**: The downloadable guest base image contains **only** open-source system and browser packages—no Claude Code binary, proprietary software, or build-host SSH public keys are bundled. Claude Code is downloaded from Anthropic's official distribution on the first `claude` invocation inside a guest VM.

---

## 5. Rust Crates Ecosystem

- **Components**: Rust crates used by `rust/cch-gateway` and `rust/cch-nethelper` (including `smoltcp`, `tokio`, `serde`, `serde_json`, `libc`, and their transitive dependencies).
- **Licenses**: Governed by their respective open-source licenses (predominantly MIT, Apache-2.0, and BSD-style licenses).
- **Lockfile**: Full dependency versions and checksums are recorded in `rust/Cargo.lock`.
