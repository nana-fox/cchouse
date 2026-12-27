# 单账号备份容器 `CCHBK01`

`.cchbackup` 封装单个账号的配置，以及可选的代理凭据、Claude Code 状态和 Chromium 状态。宿主由 `BackupContainer` 读写容器，由 `AccountBackupCoordinator` 编排导出与恢复。客机由 `LogicalStateScripts` 生成和安装逻辑态归档。通过一次性链接传输 `.cchbackup` 密文的客户端接口见 [备份链接客户端接口契约](backup-link.md)。

## 文件结构与密钥派生

文件依次包含 8 字节魔数 `CCHBK01\0`、4 字节大端头部长度、UTF-8 JSON 头部和加密分块。头部长度为 1 至 65,536 字节。头部字段为 `format_version`（当前为 `1`）、`created_at`（ISO 8601）、`kdf`、`cipher` 和 `chunk_size`。成功认证并校验载荷后，`BackupContainer.Opened.createdAt` 返回头部时间。

- 口令以 NFC 规范化后按 UTF-8 编码。导出口令最少 8 个字符。应用生成的恢复口令由安全随机源提供 120 位熵，显示为 6 组各 4 个 Crockford Base32 字符。
- `kdf.alg` 为 `pbkdf2-hmac-sha256`。`kdf.salt_b64` 是每份备份独立生成的 32 字节随机盐的 Base64 编码。`kdf.iterations` 默认 600,000，允许 600,000 至 10,000,000。PBKDF2 输出 32 字节主密钥。
- `headerHash` 为魔数、头部长度与原始 JSON 字节拼接后的 SHA-256。HKDF-SHA256 以主密钥为输入、`headerHash` 为盐、UTF-8 `cchouse-backup-v1` 为 `info`，派生 32 字节内容密钥。
- `cipher` 为 `aes-256-gcm-chunked`。每帧为 4 字节大端明文长度、等长密文、16 字节认证标签。`chunk_size` 默认 1 MiB，允许 64 KiB 至 4 MiB。每个非末帧的明文恰为 `chunk_size`，末帧较短。明文总长恰为整块倍数时，写入一个长度为零的认证末帧。
- 块序号从 0 开始。每帧 nonce 是 4 字节零值接 8 字节大端块序号。AAD 依次为 `headerHash`、8 字节大端块序号和 1 字节末帧标记（`0` 或 `1`）。读取端根据文件是否还有后续字节确定末帧，用认证和帧长度检查拒绝截断、重排与尾随数据。认证失败统一报 `corruptOrWrongPassphrase`。

导出将加密流写入权限为 `0600` 的同目录临时文件，完成后 `fsync` 并原子换名。默认明文总量上限为 2 GiB，包含 TLV 开销。单条记录上限为 1 GiB，JSON 记录另限 1 MiB。

## 加密载荷

每条 TLV 记录由 1 字节标签、4 字节大端值长度和对应字节数的值组成，可跨加密分块。写入按标签顺序进行。读取要求恰有一条 manifest，拒绝未知或重复标签及不完整记录。

| 标签 | 内容 | 条件 |
| --- | --- | --- |
| `0x01` | `manifest.json` | 必须。包含 `format_version`、`source`、`account` 和 `contents` |
| `0x02` | `ProxySecret` JSON（`exit`、可选 `front`） | 可选，仅固定节点账号允许携带 |
| `0x03` | `claude-home.tgz` | 可选，Claude Code 逻辑态 |
| `0x04` | `chromium-profile.tgz` | 可选，Chromium 逻辑态 |

`source` 记录来源 App 版本和可用的 Chromium 版本及主版本。`account` 记录建议 ID、显示名、CPU、内存、网络模式、固定节点锁、剪贴板偏好和共享目录名。`contents` 中的存在标志须与实际标签匹配，每个归档须有对应的小写十六进制 SHA-256，读取时校验归档字节。

## 客机白名单与一致性

**Claude Code**以客机用户家目录为根，导出 `.claude.json` 和 `.claude/` 中的普通文件及目录，包括 `.claude/.credentials.json`。复制时跳过树内符号链接和特殊文件，无法查看的条目使导出失败，不会静默漏掉，检查关键根路径及凭据文件的类型。两份凭据相关 JSON 存在时必须非空且可解析，导出检查失败后重新复制并重试一次，恢复在安装前再次校验。

**Chromium**以 `~/.config/chromium/` 为根，导出下列项目。

