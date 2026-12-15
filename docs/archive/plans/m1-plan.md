> [!NOTE]
> **历史归档文档**：本文记录早期里程碑的规划或复盘快照，已被现行代码与 [L1 规格](../../ux/README.md) 取代，仅作历史参考。

# cchouse M1 开发计划与分工契约（2026-12-01）

## 1. M1 目标
交付 Apple Silicon Mac（macOS 14+）原生单窗口客户端 **`cchouse.app`** 与 **`cch`** 命令行工具的端到端可用内测版：
- **真隔离**：每账号独立 Debian 13 ARM64 VM（APFS `clonefile` 秒克隆），唯一网卡走 `VZFileHandleNetworkDeviceAttachment` 接入进程内 Rust 零直连网关（`libcch_gateway.a` + Xray-core），断网/换节点 ≤1 秒撤流，零直连回退。
- **真界面**：严格对齐 [docs/design-demo.html](../../design-demo.html) 的单窗口原生界面（侧栏账号列表、三态在线/已关机/已暂停联网、Liquid Glass 分段切换 `概览 | 浏览器 | 终端`、右上角开关 + `…` 5 行菜单、跨三页统一断网横幅、菜单栏常驻）。
- **真功能**：
  - 概览 3 张卡（Claude 账号状态与 5h/7d 额度、固定节点探测/更换、项目文件夹 VirtioFS 管理）。
  - 浏览器（内嵌 2x Retina Chromium、动态缩放、`⌘C/V/L/T/W/R`、`⌘⇧I` 原生中文输入、仅前台 vsock 剪贴板、终端 OAuth 登录自动切页打开）。
  - 终端（SwiftTerm 直连客机 vsock PTY）+ 宿主机 `cch <账号>` / `cch ssh-proxy <账号>`。
- **零云端、零遥测、零强登录**。

## 2. 目录归属与零冲突边界

| 目录 | 负责人 | 职责 |
|---|---|---|
| `docs/contracts/` | Coordinator | 冻结契约，双方只读；需变更必须先向 Coordinator 提出 |
| `rust/cch-gateway/` | **Codex** | 正式版用户态网关 staticlib（从 `spikes/s1-gateway/` 升级）+ Xray 配置生成/校验 + 节点出口探测 |
| `rust/cch-guestd/` | **Codex** | 客机常驻守护进程（vsock `1024` 控制/剪贴板/输入/OAuth/缓存刷新/Claude 状态、`1025` PTY、`1026` SSH 转发） |
| `app/` | **Claude** | Mac 原生 SwiftUI + AppKit 主程序（VZ 生命周期、账号存储与 Keychain、界面、内嵌浏览器、SwiftTerm 终端、菜单栏、Xray 子进程托管） |
| `cli/` | **Claude** | `cch` 宿主机 CLI（通过 `~/.cchouse/run/control.sock` 连接主程序，支持 `cch <name>`、`cch list`、`cch start/stop`、`cch ssh-proxy <name>`） |
| `guest-image/` | **Claude** | Debian 13 ARM64 黄金镜像构建脚本（整合 X11/Openbox/Chromium、Claude Code CLI、`cch-guestd`、`cch-open-url`、静态 `10.98.0.2/24` 网卡配置）+ 磁盘长时压测脚本 `soak-disk.sh` |

## 3. M0 实测锁定的硬约束
1. **剪贴板必须走 vsock（禁用 SPICE 剪贴板）**：仅当前前台可见账号同步，支持开关与大小上限（默认 1 MiB）。
2. **SQLite 活库一律留在客机本地盘**：VirtioFS 仅挂载项目源码目录；禁止把客机正在写入的 SQLite 放共享目录。
3. **VirtioFS git 单侧写入**：提供 vsock `drop_caches` 指令应对 1.1 s 宿主写缓存窗口。
4. **磁盘缓存模式保守默认 `.cached + .fsync`**：M1 联调阶段必须跑一轮多 VM 并发 + 强制断电 soak test 验证 M0 偶发 I/O/Oops 风险。
5. **Apache-2.0 合规**：`rust/cch-gateway/` 保留 `LICENSE`、`NOTICE`、`MODIFICATIONS.md`。

## 4. M1 分阶段验收门禁
- **M1a（并行开发）**：
  - Codex：`cargo test` + `cargo clippy --locked --all-targets -- -D warnings` 全过；产出的 `libcch_gateway.a`（arm64）与 `cch-guestd`（`aarch64-unknown-linux-gnu` / musl 静态二进制）严格满足 `gateway-ffi.md` 与 `guest-vsock.md`。
  - Claude：`app/` 与 `cli/` 完整编译、签名运行；先链接 `spikes/s1-gateway` 产出的同 ABI `libcch_gateway.a`（或 `rust/cch-gateway` 就绪后直接切换），完成所有 UI、VZ 网卡对接、终端/浏览器/菜单栏/向导闭环。
- **M1b（联调 + 独立审计）**：
  - 联调 `app/` + `rust/cch-gateway/` + `rust/cch-guestd/` + `guest-image/`，实测单账号 & 双账号端到端全流程 + 磁盘 soak test。
  - Codex 独立审查 `app/` 与 `rust/` 的网络隔离、凭据存储与权限代码 diff（只拦严重问题，同类错补单测焊死）。
