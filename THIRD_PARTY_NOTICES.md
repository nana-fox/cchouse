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
- **Integration**: Bundled as a pinned, SHA-256-verified standalone runtime subprocess (`Contents/Resources/bin/xray`) to handle proxy protocols (SOCKS5, HTTP(S), VLESS, VMess, Trojan, Shadowsocks, and two-hop chains). It is not statically linked into the `cchouse` binary.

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
- **Note on Proprietary Software**: The downloadable guest base image contains **only** open-source system and browser packages—no Claude Code binary, proprietary software, or build-host SSH public keys are bundled. Claude Code is downloaded and cached on the Mac host from Anthropic's official distribution during setup or manual update and mounted read-only into guest environments (guest VMs do not silently download Claude Code on first `claude` invocation when the host cache is missing).

---

## 5. Rust Crates Ecosystem

- **Components**: Rust crates used by `rust/cch-gateway`, `rust/cch-nethelper`, and `rust/cch-guestd` (which builds `cch-guestd` and `cch-open-url`), including `smoltcp`, `tokio`, `serde`, `serde_json`, `libc`, and their transitive dependencies.
- **Licenses**: Governed by their respective open-source licenses (predominantly MIT, Apache-2.0, and BSD-style licenses).
- **Lockfile**: Full dependency versions and checksums are recorded in `rust/Cargo.lock`.

---

## 6. Sparkle (`2.10.1`)

- **License**: MIT License (with bundled third-party components under BSD-2-Clause, MIT, and zlib licenses)
- **Upstream Source**: <https://github.com/sparkle-project/Sparkle>
- **Integration**: Embedded as `Contents/Frameworks/Sparkle.framework` (non-sandboxed layout without `XPCServices`) and linked only into the `cchouse` macOS application executable for signed in-app updates.

### Sparkle License

```text
Copyright (c) 2006-2013 Andy Matuschak.
Copyright (c) 2009-2013 Elgato Systems GmbH.
Copyright (c) 2011-2014 Kornel Lesiński.
Copyright (c) 2015-2017 Mayur Pawashe.
Copyright (c) 2014 C.W. Betts.
Copyright (c) 2014 Petroules Corporation.
Copyright (c) 2014 Big Nerd Ranch.
All rights reserved.

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
the Software, and to permit persons to whom the Software is furnished to do so,
subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

### Sparkle External Licenses

#### `bspatch.c` and `bsdiff.c` (from bsdiff 4.3, <http://www.daemonology.net/bsdiff/>)

```text
Copyright 2003-2005 Colin Percival
All rights reserved

Redistribution and use in source and binary forms, with or without
modification, are permitted providing that the following conditions
are met:
1. Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.
2. Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR
IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY
DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT,
STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING
IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.
```

#### `sais.c` and `sais.h` (from sais-lite 2010/08/07, <https://sites.google.com/site/yuta256/sais>)

```text
Copyright (c) 2008-2010 Yuta Mori All Rights Reserved.

Permission is hereby granted, free of charge, to any person
obtaining a copy of this software and associated documentation
files (the "Software"), to deal in the Software without
restriction, including without limitation the rights to use,
copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the
Software is furnished to do so, subject to the following
conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
OTHER DEALINGS IN THE SOFTWARE.
```

#### Portable C implementation of Ed25519 (from <https://github.com/orlp/ed25519>)

```text
Copyright (c) 2015 Orson Peters

This software is provided 'as-is', without any express or implied warranty. In no event will the
authors be held liable for any damages arising from the use of this software.

Permission is granted to anyone to use this software for any purpose, including commercial
applications, and to alter it and redistribute it freely, subject to the following restrictions:

1. The origin of this software must not be misrepresented; you must not claim that you wrote the
   original software. If you use this software in a product, an acknowledgment in the product
   documentation would be appreciated but is not required.

2. Altered source versions must be plainly marked as such, and must not be misrepresented as
   being the original software.

3. This notice may not be removed or altered from any source distribution.
```

#### `SUSignatureVerifier.m`

```text
Copyright (c) 2011 Mark Hamlin.

All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted providing that the following conditions
are met:
1. Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.
2. Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR
IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY
DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT,
STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING
IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.
```
