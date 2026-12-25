# cchouse

**Give Claude its own space on your Mac. Secure, stable and simple.** Of the files on your Mac, Claude inside an environment can only access the project folders you share. Once you bind your own proxy link, a disconnect takes the environment offline instead of switching to your Mac’s network. The browser and Claude Code are set up on first launch, so you just sign in.

**[Download for Mac](https://github.com/nana-fox/cchouse/releases/latest)** · [Three steps to start](#three-steps-to-start) · [Documentation (Chinese)](https://cchouse.app/docs/) · [Website](https://cchouse.app) · [中文](README.md)

Free and open source. No sign-up or telemetry. You need a Mac with an M-series chip, macOS 14 or later, and your own Claude account. The app interface is in Chinese.

<p align="center">
  <img src="docs/screenshots/overview.png" alt="Environment overview with sign-in status, network and shared project folders" width="900">
</p>

## Why cchouse

- **Secure**: each environment has its own system disk, so sign-in data and installed tools stay separate from your Mac. You decide which Mac project folders to share. Newly shared folders are readable and writable by default.
- **Stable**: once you bind your own proxy link, the environment uses only that route. When a disconnect is confirmed, it goes offline instead of switching to your Mac’s network. cchouse does not provide routes, and the exit IP depends on yours.
- **Simple**: install the app, create an environment and sign in to Claude. Use the browser and terminal in the app window. If you close the main window, the environment keeps running in the background.

## Three steps to start

1. **Install**. Download and open the `.dmg`, drag the cchouse app inside it into **Applications**, open it from there and wait for first-time setup to finish.
2. **Create an environment**. To try it out, choose **Local Network** (本机网络), which shares your Mac’s exit. Choose **Dedicated network** (独立网络) to use your own proxy link.
3. **Sign in to Claude**. For the web app, sign in under **Browser** (浏览器). For Claude Code, click **Sign in to Claude** (登录 Claude) and follow the prompts in the terminal. If you see a shell prompt instead, enter `claude`.

## Install or upgrade

Download the latest `.dmg` from [Releases](https://github.com/nana-fox/cchouse/releases/latest), open it and drag **cchouse** into **Applications**. Official builds are Developer ID signed and Apple notarized.

Alternatively, run the installer in Terminal. It verifies the download and attempts to install both `cch` and `cch-claude`.

```bash
curl -fsSL https://cchouse.app/install.sh | bash
```

Official builds check for app updates automatically once a day. You can also check manually via **cchouse → Check for Updates…** (cchouse → 检查更新…) or in **Settings** (设置), turn off **Check for updates automatically** (自动检查更新) at any time, or opt in to **Download automatically and install on quit** (自动下载，退出时安装). A new version may appear in an update window or as a reminder in the menu bar and Settings. Neither shuts down running environments. Official releases are notarized by Apple and signed with EdDSA. If you choose to update and restart now, cchouse waits for tasks such as backups and upgrades to finish, then asks before shutting down any running environments. If you choose to install on quit, save your work and let those tasks finish before quitting.

To upgrade manually with a `.dmg` or by re-running `install.sh`, save your work, back up important data and quit with `⌘Q`. Wait for the app to exit before replacing it or running the installer again.

## First use in detail

The labels below match the controls in the app.

1. Open cchouse and wait for system components and Claude Code setup to finish. If the download is interrupted, follow the prompt on screen. [Troubleshooting download issues (Chinese)](https://cchouse.app/docs/troubleshooting)
2. Click **New environment** (+ 新建环境) and enter a name. For **Dedicated network** (独立网络, the default), paste one network link, click **Test** (检测), check the exit and click **Create** (创建). You can also select **Local Network** (本机网络) or **Offline** (离线). If you already have a backup file or backup link, press `⌘⇧R` to restore.
3. For the web app, sign in to claude.ai in **Browser** (浏览器). For Claude Code, if you created the environment with network access, click **Sign in to Claude** (登录 Claude) on the final setup screen to open it directly in **Terminal** (终端). If you chose **Offline** (离线), click **Done** (完成), then **Bind network** (绑定网络) under **Overview → Network** (概览 → 网络). Once connected, enter `claude` at the shell prompt in **Terminal**. If it asks for authorization, press `⌘2` in the same environment, check the account and authorize. Press `⌘3` to see the result in Terminal.
4. To work on a project, go to **Overview → Folder access → Add folder** (概览 → 文件夹访问 → + 添加文件夹). The environment can read and write the folder.

The sidebar shows Overview, Browser and Terminal for the current environment. Use the switch next to the environment name to start or shut down the environment. Click the name to create or switch environments. When the sidebar is hidden, the name and the switch move to the top of the window. By default, installed apps and services appear under **Extensions** (扩展). Click the sliders next to the heading to manage them. The sidebar hides the group when there are no visible extensions. App settings are at the bottom of the sidebar.

The browser and Claude Code can use different accounts. Overview shows the Claude Code account first. If only the browser is signed in, it may show the web account instead. Some sign-in methods omit the email or plan. Cached usage in this environment may come from an earlier session.

To change folders in a connected terminal, choose **Copy Command** (复制命令) and paste the command at an empty shell prompt. Switching sidebar views keeps the session running. When the built-in Claude session ends, choose **New Terminal** (新开终端) to open a login shell. If you use custom shell settings, run `claude` there.

By default, the browser reopens your saved regular tabs after a normal shutdown or restart. Incognito tabs stay closed. A forced shutdown can lose tabs.

To install your first extension, select **Browse extensions** (浏览扩展) in Overview. You can always open **cchouse → Manage extensions** (扩展管理…) from the menu bar. All environments share the download cache on your Mac. After you click **Install** (安装) next to Claude, keep the extension manager open and confirm when the download finishes. If you are asked to restart the environment, save your work first. Closing its window can leave the app running. Click **Quit** (退出) next to it under **Overview → Extensions** (概览 → 扩展) to stop it.

Guides in Chinese · [Installation](https://cchouse.app/docs/installation) · [Quick start](https://cchouse.app/docs/quickstart) · [Project folders](https://cchouse.app/docs/workspace) · [Claude Desktop](https://cchouse.app/docs/extensions#claude-desktop)

<p align="center">
  <img src="docs/screenshots/terminal.png" alt="Claude Code running inside the built-in terminal" width="900">
</p>

### Use a Mac terminal

Leave the app open. In **Settings → Terminal command** (设置 → 终端命令 cch), click **Enable** (启用) if needed. Open a new terminal.

1. Run `cch list` and copy the actual environment ID from the first column.
2. Run `cch use` to check the default or `cch use <environment-id>` to set it. Replace the entire placeholder with the ID. If set, `CCH_ACCOUNT` takes precedence for Claude Code.
3. Change to an authorized project directory and run `cch claude`. If the command is missing, check the path shown in Settings.

External tools can use `cch-claude`. Service extensions require a bound dedicated network. Selecting **Connect local Claude Code** (接入本机 Claude Code) changes your Mac’s Claude Code settings to route via a local `ANTHROPIC_BASE_URL` (`127.0.0.1`) proxy; if you want maximum fidelity to official direct CLI behavior, run `claude` in the environment’s built-in terminal or `cch claude` in a Mac terminal instead.

Guides in Chinese · [CLI](https://cchouse.app/docs/cli) · [Integrations](https://cchouse.app/docs/integrations) · [Extensions](https://cchouse.app/docs/extensions)

## Network and data boundaries

- **Dedicated network** routes the environment through the bound network with no direct fallback. Different links can share an exit. Choose distinct exits and verify their IPs under **Overview → Network** (概览 → 网络). Binding a network prevents switching back to Local Network.
- **Local Network (`host_direct`)** isolates files and local workspace state only; it uses macOS `VZNAT`, **does not isolate your exit IP**, and has no disconnect protection. IPv6 is disabled in the environment by default. Other environments on the same NAT subnet may reach services that listen on the network. **Offline** disables environment networking until you bind a network. Folder access is controlled separately; clipboard sync is built in and gated by foreground focus.
- For dedicated networks, forwarding stops within one second of a pause, network switch, network-component exit or a change in the Mac’s network. While waiting for a response, silent loss is detected within 20 seconds of the first unanswered request. Forwarding stops within one second of confirmation. An idle green dot reflects the last known state.
- **In-environment CLI vs. local extension proxy**: Running `claude` in the built-in terminal or `cch claude` in a Mac terminal uses that environment’s own network. Only environments bound to a dedicated network use their own route and have disconnect protection. The exit IP depends on your route. Neither command alters `ANTHROPIC_BASE_URL` or exposes a local proxy endpoint on the Mac. Enabling **Connect local Claude Code** (接入本机 Claude Code) on a service extension forwards host requests through a local `127.0.0.1` proxy into the environment; the two paths have different isolation boundaries (see [Using extensions (Chinese)](docs/plugins-user-guide.md)).
- Environment settings are stored on the Mac. By default, official builds check `https://cchouse.app/appcast.xml` for updates every day over the Mac’s network, without sending a system profile. You can turn this off in **Settings**. The Mac also downloads components. Creating a backup link uploads the encrypted backup, its size and its checksum. Browsers, Claude and other tools make requests to the services you use.
- New shares allow read and write access by default. Share only necessary folders. Files written by the environment, including `.git/hooks`, `.envrc` and `.vscode/tasks.json`, may run on the host when you use Git, load an environment or run IDE tasks.
- When you share another folder while a terminal is connected to the same environment, Overview and the updated `cch` prompt you to save your files or wait for commands to finish. You may need to re-enter the project directory and reopen files in existing terminals.
- If a shared folder is replaced at the same path, run `cch attach <environment-id>` at the shared root and confirm to keep its name and permissions. For a sensitive location, or if no confirmation appears, check the folder under **Overview → Folder access** (概览 → 文件夹访问) and reauthorize it there. Until you reauthorize a read-only share, `cch` blocks new shares from its parent folders and subfolders. If only the Unicode representation changed, or only capitalization changed on a case-insensitive volume, reauthorize it in **Folder access**.
- **Scope boundary**: cchouse provides isolated environments. With a dedicated network, a disconnect never falls back to a direct connection. You manage your own Claude account and billing.

## Back up and restore

Click the environment name and choose **Manage environment → Export backup** (管理环境 → 导出备份) to save a `.cchbackup` file locally or create a one-time backup link (this uploads the encrypted backup, its size and its checksum, but never the password; you can revoke the link until it is used). Keep the password safe. The encrypted file includes environment settings, available Claude Code and browser data, and bound network connection details.

**The backup excludes** desktop app installation records, data and logins, as well as service extension data and other files inside the environment. Save work files separately. Mac project folders stay on the Mac.

Press `⌘⇧R` to restore, paste a backup link or select a backup file, and enter the password. The preview lists Claude Code and browser data separately. **Included** may mean just settings or bookmarks. You may need to sign in again. Selecting **Skip browser data** (跳过浏览器资料) leaves it out of this restore.

Reauthorize project folders. Local Network environments restore offline by default. Rebind an unavailable network. Verify the result before deleting the original.

## Uninstall safely

1. Save your work and verify your backups. If you connected local Claude Code, uncheck **Connect local Claude Code** (接入本机 Claude Code) and confirm that the previous settings are restored.
2. If installed, remove the CLI via **Settings → Terminal command → Remove** (设置 → 终端命令 cch → 移除). Press `⌘Q`, wait for cchouse to quit and move the app to the Trash. This leaves environment data and separately stored Mac projects in place.
3. To erase environments permanently, verify the actual data directory first. The default is `~/Library/Application Support/cchouse` unless overridden by `CCHOUSE_HOME`. Remove only data you have backed up and identified as belonging to this installation. **Never delete all of `~/.cchouse` or remove commands by name alone.**

Guides in Chinese · [Network](https://cchouse.app/docs/network) · [Backups](https://cchouse.app/docs/backup) · [Uninstall](https://cchouse.app/docs/installation#彻底卸载) · [Troubleshooting](https://cchouse.app/docs/troubleshooting)

## Shortcuts and troubleshooting

| Shortcut | Action |
| --- | --- |
| `⌘N` | New environment |
| `⌘⇧R` | Restore environment from backup |
| `⌘1` / `⌘2` / `⌘3` / `⌘4` | Switch between Overview / Browser / Terminal / App (shown when a desktop app is installed) |
| `⌘,` | Open Settings |
| `⌘0` | Bring the **cchouse 主窗口** (main window) forward (resets font size while the built-in terminal is active) |
| `⌘+` / `⌘-` / `⌘0` (built-in terminal) | Zoom in / zoom out / reset built-in terminal font size |
| `⌃⌘S` / `⌃⌘F` | Toggle sidebar / toggle full screen |
| `Ctrl-V` (in Mac terminal `cch`) | Paste clipboard image into the active environment terminal |
| `⌘Q` | Shut down running environments and quit; save your work first |

- **Download interrupted or slow**: If the initial download is slow, wait or click **Pause download** (暂停下载). Once it pauses or fails, use the button shown on screen: **Resume download** (继续下载), **Download again** (重新下载) or **Retry** (重试). See [Troubleshooting (Chinese)](https://cchouse.app/docs/troubleshooting) for mirror and network checks.
- **Signed in via Browser, but CLI is signed out**: Browser and Claude Code sign-in states are separate. Open **Terminal** (终端) and run `claude` to sign in to the CLI.
- **Network disconnected banner**: Dedicated-network environments pause traffic automatically on loss. Click **Retry** (重试) in the banner, or **Replace** (更换) to switch to another link. If the banner only shows **Restart** (重启), save your work first.
- **`cch` not found or cannot reach the app**: Keep cchouse open, confirm **Settings → Terminal command** (设置 → 终端命令 cch) is enabled, verify your `PATH`, and copy the environment ID from the first column of `cch list`.
- **Collecting diagnostics**: Use **Help → Export Diagnostics…** (帮助 → 导出诊断包…) to generate a redacted diagnostics bundle when filing a [GitHub Issue](https://github.com/nana-fox/cchouse/issues).

## Development and security

The SwiftUI/AppKit client runs Debian ARM64 environments through Virtualization.framework. APFS copy-on-write clones initially share disk blocks. New files and edits consume space. Disk totals may include shared blocks.

- A dedicated-network or offline environment’s only network interface connects to the Rust `libcch_gateway.a` gateway. Xray-core supports SOCKS5, HTTP(S), VLESS, VMess, Trojan and Shadowsocks. Network credentials are written atomically to separate secret files with mode `0600`.
- The CLI filters clipboard and other terminal escape sequences only for TTY sessions with terminal output. Pipes pass raw bytes. For `cch ssh-proxy`, add your public key to `~/.ssh/authorized_keys` inside the environment first.
- Keep live SQLite databases on the environment disk. The current layout is version 3. Nonempty unmarked directories, newer layouts, and legacy `cchouse-cli` data are refused untouched; for early preview layouts (1/2), the app still refuses to load them in place and offers a one-click option to archive the original directory aside and start fresh.

Install Xcode and Python 3 on an Apple Silicon Mac. Use rustup to install stable Rust. Run these commands from the repository root.

```bash
bash scripts/ci-native.sh test
bash app/scripts/build-app.sh
```

Developer docs in Chinese · [Reference](https://cchouse.app/docs/reference) · [Extension development](docs/plugins-dev-guide.md) · [Release runbook](docs/releases/README.md)

## License

cchouse uses the [MIT License](LICENSE). The gateway retains the upstream [Apache 2.0 license](rust/cch-gateway/LICENSE) with a [record of changes](rust/cch-gateway/MODIFICATIONS.md). See [third-party notices and source information](THIRD_PARTY_NOTICES.md).
