> [!NOTE]
> **历史归档文档**：本文记录早期里程碑的规划或复盘快照，已被现行代码与 [L1 规格](../ux/README.md) 取代，仅作历史参考。

# M1 · Claude 侧交付（app / cli / guest-image）

`app/`、`cli/`、`guest-image/` 已全部写完，`rust/` 与 `docs/contracts/` 未改动，未提交 Git。cchouse.app 与 cch 编译、ad-hoc 签名和测试全部通过，并分别用 `spikes/s1-gateway` 与 `rust/cch-gateway` 两套网关库测过。同时与 Rust 侧真实产物 `cch-nethelper`、`cch-guestd` 做了对接验证。黄金镜像结果见第 4 节。

## 1. 验证结果

| 项目 | 命令 | 结果 |
|---|---|---|
| app 编译 | `cd app && swift build` | 0 error 0 warning |
| app 测试（spike 网关库） | `swift test` | 38 项通过，1 项按设计跳过：nethelper 对接测试需要设置 `CCH_NETHELPER` |
| app 测试（Rust 正式网关库 + nethelper） | `CCH_GATEWAY_LIB_DIR=../rust/target/release CCH_NETHELPER=$PWD/../rust/target/release/cch-nethelper swift test` | 38 项全过 |
| 打包签名 | `app/scripts/build-app.sh` | `build/cchouse.app`：release arm64，内含 `Resources/bin/cch`；`codesign --verify --strict` 通过，带 `com.apple.security.virtualization` |
| cli 编译、测试、签名 | `cd cli && swift build && swift test` | 7 项通过，含假 control.sock 端到端升级为 PTY 帧；`codesign -v` 通过 |
| 实机冒烟 | 用临时 `CCHOUSE_HOME` 启动 .app | `run/control.sock` 为 0600；`cch list`、`cch start` 端到端打通，错误信息正常透出；第二实例自动退出；退出 App 后删除 socket；界面截图与设计稿一致 |

切换到 Rust 正式网关：`CCH_GATEWAY_LIB_DIR=../rust/target/release scripts/build-app.sh`。两份 `cch_gateway.h` 逐字节一致，脚本会检查。

## 2. app/（cchouse.app）

结构：`CCHCore`（纯逻辑，可测，cli 复用）→ `CCHGatewayC`/`CCHGateway`（C ABI 封装）→ `CCHouseKit`（VZ、UI、服务）→ `cchouse` 可执行入口。

- **网络隔离**
  - 唯一网卡为 `VZFileHandleNetworkDeviceAttachment(cch_gateway_socketpair)`。`VMFactory.assertIsolation` 在每次启动前断言：网卡恰好一块且为 FileHandle 类型，无 NAT、无 SPICE 剪贴板口。
  - 网关以暂停状态启动：探测出口通过后才 `set_proxy`。出口 IP 与记录不同则暂停并等用户点「重试」确认。断线按 `min(2^n,30)` 秒退避重连。
  - 关机顺序为先停 VM 再停网关（网关持有客机 fd）。
- **上游**
  - 纯数字 IPv4 的 SOCKS5 直接交给网关；其余（域名、VLESS/VMess/Trojan/SS、两跳）走 Xray 子进程。Xray 配置只由内置 `cch-nethelper xray-config` 生成（Swift 侧无兜底生成器，见 §8）；Hysteria2 在向导中暂禁。
  - Xray 子进程：配置经 stdin 传入（不落盘），入站仅 loopback，带一次性随机账号；默认出站为 blackhole；禁止 freedom/direct/dns 出站；两跳用 `dialerProxy`。
  - 有 `cch-nethelper` 时由它生成配置，Swift 侧再校验一遍。
