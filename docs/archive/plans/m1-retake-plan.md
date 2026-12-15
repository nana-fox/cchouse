> [!NOTE]
> **历史归档文档**：本文记录早期里程碑的规划或复盘快照，已被现行代码与 [L1 规格](../../ux/README.md) 取代，仅作历史参考。

# cchouse M1 补考与真正过关契约（2026-12-01）

> 暂停推进 M2。本契约定义 M1 真正达到可交付标准的补考范围、目录归属与两道硬门禁（门禁 A 双视角 Code Review + 门禁 B 无 mock 真组件集成测试）。**两道门禁全部通过前，不得宣布 M1 完成或推进 M2。**

## 1. 默认数据目录与老布局守卫
- **统一规范路径**：默认数据目录保持干净统一的 **`~/Library/Application Support/cchouse/`**，不改名成 `cchouse-app`。
- **布局标记与拒启守卫**：
  - 首次在空目录初始化时写入 `layout-version`（内容为 `1`）。
  - 启动时（包括显式设置 `CCHOUSE_HOME`）检查根目录：若存在老 `cchouse-cli` 布局特征（`*/instance.env`、`front.env`，或无 `layout-version` 的非空目录），**拒绝启动**并给出清晰中文提示（告知用户先备份或移走老目录），绝不读写或覆盖老数据。
- **单测要求**：空目录首次启动写入 `layout-version`；遇到老布局或无标记非空目录立即拒绝。

## 2. M1 补考精确范围

### 2.1 Codex 归属（`rust/`）
1. **B1 · VLESS Reality 真实可用（先定位真根因再改）**：
   - 结合 Claude/实机抓到的真实 Xray debug 日志与老环境可用配置，定位 `cch-nethelper` 在真实 VLESS Reality（单跳与两跳前置）上出现 `REALITY: received real certificate` / 超时的确切根因并修复（不预设原因）。
2. **`cch-nethelper` 精准错误分类与多源出口探测**：
   - 将上游连接失败、TLS/REALITY 握手失败、代理认证失败、DNS 探测失败、本机 fake-ip 劫持（`dns_hijack_fake_ip`）明确分拆为独立结构化错误码与中文说明，不再把上游失败统一归为 `dns_probe_failed`。
   - 出口 IP 查询增加多源 HTTPS 容灾（例如 `ipwho.is` + 备用 HTTPS JSON 源），不再单点绑死 `ipwho.is`。
   - 为 `vless-reality`、`trojan`、`ss2022`、`socks5` 及两跳补充用**真 Xray 二进制**跑 `-test` 的协议契约测试。
3. **保留网段表单一事实来源**：
   - 由 Rust 侧导出保留 IPv4 网段表（FFI 或生成静态数据/接口），供 Swift 侧直接复用，消除双份手工镜像。

### 2.2 Claude 归属（`app/`、`cli/`、`guest-image/`、`scripts/m1-gate.sh`）
1. **B1 根因复现（优先第一步）**：
   - 用只读备份目录 `~/Library/Application Support/cchouse-cli-backup-20261201` 里的真实 VLESS Reality 节点（严禁输出或落盘明文凭据），开启 Xray debug 日志复现 B1 并对照老环境可用配置，将确切根因写清给 Codex。
2. **默认数据目录守卫**：
   - 保持默认目录 `~/Library/Application Support/cchouse/`，落地 `layout-version` 写入与老布局拒启守卫及单测。
3. **B2 · 向导三步检测真相化 + UI 修复**：
   - 第 1 步「节点连通性」必须经代理真实 CONNECT 远端 443 并完成握手（不再测本地 `127.0.0.1` 监听端口导致上游不通也亮绿灯 `1ms`）。
   - 按 `cch-nethelper` 新错误分类精确映射到对应步骤：哪一步失败就标红哪一步，后续未执行步骤明确显示「未执行」（不能停在「等待」）。
   - 底部错误条改为支持多行完整展示且**可选中复制**。
   - Xray 子进程内部使用 `warning` 级别按类别映射进 `XrayDiagnostics`（日志仍只写固定类别，绝不落原始凭据文本）。
4. **删双份代码 + 发布版锁 bundle + 暂禁未测协议**：
   - 删除 Swift 侧重复的 `XrayConfig.build`、`NodeURI` 转配置兜底与 `checkDNS`，统一由 `cch-nethelper` 作为唯一权威。
   - 保留网段表改为引用 Rust 单一事实来源并补一致性测试。
   - 发布版（Release）禁用 `CCH_*` 环境变量与 `/opt/homebrew/bin` 回退，只认 `.app` bundle 内置二进制（Debug 保留）。
   - UI 暂禁未在真机验证过的 `hysteria2`（明确留待后续版本）。
5. **跨层隐蔽 Bug 与体验收口**：
   - 剪贴板按 JSON 编码后的实际 NDJSON 字节数限流（确保单行严格 ≤ 1 MiB，绝不触发 vsock `1024` 的 2 MiB 上限丢包）。
   - 文件夹热挂载更新 `dev.share` 后补齐与开机一致的 `isStillInPlace` 复查。
   - OAuth 自动切页期间显示常驻状态条；剪贴板暂停时浏览器上方明确提示「点击页面后可粘贴」。
   - `guest-image/build.sh` 固定 Debian 镜像具体版本（非 `latest`）与 Claude Code 具体版本。
   - 更新 `app/REPORT.md` §5–6（移除已过时的钥匙串描述，说明 `0600` 本地文件与 `layout-version` 守卫）。
6. **无 mock 集成门禁脚本 `scripts/m1-gate.sh`**：
   - 实现可一键重复执行的 L0–L2 集成验证（L0 构建与全量单测；L1 真 `nethelper + xray` 真实节点正向 + 坏节点负向错误分类；L2 真 `gateway + VM + guestd + cch + VirtioFS + 剪贴板` 无头验收；每次新建临时 `CCHOUSE_HOME` 并在结束时 trap 清理 VM/xray，扫描报告确认零明文凭据）。

### 2.3 明确留给 M2（本轮严禁夹带）
- App 内下载/构建底包、底包升级通道、多窗口、XPC 崩溃隔离、Developer ID 公证、DNS 上游可配置、`keychain_ref` 改名、`vsock 1028` 宿主机无缝切 Claude Code。

## 3. 两道硬门禁（全绿才算 M1 真正完成）
- **门禁 A · 双向交叉 Code Review（功能架构 + 安全）**：
  - Codex 审 Claude 的 `app/`/`cli/`/`guest-image/`/`scripts/m1-gate.sh` diff；
  - Claude 审 Codex 的 `rust/` diff；
  - 共同核查清单：单一事实来源、跨层报错保真、外部工具真兼容、不碰老数据、UI 状态一致、安全红线。
- **门禁 B · 无 mock 真组件集成门禁（L0–L3）**：
  - `scripts/m1-gate.sh`（L0–L2）在宿主 Clash TUN 开 / 关各跑一遍全绿；
  - 独立真机测试员完成 L3（GUI 向导三步、报错复制、2x Retina 浏览器、`⌘⇧I` 中文输入、双向剪贴板、终端 `cch`、断网横幅、菜单栏 + OAuth 人工检查点）并截屏留证。
