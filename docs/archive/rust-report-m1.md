> [!NOTE]
> **历史归档文档**：本文记录早期里程碑的规划或复盘快照，已被现行代码与 [L1 规格](../ux/README.md) 取代，仅作历史参考。

# M1a · Rust 交付与验证

M1a 的 Rust 静态库、宿主辅助程序和 Linux ARM64 客机程序已构建。61 项工作区测试、两种目标的 Clippy、Swift 链接及 Xray 本地故障注入通过。Debian VM 内的图形、vsock 和双账号联调留在 M1b。

## 构建产物

| 产物 | 路径（相对 `rust/`） | 验证 |
|---|---|---|
| 网关静态库 | `target/release/libcch_gateway.a` | `lipo -archs` 为 arm64。Swift 以 macOS 14 为最低目标链接、调用 ABI 并构造 VZ 网卡附件。 |
| 宿主辅助程序 | `target/release/cch-nethelper` | Mach-O ARM64。Xray 26.11.9 校验 14 组配置，覆盖 7 种协议的单跳与两跳。 |
| 客机守护程序 | `target/linux/aarch64-unknown-linux-musl/release/cch-guestd` | Linux aarch64 静态 ELF。 |
| 客机浏览器助手 | `target/linux/aarch64-unknown-linux-musl/release/cch-open-url` | Linux aarch64 静态 ELF。 |

## 网关

公开 [C 头文件](../../rust/cch-gateway/include/cch_gateway.h) 与 M0 头文件逐字节一致。账户启动时处于暂停状态，只有配置 SOCKS5 并通过探测才开放。确认 `LICENSE` 和 `NOTICE` 与 M0 保留件一致，M1 迁移已追加到 [修改说明](../../rust/cch-gateway/MODIFICATIONS.md)。

本机模拟网卡测得手动暂停、换节点和关机在 1 ms 内完成 RST、代理侧 socket 关闭与回调。健康探测黑洞约 700–704 ms 完成撤流，假代理被 `SIGKILL` 后约 199–205 ms 完成撤流及新连接拒绝。保留了 IPv6、QUIC、LAN 与保留地址拒绝，以及经 SOCKS5 TCP 的 DNS 验证。两端实际 `SO_SNDBUF` 为 1 MiB，`SO_RCVBUF` 为 4 MiB。

Swift Package 可将 `CCH_GATEWAY_LIB_DIR` 指向 `rust/target/release`。Swift 入口和 fd 所有权见 [链接烟测](../../rust/cch-gateway/tests/link-smoke.swift)。

## cch-nethelper

CLI 每次从 stdin 读取一个 JSON 文档，以 stdout 返回单行 JSON。错误退出码非零，错误信息不引用输入中的凭据。生成结果本身含凭据，应从管道交给 Xray；随机本地认证在每次生成时分配，传入已有 `local_auth` 可做确定性重渲染。

| 子命令 | 输入 | 成功输出 |
|---|---|---|
| `render` | `{"listen_port":10880,"exit":{"protocol":"socks5","address":"192.0.2.10","port":1080}}` | Xray 配置。可加 `front` 和 `local_auth`，本地凭据在 `inbounds[0].settings.accounts[0]` 的 `user` / `pass`。 |
| `xray-config` | `{"listen_port":10880,"exit":"socks5://192.0.2.10:1080","front":null,"user":"fixture-user","pass":"fixture-pass"}` | 同一格式，用于现有 Swift 调用。 |
| `validate` | 即将交给 Xray 的原始 JSON | `{"ok":true}`。重复字段、非 loopback 入站、旁路出站、额外监听器和绕过前置的路由均被拒绝。 |
| `probe` | `{"proxy":"127.0.0.1:10880","auth":{"username":"fixture-user","password":"fixture-pass"},"timeout_ms":7000}` | `ip`、`location`、`country`、`city`、`isp`、`latency_ms`。 |

