# 宿主 ↔ 客机 vsock 协议契约（M1 冻结版）

本契约定义宿主 App（`app/`）与客机守护进程 `cch-guestd`（`rust/cch-guestd/`）通过 `VZVirtioSocketDevice` 通信的端口分配与报文格式。

## 1. 端口分配表

| vsock 端口 | 方向（连接发起方） | 用途 |
|---|---|---|
| `1024` | 宿主 → 客机 | **控制与遥测长连接**（就绪、剪贴板、`⌘⇧I` 粘贴、原生 IME、OAuth URL 通知、VirtioFS 缓存刷新、Claude 状态查询） |
| `1025` | 宿主 → 客机 | **交互式 PTY 会话**（每个终端标签或 `cch <账号>` 建立一条独立 vsock 连接） |
| `1026` | 宿主 → 客机 | **SSH TCP 透明转发**（`cch ssh-proxy <账号>` 透传至客机 `127.0.0.1:22`） |
| `1028` | 预留 | 预留给后续「宿主机无缝切换客机 Claude Code」桥接通道，M1 暂不实现 |

> 所有端口仅由客机 `cch-guestd` 监听 `VMADDR_CID_ANY`；宿主侧按账号隔离 `VZVirtioSocketDevice`，不会跨 VM 串线。

## 2. 端口 `1024`：控制通道协议（NDJSON）
- 编码：UTF-8，每条消息一行 JSON + `\n`（单行最大 2 MiB，避免剪贴板超限）。
- 每条请求带 `id`（字符串，可递增），响应带相同 `id` 与 `ok: bool`。客机主动推送的事件不含 `id`，带 `event` 字段。
- 响应可能乱序，按 `id` 关联；交互类请求按到达顺序执行。

### 2.1 宿主 → 客机请求（Request）
| `op` | 参数 | 语义与返回 |
|---|---|---|
| `ping` | 无 | 返回 `{id, ok:true, version, gui_ready:bool, ime_bridge:bool, uptime_ms}`。`ime_bridge` 表示私有 IBus 桥已连接且就绪 |
| `clipboard_set` | `text: string`（≤1 MiB） | 写入客机 X11 `CLIPBOARD`（UTF8_STRING），不回推给宿主 |
| `paste_text` | `text: string`（≤64 KiB） | `⌘⇧I` 中文输入：暂存原客机剪贴板 → 写入 `text` → `xdotool key --clearmodifiers ctrl+v` → 恢复原剪贴板 |
| `ime_preedit` | `text: string`（≤64 KiB），`cursor_begin, cursor_end: uint32`，`generation: uint64` | 更新原生 IBus 预编辑及选区。空串清空预编辑 |
| `ime_commit` | `text: string`（非空，≤64 KiB），`generation: uint64` | 清空预编辑并通过 IBus 提交到指定世代的输入上下文 |
| `ime_reset` | `generation: uint64` | 清空指定世代的预编辑 |
| `open_url` | `url: string`（仅允许 `http://` 或 `https://`） | 在客机 Chromium 中打开新标签页 |
| `drop_caches` | 无 | 执行 `sync` + `echo 2 > /proc/sys/vm/drop_caches`，消除 VirtioFS 1.1 s 缓存延迟 |
| `claude_status` | 无 | 只读采集：`claude auth status --json`（降级读 `~/.claude.json` `oauthAccount`）+ 被动读本地 statusline / 插件缓存里的 5h/7d 额度，返回 `{id, ok:true, logged_in:bool, email?, plan?, rate_5h_pct?, rate_5h_reset?, rate_7d_pct?, rate_7d_reset?, source, browser_logged_in?:bool}`；**禁止**主动发消耗额度的 API 请求。`browser_logged_in` 仅表示客机内置 Chromium `Default` Profile 的 Cookie 库存在未过期（`expires_utc` 非 0 且晚于当前，Chromium 1601 纪元微秒）的 `host_key` ∈ {`.claude.ai`,`claude.ai`}、`name='sessionKey'` Cookie，不保证服务端会话仍有效。Cookie 库先取 `~/.config/chromium/Default/Network/Cookies`（启用 `TriggerNetworkDataMigration` 后的位置）；仅当 `Network` 或 `Network/Cookies` 不存在时回退 `~/.config/chromium/Default/Cookies`（Debian 默认 Chromium 的位置）；`.config`/`chromium`/`Default`/`Network` 须为属主真实目录、库须为属主普通文件，任一组件为符号链接或非属主即判探测失败、不回退；`logged_in:true` 时不下发，探测失败（路径非属主真实目录/普通文件、符号链接、缺 `python3`、缺表、库损坏、结构不符、非 `0`/`1` 输出、非零退出、超 64 字节、超 2 s）时缺省，旧版 guestd 亦缺省，宿主一律按 `false`。探测为单进程、单连接：以降权客机用户、`offline:true`（独立网络命名空间）运行绝对路径 `/usr/bin/python3 -I -c <常量脚本> <uri>`（不经用户可写 `PATH`；`-I` 忽略 `PYTHON*` 环境变量、用户 site-packages 与当前目录），用标准库 `sqlite3` 以 URI `?mode=ro&immutable=1` 打开**一个**连接（不取锁、不碰 `-wal`/`-journal`、不复制 Cookie 库），在同一连接上依次：`PRAGMA trusted_schema = OFF`；语句级 `PRAGMA main.table_list('cookies')` 须恰为一行 `main`/`cookies`/`table`（非视图、非虚拟表）；语句级 `PRAGMA main.table_xinfo('cookies')` 中 `host_key`/`name`/`expires_utc` 各恰出现一次且 `hidden=0`（非隐藏、非生成列）——语句级 PRAGMA 不经 `FROM` 名字查找，不能被同名表/视图/虚拟表冒充；再以 `set_authorizer` 只允许读取 `main.cookies` 的这三列、只允许调用 `strftime`，其余一律拒绝；最后执行常量 `SELECT EXISTS(… FROM main.cookies …)`，只打印 `0`/`1`。检查与查询之间不重开文件。脚本与 SQL 只涉及上述三列，**严禁**出现 `value`/`encrypted_value`；输出上限 64 字节、2 s 超时，与另两项读取并行，不拉长最坏耗时 |

