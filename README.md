# cchouse

[English](README.en.md)

**在一台 Mac 上同时开多个独立的 Claude 账号——每个账号都有自己的浏览器、终端和网络环境，互不串号。**

专为 M 系列芯片 Mac（M1 / M2 / M3 / M4，macOS 14+）打造。纯本地运行，免费开源，不用注册，不上传任何数据。

<p align="center">
  <img src="docs/screenshots/overview.png" alt="cchouse 主界面：多账号状态、Claude 额度、独立 IP 与共享项目文件夹" width="900">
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
打开 Mac 自带的「终端」，粘贴下面这行回车（自动下载、校验安装包、装好 App，并可按提示开启 `cch` 命令行工具）：

```bash
curl -fsSL https://raw.githubusercontent.com/nana-fox/cchouse/main/install.sh | bash
```

---

## 装完怎么用？（3 步上手）

### 第 1 步：准备运行环境（仅第一次）
第一次打开 **cchouse**，主页面显示 **正在准备 cchouse**，自动下载并校验运行环境（约 577 MB），然后通过 Mac 的网络准备 Claude Code。所有账号共用已准备的底包和宿主 Claude Code 只读缓存。准备期间等进度完成即可。如果下载中断，可在同一页面重试。

### 第 2 步：新建账号
给账号起个名字（支持中文，比如「工作号」或「个人号」），选择联网方式：
- **没有代理节点？** 直接选 **先用本机网络**，立刻就能用上全部功能；以后有了节点随时可以一键绑定。
- **有独立代理节点？** 选 **绑定固定节点（更安全）**，把你的节点链接（`vless://`、`trojan://`、`ss://`、`socks5://`）粘进去即可。软件会自动检测网络是否通畅、会不会漏本机 IP。

### 第 3 步：在终端登录 Claude Code，开始写代码
1. 点 **打开终端**（或概览页里的 **在终端中登录**），输入 `claude` 回车。Claude Code 从宿主只读缓存启动，并在内置隔离浏览器中打开授权页面。如果客机提示宿主尚未准备好 Claude Code，请回到 **偏好设置（`⌘,`）→ 运行环境** 下载 Claude Code，再回到终端重试。
2. 在 **概览** 页点 **项目文件夹 → 添加**，选你要写代码的本机项目文件夹，即可在终端里直接读写。

<p align="center">
  <img src="docs/screenshots/terminal.png" alt="cchouse 内置终端运行 Claude Code" width="900">
</p>

> **习惯用自己的 Mac 终端（iTerm2 / Ghostty / 系统终端）？**
> 在菜单栏打开 **偏好设置（`⌘,`）**，点一下安装 `cch` 命令，以后在任何项目目录里直接敲：
> ```bash
> cch use work     # 切到 work 账号
> cch claude       # 直接在这个目录启动 Claude Code
> ```

---

## 它能帮你解决什么问题？

1. **彻底不串号**：工作号、个人号、备用号同时开，每个账号都在独立小环境里，浏览器登录态和终端完全隔离。
2. **断线不漏真实 IP**：绑定固定节点后，显式断网、代理进程退出或换节点会在 1 秒内撤流。上游静默卡死由健康探测触发断网，最长约 23 秒。整个过程绝不回退到本机直连。
3. **不碰你电脑里的其他文件**：你只授权哪几个项目文件夹，Claude 就只能看到哪几个，电脑上的个人文档、相册完全看不到。
4. **纯本地运行**：没有云端服务器，没有订阅费，你的账号和节点信息只存在自己电脑上。

---

## 常见疑问

**Q：占多少硬盘空间？**
- 共享运行环境下载约 **577 MB**（解压后约 1.5–2 GB）。
- 每多建一个账号采用 Mac 原生克隆技术，不会重复占满几 GB，只占该账号新增文件的空间。随时可在 **偏好设置（`⌘,`）** 里查看空间占用。

**Q：以后升级新版本，旧账号会丢吗？**
- 不会。升级新版 App 后，如果有新版运行环境，「偏好设置 → 运行环境」会提示更新；更新后点账号的 **升级环境**，会自动保留你的 Claude Code 登录态、共享文件夹和固定节点配置（内置浏览器重新登录一下即可）。

