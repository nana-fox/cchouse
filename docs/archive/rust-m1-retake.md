> [!NOTE]
> **历史归档文档**：本文记录早期里程碑的规划或复盘快照，已被现行代码与 [L1 规格](../ux/README.md) 取代，仅作历史参考。

# M1 补考 · Rust

## B1 实机结果

使用内置 Xray 26.11.9（676eaf6）。从只读旧环境备份取值，凭据只经 stdin 和进程内存传输。Xray 的 debug / warning 输出从管道读取，只记录匹配到的固定诊断类别。

旧 Mihomo 模板的 Front 和 ThreeNetworks 都要求 `xtls-rprx-vision`，ThreeNetworks 的指纹为 `ios`。逐字段核对了首跳地址、SNI、公钥、short ID、指纹和 flow；旧 Mihomo 经物理出口运行，分别返回与下表两条单跳相同的出口。

| 实验 | 实测结果 |
| --- | --- |
| 原始 Xray 配置走宿主默认首跳路由 | Front 单跳与两跳超时，ThreeNetworks 收到真实证书并拒绝握手 |
| 仅改为旧式 `tcp` / `publicKey` / `vnext.users` | Front 仍超时，ThreeNetworks 仍收到真实证书 |
| 保持 Xray 协议配置，只绑定首跳物理接口 | Front 和 ThreeNetworks 都可用；经 Front 的 Webshare 两跳也可用 |
| 物理接口上去掉 ThreeNetworks 的 Vision flow | REALITY 建连开始，随后流量超时或被重置 |