- **出口探测**：自写 SOCKS5 客户端（ATYP=domain，DNS 在远端解析），只连数字代理地址，主用 `ip-api.com`，备用 `ipinfo.io`。
- **存储**
  - 目录布局按 storage-layout.md：目录 0700，`config.json` 0600 且原子写入。
  - 新建账号：`clonefile` 复制 disk 与 efi，随机 MAC，`VZGenericMachineIdentifier` 持久化到 `machine_id_b64`。契约示例里缺这个字段的配置也能加载，首次开机时补齐。
  - 节点密钥存本地文件 `$CCHOUSE_HOME/secrets/<id>.json`（目录 0700、文件 0600、原子写），不进客机、不进 Git；已不使用钥匙串（见 §6）。
  - 数据目录根下有 `layout-version`（内容 `1`），启动时校验；遇到旧 cchouse-cli 布局或无标记的非空目录直接拒绝启动（见 §8）。
  - 磁盘模式为 `.cached` + `.fsync`。
- **界面**（对照 design-demo.html，强制浅色外观）
  - 左栏：三态圆点与副标题，无休眠状态。顶部为分段 Tab（概览｜浏览器｜终端）、开关、`…` 菜单。菜单 5 项（复制终端命令、复制 SSH 命令、重启（仅运行中）、重置环境…、删除账号…），与设计稿一致。
  - 关机时若有活动终端，会先二次确认。
  - 概览三卡：Claude 账号（额度条；guestd 返回 Unix 时间时显示为「2 小时 5 分后重置」）、固定节点（检测、更换）、项目文件夹（添加、移除后可撤销的 toast；选家目录、`~/.ssh` 等敏感目录或其上级时警示）。
  - 浏览器页
    - 画面：`VZVirtualMachineView` 2x，窗口尺寸变化时实时重配分辨率。
    - 快捷键：⌘C/V/L/T/W/R 进客机；⌘⇧I 呼出原生输入法条；⌘Q/,/H/M 留在宿主。
    - 剪贴板：仅当前台、key 窗口、选中账号、浏览器页可见时同步，宿主→客机按 JSON 编码后的整行 ≤ 1 MiB 限流，有开关。
    - 收到 `oauth_url` 自动切到浏览器页，登录成功后切回终端。
  - 终端页：SwiftTerm 经 vsock 1025 PTY，提供目录选择与外部会话计数。OSC52 只允许单向写入宿主剪贴板。
  - 断线横幅三页统一。菜单栏常驻图标：关窗不退出，不提供直连旁路。新增 / 更换节点表单做三步检测。
- **control.sock**：0600，`getpeereid` 校验同 uid，单实例保护。`attach` 把宿主 cwd 映射到共享目录；未共享的目录弹「允许访问文件夹？」；家目录或敏感目录不弹窗，直接落在客机 home。`ssh_proxy` 直通 1026。

## 3. cli/（cch）

`cch <账号> [-- cmd…]`、`cch list`、`cch start|stop <账号>`、`cch ssh-proxy <账号>`、`cch attach <账号>`（账号名与子命令重名时用）。

- **socket 查找顺序**：`CCHOUSE_HOME` → `~/Library/Application Support/cchouse/run/control.sock` → `~/.cchouse/run`。
- **自动拉起**：App 未运行时自动启动 `com.cchouse.app`（`list` 例外）。
- **attach**：raw TTY，退出或收到信号时恢复终端；SIGWINCH 转 RESIZE；stdin 转 DATA；以 EXIT 帧的退出码退出。
- **ssh-proxy**：裸字节双向直通，ssh 关闭时半关。
- **安装**：`cli/scripts/install.sh` 把 `/usr/local/bin/cch` 软链到 .app 内的副本。

## 4. guest-image/

见 [guest-image/README.md](../../guest-image/README.md)。

