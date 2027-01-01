# 账号客机桌面应用契约

本契约对应 [#223](https://github.com/nana-fox/cchouse/issues/223)。首发为 Debian 13 ARM64 上的官方 Claude Desktop（ID `claude-desktop`），支持 Chat、Code 与 MCP。Cowork 依赖的嵌套 KVM 和虚拟化包不在首发范围。应用由用户按需装入和打开，关机、重启、恢复和重连均不自动启动。仅接受签名目录内的一方官方包，项目发布物不捆绑厂商二进制。添加其他厂商须单独评估账号内信任和数据访问。

## 1. 信任边界与运行准入

- Desktop 以账号的 `claude` UID/GID 在客机内运行，与内置 Chromium、Claude Code 同享该用户的权限和 X 会话。该用户的免密 sudo、CLI/浏览器数据及其已授权的项目共享对应用可达，受共享原有读写权限约束。首次装入时应明确提示。`service` 的专属 UID 与遮蔽仍适用，见[扩展契约 §3.5](plugin.md#35-挂载遮蔽与单向隔离)。
- 安装、升级和新启动要求本次 VM 实配 ≥ 6144 MiB 且 ≥ 4 核（开机前按用途自动分配；运行中低配账号须经用户确认重启一次以扩容），且该账号实际运行模式为已绑定 `fixed_node` 或显式 `host_direct`。`offline`、待绑定、正在暂停或未连通均不准入，含桌面项、MIME 处理器和二次激活。停止、读取状态及取得停净证明独立于网络、磁盘和内存门控。
- `fixed_node` 唯一网卡为 `libcch_gateway.a`，受既有撤流规则控制。显式事件或静默故障确认后 ≤1 秒撤流，静默故障的判定时间另计。`host_direct` 使用 VZNAT，出口 IP 与宿主共享。索引和制品下载走宿主网络，客机包事务无出网，应用运行流量走本账号的 VM 网卡。应用能力和设备附加独立于 #217 `plugin_host`。参见[网络设计](../designs/41-silent-loss.md)。
- 支持的 guestd、挂载、会话或 cgroup 门禁任一失败时，仅桌面应用不可用。新 SaaS 账户、遥测、任意包源和跨出 VM 的宿主 MCP 桥不在本契约范围。

### 旧环境的桌面应用授权

- [卷身份检查](storage-layout.md#跨重启的卷身份)先于系统升级、资源分配与应用设备挂载。登记失配或不可读时跳过自动升级，不锁定重试，不按旧安装记录增加资源或附加应用设备。其他环境及普通终端启动不受影响。
- 开关、菜单、浏览器或终端切页、命令行和后台启动均不询问或代为授权。只有旧卷证据不足且符合新授权条件时，曾安装应用的环境在用户点「打开」后才询问。允许的对象是当前环境，可能是无法区分的跨卷副本。用户操作不能证明原盘。取消不写登记，不启动应用。无安装记录的环境在用户明确安装时合并确认。
- 关机时「允许并打开」先重新核验并保存授权，再按现有准入检查打开当前版本。运行中或确认时已由命令行启动，只在内存中安排「下次关机后启用」。确认期间从运行变为关机则只保存授权，不启动。正常停止或重启间隙重新核验后提交，退出时放弃。绑定固定节点触发停机时，在绑定事务完成后、再次启动前独占提交。等待系统组件让路期间确认的授权，在让路结束或取消时趁环境仍处于停机状态处理。失败提示保留到再次启动后。失配期间不提供在线备份停净证明。卷冲突、文件替换、属性损坏或失配且有未决作业时保留原件，拒绝新授权。普通备份不含桌面应用安装记录、资料及登录状态。
- 新登记中的应用声明用于首次开机分配资源和保护缓存。正常启动握手后，只有控制会话、当前 VM 与盘代次、版本、清单摘要和撤回检查均通过才允许启动。客机报告未安装时不自动安装。版本或摘要不同不改写宿主声明，保留当前环境并提示联系支持。安装未完成时等待客机收口。两类情况均禁止打开，不引导用户移除所有环境的应用。状态不明时也禁止打开。

## 2. 离线供应链

### 2.1 签发与索引

1. 签发侧从固定厂商 HTTPS 源取得 `Release` 和 `Release.gpg`（或等价的 `InRelease`），以事先可信、按指纹钉住的厂商 OpenPGP 公钥验证签名。按源和发行通道检查受签的 `Date` 不回退，以及存在的 `Valid-Until` 尚未过期。通过受签 Release 的长度与 SHA-256 核验 ARM64 `Packages`，从中核对包路径及 `Package / Version / Architecture / Size / SHA256`，再逐件下载核验。Debian 补件走 Debian 归档的独立受信任签名链，不能以厂商密钥替代。
2. 针对明确的底包 `disk_id` 和 ARM64，以该底包 dpkg 状态求解所有 `Pre-Depends`、`Depends`（含备选、版本、架构约束）及显式运行依赖。记录已满足的底包依赖、补件和本体的完整闭包。签发须验证无额外升级、卸载或下载就能完成该计划。显式补足 `gnome-keyring`、`xdg-desktop-portal-gtk`、`libglib2.0-bin` 及 `xdg-utils`（若底包已有则计入底包依赖）。跳过 `Recommends`。
3. cchouse 以限用于桌面应用索引的内置 Ed25519 公钥集为宿主根信任。索引唯一地址 `https://cchouse.app/apps/index.json`，由打开「扩展」、组内重试和 §2.3 的用户触发检查拉取，使用无 Cookie、无标识、无后台轮询的短会话，只接收无重定向的 HTTPS 200。签发与官网静态索引是上线依赖。服务插件既有索引、签名域、密钥范围、缓存和高水位各自独立。
4. 索引信封为 `{payload, signatures:[{key_id,sig}]}`。解析上下文为严格 UTF-8 JSON，拒绝 BOM、重复键、未知字段、`null` 和错误类型。base64url 无填充并要求规范往返，签名为 64 字节，信封 ≤1 MiB，签名 1–4 项且 `key_id` 不重复。签名消息为 ASCII `cchouse-desktop-app-index-v1` + 单字节 `0x00` + payload 原始字节。`key_id` 取公钥 SHA-256 前 8 字节的小写十六进制，至少一项由当前内置的 1–2 把桌面索引公钥验签通过。未知密钥不参与验证。

| payload 字段 | v1 约束 |
|---|---|
| `format`、`version` | `cchouse-desktop-app-index`、`1` |
| `serial` | JSON 整数，1–9,007,199,254,740,991（2⁵³−1） |
| `issued_at`、`expires_at` | RFC 3339 UTC 秒精度，`issued_at < expires_at`，间隔 ≤90 天。当前 UTC 在 `[issued_at − 5 分钟, expires_at)` 内 |
| `apps` | ≤32 项且 ID 唯一。每项含 `id,name,version,min_app_version,variants`，可选 `description`。ID 为 1–32 个小写 ASCII 字母、数字或连字符且首位为字母。名称 1–80、描述 1–240 UTF-8 字节，无控制字符。最低宿主版本为 `MAJOR.MINOR.PATCH`。首发只准许 `claude-desktop` |
| `apps[].variants` | 1–16 项，`base_disk_id` 唯一。字段 `base_disk_id, architecture, manifest_sha256, manifest_size, artifacts`，架构为 `arm64`，两种摘要字段为 64 位小写十六进制。`manifest_size` 为 1–262,144 字节。`artifacts` 为 1–256 个 `{sha256,size,url}`，摘要唯一，逐件 1 字节至 512 MiB，合计 ≤1 GiB |
| `revoked` | ≤256 个不重复的 `{id,version}`，首发 ID 仅 `claude-desktop`，安全撤回按 Debian 版本等价类累积。已撤回项不能同时可装入，接受更高 serial 时须保留已接受的各项。签发端在达到容量前准备带入既有撤回账本的协议升级，签发、宿主和客机均不得裁剪列表。对应 [wire 帧预算](guest-vsock.md#撤回帧预算) |

版本使用 Debian `[epoch:]upstream_version[-debian_revision]` 语法和 `dpkg --compare-versions` 的顺序。保留版本原串做包身份比对，比较等价版本视为同一排序位置，拒绝以重新拼写等价版本绕过撤回或充当升级。只允许向严格更新的版本升级。版本最长 128 ASCII 字节。URL 仅 HTTPS，长度 ≤2048 字节，主机小写，无 userinfo、显式端口、查询、片段与点路径分量。逐应用/归档源设置宿主名与路径前缀白名单，重定向拒绝。v1 字段永久封闭，后续格式或种类另用路径、签名域和高水位。

### 2.2 制品清单与宿主缓存

索引钉住每个变体的 `manifest.json` 原始字节摘要和长度。宿主从固定路径 `https://cchouse.app/apps/manifests/<manifest_sha256>.json` 获取清单，无重定向。发布前校验清单与索引身份、所有包摘要和字节数完全对应。清单规则沿用 §2.1 严格 JSON。字段如下：

| 字段 | 约束 |
|---|---|
| `version`、`app_id`、`app_version`、`base_disk_id`、`architecture` | `version=1`，其他字段须与索引和目标客机一致 |
| `packages` | 1–256 个 `{name,version,architecture,size,sha256}`，包含恰好一个名称和版本与本体匹配的 ARM64 项。包名符合 Debian 语法、≤128 字节，架构仅 `arm64` / `all`，同名唯一 |
| `base_packages` | ≤512 个 `{name,version,architecture}`，同名唯一且与 `packages` 不重叠。所列程序已配置且依赖满足 |
| `ext4_peak_bytes`、`ext4_peak_inodes`、`apfs_growth_bytes` | 正 uint64，签发侧在对应底包验证的冷装峰值预算。预算须覆盖制品与安装分配并留足文件系统元数据余量。升级另计 §3.2 |
| `keyring_sha256` | `/usr/share/keyrings/claude-desktop-archive-keyring.asc` 的唯一预期 SHA-256 |

宿主先下载校验到 `apps/part/`，对直接下载的每个包按字节数和 SHA-256 验收，包名来源固定为摘要。清单下载含重试总计限时 15 分钟。安装包不设整次下载的总时限。单次请求连续 45 秒未收到数据或连接中断时，从断点重试，依次等待 1 秒、3 秒。只有断点超过该包此前的最远位置，才重新计算重试次数。经出错恢复验证的断点可续传，最后一次校验始终从完整文件开始。以不跟随链接的 fd 查验普通文件、目录和身份，发布时从同卷 staging 原子改名到 `apps/sha256/<manifest_sha256>/`，然后原子登记 `library.json`。发布目录仅含 `manifest.json` 与 `<sha256>.deb`，目录 0555、文件 0444。已发布目录不可就地改写，开机清扫只删无登记、无租约的工件。服务归档 64 MiB 上限只适用于服务。

### 2.3 高水位、两次授权、撤回

- 索引验结构、签名与时效后，在独立应用库锁内以 `apps/index-state.json` 比较提交。文件为 0600 原子写的 `{version:1,serial,payload_sha256,issued_at,revoked}`，与索引使用同一 serial 和撤回项上限。`ENOENT` 为初始状态，内容或权限异常保留原件且拒绝目录授权。接受更大 serial 或相同 serial 同 payload 摘要。先持久化高水位，再公开新快照。可离线重用 `apps/index.json` 的已验信封，读取时仍须重新验签并与高水位和时效一致。掉电后不匹配即要求重取。已接受的撤回表不随目录过期或失联消失。已有验证信封或应用装入记录而高水位缺失时，按损坏处理。
- **缓存登记授权**：开始下载及原子发布前都在应用库锁内核对当前接受的 `(serial,payload_sha256)`、时效及变体摘要。中途允许索引提交，发布检查失败不登记已下载内容。
- **账号装入授权**：首次装入或升级前，宿主在同一应用库锁内核对当前目录、高水位、时效、撤回、底包变体与已登记摘要，持有其制品租约，并申请账号独占许可。宿主在该原子准入步骤绑定本次作业与版本、摘要、有效期，随后释放库锁再发客机作业。未获许可时失败或从头重试，不排队持有旧授权。客机在包事务真正开始前再检查该作业有效期。新 serial 提交后，未完成上述准入的旧选择重核当前目录。已准入作业有界执行，收到安全撤回后未触碰 dpkg 的作业作废，在途 dpkg 先收口且目标版本保持禁启。
- 普通下架、索引过期、索引不可达只阻止缺少当前授权的安装/升级。已装且核验一致的版本在撤回账本可核验且满足运行准入时可重新打开。撤回账本不可读时禁止新启，保留退出动作。受签撤回提交后立即封闭该版本的新启动及深链，停止已运行实例，保留数据并允许卸载或更新到获准版本。无法联系到客机时保持禁启，恢复连接先重同步撤回。若无法安全停止已知正在运行的撤回版本，走现有账号停机退路。制品缓存命中不构成授权。
- 用户明确「打开」一个已装应用时（含复开及激活），若本宿主进程未成功在线验收过目录、按单调钟距最近一次成功验收 ≥24 小时，或其按 UTC 已过期，则先发一次总计 ≤3 秒的同源检查，合并并发请求。仅 HTTPS 200 且成功验签并提交才刷新验收时间。请求结束后先采用当前已提交的撤回账本，再开启或激活应用。检查失败时沿用账本和已装版本准入。首次安装、升级仍要求有效的当前授权。任一用户触发检查成功接受撤回后，宿主主动向受影响的运行 VM 推送策略，不等下一次「打开」。会话持续运行且无人触发检查，或宿主无法连通目录时，新发布的撤回尚未触达。后台不轮询，也不在客机内拉取目录。

## 3. 专用设备与账号包事务

### 3.1 VirtioFS 制品边界

- 账号 VM 专用只读 tag `cchapps`，宿主以只读 `VZSingleDirectoryShare` **仅导出** `apps/sha256/`。索引、高水位、锁、已登记状态、下载残片、账号文件和凭据均在导出树之外。底包制备 VM 的 `cchdeb` 保持原用途。
- 创建本次正常账号 VM 时，对已绑定 `fixed_node` 或显式 `host_direct` 附加该设备，真实校验根的所有路径分量与属主。异常不阻塞 VM 启动。合格账号的设备根可为空，之后已验证文件经原子发布可见。关机时设备随 VM 释放。不纳入 `cchshare`、项目共享代次或同路径绑定。已运行但未附加设备的 VM（含离线开机后热绑定）显示「重启后可用」。离线、待绑定和临时备份/恢复 VM 不附加设备。
- guestd 固定挂载于 `/mnt/cchapps`，使用 `ro,nosuid,nodev,noexec`。每次消费重验顶层 mount ID、VirtioFS 类型、tag 和标志，逐层以目录 fd 和 `O_NOFOLLOW` 打开，核对源与子项的 mount ID、文件与链接类型和长度。以 fd 复制到客机本地 ext4 上 root 独占的 `/var/lib/cch-desktop/staging/<job_id>/`，在副本上逐件重算 SHA-256 和长度。清单摘要、包摘要或挂载身份有变即拒绝，客机执行只使用已验证副本。禁止从 VirtioFS 执行。服务遮蔽涵盖设备、应用 staging 和新的会话入口。

### 3.2 包执行、容量与恢复

- 全局应用库锁 → 账号独占许可（`store.reserve`，多个账号按 ID 顺序）→ 客机原生 APT/dpkg 锁。持账号许可不得等待应用或服务库锁，两种库锁不嵌套。版本更新、卸载和导出先冻结托管启动与深链，再取停净回执。客机用自身的持久作业记录和原生锁串行执行，所有包状态以 dpkg 查验为准。
- 在取账号许可前及真正进入包事务前复查字节和 inode。现行底包的首发样本为 79 个新增包，下载总计 224,539,404 B（214.14 MiB），本体 196,620,788 B。ext4 清理后净增 883,707,904 B / 3,983 inode，staging 未清理时实测峰值增量 1,108,639,744 B / 4,075 inode。宿主 APFS 卷可用量实测降低约 1.15 GiB，受卷上并行分配和 clone 共享块记账影响，不能直接用 raw 逻辑盘大小推导。
- 冷装客机至少预留 1.25 GiB / 5,120 inode，取该下限与清单实测预算的较大者。升级在该预算上再保留旧版本所需回退工件和新旧包文件、缓存及解包中间件共存的增量。以当前 ext4 的可用块与可用 inode 逐项核算。宿主对缓存卷检查缺件下载、staging/旧版租约共存峰值，对稀疏盘所在 APFS 卷检查新增分配与剩余写入预算。同卷时合计，客机盘增长取清单预算、预估 ext4 新增分配与 1.25 GiB 的最大值，升级另加共存增量。所有大小加法防溢出，未知按写入不可用。空间门只限制首装及升级，已装版本的打开、退出与停净独立放行。
- 包事务使用无外部网卡的网络命名空间，继承 fd 最小化，所有 APT 子进程与 maintainer 脚本继承。仅允许由已核验副本生成的 `file:` 仓及本地锁。使用独立空 lists/cache、显式加载的 APT 配置，禁用宿主和客机现有在线源，模拟计划与签发清单逐项对齐后执行 `apt-get install --no-install-recommends --no-remove`，目标指定 `package:arch=version`。拒绝计划外包、架构、版本、删除和外网访问。只清理作业自己的临时文件与缓存。
- maintainer 脚本在事务私有挂载命名空间内看到返回 101 的 `policy-rc.d`，原件保持。遮蔽系统和用户 D-Bus、systemd 私有管理及激活入口，阻止命名空间外的服务代为联网。核对包前后 systemd 单元、启用链接、timer 和 `/etc/cron.*`。只允许签发计划列明的依赖单元安装和已批准的会话激活项，新增联网定时任务、厂商自启或未经批准的启用链接拒绝。依赖的会话组件在包事务结束后由受控入口启用。
- 首装和升级前原子预写 `/etc/default/claude-desktop` 中 `CLAUDE_DESKTOP_ADD_REPO="false"`，拒绝冲突的有效值。前后对比 `/etc/apt/sources.list`、`sources.list.d`、`apt.conf`、`apt.conf.d`、有效源与 `apt-config dump`，包括原有文件的内容摘要与存在性，而非只比对文件数。APT 信任文件也逐项对比，唯一允许的差异是预期厂商 keyring 文件新增或按清单更新为已钉住摘要（相同字节可零差异），且无生效的厂商仓。检查确切已装版本/架构、`install ok installed`、依赖满足与 sandbox 权限。任一断言失败禁启并保留可诊断的作业状态。
- guestd 在首次包写入前原子记录 `job_id`、动作、底包、旧状态、目标版本和清单摘要，核验后才提交已装版本。宿主以同 VM/磁盘代次的客机事实刷新账号登记。控制请求只等待受理，包作业异步执行。有未收口的包作业或无法确认是否收口时，客机一律报告安装未完成（`incomplete`），不返回版本和清单摘要。宿主等候作业结果最多 10 分钟，超时进入重新核对，不解除仍未收口的包事务。取消、超时、控制重连或崩溃后查询现有作业和实际 dpkg 状态，`unpacked`、未配置、状态不明或 APT 断言未通过一律禁止打开。重试同一作业去重，恢复以原已验闭包重新核验、前滚收口，直至明确完成或提示修复。不得按主机缓存或超时猜测成功。
- 全局「移除」封闭该应用新准入，并在每个受影响账号独占许可内取停净、离线卸载应用包，使用计划精确指定包，保留共享依赖和账号应用资料，不运行 `autoremove`。运行中的账号可就地处理。关机账号使用维护启动，无网、不附加应用或服务制品设备，不启动账号 X 会话、Chromium、服务或 Desktop，完成后恢复关机。状态不可读或卸载中断时保留移除状态和租约，待核对后继续。所有账号结算且无读者后回收全局制品。重置或备份恢复后无已装登记，不自动重装，保留本机库供明确的首次打开。

## 4. 统一 X 会话、钥匙环与窗口

- 每个 X 会话只有一个所有者。登录时先建立 `DISPLAY`、`XAUTHORITY`、`XDG_RUNTIME_DIR=/run/user/<uid>`、`DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/<uid>/bus`，由会话入口同步 fixed environment 到用户 manager 与 D-Bus 激活环境。启动单个 `ibus-daemon` 和既有 IME bridge，发布同一 `IBUS_ADDRESS`、IME 环境和 ready generation。随后为应用准备 `gnome-keyring`、`xdg-desktop-portal` 和 GTK 后端，探测实际 owner 和就绪回执。Chromium、托管程序及 MIME 入口均使用同代会话环境，Chromium 冷启动独立于 Desktop 和 keyring 成功。
- 统一会话控制与 IME 入口位于 `/run/user/<uid>/cch-desktop/`（0700，UID `claude`）。guestd root 管理入口位于 `/run/cch-guestd/desktop/`，验证对端与生命周期。会话重建推进 generation、关旧入口、丢弃旧预编辑和窗口/OAuth 事件。旧盘显式探测会话 seed、共享总线、IME、portal、keyring、启动/停止路径与 cgroup。缺少统一 seed 时保留旧 Chromium wrapper 和现有终端。重启只解决设备缺失或已支持但待重启的就绪条件。需要换底包的旧盘提示先备份再重置，未经实现和验证的无损迁移不进入首发。
- 用户 D-Bus、IBus、portal、keyring 和托管控制只使用受遮蔽目录下的路径型 Unix socket，地址使用单一 `unix:path=`。拒绝 `unix:abstract=`、`unix:tmpdir=` 和混合回退地址。统一会话的 Xorg 只监听路径型 X11 socket，关闭 TCP 和 Xtrans 抽象 `local` transport（`-nolisten tcp -nolisten local`），并保留 Xauthority cookie 与访问控制。能力探针核实实际监听及正常 X 客户端，失败时应用能力不可用。旧盘 Xorg 的抽象监听按 [服务隔离契约](plugin.md#35-挂载遮蔽与单向隔离) 处理。 [Xtrans 实现](https://gitlab.freedesktop.org/xorg/lib/libxtrans/-/blob/master/Xtranssock.c)
- Desktop 使用厂商支持的 `--password-store=gnome-libsecret`，保留 UID、user namespace/seccomp 和 ext4 上 `root:root 4755` 的 sandbox helper。拒绝以 `--no-sandbox` 或 basic 存储降级。首次空白账号可初始化空口令集合并设置 Secret Service `default` 别名，保留已有集合、别名和口令。就绪判据是通过真实 Secret Service 第一次有界、无提示地写入、读回和删除随机合成项，实际 Desktop 选用 libsecret。冷启动 `Locked=true` 本身不否决能无提示解锁的集合。已有口令、损坏、锁定、后端不符或需要互动时提示钥匙环不可用，保留原文件。
- 空口令钥匙环依赖客机文件权限（客机用户持有的 0600），对同 UID/root 无静态加密承诺。Desktop 专属 profile（含 `~/.config/Claude/`）、Cookie、登录态和 keyring 不进备份，代理凭据契约维持原样。Chromium 保持 `--password-store=basic` 和 `v11` 备份门禁。CLI 既有白名单按 CLI 逻辑态保留，Desktop 专属数据即使由内置 Code 生成也不能混入。上线前以授权账号和合成哨兵核对 `~/.claude/`、`~/.claude.json`、凭据和 `statusLine`。无账号启动只验证这些文件在观察窗口内未变。
- Openbox 以真实 `WM_CLASS`、`_OB_APP_TYPE`、`_NET_WM_WINDOW_TYPE` 与 `WM_TRANSIENT_FOR` 判窗。`StartupWMClass=com.anthropic.Claude`。去边框和最大化仅匹配相应 Chromium / Desktop 主窗且 `type="normal"`，`dialog` / `utility` 和 portal 子窗保留标题栏、居中且可关闭。单 scanout，guestd 以 EWMH `_NET_ACTIVE_WINDOW` 为真实焦点的唯一来源。窗口使用所有者进程、XID、transient 链和会话代次核验，忽略无法归属的窗口。
- 从宿主请求浏览器或应用焦点时，仅向当前 VM 的已识别窗口发 EWMH 请求，回执和事件反映 X 的实际焦点。模态优先激活对应子窗，窗口未创建/消失时进入可见的启动或无窗状态。`⌘W` 关闭客机窗口，进程可留存。再次明确「打开」经同一启动入口激活原实例，折叠并发启动，不循环保活。宿主菜单/分段器更新抑制回环、后台账号抢前台和过时代次。保留已有 IME、缩放、剪贴板用户手势边界。
- Desktop 发起浏览器打开与 `x-scheme-handler/claude` 深链路由归当前托管实例及 X 会话。安装器检查 `xdg-utils` 与 Portal/GIO 唯一注册的实际默认处理器，应用 desktop 项、MIME 深链投递和二次激活均经 guestd 冻结和准入。安装及升级都确认厂商 autostart 条目与服务未被启用。guestd 以协议无关深链路由处理 `claude://`（不依赖 `oauth_state` 配对或浏览器祖先进程链，兼容 Google 登录、Magic Link、SSO、MCP 及应用深链），通过进程/连接身份（`SO_PEERCRED`、pidfd、cgroup 精确绑定与一次性交付）及运行闸门校验来源与卫生约束，并逐字节原样交付原始 URL。1 秒内逐字节相同的深链只交付一次，已被接收器取走的同样折叠。取走后仅在内存保留 SHA-256 指纹，满 1 秒即失效并随后清除，许可撤销、会话或实例更换、启动失败时立即清除。禁止把 `claude://`、授权码、state 或完整登录 URL 写入持久状态或发到宿主、日志或遥测。宿主切页统一由 EWMH 实际焦点驱动的 `desktop_focus` 事件触发，与普通网页通知分离，保留用户明确的页面选择。格式非法、错 cgroup、过期、已消费、超限流、导出冻结或其他账号的深链不激活。见[控制协议 §2.5](guest-vsock.md#25-桌面应用控制)。
- 桌面集成可由 Chromium 把回调 URL 作为初始 MIME 处理器参数。处理器只经私有路径 socket 把回调交给受控流程，不把 URL 传给子进程 argv、环境变量或 systemd 单元属性。厂商入口确需 argv 时，由已在受控 service 中的固定参数接收器经私有 fd 收取，完成准入后以同一 PID 的 exec 直接交给厂商入口。仅此最后一跳允许厂商 argv。浏览器回调与 OAuth 打开阶段的其他本地传递经私有 IPC。以真实服务 UID 验证 MIME 处理器及厂商入口的 `/proc/<pid>/cmdline` 不可读。桌面应用宣告就绪前须确认没有遗留的、未挂载 `hidepid=invisible` procfs 的服务实例。新服务实例在执行前也须通过隔离探针。隔离验证失败时关闭桌面应用准入，保留退出与停净能力。

## 5. cgroup、停止和导出

1. 使用 `user@<uid>.service/app.slice` 作为账号桌面应用共同预算。为该用户级 slice 安装 drop-in，`MemoryHigh=2304M`（2,415,919,104 B）、`MemoryMax=2560M`（2,684,354,560 B）、`MemorySwapMax=0`。所有托管冷启和二次激活经用户 manager 的 transient **service**，指定 `Slice=app.slice`，沿用同一 X 环境与普通 UID。Electron 可把 main 自迁至同一父组下的 `app-com.anthropic.Claude-<pid>.scope`，原 service 的后代与该 scope 共享父限额。把限额只设在启动 service、scope 或 guestd 委派叶子均不合格。首发单活，未来多应用共用父预算再单独验收。Xorg、guestd、会话依赖服务、终端和隔离服务布置在该预算外，guestd 单元 `OOMScoreAdjust=-900`。预算属于资源约束，账号内信任按 §1。 [systemd 资源控制](https://www.freedesktop.org/software/systemd/man/latest/systemd.resource-control.html)
2. 每次准入及新 manager/X 会话代次读取内核 `memory.high`、`memory.max`、`memory.swap.max` 与父组身份，检查实际有效限额，不能仅看 drop-in 或 `systemctl show`。检查启动路径、用户 manager scope 自迁、主进程及 zygote、renderer、GPU、utility、crashpad 与内置 Code 子进程的实际 `/proc/<pid>/cgroup`。任一不可证实或逃出预算时封闭新启动、清扫受托管实例并报告 `resource_unverified`。用户 manager 未应用 drop-in 时等待重启后的真实读回。进程停净无法证明时只允许走停机退路。
3. `cch-guestd` 按运行实例跟踪初始 service、迁移 scope、脱离父 PID 的 crashpad 与其他后代。使用内核身份和 cgroup 目录、活体归属与 `cgroup.events populated` 做停止证明，服务单元退出、没有可见窗口或一次进程名扫描均不能单独证明。`desktop_exit` 先阻止激活，向当前实例发优雅退出并等落盘。主动「退出」给 5 秒优雅阶段，可清扫仍存活的已验证实例组，8 秒内无法证明为空则报 `stop_unverified`。客机不杀共享 `app.slice` 作为普通「退出」。guestd 重启先关闭启动门，重查现存进程组与 dpkg。未知或残留状态拒绝启用，也不伪造空账本。
   - 进程事实核验与处置分开。每条观察先开 pidfd，只有该句柄报告退出才丢弃这条观察，并重新核对同一 PID 的新占用者。`PF_EXITING`、单次读不到文件、句柄查询被信号打断或窗口消失都不算退出；主线程先退出的僵尸主进程只要仍有活线程，就经其活线程读取程序身份与命令行。活进程的读取消失时，按单次操作共享的有界预算复核：不持处置锁时可在句柄上等待（至多 1.5 秒；停止流程共用同一截止，本地关机的在途启动等待与停止共用同一 8 秒外层期限），持锁或在串行控制通道上只做立即复读，仍未落定记为观测中并按 `busy` 处理，不出具停净证明。权限、格式、越界、禁用沙箱或仍不可核验的情况保持现有保护。
   - 后代跟踪只在 pidfd 确认无存活进程时跳过不可读条目，保留仍有活线程的僵尸主进程，锚点消失时保留仍指向它的后代。复核成功即保存新发现的后代与作用域组，供下一轮父进程退出后继续跟踪；写盘失败时仍在内存保留完整锚点、报告 `unknown` 并在下一次观测重写，不退回旧锚点。停止先按已登记的主进程身份（PID 与启动时间）经句柄直接发优雅退出，不依赖全 VM 扫描或包记录；优雅阶段的观察以 5 秒升级点为截止，仍未落定的读取不能推迟升级清扫；升级后的观察以 8 秒总截止为限，提交时已过总截止的观察（含迟到的空扫描）不清记录。仅在实例及后代锚点成功复核为空、跟踪组未占用且全 VM 扫描为空时清除记录。基于旧观测的处置在提交时核对实例、会话、许可与启动代次；本地请求（启动、回调、浏览器、准入）在第一次等待前取定会话、连接、许可与实例，持锁处置、浏览器打开后激活客机窗口前及上报焦点前复核，任一变化即拒绝或不上报。任何观测都不重开已关闭的许可。处置日志只记阶段与类别，不含 PID、路径、命令行或链接。
4. 官方命令入口 `/usr/bin/claude-desktop` 由包事务管理的 `dpkg-divert` 与固定包装器接到同一 guestd 门控，覆盖正常终端调用、菜单和 MIME。受控 service 固定执行包内已验证的真实入口，避免包装器递归。拒绝自定义启动参数和环境覆盖。升级后复核映射，卸载只移除受管包装器与 diversion。主动绕过包装器执行包内 ELF、复制后的程序或用 sudo 修改客机属于同账号信任域，无法承诺这些启动遵守预算或冻结。发现可归属的非托管实例后报告 `busy`，不得仅凭 scope 名称接管或杀死该实例。
5. 在正常客机启用应用前，由独立的 root 单元 `cch-desktop-shutdown.service` 订阅 logind 的 `PrepareForShutdown`，先获取 `Inhibit("shutdown", …, "delay")` fd，再复核 `PreparingForShutdown=false` 后才宣告就绪。该单元持有独立于 guestd 的关机状态，每次启动准入须确认其有效且未进入关机。fd 不继承给子进程，guestd 重启期间由该单元持续持有并保持关机禁令。底包固定 `HandlePowerKey=poweroff`、`PowerKeyIgnoreInhibited=no` 与 `InhibitDelayMaxSec=8s`，探针须核实本次 ACPI 电源键路径确实由 logind 处理并尊重 inhibitor。失去有效 inhibitor 或 logind 代次变化时停止新启。 [logind 配置](https://www.freedesktop.org/software/systemd/man/latest/logind.conf.html) [systemd inhibitor 语义](https://www.freedesktop.org/software/systemd/man/257/org.freedesktop.login1.html)
6. 正常关机和宿主 `⌘Q` 立即撤流、关准入并发 ACPI，宿主可并发请求退出，同一运行实例共用一次退出流程。客机收到 `PrepareForShutdown(true)` 即关闭所有托管入口，关机单元经客机 root 专用控制入口调用 guestd 的同一停止流程，无需宿主应答。在同一段 logind 延迟内给 Desktop 最多 5 秒优雅退出，再清扫已知实例，总计不超过 8 秒。确认退出与停净后立即关 fd，logind 此后才开始关停 keyring、portal、用户 manager 和 X 会话。宿主 12 秒宽限从发 ACPI 起算，延迟阶段最多占 8 秒，其余时间用于客机收尾，宿主计时不续期。guestd 无法联通、退出超时、inhibitor 失效或缺少停净证据属于关机降级，不能记为已优雅退出，达到 12 秒仍未停止则触发现有硬停。强制停止可丢未落盘数据，重启须核验。正常路径在真机断言 `readyForQuit` 和停净均早于会话进程退出。
7. 升级、卸载与在线导出先冻结托管启动，撤销排队激活与深链，再取停净回执。客机除清点登记的 service 和 scope，还从可信的包安装记录取得 ELF 及已知辅助程序的设备号与 inode，以 root 在全 VM 扫描 `/proc/<pid>/exe` 与 cgroup，使用 pidfd 验证活体归属，含已删除文件仍在执行的进程。发现任何非托管匹配为 `busy`，无法核验扫描覆盖或旧进程归属为 `unknown`。两者都禁止进包事务或挂载可写共享，有遗留实例时先让用户退出或退回停机。包作业收口后才释放租约。
8. 在线导出从取得账号许可至移除共享并提交栅栏持有托管禁令。客机重启或重连不开放启动门。已知非托管实例在窗口期间重新出现时中止导出并清理，不提交归档。检查至少覆盖挂载前与提取完成、提交归档前两点。该窗口的持续冻结针对受控入口，进程扫描用于拒绝已知非托管进程，账号内的任意命令执行不在持续冻结保证内。服务停止证明仍独立。清理失败时确认 VM 停止后才释放禁令。离线临时启动保持禁启。参见[备份契约](backup-container.md)。

隔离 6 GiB VZ 补测已观察主进程自迁、五类子进程的共同父限额与软限节流。同一硬限在合成压力下触发 memcg OOM，需达到硬限的测试临时把软限升至硬限后恢复。Xorg 与 `cch-guestd` 同 PID 保持存活。量产的 Code/MCP 混跑、双限持续压力和停净流程在集成验收中覆盖。

## 6. 实现归属与共同验收

| PR | 唯一写入归属 |
|---|---|
| A | 本文、四份配套契约与 L1 UX。共同协议、字节和状态向量由本文发布 |
| B | `rust/cch-guestd/`、`guest-image/files/` 与客机测试。若需变更 seed 后的打包清单，B 独占 `LocalProvisioner.swift` 和对应客机资源封装。实现设备消费、包事务、会话、治理进程、EWMH、OAuth 与真实服务遮蔽 |
| C | Swift 应用索引与库及测试、`CCHCore/Paths.swift` 的路径和 DataLayout 守卫、`GuestProtocol.swift`、`VMFactory.swift`、`AccountRuntime.swift`、`AccountTxn.swift`、`AccountBackupCoordinator.swift` 及对应宿主测试。C 负责 VM 设备、宿主授权/许可、状态、作业和备份编排，消费 B 的 wire |
| D | `AppModel.swift`、`AppDelegate.swift`、`GuestDisplayView.swift`、`UI/`、UX 测试、golden 与 `scripts/ux-live-audit.sh`。受 L1 作者批准约束，并补前述实际登录验收 |

合流顺序 A → B/C 可并行 → D → 独立真机验收。各端先按共同向量通过版本兼容测试，合流再跑真实宿客链接。B 的底包构建若改变 `disk_id`，签发侧须针对最终底包重新求解并发布对应变体。上线前对照中英 README、对外截图与官网文案/资产，汇总到里程碑检查。T3 按最终合并 SHA 完成独立验收再关单。

| 向量 | 宿主与客机可复核判据 |
|---|---|
| 签名与授权 | 附录签名通过，服务域/未知密钥/翻转一字节/重复键拒绝。高水位 2 后拒 1，同 serial 异摘要拒绝。时效失效与索引推进分别发生在下载和账号装入点前。既有安装仍可开，受签撤回版本禁启并停止 |
| 包和设备 | 同一清单摘要、fd 普通文件及顶层挂载身份正确才可消费。缺设备/错误 tag/可写或可执行/替换目录/链接/篡改包/ARM64 不符均拒绝。已启动服务真实探针在稳定、共享换代、guestd 重启及传输挂载夹具下读应用设备、staging 和会话入口均为 `EACCES` |
| 版本和事务 | `1:2.0~rc1-1 < 1:2.0-1 < 1:2.0-1+b1 < 2:1.0-1`。实测 79 包方案、安装/升级 APT 源与有效配置、唯一 keyring 差异、近满字节/低 inode/APFS 峰值。中断后按持久作业与 dpkg 对账。同作业重试不重复执行 |
| 兼容和网络 | 旧宿主/旧 guestd、旧盘缺 seed、已启动 VM 缺设备、离线热绑定、6144/3072 MiB、`fixed_node/host_direct/offline` 与待绑定分别验证。真实流量验 TCP、DNS、UDP/QUIC、既有流和新流、明确及静默撤流 |
| 会话和进程 | 双应用中文输入、密码上下文、Keyring 可用与锁定、合成和授权登录重启保持、Chromium v11 守卫。初开/复开采样所有角色及 Code 后代。带 Chromium/CLI/服务与 Desktop Code 实测 PSI 与 memcg OOM、Xorg/guestd 存活。另测预算外整机压力，按内核事件区分全局 OOM 与 memcg OOM，整机 OOM 不作为共同父预算的通过证据 |
| 窗口和深链 | 主窗/模态/关窗残留，1×/2× resize 与 50 次切换，应用与浏览器焦点不回环。旧客户端无新事件，事件帧、持久状态与日志零深链素材；验证 Portal/GIO 唯一注册与真实 `claude://` 深链正例（Google/Magic Link/SSO/MCP/应用内深链及冷启深链）逐字节交付，CLI 与 Desktop 同时授权、切账号、弹窗/冻结时无误切。以真实服务 UID 验证合成回调 argv 与新会话抽象地址不可达 |
| 关机排序 | 记录 ACPI、inhibitor、生效的 `PrepareForShutdown`、`readyForQuit`、停净、释放 fd、keyring/portal/Xorg 退出及 VM 停止。覆盖正常关机、宿主 `⌘Q`、guestd 重启、8 秒耗尽及 12 秒硬停。正常分支要求 Desktop 先停净再退出会话 |
| 停净和恢复 | 导出/升级/深链与终端直启争用、ACK 丢失、guestd 重启、账号同名重建、丢失登记、清理失败停机分别验证。可识别的非托管实例在其他 cgroup 或同父 slice 内均拒绝停净。传输共享全窗口禁启托管入口。用解密的 v1 TLV 和脱敏哨兵证明应用专属资料不入备份，恢复无自动安装和启动 |

### 签名与摘要字节向量

以下 JSON payload 为单行 UTF-8，无尾随换行，以 `2026-12-10T12:00:00Z` 为测试时钟。

```json
{"format":"cchouse-desktop-app-index","version":1,"serial":1,"issued_at":"2026-12-10T00:00:00Z","expires_at":"2026-12-11T00:00:00Z","apps":[],"revoked":[]}
```

- 原始 payload SHA-256 为 `c328502fa5f04bd34232c9d9b353da5a9ab347257e691215c6749eca8642b70f`。
- 公开测试公钥 `d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a`，`key_id=21fe31dfa154a261`，`sig=PAuS2oBrsc1mhfvCcPsrhKING6K2GabsAMNp_KhG02ElV627dxqprZFd83QvtOQtTbHwYuNzHkV1dnelRAclAw`。测试公钥只注入夹具。验收须验证生产公钥集不含该 `key_id`，且原样提交该夹具会被生产构建拒绝。
- 共同包字节夹具为 ASCII `test deb` 加 LF，共 9 B，SHA-256 为 `97accc7293a3380ffa30e06c1efa796c4e690ed3144ea8cd18b60b55896e9760`。摘要校验须通过，后续 Debian 包元数据校验须失败。把 LF 换为 CR 时必须在摘要阶段失败。

共同清单夹具为以下单行 UTF-8，无尾随换行。摘要为 `fd2ee2569423d316e913871ad7b1d56e0a6914813d9196d0209332ef43c99c81`。正确身份和包字节通过清单到制品绑定校验，任一底包 ID、摘要或长度变更均失败。

```json
{"version":1,"app_id":"claude-desktop","app_version":"1:2.0~rc1-1","base_disk_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","architecture":"arm64","packages":[{"name":"claude-desktop","version":"1:2.0~rc1-1","architecture":"arm64","size":9,"sha256":"97accc7293a3380ffa30e06c1efa796c4e690ed3144ea8cd18b60b55896e9760"}],"base_packages":[],"ext4_peak_bytes":1073741824,"ext4_peak_inodes":4096,"apfs_growth_bytes":1200000000,"keyring_sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}
```
