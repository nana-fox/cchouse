# M0 Spike 极简契约与验收门禁（2026-12-01）

本文件用于 M0 阶段（限时 2 天）并行推进 **Spike 1（网关防漏）** 与 **Spike 2（VZ 骨架 + 内嵌浏览器 + 共享目录）**，待两个 Spike 过关后再冻结正式 `docs/contracts/`。

## 1. 进程与目录约定
- **单进程模型**：VZ 虚拟机与 Rust 网关（staticlib FFI）运行在同一 Mac 宿主进程；主窗口关闭时驻留菜单栏，不杀 VM。
- **测试目录隔离**：
  - Spike 1 代码放 `spikes/s1-gateway/`（Codex 负责）
  - Spike 2 代码放 `spikes/s2-vz-browser/`（Claude 负责）
  - 本地缓存镜像与临时磁盘放 `.spike-cache/`（已进 `.gitignore`）
- **开源合规**：裁剪复用 `zoefix/claude-manager` 的 `cm-netstack`（Apache-2.0）时，必须保留 `LICENSE`、`NOTICE` 及修改说明。

## 2. 最小接口边界（M0 草案）
- **VZ 网卡对接**：客机唯一网卡走 `VZFileHandleNetworkDeviceAttachment`（`AF_UNIX SOCK_DGRAM` socketpair，`SO_RCVBUF >= 2 * SO_SNDBUF`），禁用 NAT/桥接/LAN 旁路/IPv6/非 DNS UDP。
- **断网撤流语义**：节点探测失败、断开、换节点或关机时，网关在 **≤1 秒内主动关闭残存 TCP/DNS 连接**，并向宿主发送状态事件（`connected` / `paused_disconnected`），绝不直连回退。
- **客机图形与输入**：统一使用 **X11（Openbox）+ 最大化原版 Chromium**（不用 Wayland `wtype`），`⌘⇧I` 原生中文输入条经客机剪贴板填入当前焦点。
- **外部命令**：CLI 短命令统一为 `cch`（避开 `/usr/bin/cc`）。

## 3. M0 硬门禁与止损退路

| Spike | 负责人 | 限时 | 通过标准 | 不通过时的预设退路 |
|---|---|---|---|---|
| **S1 · 唯一出口防漏网关** | Codex | 1.5 天 | 1) `cm-netstack` 编译为 staticlib 或可由 Swift 调用；2) 本地假 SOCKS5 转发跑通持续流；3) 模拟断节点 ≤1s 撤流、宿主机抓包 0 字节业务直出（含 DNS/IPv6/QUIC）；4) 扩展验证 Xray 单节点与两跳 | 1 天内抽离受阻 → 改评估 `gvisor-tap-vsock` |
| **S2 · VZ 骨架、浏览器与共享目录** | Claude | 1.5 天 | 1) 签名 `com.apple.security.virtualization` 跑通 Debian 13 ARM64 冷启（记录耗时）与 APFS `clonefile` 秒克隆；2) `VZVirtualMachineView` 内嵌多标签 Chromium 在 2x Retina 下清晰、窗口拖动自适应、剪贴板与 `⌘⇧I` 中文可用；3) VirtioFS 共享目录实测 `git` 操作与 SQLite WAL（验证是否损坏） | Retina 缩放或输入法不过 → 限时 2 天评 `cm-desktop-display`（Wayland LZ4）；WAL 异常 → 明确 SQLite 活库留客机盘，仅源码走 VirtioFS |