- **`build.sh`**
  - 下载 Debian 13 generic arm64 并校验 SHA512，用 cloud-init NoCloud 配置。
  - 构建 VM（`tool/` 下的 `cchimg provision`，单独签名）带临时 NAT 网卡，只用于 apt 和 Claude Code 官方安装器。
  - 收尾时写入静态 `10.98.0.2/24`（网关与 DNS 均为 `10.98.0.1`，`dhcp6: false`，IPv6 关闭），禁用 cloud-init，删除 SSH host key，清空 machine-id。
  - 导出 `base/debian13-arm64.{raw,efi}` 与 `manifest.json`，后者含 SHA256 与 Claude Code 版本。
- **镜像内容**：X11、Openbox、Chromium，`altwin:ctrl_win`，分辨率跟随；`cch-guestd.service`；`BROWSER=/usr/local/bin/cch-open-url`；VirtioFS `cchshare` 挂到 `/mnt/share`；`cch-statusline` 把额度缓存给 guestd；sshd 只监听 127.0.0.1。
- **`tests/soak-disk.sh`**：多 VM 并发，克隆盘磁盘模式与 App 相同，不挂网卡。经 guestd 1025 PTY 做 fsync 写入，中途强制断电，重启后用 SHA256 账本校验数据，并检查内核日志中的 ext4/I/O 错误。

**本机构建结果**（2026-12-01，Mac mini）

- **镜像**：`build.sh --out /tmp/claude-1001/cch-smoke/base` 成功，provision 约 1.5 分钟（不含下载）。manifest 版本 `13.20261201.1150`，Claude Code `2.1.333`，disk sha256 `a0306a57…`。
- **压测**：`soak-disk.sh -n 2 -r 2 -w 60 -k 25` PASS。4 次强制断电后账本里的文件全部完好（2303/2614/4562/4849 个），无 ext4/I/O 错误。
- **App 端到端**（临时 `CCHOUSE_HOME`，节点为本机 SOCKS5 中继 `127.0.0.1:18080`）
  - 新建账号向导：三步检测通过，`smoketest` 创建并开机，界面显示「已就绪」后可打开浏览器页（客机 Chromium 正常显示）。
  - 在未共享目录执行 `cch smoketest -- …`：弹出「允许访问文件夹？」，点允许后进入客机。
  - 结果
    - `pwd=/mnt/share/demo-proj`，客机写的文件出现在宿主。
    - `enp0s1 10.98.0.2/24`，默认路由 `10.98.0.1`，无 IPv6。
    - DNS 为 `10.98.0.1`，经网关走上游。
    - `BROWSER=/usr/local/bin/cch-open-url`，`claude 2.1.333`，`cch-guestd` active。
    - 退出码 7 原样透传。
  - 出口：直连数字 IP 的 HTTP 返回 200，中继上看到对应 CONNECT。

## 5. 假设与未验证项

1. **cch-nethelper**：唯一的节点配置与出口检测权威。Swift 调用 `xray-config`（stdin `{exit,front,listen_port,user,pass}`）与 `probe`；Swift 只复核硬约束（仅回环入站、无 freedom/direct/dns 出站、默认 blackhole）并把日志级别换成 `warning`。
2. **hysteria2**：未经真机验证，本版本在向导中禁用（链接可解析，但「检测节点」不可用并提示留待后续版本）。
3. **真实节点与 Claude 登录**：未用真实节点做端到端测试（本机没有可用于测试的节点凭据，也不应使用）。OAuth 自动切页、额度显示依赖 guestd 的真实事件，接口已按契约对齐。
4. **SSH**：镜像只授权构建时宿主的公钥，后续新增密钥需进客机自行添加。
5. **Liquid Glass**：使用系统原生分段控件；macOS 26 及以上系统会自动呈现 Liquid Glass，macOS 14/15 上为普通分段样式。
6. **节点密钥与数据目录**（原钥匙串描述已过时，钥匙串实现已于 M1b 删除）
   - 节点密钥为 `$CCHOUSE_HOME/secrets/<id>.json` 明文 JSON，保护仅依赖目录 0700 / 文件 0600 与本机账户隔离；不同 `CCHOUSE_HOME` 互不共享。
   - 数据目录守卫：首次在缺失或空目录初始化时写入 `layout-version`（`1`，0600）；含 `front.env`、`*/instance.env`（旧 cchouse-cli）、无标记的非空目录、或未知版本号时拒绝启动并弹中文说明，不读写其中任何文件。显式 `CCHOUSE_HOME` 同样校验；`guest-image/build.sh` 写 `base/` 前执行同一规则。
   - ad-hoc 签名不影响本地文件存储；Developer ID 公证留 M2。
