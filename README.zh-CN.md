# cchouse

[English](README.md)

**Apple Silicon Mac 原生多账号 Claude 隔离客户端（macOS 14+）。**

在一台 Mac 上同时运行多个完全隔离的 Claude 账号环境——每个账号拥有独立 Debian 13 虚拟机、内置浏览器与终端，以及进程内 Rust 零直连网关。纯本地运行，零云端账号、零强登录、零遥测。

---

## 核心特性与差异化

- **原生轻量 & 纯本地**：基于 SwiftUI / AppKit 与 Apple `Virtualization.framework` 原生构建（Apple Silicon，macOS 14+）；无云端服务、无强登录、无遥测监控。
- **一号一机 + APFS 秒级克隆**：每个账号运行独立轻量 Debian 13 ARM64 虚拟机，借助 APFS `clonefile` 秒级创建与一键重置环境。
- **唯一网卡 + Rust 零直连网关**：固定节点模式下，客机唯一网卡通过 `VZFileHandleNetworkDeviceAttachment` 接入进程内 `libcch_gateway.a`（配合内置 Xray-core 支持 VLESS / Trojan / SS 与两跳链路）；节点断开或更换时 **≤1 秒撤流暂停联网**，绝不静默回退到 Mac 本机直连。
- **3 种显式网络模式**：
  - **固定节点（推荐）**：严格零直连隔离，支持域名节点 `dial_ip` 入口 IP 锁定（运行时零宿主 DNS）与 3 步连通/出口/DNS 检测。
  - **暂不配置（离线）**：先创建无外网隔离环境，随时可在概览页补配固定节点。
  - **本机网络（未隔离 IP）**：显式使用 Apple `VZNATNetworkDeviceAttachment`，隔离文件与运行环境、出口走 Mac 本机网络，随时可一键升级为固定节点并锁定零直连。
- **宿主机终端无缝切号（`cch`）**：支持 `cch use <账号>` 切换默认目标，在任意授权项目目录直接运行 `cch claude` 即可拉起对应账号的客机 Claude Code。
- **左右对照目录共享（`~/share/`）**：明确展示 `Mac 目录 → ~/share/<别名>` 映射，逐目录显式授权，支持一键复制客机路径与移除撤销。

---

## 快速上手（`v0.1.0-beta`）

### 1. 安装 `cchouse.app`

前往 [GitHub Releases](../../releases) 下载最新 `.dmg`，将 `cchouse.app` 拖入 `/Applications`。

> **v0.1.0-beta 未公证版本提示**：当前 Beta 版采用本地 ad-hoc 签名，尚未经过 Apple 公证。首次打开前请在终端执行一次以下命令移除隔离属性：
>
> ```bash
> xattr -cr /Applications/cchouse.app
> ```

### 2. 获取系统底包

首次启动后，在界面引导或 **偏好设置（`⌘,`）** 中一键**下载官方 Debian 13 ARM64 底包**，或导入本地构建导出的 `.tar.zst` 底包（先运行 `guest-image/build.sh`，再运行 `guest-image/export-release.sh` 生成）。

- 公开底包**不包含 Claude Code 及任何专有软件或凭据**，仅含开源 Debian 13 ARM64 系统与 Chromium。
- 当你在客机内**首次执行 `claude` 命令时**，才会自动从 Anthropic 官方渠道下载并安装 Claude Code（不会在后台开机自动安装）。

### 3. 一键安装 `cch` 终端命令

在 `cchouse.app` 的 **偏好设置（`⌘,`）** 中点击**安装 `cch` 命令**（避开系统 `/usr/bin/cc`）：优先软链至 `/usr/local/bin/cch`，若无写权限则自动落到 `~/.local/bin/cch` 并提示将 `~/.local/bin` 加入 `PATH`。

安装完成后即可在 Mac 终端中无缝切号：

```bash
# 切换默认账号
cch use work

# 在当前项目目录直接启动默认账号的 Claude Code（首次会弹窗请求目录授权）
cch claude

# 或进入指定账号（例如 sandbox）的客机交互式终端
cch sandbox
```

> **SSH 登录说明**：公开底包**不包含构建机的任何 SSH 公钥**。如需使用 `cch ssh-proxy`，请先通过内置终端页或 `cch <账号>` 进入客机，将你自己的 SSH 公钥写入客机 `~/.ssh/authorized_keys`。

---

## 安全与隔离边界说明

`cchouse` 坚持坦诚透明的安全边界：

- **本地 `0600` 密钥存储**：代理节点链接与凭据仅以 `0600` 权限原子写入 `$CCHOUSE_HOME/secrets/<账号ID>.json`，绝不写入 `config.json`、日志、命令行 `argv` 或客机磁盘。
- **固定节点 vs. 本机网络（VZNAT）**：
  - **固定节点**模式走 `libcch_gateway.a` 强制零直连隔离，断网 ≤1 秒撤流。
  - **本机网络**模式显式走 macOS `VZNAT`，**不隔离出口 IP**（界面以橙色圆点与顶部横幅清晰标示），可随时升级为固定节点并锁定零直连。
- **SQLite 活库位置**：VirtioFS 共享目录（`~/share/`）适合源代码与项目文件；活跃的 SQLite 数据库建议保留在客机本地盘（`~`），避免跨虚拟机文件锁冲突。
- **老数据目录守卫**：默认数据目录为 `~/Library/Application Support/cchouse/`，带有 `layout-version` 标记；若检测到无标记的非空目录或老 `cchouse-cli` 布局，应用会直接拒绝启动，绝不覆盖用户原有数据。

---

## 架构概览

| 模块 | 技术栈 | 职责 |
| :--- | :--- | :--- |
| **macOS 客户端** | SwiftUI / AppKit + `Virtualization.framework` | 单窗口一体化界面（`概览 \| 浏览器 \| 终端`）、VM 生命周期、VirtioFS 共享、剪贴板与中文输入桥接 |
| **零直连网关** | Rust `libcch_gateway.a`（进程内 C ABI）+ `cch-nethelper` | 用户态 TCP/DNS 协议栈（基于 Apache-2.0 `cm-netstack` 裁剪）、零直连策略、≤1 秒撤流 |
| **代理内核** | 固定版本 `Xray-core`（MPL-2.0 子进程） | 支持 VLESS、Trojan、Shadowsocks 与两跳加密前置链路 |
| **客机环境** | Debian 13 ARM64 + Chromium | 每账号独立 APFS 克隆 VM，运行 Claude 网页端与 Claude Code CLI |
| **宿主机 CLI** | Swift `cch` | 通过本地 Unix Socket 与主程序通信（`cch use`、`cch claude`、`cch ssh-proxy`） |

---

## 从源码构建

需要 Apple Silicon Mac（**macOS 14+**）、**Xcode 15+ / Swift 5.9+** 与 **Rust（stable）**。

```bash
# 1. 编译 Rust 零直连网关静态库与探测工具
cd rust && cargo build --release && cd ..

# 2. 运行 Swift 单元测试
cd app && swift test && cd ..

# 3. 打包并签名 app/build/cchouse.app
./app/scripts/build-app.sh
```

---

## 开源协议

- `cchouse` 主体采用 **MIT License** 开源，详见 [LICENSE](LICENSE)。
- `rust/cch-gateway/` 保留上游 **Apache License 2.0**，详见 [rust/cch-gateway/LICENSE](rust/cch-gateway/LICENSE) 与 [rust/cch-gateway/MODIFICATIONS.md](rust/cch-gateway/MODIFICATIONS.md)。
- 全部第三方开源组件与许可声明见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
