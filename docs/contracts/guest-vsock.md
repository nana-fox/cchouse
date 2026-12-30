# 宿主 ↔ 客机 vsock 协议契约

本契约定义宿主 App（`app/`）与客机守护进程 `cch-guestd`（`rust/cch-guestd/`）通过 `VZVirtioSocketDevice` 通信的端口分配与报文格式。

## 1. 端口分配表

| vsock 端口 | 方向（连接发起方） | 用途 |
|---|---|---|
| `1024` | 宿主 → 客机 | **控制长连接**（就绪、剪贴板、`⌘⇧I` 粘贴、原生 IME、网页打开通知、VirtioFS 缓存刷新与共享代次栅栏、Claude 状态查询、桌面应用控制） |
| `1025` | 宿主 → 客机 | **终端会话**（`OPEN` 交互式 PTY，`OPEN2` 严格 PTY 或独立 stdin/stdout/stderr 管道） |
| `1026` | 宿主 → 客机 | **SSH TCP 透明转发**（`cch ssh-proxy <账号>` 透传至客机 `127.0.0.1:22`） |
| `1028` | 宿主 → 客机 | **扩展转发**（每个 HTTP 请求一条连接，首行握手绑定 `(guestd_boot_id, sync_generation, plugin_id, instance_id)`，随后裸字节转发至运行实例在专属目录中监听的 `AF_UNIX` socket，归属由 `SO_PEERCRED` 证明）。见 [扩展契约 §5](plugin.md#5-vsock-协议与宿主回环代理) |

> 所有端口仅由客机 `cch-guestd` 监听 `VMADDR_CID_ANY`；宿主侧按账号隔离 `VZVirtioSocketDevice`，不会跨 VM 串线。`1028` 额外只接受对端 CID 为 `VMADDR_CID_HOST` 的连接，其监听与转发须与 `1024/1025/1026` 故障隔离，异常不得拖停其余通道。

## 2. 端口 `1024`：控制通道协议（NDJSON）
- 编码：UTF-8，每条消息一行 JSON + `\n`（单行最大 2 MiB，避免剪贴板超限）。
- 每条请求带 `id`（字符串，可递增），响应带相同 `id` 与 `ok: bool`。客机主动推送的事件不含 `id`，带 `event` 字段。
- 响应可能乱序，按 `id` 关联；交互类请求按到达顺序执行。

### 2.1 宿主 → 客机请求（Request）
| `op` | 参数 | 语义与返回 |
|---|---|---|
| `ping` | 无 | 返回 `{id, ok:true, version, build, gui_ready:bool, ime_bridge:bool, uptime_ms, guestd_boot_id, cgroup_reap:bool, capabilities:[string], claude_status_version?:uint, plugin_sync_generation?:uint64, plugin_sweep_state?:string}`。`plugin_sync_generation` 为本实例已接受的最大扩展同步代次（未接受过为 `0`），`plugin_sweep_state` 取 `sweeping`（旧扩展叶子清扫未结束，新实例首次 `ping` 通常如此）、`clean`（已确认除本实例创建的叶子外没有扩展叶子）、`residual`（截止时间到仍有残留，不报告 `plugin_host`）或 `unknown`（无法核验）；只有 `clean` 能作为扩展停止证明的前提，其余三值与缺省（旧版 guestd）都按无停止证明处理。`ime_bridge` 表示私有 IBus 桥已连接且就绪。`guestd_boot_id` 每次启动随机生成，为 32 位小写十六进制字符串 |
| `share_fence_begin` | `guestd_boot_id, tx_id: string`，`generation: uint64` | 关闭 `host_path` 准入并清空已登记的同路径映射，开始共享替换事务。成功回显三元组 |
| `share_fence_commit` | 同 `begin`，另带 `expected_shares: [{share_name: string, host_ino?: uint64, require_new_inode?: bool, expected_btime_sec?: int64, expected_btime_nsec?: uint32}]` | 核验待决事务与实际目录，成功后开启该代次的准入并回显三元组 |
| `sync_binds` | `guestd_boot_id, tx_id: string`、`generation: uint64`、`binds: [{share_name: string, host_path: string, read_only: bool}]` | 全量对账当前已提交代次的同路径挂载，回显三元组及 `results: [{share_name, host_path, ok: bool, error?: string}]`。空数组卸载所有受管绑定 |
| `clipboard_set` | `text: string`（≤1 MiB） | 写入客机 X11 `CLIPBOARD`（UTF8_STRING），不回推给宿主 |
| `clipboard_image_begin` | `transfer_id: string`、`total_bytes: uint`、`sha256: string`、`ttl_ms?: uint64` | 验证元数据并替换唯一一笔待决图片上传 |
| `clipboard_image_chunk` | `transfer_id: string`、`data_base64: string` | 按请求顺序追加标准 Base64 解码字节 |
| `clipboard_image_commit` | `transfer_id: string` | 核验长度及 SHA-256。确认 X11 图片选区所有权后返回 `ok: true` |
| `clipboard_image_clear` | 无 | 清理待决上传和本进程仍持有的图片选区 |
| `paste_text` | `text: string`（≤64 KiB） | `⌘⇧I` 中文输入：暂存原客机剪贴板 → 写入 `text` → `xdotool key --clearmodifiers ctrl+v` → 恢复原剪贴板 |
| `ime_preedit` | `text: string`（≤64 KiB），`cursor_begin, cursor_end: uint32`，`generation: uint64` | 更新原生 IBus 预编辑及选区。空串清空预编辑 |
| `ime_commit` | `text: string`（非空，≤64 KiB），`generation: uint64` | 清空预编辑并通过 IBus 提交到指定世代的输入上下文 |
| `ime_reset` | `generation: uint64` | 清空指定世代的预编辑 |
| `open_url` | `url: string`（仅允许 `http://` 或 `https://`） | 在客机 Chromium 中打开新标签页 |
| `plugin_web_open` | `plugin_id:"magpie"`、`instance_id` | 仅在本次 ping 同时宣告 `plugin_host` 和 `plugin_web_v1` 时发送。由本环境默认 Chromium 的 singleton 接收，地址和认证信息不经 vsock。就绪限时 4 秒，宿主等待 7 秒，不自动重试。请求、响应和错误码见[扩展契约 §5.8](plugin.md#58-magpie-控制台)。 |
| `plugin_sync` | `guestd_boot_id: string`、`sync_generation: uint64`、`plugins: [{id, version, sha256, tree_sha256, entry: string, enabled: bool}]` | 全量对账该账号的扩展运行集：启动启用项，停止其余项，空数组停止全部。拒绝未知字段；实例不符返回 `stale_instance`，代次不大于已接受值返回 `stale_generation`。不接受可执行路径、UID、挂载目标、端口或代理目的地址；客机从 `/mnt/cchplugins/<sha256>/` 复制到本地存储并按 `tree_sha256` 核验后才执行。所有应停止的项完成停止后才回复 `{ok:true, guestd_boot_id, sync_generation, forward_ready, results:[{id, state, instance_id?, code?}]}`，可选 `stop_ids: [id]`（≤ 256，不得与启用项重叠）要求逐项停止证明。响应另带 `plugin_sweep_state`。`results` 覆盖请求项、`stop_ids` 与本次 guestd 生命周期内停止账本中的全部项（不因此前某次同步已移除而遗忘），本生命周期从未进入启动流程的 `stop_ids` 项报告 `absent`；账本只记录实际启动或停止过的 ID，仅被查询的 ID 不入账，重复查询仍为 `absent`。因此 ACK 丢失后以新代次重发仍逐项得到 `stopped`；`stopped` 或 `absent` 只在同一响应 `plugin_sweep_state == "clean"` 时构成停止证明，未出现在 `results` 中的项不构成任何结论；未变启用项跨代次沿用原实例与 `instance_id`；同一连接上代次 `g` 的响应先于标注 `g` 的事件写出。无 `plugin_host` 能力时各启用项返回 `unsupported`。见 [扩展契约 §5.1](plugin.md#51-plugin_syncvsock-1024-控制消息) |
| `color_scheme` | `scheme: string`（`"light"` 或 `"dark"`） | 宿主在连接后和外观变化时发送。回执只确认已记录最新值，缺少助手或旧版 guestd 不支持时返回 `ok:false`。宿主忽略失败 |
| `sync_geo` | `timezone: string`（严格 IANA 白名单，1–64 ASCII 字节，1–3 段，拒绝未知字段） | 宿主在连接就绪、换节点或出口探测更新时下发，并在 `host_direct` / `offline` 模式下监听 `NSSystemTimeZoneDidChange` 热同步（`fixed_node` 绝不回退或监听宿主机时区：仅取有效探测时区 → 上次持久化有效时区 → `Etc/UTC`；若客机拒绝非 `Etc/UTC` 时区如缺省历史别名，宿主立即回退下发 `Etc/UTC` 且仅在 `ok:true` 后记录已同步值）。客机在 `/usr/share/zoneinfo` 下逐级 `O_DIRECTORY\|O_NOFOLLOW` 校验目录属主与权限，以 `O_NOFOLLOW\|O_NONBLOCK` 打开叶节点（仅允许指向 `/usr/share/zoneinfo` 内部、属主合规、至多 4 跳的相对符号链接），校验普通文件与 `TZif` 4 字节魔数后，在经 `O_DIRECTORY\|O_NOFOLLOW` 校验的 `/etc` 内通过 `symlinkat` + `renameat` + `fsync(/etc)` 将 `/etc/localtime` 原子替换为相对符号链接 `../usr/share/zoneinfo/<timezone>`（与 `timedatectl` 及 ICU `detectHostTimeZone` 一致，保留精确 IANA ID），并通过临时文件 + `fsync` + `renameat` 原子写入 `/etc/timezone`（`"<timezone>\n"`，`0644`），触发 Chromium `TimeZoneMonitorLinux` 热更新免重启浏览器。成功返回 `{id, ok:true, timezone, changed:bool}`；参数或安全校验失败及旧版 guestd 不支持时返回 `ok:false` |
| `display_scale` | `scale: integer`（1 或 2） | 设置 Xft 96 或 192 DPI。异步等待本次应用结果，超时（3 秒）、失败、被更新的缩放取代而未确认时返回 `ok:false`。GTK 主题文件或 dconf 写入失败时仍独立应用缩放，主题另行重试 |
| `drop_caches` | 无 | 执行 `sync` + `echo 2 > /proc/sys/vm/drop_caches`，消除 VirtioFS 1.1 s 缓存延迟 |
| `claude_status` | 无 | `ping` 和成功响应都须有 `claude_status_version:2`。只读执行 `/usr/local/bin/claude auth status --json`，独立网络命名空间，最长 2 秒。返回 `{id, ok:true, claude_status_version:2, auth_state, logged_in:bool, email?, plan?, source, usage_cache?, browser_logged_in?:bool, browser_email?:string, browser_plan?:string}`。仅当 `source=claude_auth_status` 且 `auth_state` 为 `logged_in` 或 `logged_out`、旧布尔字段与之相符时确认状态。邮箱和套餐只取本次 CLI 的有效字段。退出码 1 且明确返回 false 时确认退出。退出码 0 且返回 false 时还要求 `authMethod=none`，避免将缺二进制时启动器的占位结果当作退出。无可核验结果时 `auth_state=unknown`、`source=unavailable`，供旧宿主的 `logged_in` 为 false，省略其余字段。新宿主不采用旧响应中的登录、身份或用量。身份未知与查询失败共用每 3 秒一次、含首次共 8 次的快速查询上限，达到上限后仍可定时刷新或切页重试。<br>`usage_cache` 只在已登录时提供，包含可选的 `five_hour` 和 `seven_day`，逐窗要求 `used_percentage` 为 0 至 100 的数值、`resets_at` 为未来的 Unix 整秒且不超出对应窗口时长。此缓存不提供账号或采集时间证明。旧版顶层额度字段不再发送。<br>**禁止**主动发消耗额度的 API 请求。`browser_logged_in` 仅表示客机内置 Chromium `Default` Profile 的 Cookie 库存在未过期（`expires_utc` 非 0 且晚于当前，Chromium 1601 纪元微秒）的 `host_key` ∈ {`.claude.ai`,`claude.ai`}、`name='sessionKey'` Cookie，不保证服务端会话仍有效。Cookie 库先取 `~/.config/chromium/Default/Network/Cookies`（启用 `TriggerNetworkDataMigration` 后的位置）；仅当 `Network` 或 `Network/Cookies` 不存在时回退 `~/.config/chromium/Default/Cookies`（Debian 默认 Chromium 的位置）；`.config`/`chromium`/`Default`/`Network` 须为属主真实目录、库须为属主普通文件，任一组件为符号链接或非属主即判探测失败、不回退；仅确认 CLI 已退出时下发，探测失败（路径非属主真实目录/普通文件、符号链接、缺 `python3`、缺表、库损坏、结构不符、非约定 JSON 输出，或在写出第 1 行之前非零退出、超 1024 字节、超 2 s）时缺省，宿主不展示网页资料。探测为单进程、单连接：以降权客机用户、`offline:true`（独立网络命名空间）运行绝对路径 `/usr/bin/python3 -I -c <常量脚本> <uri> <home> <uid>`（`home` 须为绝对 UTF-8 路径，由 guestd 校验后传入）（不经用户可写 `PATH`；`-I` 忽略 `PYTHON*` 环境变量、用户 site-packages 与当前目录），门控前先从 `home` 起以 `dir_fd` + `O_NOFOLLOW` + `fstat` 逐级打开 `.config/chromium/Default`（属主真实目录）并持有该 profile fd，Cookie 门控与元数据阶段**都只认这一个目录**：相对它打开 `Network/Cookies`（仅当 `Network` 或 `Network/Cookies` 不存在即 `FileNotFoundError` 时回退 `Cookies`；符号链接、非属主、非普通文件或 `st_nlink != 1` 一律失败、不回退），`argv[1]` 须恰为脚本自行解析出的同一文件的 URI（仅作核对，SQLite 不按该路径打开）。随后用标准库 `sqlite3` 以 `file:/proc/self/fd/<cookie_fd>?mode=ro&immutable=1`（macOS 测试环境为 `/dev/fd/<cookie_fd>`）直接打开已校验的 fd，`cookie_fd` 在连接与查询期间保持打开、结束后于 `finally` 关闭；因 SQLite 会解析符号链接（`/proc/self/fd/N` 即是），连接后另核对 SQLite 新开的描述符 `(st_dev, st_ino)` 均等于该 fd 且至少有一个，否则以非零退出。这样打开的是**一个**连接（不取锁、不碰 `-wal`/`-journal`、不复制 Cookie 库），在同一连接上依次：`PRAGMA trusted_schema = OFF`；语句级 `PRAGMA main.table_list('cookies')` 须恰为一行 `main`/`cookies`/`table`（非视图、非虚拟表）；语句级 `PRAGMA main.table_xinfo('cookies')` 中 `host_key`/`name`/`expires_utc` 各恰出现一次且 `hidden=0`（非隐藏、非生成列）——语句级 PRAGMA 不经 `FROM` 名字查找，不能被同名表/视图/虚拟表冒充；再以 `set_authorizer` 只允许读取 `main.cookies` 的这三列、只允许调用 `strftime`，其余一律拒绝；最后执行常量 `SELECT EXISTS(… FROM main.cookies …)` 并关闭连接。检查与查询之间不重开文件。脚本中 Cookie 段（`# cookie probe: begin`…`end` 标记之间）只涉及上述三列，**严禁**出现 `value`/`encrypted_value`，其后代码不再引用该库或连接。输出为至多两行 UTF-8 JSON，逐行写出并立即 flush，两行合计 ≤ `OUTPUT_LIMIT = 1024` 字节：第 1 行是 Cookie 门控结论，恰为 `{"logged_in":false}` 或 `{"logged_in":true}`；仅当会话有效且元数据核验通过时才写第 2 行 `{"logged_in":true,"email":"…","plan":"…"}`（可选字段缺失或不合法即省略，超出总上限则不写）。guestd 在 2 s 硬超时、超上限或非零退出时仍保留已收到的输出并杀掉子进程：只要第 1 行已完整写出，就按其结论返回（`true` 时不带邮箱/档位，残缺的第 2 行一律丢弃），因此元数据阶段卡死或崩溃也不会丢失已确认的 `browser_logged_in:true`；第 1 行之前失败则缺省。正常退出时须恰为第 1 行（`false` 时只有这一行）或第 1 行 + 合法的第 2 行。与另两项读取并行，不拉长最坏耗时。<br><br>**`browser_email` / `browser_plan`（#169）**：仅在 `logged_in:false && browser_logged_in:true` 时、且同一 Python 进程内 Cookie 门控已确认未过期 `sessionKey` 后才离线解析；Cookie 失效或缺失时立即输出 `{"logged_in":false}`，绝不读取 IndexedDB / Local Storage、绝不返回缓存的邮箱/档位。旧版 guestd、解析失败或任一校验不过时缺省，`browser_logged_in:true` 不受影响。适用范围：Debian ARM64 客机默认 Chromium `Default` Profile 的 LevelDB 后端（`Default/Local Storage/leveldb`、`Default/IndexedDB/https_claude.ai_0.indexeddb.leveldb` 与 `…indexeddb.blob`）；SQLite 版 IndexedDB / DOM Storage 后端等不支持的布局一律降级为仅 `browser_logged_in:true`。<br>· **文件访问**：只从门控所用的同一 profile fd 起逐级 `os.open(…, O_RDONLY|O_DIRECTORY|O_NOFOLLOW, dir_fd=父目录)` + `fstat`（`S_ISDIR` 且属主为 `uid`）；文件以 `O_RDONLY|O_NOFOLLOW|O_NONBLOCK` 相对目录 fd 打开后 `fstat` 须为属主普通文件且 `st_nlink == 1`，只读该 fd；文件名限 `CURRENT`、`MANIFEST-<数字>`、`<数字>.ldb/.sst/.log` 与十六进制 blob 路径 `<db_hex>/<shard_hex>/<blob_hex>`；**从不打开 `LOCK`**，不写任何文件。<br>· **资源上限**（分配前检查）：单目录 ≤ 512 项、≤ 64 个文件、累计读取 ≤ 32 MiB、累计 Snappy 解压 ≤ 16 MiB、V8 递归深度 ≤ 32、结构节点 ≤ 200 000（V8 值、SST 块的 restart 点与条目、blob 信息条目共用此计数，restart 点数须 ≤ 条目区字节数 + 1，逐条流式核对而不整体展开）；另有自脚本启动起算的单调时钟软预算 0.9 s，超时、I/O 错误、损坏、未知结构或输出超限均降级为只有第 1 行 `{"logged_in":true}`。<br>· **只读 LevelDB**：`CURRENT` → 活跃 `MANIFEST-*` 回放 `VersionEdit`（比较器须为 Local Storage `leveldb.BytewiseComparator` / IndexedDB `idb_cmp1`；得到存活表集、`log_number`、`prev_log_number`），只读存活 `.ldb`/`.sst` 与编号 ≥ `log_number` 或 = `prev_log_number` 的 `.log`；校验表尾魔数、索引/数据块、restart 点与边界、未压缩与 Snappy 块，SST 块与 WAL 32 KiB 分片一律校验 **masked CRC32C**，`WriteBatch` 校验条数与 56 位序号；同一逻辑键取最大序号，尊重删除墓碑（`tag == 0`）。读前记录 `CURRENT`、`MANIFEST` 与所读文件的 `(st_ino, st_size, st_mtime_ns)`，读后复核并重新列目录、重读 `CURRENT`，期间有压实、改名或写入即放弃元数据。IndexedDB 存在未提交的 LevelDB Scopes 作用域（scope 元数据带锁）时放弃。<br>· **Chromium 解码**：Local Storage 只取精确键 `_https://claude.ai\0` + 前缀字节（`0x00` UTF-16LE / `0x01` Latin-1）+ `rq-cache-confirmed-account` / `shell:whose` / `shell:org`，不做全盘字符串搜索；IndexedDB 按 KeyPrefix 与 IDB 键编码动态定位唯一含 `react-query-cache` 的数据库/对象库（不写死 `db=1, store=1`，须有对象库元数据），记录 = varint 版本 + 包装：`0xff 0x11 0x02` 内联 Snappy、`0xff 0x11 0x01` 外置 blob（须为同键 `BlobEntryKey` 列表的**最后一项**，与 Chromium `idb_value_wrapping.cc` 一致；每项先校验类型串长度不越界，再核对序号与声明大小 = 实际文件大小）或原始 `0xff 0x15` Blink SSV；顶层值须为 V8 对象（不接受 JSON 字符串、不做第二次 JSON 解析）；V8 格式版本须为 13–16（Debian Chromium 156 实测写 16），只支持已核验的标签（基本类型、三种字符串、对象、稠密/稀疏数组（恰含下标 `0..length-1` 的稀疏数组按列表解读，Chromium 156 的 `queryKey` 即如此编码）、Date、包装原始值、对已完成对象的引用），环引用、重复键、长度/计数不符、截断或未知标签一律降级。<br>· **身份与档位**：Local Storage 至少有一个合法账号指针（`rq-cache-confirmed-account` 或 `shell:whose`，两者并存须一致；任一存在但不是 UUID 即放弃元数据），IndexedDB 读前读后各读一次 Local Storage 且须一致；`clientState.queries` 中只认 `queryKey[0] == "current_account"` 且 `state.data.account.uuid` 等于该账号 uuid 的查询。真实 claude.ai 的键是 `["current_account", <shell:org>]`（按活跃组织），也接受 `["current_account", <账号 uuid>]`：`shell:org` 为合法 UUID 时只认这两种键，同一账号有多条时只取组织键那条；无 `shell:org`（或其值非 UUID）时该账号的查询须唯一，不论键为何；最终不唯一即放弃。组织：有 `shell:org` 时只认 `organization.uuid` 精确匹配者（不匹配或该值不是 UUID 时只保留邮箱、省略档位，绝不改用唯一成员资格或 `chat` 组织推断）；无 `shell:org` 时仅在唯一成员资格或唯一含 `"chat"` 能力的组织时推断，绝不猜首项。档位依次取 `plan_display_name`/`plan_display_label` → `analytics_subscription_plan` → `raven_type` → `rate_limit_tier` → `capabilities` 中的 `claude_max`/`claude_pro`，只输出白名单 `Free`/`Pro`/`Max`/`Max 5x`/`Max 20x`/`Team`/`Enterprise`；未知或缺失即省略（绝不默认 `Free`；仅显式 `claude_free`，或 `default_claude_ai` 且 `billing_type == null`、`raven_type` 为空、`capabilities` 不含 `claude_pro`/`claude_max`/`raven` 时记为 `Free`）。邮箱按 Unicode 标量计须恰含一个 `@`（紧跟的组合字符不能把它并入同一字素而藏住第二个 `@`）、本地部分与域名非空、无空白/控制字符/Unicode 双向格式字符（`U+200E..U+200F`、`U+202A..U+202E`、`U+2066..U+2069`、`U+061C`）、≤ 320 UTF-8 字节；guestd（`claude.rs`）与宿主（`ClaudeStatus`）均按同一规则复核，宿主只接受 JSON 字符串 |

**外观与缩放（#288、#319）**。guestd 启动时从 `/sys/fs/virtiofs/*/tag` 读取开机外观，存在只读标签 `cchdark` 时为深色，否则为浅色。与 Chromium 启动并行，无先后保证。两类请求共享一个后台任务，分别保留最新值，控制连接重建和 X 桌面就绪时重放。助手失败后按 250 毫秒、1 秒、3 秒有限退避，新修订取代旧重试。等待和重试均不阻塞 `ping`、输入或共享栅栏。

App 通过 `/mnt/cchbin` 向新旧账号盘下发 `cch-set-color-scheme`，以桌面用户运行。助手保留 GTK 3 启动偏好文件中的其他设置和指向普通文件的链接。盘内 `cch-set-display-scale --serve` 仍是唯一的 xsettingsd 启动入口。助手仅在原子合并 `Xft/DPI`、`Net/ThemeName` 时持锁，未收到缩放时保留原 DPI。X 启动前可先写配置，启动后用 xrdb 同步 `Xft.dpi`。仅在已确认同一 XSettings 所有者且实测值匹配时跳过重载。

Chromium 156 在首次主题通知时可能读到上一套 GTK 颜色。助手用同一套 Adwaita 样式的两个名字分两次发布，guestd 在锁外等待 500 毫秒并重验修订。每次重载核实进程身份、SIGHUP 处理器、X11 选择所有者和发布值。无 portal 时也可热切浏览器界面和网页 `prefers-color-scheme`，无需重启 Chromium。会话总线和 dconf 均存在时另同步 `/org/gnome/desktop/interface/color-scheme`（`'prefer-dark'` 或 `'default'`），供 GTK portal 通知应用。dconf 写入限时 2 秒，失败纳入同一退避流程。

IME 的长度限制按 UTF-8 字节计算。`cursor_begin` 和 `cursor_end` 按 Unicode 标量计数，从零开始，满足 `cursor_begin <= cursor_end <= text.chars().count()`。宿主仅为活跃的普通输入焦点发送 IME 请求，并携带该焦点的 `ime_state.generation`（≥1）。客机桥在应用每条命令前检查焦点世代和输入用途。世代不匹配、焦点不活跃或处于密码用途时返回 `"IME focus changed"`，保持当前输入上下文。`ping.ime_bridge` 和 `ime_state.available` 表示运行时可用性，IBus 不可用或中途崩溃时宿主回落到原始 HID 输入。

客机通过私有 Unix 长连接转发 IME 请求，收到桥的确认后返回 `ok: true`。`ime_commit` 发出 `CommitText` 后，桥在 D-Bus 连接支持时同步 flush，再通过 GLib 定时器等待缓冲窗口后确认。该窗口默认 25 ms，可由客机桥进程的 `CCH_IME_COMMIT_SETTLE_MS` 配置，为 Chromium 处理提交留出时间，宿主收到确认后再释放排队的 Enter 或 Backspace。桥未连接、请求失败或超过 2 秒时返回固定错误。守护进程和桥均拒绝包含 NUL（`U+0000`）的预编辑或提交文本，保持已有预编辑。IME 文本只在内存中传递。桥接路径不使用 X11 剪贴板，日志、错误消息、磁盘缓存和环境变量均不得包含 IME 文本。

`cch-guestd` 连接 `~claude/.cache/cchouse-ime/ime.sock` 前校验私有目录和 socket 的类型、属主及权限，并核对对端 UID。目录以 `0700` 创建，socket 以 `0600` 创建。连接拒绝符号链接、属主非 `claude` 的端点以及对同组或他人开放权限的端点。

### 2.2 两阶段共享代次栅栏

- 守护进程启动时栅栏关闭。`ping` 提供当前实例标识和诊断能力。固定能力为 `open2`、`pty_pipe`、`strict_cwd`、`window_flow`、`share_fence`。只有 systemd 实际委派 cgroup v2 且启动自检通过，才报告 `cgroup_reap: true` 和 `require_cgroup_reap` 能力。有委派时守护进程把自身移入委派根下的 `daemon/` 叶子，委派根不驻留进程，会话叶子建在 `sessions/` 下，扩展叶子建在 `plugins/` 下，启动时一并回收旧版直接建在委派根下的会话叶子，布局见 [扩展契约 §3.2](plugin.md#32-cgroup-布局)。`plugins/` 下旧扩展叶子的清扫在后台进行，单叶子 2 秒、合计 3 秒硬截止，清扫中 `ping` 报告 `plugin_sweep_state: "sweeping"`，残留只导致本次生命周期不报告 `plugin_host` 并报告 `residual`；扩展清扫与探针都不阻塞 `ping`、控制通道、终端通道或会话准入。另一独立能力 `plugin_host` 仅在扩展探针走真实启动路径，实证 `memory.max`/`cpu.max`/`pids.max` 可写可回读、`CLONE_INTO_CGROUP` 原子入组、降权后能力集与 `no_new_privs` 读回正确、脱离后代可回收、无挂载泄漏且 `/mnt/cchplugins` 挂载核验通过后才报告，探针规则与 3 秒时限见 [扩展契约 §3.4](plugin.md#34-plugin_host-能力探针)；缺少该能力只拒启扩展，不影响其他功能。
- 宿主分配递增的 `generation` 和 `tx_id`（1 至 128 UTF-8 字节，无控制字符），先发 `share_fence_begin`。客机核对实例标识，等待已经准入的 `host_path` 会话完成目录打开及启动，再独占栅栏并记录旧代次的客机 inode。旧快照结合此前提交的 inode 和当前对共享根的无跟链扫描，覆盖客机首次收到事务之前已经可见的共享。关栅后记录待决事务。宿主确认响应三个字段精确匹配后，才可替换共享挂载。
- 宿主替换并复核共享后，以同一三元组提交 `share_fence_commit`。目录表最多 256 项，名称唯一。空串、`.`、`..`、含 `/` 或 NUL、超过 255 UTF-8 字节及内部备份共享 `__cchouse_transfer__` 均拒绝。空表可以提交，只允许该代次的空集合。
- 客机在总计 2 秒的窗口内执行一次 `sync` 与 `drop_caches`，随后无跟链打开共享并核验完整快照。每个期望目录的设备须与共享根一致。旧快照中已移除的名称须返回 `ENOENT`。验证失败时保持关栅，控制面返回 `ok: false`。
- `require_new_inode` 缺省为 `false`。若为 `true` 且旧快照中存在同名共享，当前客机 inode 必须与记录的旧 inode 不同。可选的 `host_ino` 仅用于已知客机可见 inode 的情况。Apple VirtioFS 分配自己的客机 inode，宿主 APFS inode 仅用于宿主授权检查。
- `expected_btime_sec` 和 `expected_btime_nsec` 须成对提供或同时省略，纳秒须小于 1,000,000,000。传入时，客机对同一目录 fd 读取 `statx`，要求 `STATX_BTIME` 有效且秒和纳秒均精确匹配。将同名共享换至另一宿主目录时，宿主须要求新 inode 并提供可区分目标目录的创建时间。无法证明目标身份时保持关栅。
- 全部检查通过后，客机发布该代次以及每个共享实际核验通过的客机 inode。此后每次 `host_path` 准入都核对已提交 inode，直到下一次 `begin`。
- 三元组不匹配、确认丢失、控制连接中断或实例变化时，宿主作废旧事务，重新读取实例标识和共享快照，再执行完整的 `begin`、挂载复核和 `commit`。栅栏只约束新 `host_path` 启动，已有会话及旧 `OPEN` 继续按原契约执行。

### 2.3 同路径挂载与图片剪贴板

- Linux 客机以 root 运行时通过 `ping.capabilities` 和 `OPENED.caps` 声明 `same_path`，每次对账还须通过挂载权限与属性核验。客机也声明 `clipboard_image`，提交时须连上 X11 并确认选区所有权。
- `sync_binds` 只接受当前实例、已提交且仍开放的共享代次。`tx_id` 为 1 至 128 UTF-8 字节，无控制字符。请求及绑定项的未知字段均拒绝。整批最多 256 项，共享名和目标各自唯一，目标也不可互为祖先。
- `host_path` 为规范绝对路径，仅接受 `/Users/<user>/<project>[/…]`、`/Volumes/<volume>[/…]`。禁止空组件、`.`、`..`、NUL、尾斜杠和内部备份共享名。单组件最多 255 UTF-8 字节，总长小于客机 `PATH_MAX`。例如 `/Users/example/repo` 与 `/Users/example/wt-a` 可同时映射。
- 客机在私有、root 所有的顶层挂载内无跟链创建空目标。同名已提交共享的 inode、设备、出生时间，以及绑定的只读状态、`nosuid,nodev` 和私有传播均通过核验时才复用。失效绑定先卸载，替代挂载在离屏树或 root 私有暂存点完成加固，原子发布并回读核验。回读失败时卸载新挂载。外来挂载遮蔽时拒绝操作该目标。挂载已失效的旧工作目录需要重新进入。
- `sync_binds.ok: true` 表示逐项结果已返回。宿主须核对回显及对应项的 `ok: true`，失败项不会登记供严格启动使用。实例、代次或整批请求校验失败，以及无法安全清掉已取消的挂载时返回顶层 `ok: false`。每次 `share_fence_begin` 都使旧同路径准入失效，新代次须提交后重新对账。
- 扩展进程在启动时获得私有传播的挂载命名空间，并遮蔽 `/home/claude`、`/mnt/share`、`/Users`、`/Volumes` 与各宿主导出设备挂载点。本节的共享代次栅栏与同路径绑定只改变守护进程所在命名空间，不会传播进扩展，因此栅栏与对账不需要等待或改动运行中的扩展。在线导出由账号独占操作许可持有扩展启动禁令：取得许可起不启动新实例；加入 `__cchouse_transfer__` 前宿主先撤流，取得许可时取消未发出的对账与排队重试（已发同步由更大代次的空同步覆盖），以 `plugins: []`（不带 `stop_ids`）的 `plugin_sync` 取得 `clean` 下完整账本逐项 `stopped` 的零实例证明，此后至清理完成保证零实例，禁令持续到传输共享移除且 `share_fence_commit` 成功，期间任何对账、重连或 guestd 重启后的同步都不下发启用项；移除或提交失败时停机。见 [扩展契约 §3.5、§7.5](plugin.md#35-挂载遮蔽与单向隔离)。
- `clipboard_image_*` 拒绝未知字段。上传标识为 1 至 128 UTF-8 字节，无控制字符。图片总长为 1 至 3 MiB 上限内的字节数（最多 3,145,728 字节），单块解码后为 1 至 1,048,576 字节，且首块从 PNG 的 8 字节签名开始。`sha256` 为 64 个小写十六进制字符。`ttl_ms` 可取 1,000 至 60,000，默认为 30,000；分别从上传开始、图片提交到 X11 时计时。块或提交验证失败即丢弃待决上传。
- 宿主应在收到图片提交确认后再透传粘贴按键。图片是整个客机 X11 会话内的一次性选区。读取 `TARGETS` 只返回 `TARGETS` 与 `image/png`。图片直传成功，或超过 64 KiB 的 `INCR` 成功写出零字节 `image/png` 结束块后，客机释放选区。清理命令、过期和外部选区替换也会清除图片；常规文本同步在图片仍有效时不能覆盖图片。上传数据只在 `cch-guestd` 进程内存中解码与计算 SHA-256，不经任何子进程；摘要须在上传 TTL 截止与提交后 2 秒校验时限中较早者之前完成，否则提交失败并丢弃待决上传。

### 2.4 客机 → 宿主主动事件（Event）
| `event` | 字段 | 触发时机 |
|---|---|---|
| `gui_ready` | `width, height` | X11/Openbox + Chromium 首窗映射完成 |
| `ime_state` | `available, active, password: bool`，`generation: uint64`，`x, y, width, height: int` | 建立控制通道时若桥已连接则发送初始快照，此后在桥可用性、输入焦点世代、密码状态或光标矩形变化时发送 |
| `clipboard_changed` | `text: string`（≤1 MiB） | 客机内用户复制新纯文本（排除宿主刚通过 `clipboard_set` / `paste_text` 写入的内容，防回环） |
| `plugin_state` | `guestd_boot_id: string`、`sync_generation: uint64`、`id: string`、`state: string`、`code?: string` | 扩展运行状态变化（`starting`、`running`、`stopped`、`failed`），`running` 附 `instance_id?: string`。每次状态变化或实例更换时发送，`sync_generation` 为发送时已接受的代次；`stopped` 附被停实例的 `instance_id`，即其关闭回执（连接表已空、监听已关闭、叶子已删除）。宿主只采纳当前 `guestd_boot_id` 且 `sync_generation` 不小于已确认代次的事件 |
| `plugin_forward` | `guestd_boot_id: string`、`ready: bool` | `1028` 监听可用性变化（绑定失败后每 5 秒重试） |
| `browser_opened` | 无 | 客机已受理通用网页打开，宿主忽略此通知 |

> `cch-open-url <url>` 经客机本地 Unix socket 让客机打开一次网页。新通知不传 URL，旧宿主视作未知事件。宿主也忽略旧版 `oauth_url`，不保存或重放其中的 URL。终端显式点击链接通过 `open_url` 请求同一客机，宿主等对应应答再判断是否仍可展示，超时不重发。受理只说明打开请求已处理，授权是否完成由原应用确认。

在 IBus 报告普通可编辑上下文聚焦时 `active: true`。桥每次收到普通可编辑焦点进入回调或从密码用途切回普通输入时分配一个递增的 `generation`。当 `!available || !active || password` 时，`generation` 为 0。IBus 输入用途为 `8` 或 `9` 的聚焦上下文报告 `password: true`、`active: false`。客机依赖输入客户端上报的 IBus 用途。Chromium 的 X11/GTK 路径通过简单输入上下文处理密码框，忽略私有 IBus 的提交，且不发送密码用途。光标矩形以 X11 左上角为原点，单位为物理像素。客户端尚未送出坐标时报告四个零。桥断开后 `available`、`active`、`password` 全部重置为 `false`，世代和矩形字段全部为零。

### 2.5 桌面应用控制

桌面应用原语走 `1024`，只接受对端 CID 为 `VMADDR_CID_HOST` 的连接。`ping.capabilities` 可独立宣告 `desktop_control_v1`（认识本节协议，提供核对、停止和停净），`desktop_apps_v1`（当前客机探针确认设备、统一会话、会话隔离、关机延迟与有效 cgroup 限额），`desktop_oauth_v1`（保留握手与解码兼容，guestd 不再发送 `desktop_oauth` 事件）。无应用就绪能力时，仍支持核对和退出。宿主单独核对 VM 实际设备、账号档位、网络与许可。应用可在没有 `plugin_host` 时运行，已有服务实例仍须满足应用契约的会话隔离前提。

#### 握手、代次与报文边界

- `desktop_hello` 请求 `{guestd_boot_id,client_session_id,events:[string]}`。宿主在新控制连接生成随机 `client_session_id`，仅请求双方支持的事件。响应回显这两个字段及选中的 `events`、`session_generation`（未就绪为 0）。未握手的宿主不接收桌面事件，旧 guestd 不收到桌面请求。桌面事件名为 `desktop_state`、`desktop_focus`、`desktop_job`、`desktop_quiesced`、`desktop_oauth`，最后一项须同时宣告 `desktop_oauth_v1`。
- 以下请求、成功响应和事件均携带 `guestd_boot_id,client_session_id,session_generation`，前两字段必须与本连接握手匹配。新会话以 `desktop_state` 发布新代次，宿主也可通过新握手或 `desktop_status` 取当前代次。会话相关的启动、焦点和 OAuth 使用非零的当前代次。查询、停止、停净或离线卸载可在 0 代次运行，但旧停止证明不能跨会话重建继续使用。宿主还须在本地绑定账号实例、磁盘代次、当前 VM UUID 和发送时的账号许可。
- ID（`client_session_id`、`instance_id`、`job_id`、`lease_id`、`focus_id`）为 16 随机字节的 32 位小写十六进制。桌面应用请求的封套 `id` 为 1–128 字节 ASCII，限 `[A-Za-z0-9_-]`。应用目标的 `app_id` 首发只允许 `claude-desktop`，版本和摘要按[应用契约 §2](desktop-app.md#2-离线供应链)。每条桌面帧含 LF 总长 ≤64 KiB，列表元素唯一，严格类型校验，拒绝未知请求字段和 `null`。不接受任意 UID、路径、argv、URL 或挂载目标。错误响应 `{id,ok:false,code}`，可带当前代次供重同步，绝不回显输入值。桌面协议的 `index_serial`、`session_generation`、`policy_generation` 为十进制 JSON 整数，上限 9,007,199,254,740,991（2⁵³−1），拒绝小数、指数、字符串与越界值。仅未初始化的会话或策略代次可为 0。
- 连接中断、guestd 重启或 X 会话重建即关闭新启动和二次激活准入，且旧连接事件无效。重连不取消已接收的 dpkg 作业，也不释放仍持有的停净租约。guestd 重启后租约回执失效且默认禁启，重做冻结与实况核验后才能给出新证明。宿主还须在传输窗口结束前维持禁启，重连后照常启动的路径也受该禁令约束。

#### 请求原语

| `op` | 额外字段 | 语义及成功响应的额外字段 |
|---|---|---|
| `desktop_status` | 可选 `job_id` 或 `lease_id`（最多一个） | 返回 `{device,session,resource,entries,focus,policy_generation,job?,quiescence?}`，以原 ID 查作业或重新验证当前停净。同一台 VM 读状态不启动程序 |
| `desktop_policy` | `policy_generation, allow_launch:bool, allow_install:bool, revoked:[{app_id,app_version}]` | 账号许可、已实配内存、网络状态和完整撤回账本生效。代次为该连接内递增正整数，响应回显代次。处理新代次后旧代排队激活失效。策略许可不能覆盖冻结、客机探针或撤回。连接首次握手后代次为 0，两项许可均为 `false` |
| `desktop_launch` | `app_id,policy_generation` | 只启动经 dpkg 和客机安装账本核验的已装版本。返回 `instance_id` 与 `state`（`starting` 或 `running`），进程、子窗和真实活动窗口以状态事件为准。同账号同 app 折叠并发，已有无窗实例按正常入口唤回 |
| `desktop_exit` | `app_id,instance_id` | 仅停止指定实例。重复退出可查询同一状态。接受后返回 `state:"stopping"` 或已核验的 `state:"stopped"`，实际完成以状态或停净回执为准 |
| `desktop_activate` | `focus_id,target`，`target` 为 `browser` 或 `app`，后者另需 `app_id,instance_id,policy_generation` | 只激活已识别窗口，不隐式启动应用。返回 `{focus_id,focus}`，以 EWMH 实际焦点为准，可报 `no_window`。浏览器激活不依赖应用运行许可 |
| `desktop_quiesce` | `lease_id,purpose`（`backup` 或 `package`） | 在同一控制序列先关闭此账号全部托管启动、二次激活和深链，再撤销排队激活，等待在途作业并查进程树。返回 `quiescence`，至多等 10 秒。请求不替用户强制退出正在运行的应用。`busy`/`unknown` 仍保持禁令 |
| `desktop_package` | `job_id,lease_id,kind,app_id`，`kind` 为 `install/upgrade/uninstall`。前两种另需 `policy_generation,app_version,manifest_sha256,index_serial,index_payload_sha256,expires_at` | `lease_id` 须为当前连接的 `package` 且最近重新验证为 `clear`。首装和升级须有当前策略的 `allow_install`，还核对设备、配额、兼容身份及有效期，拒绝策略中已撤回的版本。接受后返回 `job`，写盘完成由作业状态确认。`uninstall` 只允许当前已登记包，无下载字段。同一 `job_id` 的动作、应用与目标制品一致时返回已有作业，不同时拒绝。新连接按 `desktop_status` 查旧作业 |
| `desktop_release` | `lease_id` | 仅释放同一冻结操作，回显 `lease_id`。备份由宿主确认共享已移除且栅栏提交后才请求。包作业须无未收口状态。对已释放的本代租约幂等。断线中持有的冻结可在新连接以同一 `lease_id` 重发 `quiesce` 取得新回执，再显式释放 |

- `device` 为 `ready/missing/unverified`，`session` 为 `ready/legacy/starting/keyring_unavailable/unverified`，`resource` 为 `ready/insufficient_memory/unverified`。首发 `entries` 最多一项，字段 `app_id,install_state,run_state,has_window`，可选 `app_version,manifest_sha256,instance_id,code`。`install_state` 为 `absent/installed/incomplete/unknown`，仅已核验的 `installed` 返回版本与摘要。`run_state` 为 `stopped/starting/running/stopping/failed/unknown`，有活动实例返回 `instance_id`。应用状态、窗存在与焦点独立。
- `focus` 为 `{target:"none"|"browser"|"app"}`，`app` 附 `app_id,instance_id`，无需把 XID 或标题送宿主。
- `job` 为 `{job_id,app_id,kind,state,code?}`，`state` 为 `accepted/running/succeeded/failed/unknown`。作业只在持久记录、dpkg、APT 断言与最终状态一致时报告成功，ACK 丢失依原 ID 查询。
- `quiescence` 为 `{lease_id,purpose,state}`，`state` 为 `clear/busy/unknown`。`clear` 证明托管启动门仍关闭、受托管进程已停净、无可识别的非托管实例且包作业已收口，客机证明规则见[应用契约 §5](desktop-app.md#5-cgroup停止和导出)。合法租约已建立时，三种停净结果均以 `ok:true` 返回。失败码 `busy` 用于其他操作，或与既有租约冲突且未建立该租约的请求。宿主只为本次操作使用此证明。包请求进入执行前在锁下再复核，导出只在应用和服务证明均有效时开放共享。
- 首装及升级的 `expires_at` 使用签名索引的 RFC 3339 UTC 秒精度上限。宿主发起前按宿主 UTC 检查，客机在写包前按其 UTC（`CLOCK_REALTIME`）再次检查。已知时钟不可用或失准时拒绝，作业等待与取消的持续时间以单调钟计算。
- 失败码为 `unsupported`、`invalid_request`、`stale_instance`、`stale_generation`、`not_allowed`、`busy`、`no_window`、`needs_restart`、`resource_unverified`、`insufficient_space`、`artifact_unverified`、`authorization_expired`、`package_failed`、`stop_unverified`、`keyring_unavailable`。错误正文由宿主投影，不附应用输出或包管理器日志。

#### 撤回帧预算

- 宿主全量映射索引及高水位的 `{id,version}` 到 wire 的 `{app_id,app_version}`，上限一致为 256 条。两端按 Debian 版本等价拒绝重复项。使用紧凑 UTF-8 JSON，字段名及 ASCII 值按原字节序列化，无可选填充、ASCII 的 Unicode 转义、额外空白或未知字段，末尾一个 LF。不得省略条目或分帧提交。
- `app_id` 固定 14 字节，版本最长 128 ASCII 字节且无 JSON 需转义字符，单条对象最多 172 字节。最宽请求封套含空数组和 LF 为 398 字节（128 字节 `id`、两代次各 16 位、两许可均为 `false`）。满数组最多 `398 + 256 × 172 + 255 = 44,685` 字节，严格小于 65,536。发送端预检，接收端拒绝超 256 条、超 44,685 字节或同一策略中任何无效项，禁止部分应用。策略同步失败时关闭启动和包准入，重新同步取得完整策略回执后才恢复。当前连接应用新策略时先封闭已撤回版本，再确认策略生效。

#### 客机事件

| `event` | 握手代次以外的字段 | 意义 |
|---|---|---|
| `desktop_state` | `policy_generation,device,session,resource,entries` | 与状态查询同型，公布能力探针和实例变化 |
| `desktop_focus` | `focus,focus_id?` | 活动窗口已改变。宿主请求引起的事件附该 `focus_id`，本地变化无此字段 |
| `desktop_job` | `job` | 与查询同型的作业状态，旧连接的迟到结果须重查 |
| `desktop_quiesced` | `quiescence` | 与冻结请求同型，可作为相同 lease、用途与代次的停止回执 |
| `desktop_oauth` | `app_id,instance_id,stage`，`stage` 为 `browser_opened` 或 `app_activated` | **兼容保留（已退役发送）**：`desktop_oauth_v1` 能力位、握手协商与宿主闭集合解码保持兼容，但 `cch-guestd` 不再发送此事件；宿主浏览器/应用切页统一由 EWMH 驱动的 `desktop_focus` 驱动。帧无 `claude://`、授权码、state 值、完整登录 URL 或用户数据 |

同一控制连接上，由请求引起的事件在其应答写出后发送。宿主忽略非当前连接/会话/账号/VM/实例与过时代次的事件。焦点事件仅确认或更新实际选择，不反向再发同一次激活。桌面应用与浏览器间切页统一由 `desktop_focus` 驱动（仅用于当前前台账号且无弹窗或操作冻结时），独立于通用 `browser_opened`、不触发宿主外部客户端，不获得剪贴板权限。

[共同 wire 向量](desktop-wire.tsv)每行以唯一名称和一个 TAB 开头，之后是原始 JSON 字节和一个 LF。按名称取样，保留重复键、指数写法和末尾 LF。`versions` 是撤回版本的等价对与升序样本。各帧独立验报文，不构成连续作业。

- `hello` 请求协商 OAuth 事件。旧 boot 的 `hello_old_boot` 应被拒绝。更换 `client_session_id`、未协商 OAuth（`hello_no_oauth`）或追加任何 URL 字段时，`oauth` 不得进入 UI。
- `clearance` 只在同 VM 的导出操作持有匹配租约且回执仍有效时提供应用停净证明，服务仍须独立证明。替换 boot ID、租约 ID，或把 `clear` 改为 `busy` 时，宿主不得挂载可写共享。
- `package` 测试装包字段，须另有匹配的 `package` 租约及目录授权，测试清单不能执行实际安装。把其中 `index_serial` 改为 9,007,199,254,740,992 或令装入版本命中完整策略的撤回项，客机均须拒绝。

满帧向量 `policy_full` 按 `policy` 键序构造。`id` 为 128 个 ASCII `x`，两代次均为 `9007199254740991`，两许可均为 `false`。撤回版本依序为 ASCII `1`、从 `000` 到 `255` 的三位序号、124 个 `a`，每项 ID 均为 `claude-desktop`。保留相同的两个握手 ID，UTF-8 紧凑序列化并追加一个 LF。总长为 44,685 B，SHA-256 为 `20e1c498e3fb836c30b8ee2c2a9b91ac0ce6cc7a10baef8fd67f788e19895629`。追加同形的第 257 项必须被拒绝。

## 3. 端口 `1025`：终端会话协议

每条连接对应一个会话。帧格式为 `[1 字节 type][4 字节 big-endian uint32 length][payload]`，首帧上限 4 MiB。32 个会话槽已满时，客机从独立的 8 槽拒绝池返回 `ERROR {"code":"busy","message":"..."}` 并关闭连接。拒绝回复的绝对截止为 1 秒，拒绝池饱和时直接关闭新连接。

### 3.1 `OPEN` 交互式 PTY 会话

| `type` | 方向 | `payload` | 说明 |
|---|---|---|---|
| `0x01` `OPEN` | 宿主 → 客机 | UTF-8 JSON：`{"cols":120,"rows":36,"cwd":"/mnt/share/...","cmd":[]}` | 建连后首帧；`cmd` 为空则启动默认登录 shell，非空则直接执行（如 `["claude"]`）；若 `cwd` 不存在则回退 `$HOME` |
| `0x02` `DATA` | 双向 | 原始 PTY 字节流 | 标准输入 / 终端输出 |
| `0x03` `RESIZE` | 宿主 → 客机 | UTF-8 JSON：`{"cols":140,"rows":40}` | 触发 `TIOCSWINSZ` |
| `0x04` `EXIT` | 客机 → 宿主 | UTF-8 JSON：`{"code":0}` | 进程退出后发送并关闭连接 |
| `0x05` `ERROR` | 客机 → 宿主 | UTF-8 JSON：`{"message":"..."}` | 启动失败时发送并关闭连接 |

| 状态 | 宿主可发送 | 客机响应与转移 |
|---|---|---|
| 建连 | `OPEN` | 成功后进入会话，失败时发送 `ERROR` 并关闭 |
| 会话 | `DATA`、`RESIZE` | PTY 的 stdout/stderr 合流为 `DATA`。退出时发送 `EXIT` 并关闭 |

旧 App 和 CLI 可继续直接发送 `OPEN`，该模式没有启动确认帧或输入信用窗口。

### 3.2 `OPEN2` 严格会话

首帧为 `0x0A OPEN2`，UTF-8 JSON 对象，未知字段拒绝。公共字段包括 `cols`、`rows`（`uint16`）、`cmd: [string]`、`tty: bool`、`cwd`、`required_caps: [string]`，以及可省略的 `env: {string: string}`。`tty: true` 时行列须非零，空 `cmd` 启动默认登录 shell。`tty: false` 时行列可为零，`cmd` 必须非空，`stdin` 仅接受字符串 `pipe` 或 `null`，省略时为 `pipe`。`tty: true` 时省略 `stdin` 字段。

`cwd` 必须显式选择以下一种：

| `kind` | 额外字段 | 客机检查 |
|---|---|---|
| `guest_home` | 无 | 降权后进入客机用户家目录，失败即拒绝 |
| `guest_path` | `path: string` | 无 NUL 的绝对路径。降权后打开目录并对同一 fd 执行 `fchdir` |
| `host_path` | `share_name: string`、`rel_components: [string]`、`expected_guestd_boot_id: string`、`expected_share_generation: uint64`、`same_path?: bool` | 实例和代次须精确匹配，共享名须在已提交表内，每个组件须是合法的单一文件名。`same_path` 缺省为 `false`，使用 `/mnt/share/<share_name>`。为 `true` 时要求该实例及代次已成功登记对应同路径绑定，并在 `fork` 前复核挂载根身份，否则返回 `cwd_unavailable`。两种情况下都在降权后从已打开的根逐级使用 `openat(O_DIRECTORY \| O_NOFOLLOW \| O_CLOEXEC)`，对最终 fd 执行 `fchdir`。同路径启动时子进程的 `getcwd()` 和 `PWD` 使用同一绝对路径 |

两种路径模式都拒绝内部备份共享 `__cchouse_transfer__`。客机在 `fork` 前校验请求、能力及共享代次。已提交共享根遇到瞬态 `ENOENT` 时可在总准入截止内短退避重试，重试窗口至多 2 秒。准入检查、目录打开与启动和栅栏切换互斥。降权、严格切换目录等启动步骤通过关闭时自动释放的 CLOEXEC 状态管道确认，目录切换失败时目标程序尚未执行，且不会回退到家目录。

环境变量只接受 `CLAUDE_CODE_ENTRYPOINT`、`CLAUDE_AGENT_SDK_VERSION`、`MAX_THINKING_TOKENS`、`COLORTERM`、`FORCE_COLOR`、`NO_COLOR`、`LANG`、`LC_ALL`、`LC_CTYPE`，最多 16 项，键和值合计最多 4096 UTF-8 字节。拒绝重复键、NUL 和含 `=` 的键。客机清空继承环境，设 `LANG=C.UTF-8`，再应用白名单值，最后强制设置 `PATH`、`HOME`、`USER`、`LOGNAME`、`SHELL`、`TERM`、`DISPLAY`、`XAUTHORITY`、`BROWSER`。PTY 的 `TERM` 为 `xterm-256color`，管道为 `dumb`。拒绝消息和日志不含环境变量值。客机只带 C 类 locale，`cch` 发送前把 `LANG`、`LC_ALL`、`LC_CTYPE` 中除空值、`C`、`POSIX` 以外的值改为 `C.UTF-8`。

| 帧 | 方向 | 负载与语义 |
|---|---|---|
| `0x02 DATA` | 双向 | 宿主发输入原始字节，客机发 PTY 字节或管道 stdout |
| `0x03 RESIZE` | 宿主 → 客机 | `{"cols":140,"rows":40}`，仅 PTY，行列须非零 |
| `0x04 EXIT` | 客机 → 宿主 | `{"code":N}`，输出完整时发送，信号退出按 `128 + signal` |
| `0x05 ERROR` | 客机 → 宿主 | `{"code":"...","message":"...","exit_code"?:N}`，发送后关闭 |
| `0x06 STDERR` | 客机 → 宿主 | 管道 stderr 原始字节 |
| `0x07 STDIN_EOF` | 宿主 → 客机 | 空负载，仅非 PTY。排在已接收 `DATA` 之后，关闭子进程 stdin。随后禁止再发 `DATA` 或 `STDIN_EOF` |
| `0x08 SIGNAL` | 宿主 → 客机 | `{"sig":"INT"\|"TERM"\|"HUP"\|"QUIT"}`。立即向管道会话组或 PTY 前台组发温和信号，取不到可用 PTY 前台组时发往会话组 |
| `0x09 WINDOW` | 客机 → 宿主 | `{"bytes":N}`，为两种模式增加输入信用，首个窗口为 `262144` 字节 |
| `0x0A OPEN2` | 宿主 → 客机 | 上文定义的严格启动请求，只允许作为首帧 |
| `0x0B OPENED` | 客机 → 宿主 | `{"caps":[...],"cgroup_reap":true,"guestd_boot_id":"..."}`，启动成功的第一帧。`cgroup_reap` 如实报告本会话是否使用委派的回收子组 |

| 状态 | 宿主可发送 | 客机响应与转移 |
|---|---|---|
| 建连 | `OPEN2` | 拒绝时仅发 `ERROR`。成功时先发 `OPENED`，紧接初始 `WINDOW`，之后才发会话输出 |
| PTY 会话 | `DATA`、`RESIZE`、`SIGNAL` | 客机发 `DATA` 及回补 `WINDOW` |
| 管道会话 | `DATA`（仅 `stdin: pipe`）、`STDIN_EOF`、`SIGNAL` | 客机发 stdout `DATA`、`STDERR` 及回补 `WINDOW`。`stdin: null` 绑定 `/dev/null` |
| 结束 | 无 | 清理会话后发送 `EXIT` 或 `ERROR` 并关闭。连接已断或写入超时时直接清理并结束 |

`DATA` 必须非空且不超过剩余信用。启用信用后单帧与在途输入总量上限均为 256 KiB。消费或管道 `EPIPE` 后丢弃的字节在累计 64 KiB 或输入队列排空时回补，每字节最多回补一次。输入写入和控制帧分发独立进行。所有输出经单一写者按整帧发送，单帧写入超过 15 秒时直接断连。

会话子进程在两种模式都创建新进程组，仅 PTY 设置控制终端。有可用委派时，子进程在降权前进入 `sessions/` 下的专属 cgroup v2 叶级子组。`SIGNAL` 始终使用温和的进程组信号。正常退出、启动失败、协议错误、断连及写超时均触发清理。委派模式杀死并移除整个会话子组，可回收已脱离进程组的后代。无委派时回收原进程组；要求完整进程树回收的客户端应在 `required_caps` 中声明 `require_cgroup_reap`。

子进程退出后最多等待 2 秒排空输出。各输出都正常到达 EOF 时，客机发完已排队输出，随后发 `EXIT`。输出未到 EOF 时，停止读取并清理子树，随后发送 `output_incomplete`，即使子进程原本退出码是 `0`。

| `ERROR.code` | 含义 |
|---|---|
| `protocol_error` | 请求格式、字段、环境、帧顺序或输入信用非法 |
| `unsupported` | `required_caps` 包含当前实例不支持的能力 |
| `busy` | 会话槽满或共享栅栏准入等待超时 |
| `cwd_unavailable` | 实例、共享代次或目录核验失败，或降权后无法进入严格工作目录 |
| `spawn_failed` | 会话创建或目标程序启动失败 |
| `output_incomplete` | 进程退出后输出未完整交付。`exit_code` 仅是诊断数据 |

## 4. 端口 `1026`：SSH 转发协议
- 纯裸字节流：宿主连接客机 vsock `1026`，`cch-guestd` 立即连接 `127.0.0.1:22` 并双向拷贝，任一端 EOF 则半关闭/释放。
- 宿主机 `~/.ssh/config` 写法示例：
  ```
  Host cch-work
    User claude
    ProxyCommand cch ssh-proxy work
    StrictHostKeyChecking accept-new
  ```

## 5. 端口 `1028`：扩展转发协议
- 仅接受 `VMADDR_CID_HOST`。宿主每个 HTTP 请求新建一条连接，首行为 ≤ 1 KiB 的严格 UTF-8 JSON + `\n`，字段恰为 `{"v":1,"guestd_boot_id":"…","sync_generation":N,"plugin_id":"hello-http","instance_id":"…"}`，2 秒内必须到达。重复键、未知字段、类型不符或超时均为 `protocol_error`。
- 客机核对实例、`instance_id` 为该扩展当前 `running` 的实例，且 `sync_generation` 不小于该实例的启动代次、不大于当前已接受代次。扩展不监听 TCP，只在 supervisor 为该实例创建的 `/run/cch-plugins/<instance_id>/`（属主为扩展专属用户、`0700`，父目录 `0711`）中以 `AF_UNIX` 监听 `http.sock`；不切换网络命名空间，扩展出网仍走账号网关。拨号前在该扩展的串行域中把 `1028` fd 与新建上游 fd 以 `dialing` 登记，经端点目录 fd connect 后读取 `SO_PEERCRED`，内核记录的监听者 UID/GID 须为该扩展专属用户；再从同一 socket 读取 `SO_PEERPIDFD`，该 pidfd 所指进程须存活、位于当前实例 cgroup 叶子且实际 UID/GID 相符，读取 `/proc` 前后都确认 pidfd 存活，以排除 PID 复用（内核不支持 `SO_PEERPIDFD` 时不报告 `plugin_host`）；最后回到同一串行域复核实例未变、未撤销且 pidfd 仍存活，才转为 `established`，回 `{"ok":true}\n` 并双向裸字节拷贝；失败回 `{"ok":false,"code":"…"}\n`（≤ 256 字节）并关闭。
- 尚未完成握手的连接全局最多 16 条，超出直接关闭；已转发连接每个扩展最多 32 条、全局 256 条，超出回 `busy`。实例撤销时先标记撤销，再关闭其登记的全部 `dialing` 与 `established` 连接，然后停止进程树、删除端点目录与叶子，最后发出 `plugin_state` `stopped` 作为关闭回执。完整规则、错误码与故障隔离要求见 [扩展契约 §3.7、§5.2–§5.3](plugin.md#52-1028-握手)。