7. **E2E 用的是本机中继而不是真实节点**
   - 本机有 TUN（fake-ip），中继发往 8.8.8.8 的 DNS 被它劫持，域名解析成了 `198.18.x`，而网关策略按设计拒绝这个网段（`rust/cch-gateway/src/policy.rs`）。所以这台机器上客机 `curl 域名` 失败，数字 IP 正常。
   - 真实远端节点上 DNS 在远端解析，不会遇到这个问题，但尚未实测。

## 6. M1b 安全修复（2026-12-01，按 M1B-REVIEW.md 三档 SecretStore 方案）

**验证**：`app/ swift build` 0 警告；`swift test` 84 项全过（CCHCore 78 / CCHGateway 2 / CCHouseKit 4；去掉钥匙串后重跑，连跑 3 次稳定，nethelper 互操作测试默认用 `../rust/target/release`，缺失即失败）；`cli/ swift test` 9 项全过；`guest-image/tests/test-write-manifest.sh` 28 项全过；`scripts/build-app.sh` 成功（bin/ 含 cch、cch-nethelper、xray v26.11.9，签名与虚拟化 entitlement 校验通过）；负向：缺 libcch_gateway.a → Package.swift 直接 fatalError，Xray 压缩包哈希不符 → 构建中止；冒烟：启动选用「本地文件（仅本人可读）」存储，release 二进制无 SecItem 符号，SIGTERM 后正常退出（0）。

| 项 | 修法 | 回归测试 |
|---|---|---|
| P0 build.sh 注入 | CLAUDE_VER 经 argv 交固定脚本 `scripts/write-manifest.py`（正则白名单 + json.dump，原子 0600）；`serial-getty@hvc0` mask | test-write-manifest.sh |
| P1 VirtioFS TOCTOU | `FolderPolicy.inspect/revalidate/verify`：realpath + st_dev/st_ino，在确认框、保存、开机、热挂载各查一次；不符拒挂并标「需重新授权」 | FolderTOCTOUTests（符号链接替换、目录重建、中间目录换链、旧配置无身份） |
| P1 GuestChannel | 每连接独立 `SerialFDWriter`（独立队列 + generation）；断开先 cancelAndDrain 再 close | SerialFDWriterTests（含 fd 复用场景） |
| P1 AccountRuntime | `NetGate`：进入 stopping 立即 close（换代），setProxy 只在 `gate.arm(gen)` 锁内执行 | NetGateTests |
| P1 Xray 日志 | stdout/stderr 走 Pipe → `RedactingLogSink`（字面量 + 形状规则 + URI 查询参数，0600，1 MiB 上限） | LogRedactionTests、XrayLogRedactionTests（假 xray 回显整份配置） |
| P1 ProxyProbe | 删除明文 HTTP；出口 IP 只认 `cch-nethelper probe`（HTTPS）；网关同路径 DNS 校验（M1 补考起由 nethelper 执行，Swift 侧副本已删，见 §8），fake-ip 明确提示 | ProbeTests（假 nethelper、假 SOCKS DNS 198.18.x 判劫持） |
| P1 Keychain | 按 storage-layout.md 签认的契约：只留 `SecretStore` 协议 + `FileSecretStore`（运行时默认，`$CCHOUSE_HOME/secrets/<id>.json`，目录 0700、文件 0600、原子写）+ `MemorySecretStore`（XCTest，或仅 Debug 构建下 `CCH_SECRET_STORE=memory`；Release 忽略所有 `CCH_*`）；登录钥匙串实现与 Team ID 分支已删除 | SecretStorePolicyTests、SecretStoreTests、HostSecretStoreTests（含源码中无 SecItem 调用的断言） |
| M1b 构建 | 默认链接 `../rust/target/release`，头文件不一致即失败；打包 nethelper + 固定哈希 Xray（缓存 `app/.cache/`） | 负向构建验证 |
| M1b 交互 | 文件夹授权改独立浮窗队列，60 s 未答自动拒绝，`cch` 2 s 后提示去窗口确认；就绪 ping 即放行、回退 30 s；登录状态 3 s 重试；SIGTERM→NSApp.terminate；`cch` 自动启动 `open --env CCHOUSE_HOME` | CommandTests 新增 2 项 |