IME 的长度限制按 UTF-8 字节计算。`cursor_begin` 和 `cursor_end` 按 Unicode 标量计数，从零开始，满足 `cursor_begin <= cursor_end <= text.chars().count()`。宿主仅为活跃的普通输入焦点发送 IME 请求，并携带该焦点的 `ime_state.generation`（≥1）。客机桥在应用每条命令前检查焦点世代和输入用途。世代不匹配、焦点不活跃或处于密码用途时返回 `"IME focus changed"`，保持当前输入上下文。`ping.ime_bridge` 和 `ime_state.available` 表示运行时可用性，IBus 不可用或中途崩溃时宿主回落到原始 HID 输入。

客机通过私有 Unix 长连接转发 IME 请求，收到桥的确认后返回 `ok: true`。`ime_commit` 发出 `CommitText` 后，桥在 D-Bus 连接支持时同步 flush，再通过 GLib 定时器等待缓冲窗口后确认。该窗口默认 25 ms，可由客机桥进程的 `CCH_IME_COMMIT_SETTLE_MS` 配置，为 Chromium 处理提交留出时间，宿主收到确认后再释放排队的 Enter 或 Backspace。桥未连接、请求失败或超过 2 秒时返回固定错误。守护进程和桥均拒绝包含 NUL（`U+0000`）的预编辑或提交文本，保持已有预编辑。IME 文本只在内存中传递。桥接路径不使用 X11 剪贴板，日志、错误消息、磁盘缓存和环境变量均不得包含 IME 文本。

`cch-guestd` 连接 `~claude/.cache/cchouse-ime/ime.sock` 前校验私有目录和 socket 的类型、属主及权限，并核对对端 UID。目录以 `0700` 创建，socket 以 `0600` 创建。连接拒绝符号链接、属主非 `claude` 的端点以及对同组或他人开放权限的端点。

### 2.2 客机 → 宿主主动事件（Event）
| `event` | 字段 | 触发时机 |
|---|---|---|
| `gui_ready` | `width, height` | X11/Openbox + Chromium 首窗映射完成 |
| `ime_state` | `available, active, password: bool`，`generation: uint64`，`x, y, width, height: int` | 建立控制通道时若桥已连接则发送初始快照，此后在桥可用性、输入焦点世代、密码状态或光标矩形变化时发送 |
| `clipboard_changed` | `text: string`（≤1 MiB） | 客机内用户复制新纯文本（排除宿主刚通过 `clipboard_set` / `paste_text` 写入的内容，防回环） |
| `oauth_url` | `url: string` | 客机终端内 `BROWSER=/usr/local/bin/cch-open-url` 被触发（如 `claude login`），宿主收到后自动切换到「浏览器」标签并通知客机 Chromium 打开（或客机直接打开并通知宿主切页） |

> 约定：`cch-open-url <url>` 通过客机本地 Unix socket `/run/cch-guestd/open-url.sock` 通知 `cch-guestd`；`cch-guestd` 一方面在客机 Chromium 打开该 URL，另一方面向宿主推送 `oauth_url` 事件，宿主自动切到「浏览器」标签页。

在 IBus 报告普通可编辑上下文聚焦时 `active: true`。桥每次收到普通可编辑焦点进入回调或从密码用途切回普通输入时分配一个递增的 `generation`。当 `!available || !active || password` 时，`generation` 为 0。IBus 输入用途为 `8` 或 `9` 的聚焦上下文报告 `password: true`、`active: false`。客机依赖输入客户端上报的 IBus 用途。Chromium 的 X11/GTK 路径通过简单输入上下文处理密码框，忽略私有 IBus 的提交，且不发送密码用途。光标矩形以 X11 左上角为原点，单位为物理像素。客户端尚未送出坐标时报告四个零。桥断开后 `available`、`active`、`password` 全部重置为 `false`，世代和矩形字段全部为零。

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