`route -n get` 证实两个公网首跳原本都经 `utun11`、网关 `198.18.0.1`，而物理默认出口为 `en1`。同一二进制、同一组节点参数、同一时间窗口内，仅改变首跳接口即可消除失败，定位到宿主 Clash Fake-IP TUN 对首跳 TCP 的接管。ThreeNetworks 仍需使用原节点的 Vision flow。Xray 的 `raw` 和 `password` 字段保留。 [Xray 26.11.9 Darwin socket 绑定实现](https://github.com/XTLS/Xray-core/blob/676eaf6/transport/internet/sockopt_darwin.go)

macOS 渲染器仅在公网 IPv4 VLESS Reality 首跳命中 Fake-IP `utun` 路由、且系统默认路由在 `enN` 时设置 `sockopt.interface`。两跳时只绑定 `front` 的加密连接，`exit` 仍强制使用 `dialerProxy: front`，默认出站仍是 blackhole。路由在生成配置时读取，网络切换后重新生成配置才会重新判断。

以下结果使用新 helper 生成的配置，Clash TUN 保持开启。通过独立 HTTPS 查询和 `cch-nethelper probe` 双重确认，公网 IP 已掩码。

| 拓扑 | HTTPS 与 helper 返回的同一出口 |
| --- | --- |
| 宿主基线 | `<host-baseline-ipv4>` |
| Front VLESS Reality 单跳 | `<front-exit-ipv4>` |
| ThreeNetworks VLESS Reality 单跳 | `<alt-front-exit-ipv4>` |
| Front VLESS Reality → Webshare SOCKS5 | `<residential-exit-ipv4>` |
| 两跳阻断 `ipwho.is`，转到 IPinfo | 同一出口 `<residential-exit-ipv4>` |

## nethelper 接口

`probe` 先通过 SOCKS5 域名 CONNECT 完成 HTTPS 出口查询，再通过同一 SOCKS5 检查客机 DNS 的 TCP 路径和应答。保留请求及成功结果格式。`probe-exit` 用相同请求，只做 HTTPS 出口查询。`probe-dns` 用相同请求，只做 TCP DNS 校验，成功输出 `{"ok":true}`，可在 HTTPS 连通后单独调用。

主源为 `https://ipwho.is/`，备用为 `https://ipinfo.io/json`。HTTPS 请求禁用本机解析、环境代理、重定向与自动重试。给备用源及全量探针的 DNS 阶段预留时间，全部耗时受同一个 `timeout_ms` 约束，默认 10 秒。备用源的 `country` 是国家代码，`isp` 为该源返回的 ASN 与运营商。 [IPinfo JSON 接口](https://support.ipinfo.io/hc/en-us/articles/30792479436562-What-Is-the-Difference-Between-Using-the-Authenticated-Free-Plan-and-the-Public-API-With-No-Account)

普通命令失败时退出非零，stderr 输出一行 `{"error_code":"…","message":"…"}`，stdout 为空。

| `error_code` | 证据 |
| --- | --- |
| `upstream_connect_failed` | SOCKS5 或远端 443 连接失败、超时，或者连接被关闭且协议未提供更多原因 |
| `tls_handshake_failed` | 可识别的 TLS 错误，或 Xray 给出的明确 TLS / REALITY 握手诊断 |
| `proxy_auth_failed` | SOCKS5 拒绝认证或没有匹配认证方式，或 Xray 给出的明确上游认证诊断 |
| `exit_lookup_failed` | 出口查询服务的 HTTP 或 JSON 结果无效 |
| `dns_probe_failed` | 经代理访问客机 TCP DNS 失败或收到无效应答 |
| `dns_hijack_fake_ip` | 出口结果或 DNS 应答含网关策略禁止的保留地址 |
| `invalid_config`、`helper_io_failed`、`entropy_failed` | 请求校验、进程 I/O 或随机源错误 |

Xray 的 SOCKS5 入站可能在拨通上游前便返回 CONNECT 成功，随后只关闭流。监督进程可直接使用 Xray 本次探测的类别，或把本次探测的原始日志通过 stdin 交给 `xray-diagnostic`。该命令按固定类别输出 JSON 到 stdout，无确切证据时输出 `{"ok":true}`。实测错误 REALITY 公钥在 SOCKS5 层返回 `upstream_connect_failed`，同次 Xray warning 管道的真实证书事件由 `xray-diagnostic` 识别为 `tls_handshake_failed`。Xray 配置默认 `warning` 且关闭 access log，调用方应持续读取两个输出流并只记录固定类别。

## 保留 IPv4 网段表

`cch_gateway.h` 提供 `cch_gateway_reserved_ipv4_count()` 与 `cch_gateway_reserved_ipv4_ranges()`。Rust 网关、探针 IPv4 判定及 C ABI 都引用 `cch-gateway/src/policy.rs` 的同一静态表。返回指针只读，进程内有效，无需 gateway handle 或释放。每项的 `network` 为数值 IPv4（如 `10.0.0.0` 对应 `0x0A000000`），`prefix` 为 CIDR 长度。Swift 可用 `UnsafeBufferPointer(start: cch_gateway_reserved_ipv4_ranges(), count: cch_gateway_reserved_ipv4_count())` 访问。

## 复验

- `cargo fmt --all -- --check`、`cargo clippy --locked --all-targets -- -D warnings`、`cargo test --locked` 均通过，共 69 个 Rust 测试。
- `cargo build --locked --release -p cch-gateway -p cch-nethelper` 对应 `target/release/libcch_gateway.a` 与 `target/release/cch-nethelper`。本机 macOS 27 / Rust 1.93.1 使用 `CARGO_PROFILE_RELEASE_STRIP=none` 绕过 proc-macro dylib 的 LINKEDIT 对齐问题。 [Rust 编译器问题](https://github.com/rust-lang/rust/issues/157750)
- `python3 cch-nethelper/tests/xray_smoke.py target/release/cch-nethelper ../.spike-cache/s1/xray`。真 Xray `-test` 覆盖 VLESS Reality、Trojan、SS2022、SOCKS5 和 VLESS Reality → SOCKS5。另有本机实际 Xray 流量转发，以及前置失联后禁止绕过的检查。
- `cch-gateway/tests/link-smoke.swift` 使用 release 静态库，通过 Swift 读取 FFI 保留网段及启动、暂停、停止网关。
- 负向实测覆盖关闭端口、错误本地 SOCKS5 认证、错误 REALITY 公钥和两跳中阻断 TCP 53。保留地址检测由 Rust 针对 IPv4、IPv6 和映射 IPv4 的回归测试覆盖。

真实节点验收在 TUN 开启的宿主完成。这里记录 Rust/L1 验证；TUN 关闭、App/VM 集成与 GUI 属于补考总门禁。