**需注意**
- 节点密钥以明文 JSON 存于数据目录，安全性仅依赖 0600 权限与本机账户隔离（契约已接受；Developer ID 到位后可再扩展 Data Protection Keychain）。
- `shared_folders[]` 新增 `host_dev`/`host_ino`/`sensitive_ack`（后者仅为 true 时写出），已由 docs/contracts/storage-layout.md 签认。
- M1b 前保存的文件夹没有身份信息，升级后显示「需重新授权」，需重新添加一次。

## 7. Codex 二轮 4 项 P1（2026-12-01）

**验证**：`swift build` 0 警告；`swift test` 98 项全过（CCHCore 90 / CCHGateway 2 / CCHouseKit 6，连跑 3 次稳定）；`cli swift test` 9 项全过；`scripts/build-app.sh` 成功并通过签名校验；冒烟启动 + SIGTERM 退出 0。

| 项 | 修法 | 回归测试 |
|---|---|---|
| 共享目录与 CCHOUSE_HOME 重叠 | 新增阻断级 `Warning.dataDirectory`：等于、位于其内、或是其祖先（按 realpath 与字面两种写法比对，目录尚不存在也生效）一律硬拒，`sensitive_ack` 不能豁免；选择、CLI 授权、保存、开机、热挂载都走同一规则 | FolderTOCTOUTests（精确、子目录、祖先、软链指入、经软链给出的 HOME、未创建的 HOME）、FolderPolicyTests、VMShareTests |
| 挂载身份紧绑定 | `FolderPolicy.pin`：`open(O_RDONLY\|O_DIRECTORY\|O_NOFOLLOW)` → `fstat` 核对 st_dev/st_ino → `F_GETPATH` 取内核路径须等于批准路径 → 再跑敏感 / 数据目录规则；VZSharedDirectory 只收 URL（框架自行按路径打开，无法传 fd），故用内核路径构造，并在共享存续期间持有 fd（批准的 inode 不会被回收复用），VZ 挂上后与每次热挂载再查 `isStillInPlace`，被改名或替换的目录立即移出共享 | pin 系列测试（末端软链、文件顶替、校验后被替换）、VMShareTests |
| Xray 日志 | 删除 LogRedactor / RedactingLogSink；Xray 输出经 Pipe 只在内存里归类，`xray.log` 只写本文件内固定的类别标签和退出码，原文任何片段都不落盘 | XrayDiagnosticsTests（含引号、反斜杠、% 的口令及其 JSON / URL 变体，逐行只允许固定标签）、XrayLogRedactionTests（假 xray 回显整份配置） |
| oauth_url 抢前台推剪贴板 | `ClipboardBridge`：oauth_url 与终端链接切到浏览器记为程序化聚焦，暂停该账号宿主→客机同步；只有浏览器视图里的真实点击、按键，或用户自己切页才恢复；定时推送与成为第一响应者都受此约束 | ClipboardBridgeTests（程序化切页后不产生 clipboard_set） |