| 类型 | 路径 |
| --- | --- |
| SQLite | `Default/Network/Cookies`、`Default/Cookies`、`Default/Login Data`、`Default/Login Data For Account`、`Default/Web Data` |
| 独立文件 | `Local State`、`Default/Preferences`、`Default/Secure Preferences`、`Default/Bookmarks` |
| 目录及内容 | `Default/Local Storage`、`Default/Session Storage`、`Default/IndexedDB`、`Default/Extension State`、`Default/Local Extension Settings`、`Default/Extensions` |

Chromium 暂停租约覆盖客机导出或恢复阶段。导出对非空 SQLite 库执行 `VACUUM INTO` 并对副本执行 `PRAGMA quick_check`。Cookies 的 `encrypted_value` 或 Login Data 的 `password_value` 以 `v11` 开头时拒绝导出。客机 Chromium 使用 `--password-store=basic`。恢复安装前对暂存的 SQLite 库再次执行 `PRAGMA quick_check`。浏览器恢复会比对备份来源和已知的目标底包或运行中客机的 Chromium 主版本，目标主版本较低时可只恢复 Claude Code 与配置。

宿主把备份中实际包含且用户选择恢复的类别传给客机脚本。应有的归档缺失或无法读取时，脚本返回 `6`，不改动环境，也不会只恢复另一类。恢复按白名单提取到客机私有目录，仅接受普通文件和目录，拒绝绝对路径、`..` 路径段、链接和设备等特殊类型。Chromium 可接受 `Default`、`Default/Network` 及其子目录结构，其中普通文件仍须匹配表中路径。`SingletonLock`、`SingletonSocket`、`SingletonCookie`、`RunningChromeVersion` 和 `lockfile` 这些名称一律拒绝。修改白名单时应同步调整导出与恢复两端及其放行和拒绝测试。

## 客机暂存与清理

导出和恢复分别在客机家目录建立权限为 `0700` 的 `.cch-backup.XXXXXX`、`.cch-restore.XXXXXX`。正常结束和脚本内失败时脚本自行删除。取消、超时或断线时 guestd 强制结束整个进程组，脚本无法清理，由下列步骤补上。

- 脚本从开始到最后一个子进程退出，一直持有客机家目录的 `flock`。清理拿到同一把锁才判断残留，因此不会碰到正在写入的暂存。备份脚本最多等锁 30 秒，等不到就跳过清理继续执行。
- 命令异常结束后，宿主在交还操作许可前执行一次清理，最长 10 秒。环境普通开机首次就绪时、每次导出或恢复开始时也会清理，覆盖旧版本留下的残留。清理失败不影响原操作结果。
- 只删除同时满足以下条件的目录：名字完整匹配；是真实目录；属主为客机用户；组和其他用户无权限；顶层只有同一种操作会建立的目录；其中任何条目的 `ctime`，都不晚于暂存根目录的创建时间加 900 秒（脚本单次最长 600 秒）。判定可删后先给根目录加粘滞位。清理中途被打断会刷新目录的 `ctime`，再次清理带此标记的暂存时不看真实目录的时间，文件和链接仍逐个检查。任一不符或无法读取时整份保留，宿主只记录不含路径的日志。
- 恢复在替换浏览器资料的两次改名之间中断时，清理先把原资料移回。移不回，或正式位置已另有资料时，保留整份暂存。脚本自身失败时同样如此。

## 导出与恢复上限

本地备份和备份链接共用同一个导出流程。Claude Code 和 Chromium 分开计数，每类普通文件内容最多 4 GiB，文件和目录合计最多 100,000 个。等于上限时允许导出和恢复。目录自身计一个成员，暂存根目录和 tar 扩展头不计入。SQLite 按快照计。压缩后每类仍限 1 GiB，容器明文总量仍限 2 GiB（含配置和 TLV 开销）。链接服务可另设更低的上传上限。

