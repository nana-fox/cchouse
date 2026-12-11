# cchouse

[官网 cchouse.app](https://cchouse.app) · [English](README.en.md)

**在一台 Mac 上同时开多个独立的 Claude 账号——每个账号都有自己的浏览器、终端和网络环境，互不串号。**

专为 M 系列芯片 Mac（M1 / M2 / M3 / M4，macOS 14+）打造。纯本地运行，免费开源，不用注册，不上传任何数据。

<p align="center">
  <img src="docs/screenshots/overview.png" alt="cchouse 主界面：macOS Liquid Glass 侧边栏、Claude 账号与额度、独立代理出口 IP 与共享项目文件夹" width="900">
</p>

---

## 怎么安装？（二选一，1 分钟装好）

> 适用电脑：**M1 / M2 / M3 / M4 芯片的 Mac**，系统 **macOS 14 及以上**。

### 方式一：下载 `.dmg` 双击安装（最简单，推荐）
1. 点这里打开下载页：**[前往 Releases 下载最新 `.dmg` →](https://github.com/nana-fox/cchouse/releases/latest)**
2. 下载最新 Release 的 Apple Silicon `.dmg` 并双击打开。
3. 把 **cchouse** 图标拖进旁边的 **应用程序（Applications）** 文件夹，双击即可打开。

> 升级前，请先按 `⌘Q` 退出正在运行的 cchouse，再替换 App 或运行一键安装。

> 已通过 Apple Developer ID 签名与官方公证，不会触发“无法验证开发者”拦截（首次打开时按 macOS 常规提示点一下「打开」即可）。

### 方式二：终端一行命令自动装好
打开 Mac 自带的「终端」，粘贴下面这行回车（自动下载、校验安装包、装好 App，并在 `~/.local/bin` 安装 `cch` 和 `cch-claude`）：

```bash
curl -fsSL https://raw.githubusercontent.com/nana-fox/cchouse/main/install.sh | bash
```

---

## 装完怎么用？（3 步上手）

### 第 1 步：准备运行环境（仅第一次）
第一次打开 **cchouse**，主页面显示 **正在准备 cchouse**（等待期间可直接浏览内置的三页上手说明，随时也可从菜单栏 **帮助 → cchouse 使用说明** 重新查看），自动下载并校验所需组件，在本机离线装盘并同步准备 Claude Code。所有账号从公共盘快速克隆，共用本机只读的 Claude Code 缓存。如果下载中断，可在同一页面继续下载。

### 第 2 步：新建或恢复账号
点侧边栏底部的 **+ 新建账号**（或点欢迎页上的 **从备份恢复…** / 按 `⌘⇧R` 切换到加密备份恢复），给账号起个名字（支持中文，比如「工作号」或「个人号」），选择联网方式：
- **有代理链接？** 选 **独立代理**（默认），粘贴**单条**代理链接（`vless://`、`trojan://`、`ss://`、`socks5://`、`http://`，或住宅代理常见的 `IP:端口:用户名:密码` 裸格式一键转换；注意不能直接填机场的 `https://` 订阅链接，需在代理软件里复制单条代理链接；低频中转链路可在「高级：经中转连接」展开填写），软件会自动验证连通性与 IP 是否固定；导出账号备份时代理连接信息也会一并加密打包。
- **没有代理？** 先选 **本机网络**，免设置直接用这台 Mac 的网络（多个账号共用同一 IP）；以后有了代理随时可以点击 **绑定代理** 切换。
- **暂不联网？** 选 **离线**，完全不联网，之后也可随时绑定代理。

### 第 3 步：登录 Claude，开始写代码
1. 打开 **浏览器** 页可直接登录 `claude.ai` 对话；或切到 **终端** 页输入 `claude` 回车（自动拉起当前账号的内置浏览器完成登录授权）；如果暂时只登录了内置浏览器、还没登录 Claude Code，概览页也会自动显示「已在浏览器登录」。若缺少 Claude Code，可按 `⌘,` 打开 **偏好设置**，在 **Claude Code** 一行点 **下载**。
2. 在 **概览** 页点 **项目文件夹 → + 添加**，选要授权的项目文件夹，即可在终端里读写；浏览器获焦时仍可用 `⌘1` / `⌘2` / `⌘3` 切页、用 `⌘V` 粘贴及直接输入中文。

<p align="center">
  <img src="docs/screenshots/terminal.png" alt="cchouse 内置终端运行 Claude Code" width="900">
</p>

### 在 Mac 终端运行 Claude Code

在 **偏好设置（`⌘,`）** 安装命令行工具，会将 `cch` 和 `cch-claude` 链接到 `/usr/local/bin` 或 `~/.local/bin`。打开已共享的项目目录后运行：

```bash
cch use work                             # 设置默认账号
cch claude                               # 交互式会话
cch claude -p "概括这个项目"               # 单次提示
git diff | cch-claude -p "审查这些改动"     # 从管道读取
cch -T claude -p "概括这个项目" --output-format json
```

使用 `--output-format json` 或 `stream-json` 时，管道模式分别传递 stdout 和 stderr 的原始字节，避免 PTY 引入 `\r\n` 或转义序列。用 `cch -t` / `cch -T` 强制选择终端或管道模式，也可为任一入口设置 `CCH_TTY=0`（管道）或 `CCH_TTY=1`（终端）。在非交互会话中，当前目录未共享时返回退出码 `3`，不会退回客机的 `~`。

在 Ghostty、iTerm2、WezTerm 或 kitty 中通过 `cch claude` 或 `cch-claude` 打开交互会话后，按 `Ctrl-V` 可粘贴 Mac 剪贴板里的截图或图片。cchouse 会显示目标账号并请求确认，可选择本次会话不再询问。图片以 PNG 发送，最大 3 MiB，受该账号的「剪贴板同步」开关控制。

### CLI 命令

| 命令 | 用途 |
|---|---|
| `cch help` / `cch --help` | 查看用法 |
| `cch list` / `cch ls` | 列出账号及状态 |
| `cch start <account>` / `cch stop <account>` | 启动或关机 |
| `cch <account> [-- command args…]` / `cch attach <account> [-- command args…]` | 打开账号终端或执行命令。账号 ID 与子命令重名时使用 `attach` |
| `cch use [<account>]` | 查看或设置默认账号 |
| `cch claude [args…]` / `cch-claude [args…]` | 在选定账号内运行 Claude Code |
| `cch ssh-proxy <account>` | 为 SSH `ProxyCommand` 提供字节通道 |
| `cch plugin ls` | 列出已安装扩展及状态 |
| `cch plugin on <extension> [-a <account>]` / `cch plugin off <extension> [-a <account>]` | 启动或停止扩展 |
| `cch plugin use <extension> [-a <account>] [--force]` / `cch plugin unuse` | 让本机 Claude Code 接入扩展或还原设置 |
| `cch plugin add <archive.tar.gz>` / `cch plugin rm <extension>` | 安装本地扩展包或移除扩展 |

`cch p` 是 `cch plugin` 的简写。

### 接入宿主机 AI 客户端

在 Orca、Paseo 或 T3 Code 的自定义 Claude 可执行文件设置里填写 `~/.local/bin/cch-claude` 或 `/usr/local/bin/cch-claude`。可为每个工作区或 agent 设置 `CCH_ACCOUNT=<account-id>`，并行使用不同的隔离账号。该变量仅由宿主 CLI 读取，默认账号不变，也不会传入客机。

```bash
CCH_ACCOUNT=work ~/.local/bin/cch-claude --version
```

`cch-claude --version` 在 App 未运行或目标账号已停止时读取已校验的本地 Claude Code 缓存，无需启动 App 或客机。缓存缺失或校验失败时返回退出码 `125`。

在所选账号的「项目文件夹」卡片勾选 **Mac 同路径**，即可在账号环境中使用相同的 `/Users/<user>/…` 或 `/Volumes/…` 绝对路径。使用 Orca、Paseo 或 T3 Code 的外部 Git worktree 时，请同时共享 worktree 和主仓库所在的目录。共享目录必须互不重叠，可由同一个父目录覆盖两个位置。

### 桌面应用与扩展

在「扩展管理…」下载官方 Claude Desktop，再从对应账号的概览页点「打开」。装入该账号后显示「应用」页签，可用 `⌘4` 切换。桌面应用在所选账号环境中运行。

从菜单打开「扩展管理…」安装或更新官方服务扩展。在独立代理账号的概览页打开扩展行的开关。支持宿主接入的扩展可勾选「接入本机 Claude Code」，也可在运行时从「···」菜单复制地址与令牌，供客户端连接。
详见[扩展使用指南](docs/plugins-user-guide.md)和[扩展开发指南](docs/plugins-dev-guide.md)。

---

## 它能帮你解决什么问题？

1. **彻底不串号**：工作号、个人号、备用号同时开，每个账号都在独立小环境里，浏览器登录态和终端完全隔离。
2. **断线不漏真实 IP**：使用独立代理时，显式断网、代理进程退出或更换代理会在 1 秒内暂停联网。上游静默卡死由健康探测触发暂停，最长约 23 秒。整个过程绝不回退到本机直连。
3. **不碰你电脑里的其他文件**：你只授权哪几个项目文件夹，Claude 就只能看到哪几个，电脑上的个人文档、相册完全看不到。
4. **纯本地运行与加密迁移**：没有云端服务器，没有统计追踪；设口令即可将账号与代理连接信息一并加密导出备份，在新 Mac 点 **+** 或按 `⌘⇧R` 即可一键恢复（备份中的代理不可用时自动保留安全态并在恢复后重新绑定）。

---

## 常见疑问

**Q：占多少硬盘空间？**
- 首次准备时，App 显示组件下载总量。偏好设置可查看公共盘和下载缓存占用。
- 每多建一个账号采用 Mac 原生克隆技术，不会重复占满几 GB，只占该账号新增文件的空间。随时可在 **偏好设置（`⌘,`）** 里查看空间占用。

**Q：以后升级新版本，旧账号会丢吗？**
- 不会。升级新版 App 后，如果有新版运行环境，「偏好设置 → 运行环境」会提示更新；更新后现有账号继续独立运行，新建账号自动使用最新运行环境。

**Q：不想用了怎么彻底卸载？**
1. 退出 **cchouse**（`⌘Q`）。
2. 把「应用程序」里的 **cchouse** 拖进废纸篓。
3. 如需把所有账号环境和运行环境一起清掉，删除 `~/Library/Application Support/cchouse` 与 `~/.cchouse`。如果装过命令行工具，请从 `~/.local/bin` 或 `/usr/local/bin` 移除 cchouse 安装的 `cch` 和 `cch-claude` 链接。
- 卸载**绝不会删除**你自己 Mac 上的项目代码。

---

<details>
<summary><strong>技术架构、安全边界与从源码编译（开发者查看）</strong></summary>

### 架构概览

| 模块 | 技术栈 | 职责 |
| :--- | :--- | :--- |
| **macOS 客户端** | SwiftUI / AppKit + `Virtualization.framework` | macOS 原生 Liquid Glass 单窗口界面（`概览 \| 浏览器 \| 终端 \| 已装入时显示应用`）、VM 生命周期、VirtioFS 共享、剪贴板与中文输入桥接 |
| **零直连网关** | Rust `libcch_gateway.a`（进程内 C ABI）+ `cch-nethelper` | 用户态 TCP/DNS 协议栈（基于 Apache-2.0 `cm-netstack` 裁剪）、唯一 `VZFileHandleNetworkDeviceAttachment` 网卡、受控撤流 |
| **代理内核** | 固定版本 `Xray-core`（MPL-2.0 子进程） | 支持 SOCKS5、HTTP、VLESS、Trojan、Shadowsocks 与两跳加密前置链路 |
| **客机环境** | Debian 13 ARM64 + Chromium | 每账号独立 APFS `clonefile` VM；公共运行环境不含任何专有软件或凭据 |
| **宿主机 CLI** | Swift `cch` / `cch-claude` | 本地 Unix Socket 控制端（`cch use`、`cch claude`、`cch ssh-proxy`），两个入口链接到同一份可执行文件 |

### 安全与隔离边界

- **本地 `0600` 密钥存储**：代理链接与凭据仅以 `0600` 权限原子写入 `$CCHOUSE_HOME/secrets/<账号ID>.json`，绝不写入 `config.json`、日志、`argv`、诊断包或客机磁盘。
- **独立代理与本机网络（`VZNAT`）**：
  - **独立代理**经 `libcch_gateway.a` 强制零直连隔离，配置时锁定域名 `dial_ip`（运行时零宿主 DNS）。客机 DNS 和链路健康检查都经绑定节点，优先使用 TCP 53，受限时也可使用 TCP 443 上的标准 DNS。显式断网、代理进程退出或换节点在 1 秒内撤流。业务等待回包时，静默失联在 20 秒内判定，判定后在 1 秒内撤流。
  - **本机网络**显式走 macOS `VZNAT`，**不隔离出口 IP**（概览页「网络」卡片标明，随时可绑定独立代理）。使用本机网络的账号同在 macOS NAT 子网，可互访对方客机上监听的服务。
- **读写共享目录**允许客机改动宿主文件。客机写入的 `.git/hooks`、`.envrc` 或 `.vscode/tasks.json` 等文件，可能在宿主运行 Git、加载目录环境或运行 IDE 任务时被执行。
- **外部终端转义序列**在 TTY 模式下过滤客机输出中的 `OSC 52`、kitty 剪贴板序列（`OSC 5522` / `?5522`）、`OSC 1337` 和 `DCS` 透传序列。非 TTY 管道模式原样传递 stdout 和 stderr 字节。
- **SQLite 活库位置**：活跃的 SQLite 数据库请保留在客机本地盘（`~`），勿直接放在 VirtioFS 共享目录（`~/share/`）中，避免跨虚拟机文件锁冲突。
- **SSH 登录**：公共运行环境不包含构建机的任何 SSH 公钥；如需使用 `cch ssh-proxy`，请先将个人公钥写入客机 `~/.ssh/authorized_keys`。
- **老数据目录守卫**：`~/Library/Application Support/cchouse/` 使用 `layout-version=3`。布局 1、2、无标记非空目录及老 `cchouse-cli` 数据保持原件并拒启。

### 从源码编译

需要 Apple Silicon Mac（**macOS 14+**）、**Xcode 15+ / Swift 5.9+** 与 **Rust（stable）**。

```bash
bash scripts/ci-native.sh test
bash app/scripts/build-app.sh
```

### 发布验收

维护者发布操作见 [发布手册](docs/releases/README.md)。

### 开源协议与第三方声明

- `cchouse` 主体采用 **MIT License** 开源，详见 [LICENSE](LICENSE)。
- `rust/cch-gateway/` 保留上游 **Apache License 2.0**，详见 [rust/cch-gateway/LICENSE](rust/cch-gateway/LICENSE) 与 [rust/cch-gateway/MODIFICATIONS.md](rust/cch-gateway/MODIFICATIONS.md)。
- 全部第三方开源组件及 Debian GPL/LGPL 源码指引见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

</details>