**行为变化**：默认数据目录在 `~/Library/Application Support/cchouse`，因此整个家目录及其上级（如 `/Users`）现在直接拒绝共享，不再弹「仍然添加」。xray.log 只剩类别级诊断。

## 8. M1 补考（2026-12-01，m1-retake-plan.md §2.2）

| 项 | 修法 | 回归测试 |
|---|---|---|
| 数据目录守卫 | `CCHCore.DataLayout`：空/缺失目录写 `layout-version`=1；`front.env`、`*/instance.env`、无标记非空目录、未知版本一律拒绝且零写入；App 启动（含显式 `CCHOUSE_HOME`）在任何文件操作前校验并弹窗退出，`AccountStore.prepareDirectories` 再校验一次；`build.sh` 同规则（`guest-image/scripts/data-root-guard.sh`） | DataLayoutTests（9 项）、HelperLookupTests.testAccountStoreRefusesLegacyRoot、guest-image/tests/test-data-root-guard.sh |
| B2 第 1 步真相化（已被 §9 取代） | `ProxyProbe.tlsHandshake`：经代理 SOCKS5 CONNECT `www.gstatic.com:443`（域名交节点解析）后发 TLS ClientHello，必须收到 ServerHello 才算通；链路关闭→「经节点连接远端失败」、静默→超时、alert/非 TLS→握手失败。本地 Xray 先回 CONNECT 成功导致的 `1ms` 绿灯不再可能 | ProbeTests（ServerHello、CONNECT 后断开、静默超时、TLS alert、HTTP 应答、SOCKS 拒绝） |
| B2 步骤映射 | `NetHelperFailure` 解析 nethelper 结构化错误（`{"error_code","message"}` 与旧 `code: 文本` 两种），`upstream_connect_failed`/`tls_handshake_failed`/`proxy_auth_failed`→第 1 步，`dns_probe_failed`/`dns_hijack_fake_ip`→第 3 步，`exit_lookup_failed`→第 2 步；未知码按文本推断。失败行标红，其余未完成行显示「未执行」；出口 IP 落在网关保留网段也判第 2 步失败 | NetHelperFailureTests、NodeCheckReportTests |
| 错误条 | `ErrorNote`：多行完整显示、可选中、带「复制错误信息」；`NoteBox` 与工作区错误条同样可选中、不截断 | — |
| Xray 诊断（级别见 §9） | 子进程配置换成 `loglevel: warning`、无 access/error 文件；warning 行也按原因归类，新增「REALITY 校验失败（收到真实证书…）」标签；向导失败时附带本次 Xray 的类别摘要（只含固定标签） | XrayConfigTests.testDiagnosticsLoggingOverride、XrayDiagnosticsTests |
| 删双份代码 | 删除 Swift `XrayConfig.build/outbound/stream`、`NodeURI`→配置兜底、`checkDNS`/`DNSMessage`/`ReservedIPv4` 副本；保留网段改由 FFI `cch_gateway_reserved_ipv4_ranges` 读取（`CCHGateway.ReservedIPv4`） | ProbeTests.testNoSwiftDNSReplayOrReservedCopyRemains、ReservedIPv4Tests（FFI 与 policy.rs 源表逐项一致） |
| Release 锁 bundle | `Helpers.candidates`：Release 只认 `Contents/Resources/bin`；`CCH_XRAY`/`CCH_NETHELPER`/Homebrew/可执行文件旁路仅 Debug；`CCH_SECRET_STORE` 仅 Debug | HelperLookupTests |
| Hysteria2 暂禁 | `NodeSpec.unsupportedReason`，向导校验拦截出口与前置 | XrayConfigTests.testHysteria2IsDisabledInThisRelease |
| 剪贴板限流 | `GuestProtocol.clipboardLineFits`：按最长 id 编码后的整行 ≤ 1 MiB；`GuestChannel.send` 再兜底拒绝超过 2 MiB 的行 | ClipboardLineTests（控制字符 6× 膨胀、引号 2× 膨胀、边界、桥接拒发） |
| 热挂载复查 | `remount` 在 VZ 换上新 share 后复查 `isStillInPlace`，不符最多重建 2 次，仍不符则清空共享并提示 | — |
| OAuth / 剪贴板提示 | OAuth 期间所有标签页顶部常驻状态条（含「去授权」「取消」，完成后显示「已登录，已自动切回终端」4 s；10 分钟超时提示）；程序化切到浏览器后顶部提示「剪贴板同步已暂停…点击页面后可粘贴」 | SecurityTests.testAppModelWiring |
| 底包固定版本 | Debian `20261130-2678`（SHA-512 写死，不再读 `latest`）；Claude Code `2.1.333`（安装器带版本参数，装后核对，客机 `DISABLE_AUTOUPDATER=1`，导出前再核对） | build.sh 自检 |
| 集成门禁 | `scripts/m1-gate.sh`：L0 构建与全量单测；L1 真 nethelper + xray 正/负向；L2 真 App + VM + guestd + cch + VirtioFS + 剪贴板无头验收；临时 `CCHOUSE_HOME` + trap 清理 + 报告明文扫描 | 脚本自身 |