**Q：不想用了怎么彻底卸载？**
1. 退出 **cchouse**（`⌘Q`）。
2. 把「应用程序」里的 **cchouse** 拖进废纸篓。
3. 如需把所有账号环境和运行环境一起清掉，删除 `~/Library/Application Support/cchouse` 与 `~/.cchouse`（如果装过命令行工具，再删掉 `~/.local/bin/cch` 或 `/usr/local/bin/cch`）。
- 卸载**绝不会删除**你自己 Mac 上的项目代码。

---

<details>
<summary><strong>技术架构、安全边界与从源码编译（开发者查看）</strong></summary>

### 架构概览

| 模块 | 技术栈 | 职责 |
| :--- | :--- | :--- |
| **macOS 客户端** | SwiftUI / AppKit + `Virtualization.framework` | 单窗口一体化界面（`概览 \| 浏览器 \| 终端`）、VM 生命周期、VirtioFS 共享、剪贴板与中文输入桥接 |
| **零直连网关** | Rust `libcch_gateway.a`（进程内 C ABI）+ `cch-nethelper` | 用户态 TCP/DNS 协议栈（基于 Apache-2.0 `cm-netstack` 裁剪）、唯一 `VZFileHandleNetworkDeviceAttachment` 网卡、受控撤流 |
| **代理内核** | 固定版本 `Xray-core`（MPL-2.0 子进程） | 支持 VLESS、Trojan、Shadowsocks 与两跳加密前置链路 |
| **客机环境** | Debian 13 ARM64 + Chromium | 每账号独立 APFS `clonefile` VM；公开底包不含任何专有软件或凭据 |
| **宿主机 CLI** | Swift `cch` | 本地 Unix Socket 控制端（`cch use`、`cch claude`、`cch ssh-proxy`） |

### 安全与隔离边界

- **本地 `0600` 密钥存储**：代理链接与凭据仅以 `0600` 权限原子写入 `$CCHOUSE_HOME/secrets/<账号ID>.json`，绝不写入 `config.json`、日志、`argv`、诊断包或客机磁盘。
- **固定节点 vs. 本机网络（`VZNAT`）**：
  - **固定节点**经 `libcch_gateway.a` 强制零直连隔离，配置时锁定域名 `dial_ip`（运行时零宿主 DNS）。显式断网、代理进程退出或换节点在 1 秒内撤流。上游静默卡死等健康探测触发断网，最长约 23 秒，期间绝不回退直连。
  - **本机网络**显式走 macOS `VZNAT`，**不隔离出口 IP**（概览页「网络」卡片标明，随时可升级为固定节点）。使用本机网络的账号同在 macOS NAT 子网，可互访对方客机上监听的服务。
- **读写共享目录**允许客机改动宿主文件。客机写入的 `.git/hooks`、`.envrc` 或 `.vscode/tasks.json` 等文件，可能在宿主运行 Git、加载目录环境或运行 IDE 任务时被执行。
- **SQLite 活库位置**：活跃的 SQLite 数据库请保留在客机本地盘（`~`），勿直接放在 VirtioFS 共享目录（`~/share/`）中，避免跨虚拟机文件锁冲突。
- **SSH 登录**：公开底包不包含构建机的任何 SSH 公钥；如需使用 `cch ssh-proxy`，请先将个人公钥写入客机 `~/.ssh/authorized_keys`。
- **老数据目录守卫**：`~/Library/Application Support/cchouse/` 带 `layout-version` 标记；遇到无标记非空目录或老 `cchouse-cli` 布局会直接拒绝启动，绝不覆盖数据。

### 从源码编译

需要 Apple Silicon Mac（**macOS 14+**）、**Xcode 15+ / Swift 5.9+** 与 **Rust（stable）**。