结构化节点支持 `socks5`、`http`、`vless`、`vmess`、`trojan`、`shadowsocks`、`hysteria2`。字段、传输和安全选项见 [节点类型](../../rust/cch-nethelper/src/config.rs)。两跳为 `exit.streamSettings.sockopt.dialerProxy=front`，默认出站为 `blackhole`。Hysteria2 出口需要可转发 UDP 的前置节点，HTTP 前置会被拒绝。 [Xray sockopt](https://xtls.github.io/en/config/transports/sockopt.html)

第一跳接受 IP 字面量。使用域名时提供 `dial_ip`（URI 用 `?dial_ip=…`），域名仍用于 TLS SNI。两跳出去的目标节点域名可由前置处理。此约定避免入口启动靠宿主 DNS。调用方提供已分配的非零 loopback 端口。

探测只用指定的数字 SOCKS5 地址，经代理访问 HTTPS IP 查询端点。DNS 由 SOCKS5 端处理，禁用宿主 DNS、环境代理、重定向和自动重试。假代理测试观察到域名 CONNECT，代理拒绝后测试收到失败。没有使用真实账号节点或实测第三方出口 ISP 数据。 [IP 查询服务字段](https://ipwhois.io/documentation)

## cch-guestd

- **1024** 接收 UTF-8 NDJSON。实现全部六项操作，以及 `gui_ready`、`clipboard_changed`、`oauth_url`。通过 Openbox 的 EWMH 属性定位 Chromium 已映射窗口。UTF-8 剪贴板使用 X11 selection ownership，大数据使用 INCR。粘贴等待应用发起数据请求后恢复旧内容，客机在此期间的新复制优先。Daemon 自己持有的 selection 不回推。
- **1025** 使用 `openpty` 和 `TIOCSWINSZ`，按冻结格式处理 `OPEN/DATA/RESIZE/EXIT/ERROR`。子进程以客机用户运行，空命令使用登录 shell，请求目录不可用时落回用户家目录。PTY 单帧上限与 Swift 端一致，为 4 MiB。
- **1026** 双向透传到 `127.0.0.1:22`，EOF 触发半关闭。三路 listener 均绑定 `VMADDR_CID_ANY`，仅接受宿主 CID。
- **镜像配置** 默认客机用户 `claude`、X11 显示 `:0`。可通过 `CCH_GUEST_USER`、`CCH_DISPLAY`、`XAUTHORITY` 配置。守护程序服务需要 root 执行 `drop_caches`，图形命令和 PTY 均降权运行。安装 `cch-open-url` 到 `/usr/local/bin/`。浏览器助手经 `/run/cch-guestd/open-url.sock` 发起请求，socket 为客机用户所有、权限 `0600`。
- **Claude 状态** 在隔离网络命名空间中运行 `claude auth status --json`。无法隔离或读取时使用 `~/.claude.json` 的 `oauthAccount`。默认被动读取 `~/.claude/cchouse-rate-limits.json`，也可设 `CCH_RATE_CACHE`，支持 statusline 的 `rate_limits.five_hour` 和 `seven_day`。没有缓存或窗口已过期时省略额度字段。 [Claude Code statusline 字段](https://code.claude.com/docs/en/statusline#available-data)

## 复现命令

从仓库的 `rust/` 执行。

```bash
mkdir -p target/cargo target/tmp
export CARGO_HOME="$PWD/target/cargo" TMPDIR="$PWD/target/tmp"
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo fmt --all -- --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
CARGO_PROFILE_RELEASE_STRIP=none \
  RUSTFLAGS="--remap-path-prefix=$HOME=/build --remap-path-prefix=$PWD=/src" \
  cargo build --locked --release -p cch-gateway -p cch-nethelper
lipo -archs target/release/libcch_gateway.a
swiftc -target arm64-apple-macosx14.0 -module-cache-path target/swift-modules \
  -import-objc-header cch-gateway/include/cch_gateway.h cch-gateway/tests/link-smoke.swift \
  target/release/libcch_gateway.a -o target/link-smoke
target/link-smoke
python3 cch-nethelper/tests/xray_smoke.py target/release/cch-nethelper ../.spike-cache/s1/xray
```

Xray 测试使用 M0 已下载的 26.11.9 二进制，可替换为同版本 Xray 的绝对路径。除配置校验外，启动单跳和两跳各转发实流，验证未认证连接拒绝，并在前置停止、出口保留时确认无直出回退。

```bash
export RUSTUP_HOME="$PWD/target/rustup"
rustup toolchain install 1.93.1 --profile minimal --component clippy \
  --target aarch64-unknown-linux-musl --no-self-update
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER=rust-lld
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUSTFLAGS='-C linker-flavor=ld.lld'
cargo +1.93.1 clippy --locked -p cch-guestd --all-targets \
  --target aarch64-unknown-linux-musl --target-dir target/linux -- -D warnings
RUSTFLAGS="--remap-path-prefix=$HOME=/build --remap-path-prefix=$PWD=/src -C linker-flavor=ld.lld" \
  cargo +1.93.1 build --locked --release -p cch-guestd \
  --target aarch64-unknown-linux-musl --target-dir target/linux
file target/linux/aarch64-unknown-linux-musl/release/{cch-guestd,cch-open-url}
for artifact in target/release/{libcch_gateway.a,cch-nethelper} \
  target/linux/aarch64-unknown-linux-musl/release/{cch-guestd,cch-open-url}; do
  if strings -a "$artifact" | grep -F -- "$HOME" >/dev/null; then
    echo "构建机家目录仍在产物中：$(basename "$artifact")" >&2
    exit 1
  fi
done
```

Linux 工具链、依赖和构建产物存放在 `rust/target/`。首次安装交叉工具链时，rustup 还自动更新了宿主 `~/.cargo/bin/rustup`，活跃 Rust 编译器仍为 1.93.1。上方命令已加入 `--no-self-update`。