`scripts/m1-gate.sh` 本机实跑（2026-12-01，宿主 Clash TUN 开）：L0 8/8 通过；L1 负向 N1–N5 全部按预期错误码分类（`upstream_connect_failed` / `proxy_auth_failed` / `invalid_config`），正向因未提供 `CCH_GATE_NODES` 为 BLOCKED；L2 14/14 通过（App + VM + guestd + `cch` exec/退出码 + VirtioFS 双向 + 客机 X 剪贴板 + 占位节点零直连 + 零明文凭据），真实节点出口为 BLOCKED。脚本退出码：0 PASS / 1 FAIL / 4 BLOCKED。宿主 ↔ 客机剪贴板桥受焦点门控，归 L3 人工项；Clash TUN 关闭的一轮与真实节点正向待门禁 B 执行人提供节点文件后补跑。

## 9. Codex 门禁 A 交叉评审（2026-12-02）

| 项 | 修法 | 回归测试 |
|---|---|---|
| P0 门禁删库风险 | `m1-gate.sh` 只用 `mktemp -d /tmp/cch-m1-gate.XXXXXX`。返回值必须非空、是真实目录、不是符号链接、属于当前用户；`pwd -P` 规范化后再按 `^(/private)?/tmp/cch-m1-gate\.[A-Za-z0-9]{6}$` 校验。任一不符直接 `exit 1`，这时 EXIT trap 还没注册。清理只经 `safe_rm_work`（删除前重新校验），全脚本只有这一处 `rm -rf` | scripts/tests/test-m1-gate-workdir.sh（14 项：mktemp 失败 / 输出为空 / 只输出空行 / 返回仓库 / `.` / `/` / 其他目录 / 符号链接 / 伪造前缀 / 不存在的路径；预置同名符号链接；真 mktemp 只删自己；静态检查） |
| P1-2 门禁凭据 | shell 不再持有任何节点链接。`scripts/m1-gate-kit.py` 自己读 `$CCH_GATE_NODES`，经 stdin 交给 `cch-nethelper xray-config`；Xray 以 `run -c stdin:` 启动。Xray 原始输出只存在于 kit 进程内存，结束即丢弃，带出来的只有固定类别和 `xray-diagnostic` 错误码。入站一次性口令也只在 kit 内。seed 由 kit 直接写产品自己的 0600 `secrets/<id>.json`。出口 IP 经 fd 3 交给 scrub / leak-scan。报告和整个工作目录（secrets/ 与磁盘镜像除外）扫描零命中 | scripts/tests/test-m1-gate-secrets.sh（静态检查；实跑 L1 期间每 50 ms 采样全部进程 argv，零命中；报告零命中；工作目录已清） |
| P1-2 N4 严格 | 目标换成 kit 起的回环 TLS 服务（自签证书，不是 REALITY 服务），绕开宿主路由（Clash TUN 下 1.1.1.1 卡在握手之前）。探测结果经 Xray 证据归类后必须恰为 `tls_handshake_failed`，`xray-diagnostic` 也必须给出 `tls_handshake_failed`。N1–N3、N5 也改为精确匹配错误码 | 门禁 L1 实跑 |
| Xray 日志级别 | 实测 Xray 26.11.9 只在 Info 级记录出站 TLS/REALITY 失败（`failed to process outbound traffic > … x509: certificate …`），用 `warning` 会丢掉这条证据，向导第 1 步就给不出「TLS 握手失败」。子进程改为 `loglevel: info`：仍不开 access/DNS 日志，原始文本仍只在内存、只落类别；常规 Info 行没有错误标记，不会被归类 | XrayConfigTests.testDiagnosticsLoggingOverride、XrayDiagnosticsTests（Xray 26.11.9 原样日志行） |
| P1-2 L2 剪贴板走 vsock | 新增两条只走本机 control.sock 的命令：`guest_clipboard_set`（≤ 4 KiB，经 GuestChannel 把 `clipboard_set` 发到 vsock 1024）；`guest_clipboard_wait`（等客机下一次 `clipboard_changed`，只回 sha256 和字节数，不回文本）。门禁做两个方向：宿主 set 后客机 `xclip -o` 必须一致；客机 `xclip -i` 后 wait 返回的 sha256 必须一致。宿主 NSPasteboard 一侧仍归 L3 | ControlProtocolTests.testRoundTrip / testGuestClipboardCommands；门禁 L2 实跑 |
| P1-2 L2 出口严格 | 期望出口取节点文件里的 `expect_ip=`，没有则取 L1（或 L2 现测）的 probe-exit 结果；宿主出口经 ipify / ipinfo 获取。客机出口必须是公网 IPv4、等于期望出口、且不等于宿主出口；任何一项取不到即判失败 | 门禁 L2 实跑（需节点文件） |
| P1-3 向导 | Swift 不再自建任何 socket 或 TLS 判断（删除 `TLSHello.swift` 和 `tlsHandshake`）。第 1 步 `probe-exit`（nethelper / rustls 完整 TLS + 证书校验 + 出口查询）；第 2 步再做两次 `probe-exit`，核对出口稳定且不在保留网段；第 3 步 `probe-dns`。失败时用本次 Xray 类别把 `upstream_connect_failed` 细化为 TLS 或认证错误 | ProbeTests（每步独立子命令、口令不进 argv、第 3 步失败归属、无 Swift 侧 TLS 启发式）、NodeCheckReportTests |
| P1-4 App 目录守卫 | `AppModel.init` 改为 `throws`，`AppDelegate` 与启动校验共用同一个致命弹窗并退出。`AccountStore.ensureLayout()` 在 save、saveState、create、reset、delete 以及换节点写 secrets 之前重新校验（标记缺失也拒绝）；每次拒绝都经 `onLayoutRefusal` 弹出错误框，写入被阻断；`loadAll` 不读取被拒目录 | DataRootGuardTests（每次写都重验并逐次上报；标记被删后拒写；源码里没有 `try? store.prepareDirectories`） |
| P1-4 build.sh --out | `--out` 也要过守卫：`guard_out_dir` 先规范化路径，再逐级检查目标及所有祖先，遇到 `front.env`、`instance.env`、`*/instance.env`、路径含 `cchouse-cli` 即拒绝；带 `layout-version` 的祖先还必须通过 `guard_data_root`。非空目标只允许含上次导出的文件。默认路径也再过一次 | guest-image/tests/test-data-root-guard.sh（25 项，含 build.sh 实际拒绝） |