- 复制时检查大小和数量，写 tar 时按实际归档成员再检查。压缩流写入前逐块检查，计入 gzip 尾部。两类归档均通过后才完成传输清单。容器总量在创建加密输出前核对，失败不替换目标文件，也不进入上传。
- 恢复先检查成员和声明大小，再按最多 128 KiB 一块读取并逐项核对实际长度、填充和归档结尾。保留 v1 导出的高压缩比资料，按解压量限制，不按压缩比猜测大小。单个成员的 tar 头及扩展头读取预算为 128 KiB，不保留已处理的成员列表。
- 恢复暂存的路径比导出暂存长 1 字节。导出逐项检查文件和目录，恢复时会超出 Linux 路径上限（4,095 字节）的资料在导出时拒绝，以保证本版和 0.1.54 都能恢复。0.1.54 及更早版本已导出的临界路径备份可在新版恢复。
- 新环境磁盘为 24 GiB。最满时两套暂存资料加上 Claude Code 安装副本的文件内容合计最多 12 GiB，另需系统、文件系统和目录空间。浏览器资料在同一文件系统内改名安装。复制 Claude Code 前检查剩余空间，磁盘不足时恢复可能失败。宿主也需要足够的实际可用空间。
- v1 容器及归档格式不变。旧版导出的备份可按新上限恢复。超过旧上限的备份需要使用支持新上限的版本恢复。

## 客机退出码

| 退出码 | 含义 |
| --- | --- |
| `0` | 客机脚本成功 |
| `3` | 导出未找到逻辑态。宿主可继续生成仅含配置及可选代理凭据的备份 |
| `4` | 源路径或安装目标存在符号链接或异常类型 |
| `5` | 复制、JSON、凭据文件或 SQLite 完整性校验失败，或 Chromium 安装失败 |
| `6` | 恢复归档不可读、应有的归档缺失、包含非白名单路径或类型，或没有可恢复的归档 |
| `7` | 导出发现不可迁移的 Chromium `v11` 密钥环数据 |
| `8` / `9` | Claude Code 资料超出解压大小 / 成员数上限 |
| `10` / `11` | 浏览器资料超出解压大小 / 成员数上限 |
| `12` / `13` | 导出时 Claude Code / 浏览器资料压缩后过大 |
| `14` | 恢复时新环境磁盘空间不足 |
| `15` / `16` | 导出时 Claude Code / 浏览器资料的路径过长 |
| `20` | 仅用于清理：有残留在脚本结束后被改动过或无法判断，已保留 |

恢复时，建立暂存、解包、建目录、打开、写入或关闭目标文件，以及安装浏览器资料遇到 `ENOSPC` 均返回 `14`。其他目标错误（含 `EDQUOT`）在解包阶段返回 `6`，其余阶段返回 `5`。读取归档出错返回 `6`，读取暂存出错返回 `5`，不按 `ENOSPC` 归类。若复制已经失败，关闭文件时的错误不覆盖原错误。

## 隐私与隔离