```bash
# 1. 编译 Rust 零直连网关静态库与探测工具
cd rust && cargo build --release && cd ..

# 2. 运行 Swift 单元测试
cd app && swift test && cd ..

# 3. 打包并签名 app/build/cchouse.app
./app/scripts/build-app.sh

# 4. （可选）本地构建并导出 .tar.zst 系统底包
./guest-image/build.sh && ./guest-image/export-release.sh
```

### 发布验收

正式 App 由 `scripts/release.sh` 发布。默认的 `--dry-run` 清理重编并按档位验证本机开发镜像。正式发布时，从干净的候选提交运行以下命令，并配置团队 `LTLULSL8A2` 的 `CODESIGN_IDENTITY` 和 `NOTARY_PROFILE`。将 `VERSION` 设为候选版本号，`NOTES` 设为已定稿的发布说明文件。仅在显式开发测试中设置 `CCH_ALLOW_ADHOC=1`。一键安装在该标志下跳过公证与发布团队检查，仍校验文件摘要及 App 签名完整性。

```bash
evidence="$(mktemp -d "${TMPDIR:-/tmp}/cchouse-release-evidence.XXXXXX")"
mkdir -m 700 "$evidence/fresh-install" "$evidence/previous-base-upgrade"
scripts/release.sh "$VERSION" --publish --wait-for-m1 --m1-evidence "$evidence" --notes-file "$NOTES"
```

正式发布要求候选等于最新的 `origin/main`，且同一提交的 `ci.yml` push 运行已通过。脚本以最近一次公开发版到候选的完整差异判档，可加 `--tier heavy` 升档。light 发布在签名前写入请求的版本号，并从最终 DMG 自动跑空目录首装和上一版官方底包验证，生成 `release-smoke.json`。heavy 发布的源码 plist 须已改到候选版本，沿用真机 L2 和截图。

脚本打印公证后 DMG 的路径和 SHA-256，轮询证据目录。默认等 3600 秒，可用 `--evidence-timeout` 修改。heavy 在另一台 Apple Silicon Mac 的同提交 checkout 上执行 L2。把回执和截图交到发布终端创建的私有目录。

```bash
CCH_GATE_DMG="$DMG" CCH_GATE_BASE_ARCHIVE="$ARCHIVE" CCH_GATE_NODES="$NODES" \
  CCH_GATE_REPORT_DIR="$evidence" scripts/m1-gate.sh L2
```

`ARCHIVE` 指向候选 App 锁定的官方 `.tar.zst` 底包，`NODES` 指向私有节点文件。L2 按候选 App 的 SHA-256 解包并验证 raw/EFI 和 manifest 版本。L2 生成 `m1-result.json` 和扫描过的 `m1-result.md`。用隔离数据目录验证 README 首装及上一版真实底包和旧账号升级，确认旧账号能启动并保留 Claude Code 登录态。将两项通过的关键截图分别保存到 `fresh-install/` 和 `previous-base-upgrade/`。证据齐全且校验通过后脚本自动继续。验收记录会写入 CI run ID、L2 报告摘要及截图文件名和 SHA-256，L2 报告作为发布附件。

脚本将通过隐私扫描的说明写入草稿，回读说明和附件后再公开 Release。带后缀的版本发布为预发布版。正式版只有在版本号达到当前 Latest 时才会接替 Latest。失败时先删除本次草稿，然后按对象 ID 删除本次远端和本地标签，保留本地已验收文件。若网络或权限阻断清理，按错误中给出的发布标记与标签对象 ID 检查远端。确认仍是本次草稿后删除草稿，再删除对象 ID 匹配的标签。若丢失响应时 Release 已公开，保留已完整验证的发布。

### 开源协议与第三方声明

- `cchouse` 主体采用 **MIT License** 开源，详见 [LICENSE](LICENSE)。
- `rust/cch-gateway/` 保留上游 **Apache License 2.0**，详见 [rust/cch-gateway/LICENSE](rust/cch-gateway/LICENSE) 与 [rust/cch-gateway/MODIFICATIONS.md](rust/cch-gateway/MODIFICATIONS.md)。
- 全部第三方开源组件及 Debian GPL/LGPL 源码指引见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

</details>
