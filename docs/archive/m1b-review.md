> [!NOTE]
> **历史归档文档**：本文记录早期里程碑的规划或复盘快照，已被现行代码与 [L1 规格](../ux/README.md) 取代，仅作历史参考。

# M1b 复盘意见（Claude 侧，未改代码）

## 1. Keychain 弹窗与测试隔离

**现状核实**
- 单测从不碰钥匙串：`Keychain.swift` 在 CCHouseKit 里，测试里没有任何引用。
- 维护者遇到的弹窗来自我做冒烟时两次碰了真实登录钥匙串：
  - 第一次是用 `security` 命令行预写节点密钥。这样写入的条目会被系统归给 Apple 工具，App 读取时就弹框。
  - 第二次是经 App 界面新建 `smoketest`。
- 这两条都已删除，`security find-generic-password -s com.cchouse.app.proxy` 现在查不到任何条目。
- 共用的根因：`Keychain.swift` 用的是传统文件钥匙串，没设 `kSecUseDataProtectionKeychain`。这种钥匙串的访问授权绑定 cdhash，ad-hoc 签名每次重编译 cdhash 都变，所以必然反复弹窗。

**Data Protection Keychain 不可行**：它要求 `keychain-access-groups`（或 application-identifier）这类受限 entitlement，必须配 provisioning profile。ad-hoc 签名拿不到，调用会直接失败（`errSecMissingEntitlement -34018`），换它也解决不了 ad-hoc 的问题。

**建议：(a)、(b) 两条都做，抽一个 `SecretStore` 协议，启动时选一次实现**

| 实现 | 何时启用 |
|---|---|
| `MemorySecretStore` | 单测、`CCH_SECRET_STORE=memory` |
| `FileSecretStore`：`$CCHOUSE_HOME/secrets/<id>.json`，目录 0700、文件 0600，原子写 | 签名信息里没有 TeamIdentifier（ad-hoc 或未签名），或者显式设了 `CCHOUSE_HOME` |
| `KeychainSecretStore` | Developer ID 签名、且 `CCHOUSE_HOME` 为默认值。有证书后可再切到 Data Protection Keychain，彻底不弹框 |

- **识别签名**：判断依据用 `SecCodeCopySigningInformation` 读出的 TeamIdentifier。不要靠编译宏，避免 release 包误走文件模式。
- **标明模式**：偏好设置和日志里写明当前是「开发模式：密钥存于本地文件」。
- **焊死测试**
  - 加一个单测：断言 ad-hoc 构建或 `CCHOUSE_HOME` 指向临时目录时，选中的实现绝不是 Keychain。
  - `soak-disk.sh` 和冒烟脚本统一设 `CCH_SECRET_STORE=memory|file`。
- **跨 HOME 共用的问题**：文件模式天然按 HOME 隔离。Keychain 模式也应把 HOME 带进 key，例如 service 写成 `com.cchouse.app.proxy`，account 写成 `<home-hash>/<id>`，默认 HOME 保持原格式不变。
- **风险**：文件模式是明文（0600）存放代理凭据，与「高风险凭据不落明文」的原则有冲突。用本机密钥再加一层加密并不能提高安全性，因为密钥也在同一块盘上。所以只能当成开发模式的显式例外：仅限测试节点，正式版不提供这条路径。是否接受这个例外，请维护者拍板。

## 2. 默认构建切正式 Rust 产物

**结论：应该切。**
- **默认链接**：`Package.swift` 和 `build-app.sh` 的默认库目录改成 `../rust/target/release`。库缺失时直接报错，不再静默退回 `spikes/`；spike 只保留成显式开关。
- **注释有误**：`build-app.sh` 注释里写的路径 `rust/cch-gateway/target/release` 不对，workspace 实际产物在 `rust/target/release`，一并改掉。
- **头文件检查**：现在只是告警，改成两份 `cch_gateway.h` 不一致就让构建失败。
- **nethelper 默认打包**：`cch-nethelper` 默认打进 `Resources/bin`，与 Swift 自带的配置生成器保留同一套校验。
- **Xray 也要随包**：域名节点、VLESS 等协议都必须靠它，不随包 App 就不完整。做法是固定版本和 sha256，构建时下载到 `.cache` 并校验，缺失则失败。
- **swift test 同步**：`swift test` 也默认链接正式库，`CCH_NETHELPER` 默认指向 rust 产物，这样就不再有「1 项跳过」。

## 3. E2E 复盘：值得在 M1b 焊死的点

按重要程度排序：

1. **本机 Clash/Surge 当节点会坏（重要，产品问题，不只是测试环境）**
   - 用户很可能把本机代理的 SOCKS 端口填成节点。这类代理多数开着 fake-ip：网关经 SOCKS 发往 8.8.8.8 的 DNS 被劫持，返回 198.18/15，而网关按设计拒绝这个网段。结果是客机里所有域名都不通，健康检查却全绿。
   - 建议（需和 Rust 侧一起定）
     - 健康检查加一项：经上游解析一个已知域名。拿到私有地址或 198.18 地址就报「节点做了 DNS 劫持」。
     - 更彻底的做法：网关自己做 fake-DNS，把域名以 ATYP=domain 交给上游，让远端解析。
2. **「允许访问文件夹？」会被新建账号 sheet 挡住**
   - 冒烟中 `cch` 的请求一直挂到我关掉向导，弹框才出现。
   - 建议：有 sheet 时把询问排进 sheet 之后，或改成独立窗口；`cch` 端打印「请在 cchouse 窗口中确认」；询问加超时，默认拒绝。
3. **向导进度落后于实际状态**
   - 左栏已经显示「在线 · Los Angeles」，向导仍停在「正在启动环境…」，过了约 30 秒才变成「已就绪」。
   - 概览一直显示「正在读取登录状态…」。未登录账号应在 guestd 应答后显示「未登录」，并在读不到时设超时兜底。
4. **SIGTERM 不走优雅关机**
   - `kill`、注销、`launchctl` 发来的 SIGTERM 不会触发 `applicationShouldTerminate`，VM 会被硬断。磁盘有 fsync 不会丢数，但客机不是干净关机。
   - 建议：用 `DispatchSource` 接住 SIGTERM，转成 `NSApp.terminate`。
5. **客机 hvc0 上有 serial getty**
   - 控制台日志里出现 `cch login:` 登录提示，构建期它的 vhangup 还吞过日志标记。hvc0 只用来出日志，建议在镜像里 mask `serial-getty@hvc0`。
6. **网关每条 DNS 查询都新开一条上游 TCP**
   - 中继日志里是成串的 `CONNECT 8.8.8.8:53`，真实节点上每次查询都会多付一次握手延迟。建议 Rust 侧复用连接（DNS over TCP 可以 pipeline）。
7. **`cch` 自动拉起时 `CCHOUSE_HOME` 传不过去（仅开发场景）**
   - `open -g -b` 不传环境变量，而且同 bundle id 已在运行时只会激活那个实例。
   - 建议：自动拉起时用 `open --env CCHOUSE_HOME=…`，并在 HOME 不一致时报错。

**未覆盖，需要说明**：这轮实机没有测 Retina 下的缩放清晰度细节、客机中文输入（⌘⇧I 输入法条）、双向剪贴板和 SwiftTerm 的长时间会话，也没有测真实节点和 Claude 登录。建议把这几项列进 M1b 的手工验收清单，由实测人员核验。
