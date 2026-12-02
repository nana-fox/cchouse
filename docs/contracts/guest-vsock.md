# 宿主 ↔ 客机 vsock 协议契约（M1 冻结版）

本契约定义宿主 App（`app/`）与客机守护进程 `cch-guestd`（`rust/cch-guestd/`）通过 `VZVirtioSocketDevice` 通信的端口分配与报文格式。

## 1. 端口分配表

| vsock 端口 | 方向（连接发起方） | 用途 |
|---|---|---|
| `1024` | 宿主 → 客机 | **控制与遥测长连接**（就绪、剪贴板、`⌘⇧I` 粘贴、OAuth URL 通知、VirtioFS 缓存刷新、Claude 状态查询） |
| `1025` | 宿主 → 客机 | **交互式 PTY 会话**（每个终端标签或 `cch <账号>` 建立一条独立 vsock 连接） |
| `1026` | 宿主 → 客机 | **SSH TCP 透明转发**（`cch ssh-proxy <账号>` 透传至客机 `127.0.0.1:22`） |
| `1028` | 预留 | 预留给后续「宿主机无缝切换客机 Claude Code」桥接通道，M1 暂不实现 |

> 所有端口仅由客机 `cch-guestd` 监听 `VMADDR_CID_ANY`；宿主侧按账号隔离 `VZVirtioSocketDevice`，不会跨 VM 串线。

## 2. 端口 `1024`：控制通道协议（NDJSON）
- 编码：UTF-8，每条消息一行 JSON + `\n`（单行最大 2 MiB，避免剪贴板超限）。
- 每条请求带 `id`（字符串，可递增），响应带相同 `id` 与 `ok: bool`。客机主动推送的事件不含 `id`，带 `event` 字段。

### 2.1 宿主 → 客机请求（Request）
| `op` | 参数 | 语义与返回 |
|---|---|---|
| `ping` | 无 | 返回 `{id, ok:true, version, gui_ready:bool, uptime_ms}` |
| `clipboard_set` | `text: string`（≤1 MiB） | 写入客机 X11 `CLIPBOARD`（UTF8_STRING），不回推给宿主 |
| `paste_text` | `text: string`（≤64 KiB） | `⌘⇧I` 中文输入：暂存原客机剪贴板 → 写入 `text` → `xdotool key --clearmodifiers ctrl+v` → 恢复原剪贴板 |
| `open_url` | `url: string`（仅允许 `http://` 或 `https://`） | 在客机 Chromium 中打开新标签页 |
| `drop_caches` | 无 | 执行 `sync` + `echo 2 > /proc/sys/vm/drop_caches`，消除 VirtioFS 1.1 s 缓存延迟 |
| `claude_status` | 无 | 只读采集：`claude auth status --json`（降级读 `~/.claude.json` `oauthAccount`）+ 被动读本地 statusline / 插件缓存里的 5h/7d 额度，返回 `{id, ok:true, logged_in:bool, email?, plan?, rate_5h_pct?, rate_5h_reset?, rate_7d_pct?, rate_7d_reset?, source}`；**禁止**主动发消耗额度的 API 请求 |

### 2.2 客机 → 宿主主动事件（Event）
| `event` | 字段 | 触发时机 |
|---|---|---|
| `gui_ready` | `width, height` | X11/Openbox + Chromium 首窗映射完成 |
| `clipboard_changed` | `text: string`（≤1 MiB） | 客机内用户复制新纯文本（排除宿主刚通过 `clipboard_set` / `paste_text` 写入的内容，防回环） |
| `oauth_url` | `url: string` | 客机终端内 `BROWSER=/usr/local/bin/cch-open-url` 被触发（如 `claude login`），宿主收到后自动切换到「浏览器」标签并通知客机 Chromium 打开（或客机直接打开并通知宿主切页） |

> 约定：`cch-open-url <url>` 通过客机本地 Unix socket `/run/cch-guestd/open-url.sock` 通知 `cch-guestd`；`cch-guestd` 一方面在客机 Chromium 打开该 URL，另一方面向宿主推送 `oauth_url` 事件，宿主自动切到「浏览器」标签页。

## 3. 端口 `1025`：交互式 PTY 协议（定长帧）
每条连接对应一个独立 PTY 会话，帧格式：`[1 字节 type][4 字节 big-endian uint32 length][payload]`：

| `type` | 方向 | `payload` | 说明 |
|---|---|---|---|
| `0x01` `OPEN` | 宿主 → 客机 | UTF-8 JSON：`{"cols":120,"rows":36,"cwd":"/mnt/share/...","cmd":[]}` | 建连后首帧；`cmd` 为空则启动默认登录 shell，非空则直接执行（如 `["claude"]`）；若 `cwd` 不存在则回退 `$HOME` |
| `0x02` `DATA` | 双向 | 原始 PTY 字节流 | 标准输入 / 终端输出 |
| `0x03` `RESIZE` | 宿主 → 客机 | UTF-8 JSON：`{"cols":140,"rows":40}` | 触发 `TIOCSWINSZ` |
| `0x04` `EXIT` | 客机 → 宿主 | UTF-8 JSON：`{"code":0}` | 进程退出后发送并关闭连接 |
| `0x05` `ERROR` | 客机 → 宿主 | UTF-8 JSON：`{"message":"..."}` | 启动失败时发送并关闭连接 |

## 4. 端口 `1026`：SSH 转发协议
- 纯裸字节流：宿主连接客机 vsock `1026`，`cch-guestd` 立即连接 `127.0.0.1:22` 并双向拷贝，任一端 EOF 则半关闭/释放。
- 宿主机 `~/.ssh/config` 写法示例：
  ```
  Host cch-work
    User claude
    ProxyCommand cch ssh-proxy work
    StrictHostKeyChecking accept-new
  ```