- 明文头部只含容器参数和创建时间。Manifest 位于密文中，不包含宿主绝对路径、设备或 inode、MAC、machine ID、探活 IP 或地区、代理凭据。恢复生成新虚拟硬件身份，共享目录需在目标机重新授权。Manifest 可保存账号的 `same_path` 开关，旧归档缺少该字段时按关闭恢复。
- 导出从宿主凭据存储读取代理凭据。恢复前，解密后的凭据仅在宿主内存中传递，建号时可写入宿主凭据存储。客机传输挂载只包含逻辑态归档，恢复时以只读挂载供离线临时客机读取。导出未运行的账号时也以离线模式临时启动。暂存的权限与生命周期见 [存储布局](storage-layout.md)。
- 节点预览按配置 `endpoint_label` 使用协议和 `host:port`。完整链接、用户名、密码、UUID 和私钥禁止进入预览、日志或客机。恢复预览通过宿主临时 Xray 探活，成功后将结果作为已绑定账号的 `last_probe` 写入本机配置。检测失败时默认勾选跳过备份节点，用户可以更改选项。跳过后创建保留 `.fixed-node-locked` 的待绑定账号，正常开机在绑定前拒绝执行。
- **扩展不入备份**：v1 不包含扩展制品、扩展库状态、启用意图（`plugins.json`）、稳定端口、令牌（`secrets/plugins/`）与客机扩展数据目录（`/var/lib/cch-plugins/`），不为此新增 TLV 标签或 manifest 键。恢复出的账号扩展全部为停用，需在目标机重新安装并启动。离线临时启动的导出/恢复 VM 不附加 `cchplugins`、不运行扩展。在线导出时，导出的账号独占操作许可同时持有该账号的**扩展启动禁令**：取得许可后、把 `__cchouse_transfer__` 加入 `cchshare` 之前设置禁令并撤流（扩展代理返回 `503`），取消许可前尚未发出的对账与排队重试，下发 `plugins: []`（不带 `stop_ids`）的 `plugin_sync`，响应须为 `plugin_sweep_state == "clean"` 且完整停止账本每项为 `stopped`（零实例证明），否则中止导出。从取得许可起不启动新实例，从取得零实例证明起至清理完成保证零实例。禁令持有期间普通对账、控制通道重连、guestd 重启后的对账与排队重试都只下发空期望集合，不启动任何扩展。传输共享从 `cchshare` 移除且对应 `share_fence_commit` 成功后才清除禁令并恢复扩展；移除或提交失败时沿用 `AccountBackupCoordinator.cleanupResources` 的 `stopForBackup` 停机退路，VM 确认停止后才清除禁令。因此导出挂载期间不存在扩展实例；扩展进程的私有挂载命名空间另外遮蔽 `/mnt/share`，作为纵深防御，由隔离探针单独验证。见 [扩展契约 §3.5、§7.5](plugin.md#75-停机重置换节点与备份)。
- 备份口令不持久化。复制时写入 `org.nspasteboard.TransientType` 和 `com.cchouse.backup-passphrase`，同步至客机时跳过带私有标记的剪贴板条目。默认 60 秒到期后仅清理仍持有原标记且 `changeCount` 等于写入时记录值的剪贴板。

## 托管桌面应用与在线导出

- `CCHBK01` 格式 v1 的头部、manifest、TLV、密钥派生和加密分块零改动。桌面应用制品、登记、启动意图、应用专属资料（含 Electron profile、Cookie、keyring 及应用登录态）均在 v1 白名单之外。现有 Claude Code 白名单仅携带 CLI 逻辑态，Chromium 仍使用 basic 存储并执行 v11 门禁。
- 在线导出在 `AccountBackupCoordinator` 取得账号独占许可时，在宿主封闭新的托管启动、窗口二次激活、MIME/深链与包作业，取消尚未发出的排队操作。等待已开始的 dpkg/apt 作业结束，向客机下发 `desktop_quiesce(purpose:"backup")`，客机冻结对应入口后确认全部受管应用 service/scope 和可脱离后代为空。以同一 VM、guestd boot ID、控制连接及导出操作的 `desktop_quiesced` 或等价查询回执证明停净。应用证明与上节服务零实例证明均通过后才允许挂载可写 `__cchouse_transfer__`。
- 应用（含可识别的非托管实例）仍运行、包作业未收口、任一回执缺失或无法证明停净时，不挂传输共享。提示先退出或沿用已有停机导出路径。能够使用桌面控制协议的客机均须取得本次 `desktop_quiesce` 回执，普通状态查询即便显示 `absent` 也不证明已冻结。
- 旧客机省略回执须同时满足两项正向证据。其一是与账号实例和当前磁盘代次匹配的有效宿主登记显示 `never_admitted:true`，自已验证黄金盘创建起持久保留。其二是本次 VM 确认从未附加应用设备，且当前握手身份与已知不具备托管应用入口的客机构建匹配。新控制连接重验 VM 与 boot ID。登记缺失（包括已有盘的 `ENOENT`）、损坏、来源不明、磁盘代次无法验证或仅有空应用列表时，这条退路不成立。 [磁盘代次登记](storage-layout.md#桌面应用与布局兼容)
- 禁令覆盖恢复控制连接、guestd 重启、传输共享挂载与提取，直到共享移除且相应 `share_fence_commit` 成功。新 guestd 默认禁启，旧 boot ID 的回执作废。意外断线期间不继续打开共享。清理失败按 `stopForBackup` 退回停机，确认 VM 停止后才释放禁令。临时离线导出/恢复 VM 不附加 `cchapps`，不自动启动应用。
- 若导出窗口内检查发现非托管实例或失去停净证据，停止提取并清理共享，归档不发布。连续禁启覆盖受控入口，客机任意命令执行的账号内信任边界与复核时点见[桌面应用契约 §5](desktop-app.md#5-cgroup停止和导出)。
- 恢复创建新的账号磁盘代次，无桌面应用装入记录。恢复结果页可显示「扩展与桌面应用需在恢复后重新启用或登录」。参见[桌面应用契约 §5](desktop-app.md#5-cgroup停止和导出)。

## 版本演进

头部和 manifest 均使用 `format_version = 1`。添加不影响安全判定的可选 manifest JSON 键时继续使用 v1，旧读取端忽略未知 JSON 键。增加 TLV 标签或更换 KDF、AEAD 或分块契约时发布 v2，并在新读取端保留 v1 读取能力。v2 头部需保留旧端可解码的版本字段及头部结构，让 v1 读取端用 `unsupportedVersion` 提示升级。
