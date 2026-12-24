# cchouse

**一台 Mac，同时用多个 Claude 账号。** 工作号、个人号各有自己的浏览器、终端和登录状态，互不串号，切换不用重新登录。

**[下载 Mac 版](https://github.com/nana-fox/cchouse/releases/latest)** · [三步上手](#三步上手) · [使用文档](https://cchouse.app/docs/) · [官网](https://cchouse.app) · [English](README.en.md)

免费开源，无需注册，无统计追踪。需要 M 系列芯片的 Mac、macOS 14 及以上，以及你自己的 Claude 账号。

<p align="center">
  <img src="docs/screenshots/overview.png" alt="cchouse 概览中的环境、登录状态、网络和项目文件夹" width="900">
</p>

## 适合谁

- **有多个 Claude 账号**：每个账号住在自己的隔离环境里，可以同时在线。
- **想给账号固定出口**：可为每个环境绑定独立网络，断线就暂停联网，不走本机直连。
- **不想让工具看到整台 Mac**：环境只能读写你授权的项目文件夹。

## 三步上手

1. **安装**。下载并双击打开 `.dmg`，把里面的 cchouse 拖到「应用程序」，再从那里打开，等待首次准备完成。
2. **新建环境**。想先试试就选「本机网络」，与 Mac 共用出口。需要独立出口时选「独立网络」。
3. **登录 Claude**。网页版在「浏览器」登录。Claude Code 点「登录 Claude」后按终端提示操作。如果打开的是命令提示符，输入 `claude`。

## 安装与升级

从 [Releases](https://github.com/nana-fox/cchouse/releases/latest) 下载最新的 `.dmg`，双击打开，将 **cchouse** 拖到「应用程序」。正式版使用 Developer ID 签名并经 Apple 公证。

也可在终端运行安装脚本。脚本校验安装包并尝试安装 `cch` 和 `cch-claude` 命令。

```bash
curl -fsSL https://cchouse.app/install.sh | bash
```

正式版默认每天自动检查一次应用更新，也可通过菜单栏「cchouse → 检查更新…」或在「设置」手动检查、随时关闭「自动检查更新」，或按需开启「自动下载，退出时安装」。发现新版本时采用温和提醒（在菜单栏和设置中提示，不打断运行中的环境）；更新包经 Apple 公证与 EdDSA 签名双重校验，重启更新前会先安全关闭运行中的环境，若有备份、升级或安装任务正在进行则自动推迟至完成后再更新。

如需手动下载 `.dmg` 或重新运行 `install.sh` 升级，请先保存工作、备份重要资料，按 `⌘Q` 等待退出，再替换 App 或重新运行脚本。[安装指南](https://cchouse.app/docs/installation)

## 第一次使用：详细步骤

1. 打开 cchouse，等待系统组件和 Claude Code 准备完成。下载中断时按页面提示继续或重试。[排查下载问题](https://cchouse.app/docs/troubleshooting)
2. 点「+ 新建环境」，填写名称。默认「独立网络」需粘贴单条网络链接，点「检测」，核对出口后点「创建」。也可选「本机网络」或「离线」。已有备份文件或备份链接可按 `⌘⇧R` 恢复。
3. 使用网页版时，在「浏览器」登录 claude.ai。使用 Claude Code 时，点「登录 Claude」会直接在「终端」打开它。如果终端停在命令提示符，输入 `claude`。终端提示授权时，在同一环境按 `⌘2` 查看浏览器，核对账号后授权，再按 `⌘3` 返回终端查看结果。需要读写代码时，在「概览 → 文件夹访问」点「+ 添加文件夹」。
4. 首次安装时，在当前环境的「概览」点「浏览扩展」。也可随时从菜单栏「cchouse → 扩展管理…」进入。多个环境共用本机下载缓存。点击 Claude 的「安装」完成缓存后，会自动衔接一次确认并装入当前环境（内存和 CPU 会按用途在开机时自动分配；若环境正在运行，会提示重启一次以增加内存）。关闭窗口后应用可能仍在运行，可在「概览 → 扩展」点它旁边的「退出」。

侧栏显示当前环境的概览、浏览器和终端。环境名右侧的开关用来启动和关机。点环境名可以新建或切换环境。收起侧栏后，环境名和开关显示在窗口顶部。没有可见扩展时，侧栏隐藏扩展分组。已安装的应用和服务默认显示在「扩展」下方，点分组右侧的调节图标可管理扩展。应用设置在侧栏底部。

网页和 Claude Code 可以登录不同账号。概览只显示 Claude Code 能确认的账号资料。某些登录方式不提供邮箱或套餐。查看本环境缓存的用量时，请留意它可能来自先前的会话。

在已连接的终端选择项目目录后，点「复制命令」，回到空白的 Shell 提示符后再粘贴执行。切换工作区页面会保留当前会话。内置 Claude 退出后，点「新开终端」打开普通 Shell。依赖自定义 Shell 配置时，请在这里手动运行 `claude`。

正常关机或重启后，再打开同一环境，浏览器默认恢复上次保留的普通标签页。隐身页不会恢复，强制退出时可能丢失页面。

[快速开始](https://cchouse.app/docs/quickstart) · [授权项目文件夹](https://cchouse.app/docs/workspace) · [Claude Desktop](https://cchouse.app/docs/extensions#claude-desktop)

<p align="center">
  <img src="docs/screenshots/terminal.png" alt="cchouse 内置终端运行 Claude Code" width="900">
</p>

### 从 Mac 终端运行

保持 App 打开。在「设置 → 终端命令 cch」点「启用」，新开终端运行 `cch list`，从首列复制实际环境 ID。用 `cch use` 查看默认环境，用 `cch use <环境ID>` 设置默认环境（用实际 ID 替换整个占位符）。进入已授权的项目目录后运行 `cch claude`；如果提示找不到命令，请对照设置中显示的路径检查 `PATH`。设置了 `CCH_ACCOUNT` 时优先使用该环境。

外部工具可调用 `cch-claude`。服务扩展需在已绑定独立网络的环境中开启。勾选「接入本机 Claude Code」会通过本地 `ANTHROPIC_BASE_URL`（`127.0.0.1`）代理修改 Mac 上的 Claude Code 设置；若希望尽量贴近官方 CLI 直连行为，建议优先在环境内置终端或通过 `cch claude` 在环境内运行。

[CLI 命令](https://cchouse.app/docs/cli) · [外部工具接入](https://cchouse.app/docs/integrations) · [扩展管理](https://cchouse.app/docs/extensions)

## 网络与数据边界

- **独立网络**只走绑定的网络，断开时暂停联网，不回退直连。不同线路可能共用出口，需隔离 IP 时请选不同出口，并在「概览 → 网络」核对。绑定网络后不能改回本机网络。
- **本机网络（`host_direct`）**仅隔离环境内的文件与本地工作状态，通过 macOS `VZNAT` 共享 Mac 出口，**不隔离出口 IP**，也不提供零直连断网保护；其出口 IP 与 IPv6 行为完全取决于 Mac 本机的网络或代理配置。同一 NAT 子网的环境可互访监听服务。**离线**禁用环境联网，之后可绑定网络。文件夹授权另行控制，剪贴板同步内置开启并受前台焦点保护。
- 暂停、更换环境网络、网络组件退出或 Mac 换网后，独立网络在 1 秒内停止转发。上游静默失联时，从首笔等待回包的业务请求起 20 秒内判定，确认后 1 秒内停止转发。空闲时绿点表示最近状态。[网络设置与检测](https://cchouse.app/docs/network)
- **环境内运行与扩展本机接入**：在环境内置终端或通过 `cch claude` 运行时，请求走该环境自己的网络。固定出口和断线保护只适用于已绑定独立网络的环境。这两种方式都不修改 `ANTHROPIC_BASE_URL`，也不在 Mac 暴露本地代理入口；服务扩展的「接入本机 Claude Code」则经本地 `127.0.0.1` 代理将本机请求转发进环境，二者隔离边界不同（详见[使用扩展](docs/plugins-user-guide.md)）。
- 环境配置保存在本机。正式版客户端默认每天通过 Mac 本机网络向 `https://cchouse.app/appcast.xml` 自动检查一次更新（仅带常规 User-Agent，不收集设备或系统画像 `SUEnableSystemProfiling=NO`，不经过任何环境网关；可在「设置」随时关闭）。此外，Mac 会联网下载组件、生成备份链接时上传加密后的备份文件，环境内的浏览器、Claude 和其他工具会向所用服务发送请求。
- 新添加的项目文件夹默认允许读写。请只授权需要的目录。环境写入的 `.git/hooks`、`.envrc` 和 `.vscode/tasks.json` 等文件可能在 Mac 上被执行。
- 给已有终端连接的环境添加文件夹时，概览和新版 `cch` 会提醒你先保存文件或等命令结束。继续后，旧终端可能需要重新进入项目并重新打开文件。
- 文件夹被移走并在原路径重建后，在共享根目录运行 `cch attach <环境ID>` 并确认，可保留原共享名称和权限。如果是敏感位置，或没有出现确认提示，请到「概览 → 文件夹访问」核对目录并重新授权。只读共享失效后，`cch` 会阻止从其上级或子目录新增共享。如果重建时只改了名称的 Unicode 写法，或在不区分大小写的卷上只改了大小写，请在「文件夹访问」中重新授权。
- **职责边界**：cchouse 提供隔离环境与零直连网络路由；Claude 账号的注册、计费与支付环境卫生由用户自行负责。

## 备份、恢复与卸载

点击左上角的环境名，选择「管理环境 → 导出备份」。备份用密码加密环境配置、已有的 Claude Code 和浏览器资料及已绑定的网络连接信息。可「保存到本机…」得到 `.cchbackup` 备份文件，或「生成备份链接」换取一条一次性链接在其他设备按 `⌘⇧R` 粘贴恢复（只上传密文，密码不离开本机，可撤销）。**不包含桌面应用的安装记录、资料和登录状态、服务扩展数据或环境内其他文件**。请另存工作文件，妥善保管密码。

恢复预览分别列出「Claude Code 资料」和「浏览器资料」。**已包含**可能只代表有配置或书签，恢复后仍可能需要重新登录。若勾选「跳过浏览器资料」，本次不会恢复这部分资料。

Mac 项目文件夹不会复制，恢复后需重新授权。原本机网络环境默认离线恢复，备份中的网络不可用时需重新绑定。确认恢复结果后再删除原件。[备份与恢复](https://cchouse.app/docs/backup)

1. 卸载前先保存工作并核对备份。若接入过本机 Claude Code，请取消勾选并确认原设置已恢复。
2. 在「设置 → 终端命令 cch」点「移除」（如已安装）。按 `⌘Q`，等应用退出后将它移到废纸篓。环境数据和另行存放的 Mac 项目文件夹都会保留。
3. 如需永久清空环境，先核对实际数据目录。默认是 `~/Library/Application Support/cchouse`，自定义时以 `CCHOUSE_HOME` 为准。只清理确认属于此次安装且已备份的数据。**不要整删 `~/.cchouse`，不要按名称删除同名命令。** [卸载指南](https://cchouse.app/docs/installation#彻底卸载)

## 快捷键与常见排障

| 快捷键 | 功能 |
| --- | --- |
| `⌘N` | 新建环境 |
| `⌘⇧R` | 从备份恢复环境 |
| `⌘1` / `⌘2` / `⌘3` / `⌘4` | 切换概览 / 浏览器 / 终端 / 应用（已装入桌面应用时显示） |
| `⌘,` | 打开设置 |
| `⌘0` | 唤出「cchouse 主窗口」（处于运行中的内置终端页时改为重置终端字号） |
| `⌘+` / `⌘-` / `⌘0`（内置终端） | 放大 / 缩小 / 重置内置终端字号 |
| `⌃⌘S` / `⌃⌘F` | 显示或隐藏侧边栏 / 切换全屏 |
| `Ctrl-V`（外部终端 `cch`） | 将剪贴板图片粘贴到当前环境终端 |
| `⌘Q` | 安全关闭运行中的环境并退出 |

- **下载中断或速度慢**：首启下载支持断点续传，可直接点「继续下载」或「重试」；完整排查见[排查下载问题](https://cchouse.app/docs/troubleshooting)。
- **浏览器已登录但终端提示未登录**：内置浏览器与终端中的 Claude Code 登录状态相互独立，请在「终端」运行 `claude` 完成 CLI 授权。
- **提示「网络已断开，已暂停联网」**：独立网络断线后会主动停网保护，点横幅右侧「重试」，或点「更换」切换可用线路。横幅只有「重启」时，先保存工作再点。
- **Mac 终端提示找不到 `cch` 或连不上应用**：先保持 cchouse 运行，在「设置 → 终端命令 cch」确认已启用并核对 `PATH`；运行 `cch list` 复制首列环境 ID（而非中文显示名）。
- **定位异常问题**：通过菜单栏「帮助 → 导出诊断包…」生成脱敏诊断包，附在 [GitHub Issues](https://github.com/nana-fox/cchouse/issues) 反馈。

## 开发与安全

SwiftUI / AppKit 客户端通过 Virtualization.framework 运行 Debian ARM64 环境。APFS 写时复制让环境磁盘初始共享数据块，新增或改写文件都会增加占用，磁盘统计可能包含共享块。

- 独立网络和离线环境的唯一网卡接入 Rust `libcch_gateway.a`。网络转发由 Xray-core 提供，支持 SOCKS5、HTTP(S)、VLESS、VMess、Trojan 和 Shadowsocks 等。网络凭据以 `0600` 权限原子写入独立的密钥文件。
- 仅当会话使用 TTY 且输出也是终端时，CLI 才过滤剪贴板等终端转义序列。管道模式透传原始字节。使用 `cch ssh-proxy` 前需在环境内的 `~/.ssh/authorized_keys` 添加个人公钥。
- 活跃的 SQLite 数据库请放在环境磁盘上。当前数据布局为 3，无标记的非空目录、高于 3 的布局及旧 `cchouse-cli` 数据会被保留并拒绝启动；检测到早期测试版布局（1/2）时拒绝直接加载，但提供「保留旧数据并全新开始」将旧目录原样重命名保留在同级位置后初始化新目录。

在 Apple Silicon Mac 上安装 Xcode、Python 3 和 Rust（rustup，stable），在仓库根目录运行以下命令。

```bash
bash scripts/ci-native.sh test
bash app/scripts/build-app.sh
```

[完整参考](https://cchouse.app/docs/reference) · [扩展开发](docs/plugins-dev-guide.md) · [发布手册](docs/releases/README.md)

## 许可证

主体采用 [MIT](LICENSE)。网关保留上游 [Apache 2.0](rust/cch-gateway/LICENSE) 和[修改记录](rust/cch-gateway/MODIFICATIONS.md)。详见[第三方声明与源码指引](THIRD_PARTY_NOTICES.md)。
