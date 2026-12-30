# 存储布局、凭据与本地控制契约

## 1. 宿主机目录结构

应用默认使用 `~/Library/Application Support/cchouse/`。可用 `CCHOUSE_HOME` 启动独立实例或隔离测试。同一个数据根由单实例负责恢复与写入。启动遇到无标记的非空目录、旧 CLI 痕迹或不支持的布局版本时拒绝写入。

```text
<CCHOUSE_HOME>/
├── layout-version               # 当前为 3。布局 1、2 及其他未知版本保持原件并拒启
├── state.json                   # 选中账号、默认账号、窗口、全局偏好和侧栏隐藏项
├── base/
│   ├── debian13-arm64.raw        # 黄金盘，APFS clonefile 源
│   ├── debian13-arm64.efi        # 黄金 EFI 模板
│   └── manifest.json            # 清单版本、disk_id 和介质 SHA-256
├── downloads/
│   ├── sha256/<hash>            # 已校验组件
│   └── part/<hash>.part         # 大于 20 MB 的组件断点
├── guest-bin/<hash>/            # 校验后的随 App 客机程序，只读挂载
├── plugins/                     # 全局扩展库（见 plugin.md §6）
│   ├── .lock                    # 全局扩展库锁（flock，0600）
│   ├── library.json             # 已安装扩展登记，含 tree_sha256、installed/removing 状态与 pending_accounts（0600 原子写）
│   ├── index-state.json         # 官方签名索引 serial 高水位（0600 原子写）
│   ├── sha256/<hash>/           # 已校验只读制品（目录 0555，文件 0444/0555）；sha256/ 根 0755 为 cchplugins 共享源
│   └── part/                    # 0700：<hash>.part 下载断点、<hash>.verify-<uuid> 校验中归档、<uuid>.staging/ 解包暂存
├── apps/                        # 独立的桌面应用库（见 desktop-app.md）
│   ├── .lock                    # 独立库锁（flock，0600）
│   ├── index.json               # 最后接受的签名信封，0600 原子写
│   ├── index-state.json         # serial、payload_sha256、时效关联字段与撤回账本，0600 原子写
│   ├── library.json             # 账号外制品登记与移除状态，0600 原子写
│   ├── sha256/<manifest_sha256>/ # 目录 0555，文件 0444。只向 cchapps 导出 sha256/ 根（0755）
│   └── part/                    # 0700，下载、复核及同卷发布前暂存
├── claude-bin/
│   ├── current                  # 当前验证通过的版本
│   ├── versions/<version>/      # claude、manifest.json（保留到下次启动再清理旧版）
│   ├── .install.lock            # 缓存安装互斥
│   └── .install-<uuid>/         # 下载、解压和发布前校验的临时工作区
├── accounts/
│   ├── .txn/                   # 私有账号事务目录（0700）
│   │   ├── <account-id>/
│   │   │   ├── op.json         # 统一日志（0600）
│   │   │   └── ...             # 暂存账号、系统盘或 EFI 等工件
│   │   ├── .deleting-<uuid>/    # 删除记录及已移出的账号，按操作 UUID 独立收尾
│   │   └── .retired-<uuid>/     # 已结算、等待清理
│   └── <account-id>/
│       ├── config.json          # 账号元数据（见 §2）
│       ├── plugins.json         # 扩展启用意图与账号实例 UUID（0600，独立版本化）
│       ├── desktop-apps.json    # 本账号盘代次的应用登记及未决作业，0600，独立版本化
│       ├── disk.raw             # 独立稀疏客机盘，已有盘保持原容量
│       ├── efi.nvram            # 独立 EFI 变量盘
│       ├── logs/                # gateway.log、xray.log、console.log
│       ├── nat-marker/          # 本机网络模式的只读挂载标记
│       ├── .fixed-node-locked   # 固定节点的永久单向锁
│       ├── .restore-pending     # 登录态尚未恢复完成的标记（0600）
│       ├── .restored-folders.json # 备份来源的共享目录名（0600）
│       └── recovery/<uuid>/     # 重置事务的私有原盘及 EFI 备份
├── secrets/
│   ├── <account-id>.json        # 活动代理凭据
│   ├── .<account-id>.replacement # 换节点待提交凭据
│   ├── plugins/<account-id>/<plugin-id>.json # 扩展稳定端口与令牌（目录 0700、文件 0600）
│   ├── host-activation/        # 宿主激活专用目录（0700）
│   │   ├── .host-activation.lock # 宿主激活记录锁（0600）
│   │   └── state.json           # 宿主激活的原配置快照与已应用值指纹（0600）
│   ├── relay-presets/          # 前置中转预设专用目录（0700，排除系统备份）
│   │   └── presets.json         # 已保存的前置中转预设与中转链接（0600 原子写，不进诊断包或备份）
│   └── backup-links/            # 备份链接撤销凭据与待核实激活记录（目录 0700、文件 0600）
│       └── <account-id>.json    # 含账号代次与机器标识、active 与 activation_pending（不含密码）
└── run/
    ├── app.lock                 # flock，保证一个数据根只有一个应用实例
    ├── control.sock             # 本机同 UID 控制入口（0600）
    ├── <account-id>.sock        # 预留
    ├── xray-<owner>.pid         # 清理本实例遗留代理进程
    ├── base-paused              # 用户主动暂停准备的标记（0600）
    ├── base-staging-<uuid>/     # 离线装盘、校验和原子交换工作区
    ├── backup-stage-*/          # backup-stage-{export,restore}-<uuid>（0700）
    ├── backup-link-up-<uuid>/   # 仅宿主可访问的待上传密文暂存（0700，绝不挂载进客机）
    └── backup-link-dl-<hash>/   # 按 link_id 摘要命名的断点与本机完整副本（0700，文件 0600）
```

Claude Code 更新后，旧会话仍可读取原文件。下次启动取得数据目录独占锁、尚未启动任何环境且能识别当前版本时，才清理旧版本。每多保留一个手动更新的版本，二进制文件最多多占 1 GiB。一次运行中累计占用随不同版本数增长，没有固定总上限。

新建和重置仅对已校验的 13.20261215.1、13.20261221.1、13.20261226.1 原厂 12 GiB 模板（版本与 disk_id 均匹配）在事务目录内将全新克隆稀疏扩至 24 GiB。模板、旧环境和配置中的模板标识不变。重置提交后，若原 Desktop 登记可读或不存在，新登记写入失败时保留日志，待恢复后重放。原有损坏登记保留。

账号 ID 满足 `^[a-z0-9][a-z0-9-]{0,31}$`。正常名称按 `accounts/` 的目录项占用，未能加载的账号也占用 ID。只有真实默认根目录的非测试运行可创建 `~/.cchouse/run` 便捷链接，现有外部项不覆盖。

### 公共盘和账号提交

App 在与 `base/` 同卷的暂存目录离线装盘，验证介质的 SHA-256 后原子发布。已有账号保留自己的系统盘。新建暂存在事务目录的 `new-account`，删除将正式目录移到删除记录的 `removed-account`。重置在 `recovery/<uuid>/` 保留原介质，通过 `replacement.tmp` 原子替换。凭据及暂存凭据位于宿主的 `secrets/`。参见 [账号事务契约](account-txn.md)。

若有人把旧版（v0.1.7 及更早）的账号目录复制到 layout 3，`.fixed-node-binding.json`、`.reset-new/` 或 `.reset-old/` 任一残留都会导致该账号拒绝加载。只有路径确实不存在（`ENOENT`）才视为无残留，权限或其他查询错误同样阻止加载。启动保留该账号的目录、配置、磁盘和凭据原件，其他健康账号照常加载。

本机网络账号的旧 VM 确认停止且固定节点绑定提交后，删除空的 `nat-marker/`。启动恢复完成后也清理固定节点和离线账号的空标记目录。清理失败只写日志，已提交的配置仍然有效。

### 扩展数据与布局兼容

扩展状态不升级 `layout-version`，仍为 `3`。旧版 App 打开含扩展数据的数据根时照常加载账号，忽略 `plugins/`、`accounts/<id>/plugins.json`、`secrets/plugins/` 与 `secrets/host-activation/`，也不会运行扩展。扩展状态不写入 `config.json`，避免旧版 `AccountConfig` 回写丢弃。

- `accounts/<id>/plugins.json` 的 `version` 当前为 `1`，内含不可复用的 `account_instance_uuid` 与各扩展的 `enabled`。文件随账号目录一起移入删除工件；同名重建账号生成新 UUID。读取区分三种结果：`ENOENT` 表示未启用任何扩展；合法 v1 正常使用；未知 `version`、解析失败、权限或类型不符及其他 I/O 错误时，该账号扩展全部停用，保留原件和该账号全部令牌文件，不改写，孤儿清扫跳过该账号；卸载遇到此类账号时同样不删令牌、不改写，只把账号 ID 记入 `library.json` 该项的 `pending_accounts`，待文件可读后续做。`library.json` 本身无法读取时扩展功能整体不可用，保留原件。
- `secrets/plugins/<account-id>/<plugin-id>.json` 按账号目录、扩展文件两级分层，避免含连字符的 ID 拼接歧义。文件记录 `account_instance_uuid`、稳定 `host_port`、令牌与令牌版本，与 `plugins.json` 实例 UUID 不符的文件视为孤儿，按 [账号事务契约](account-txn.md#扩展清理) 清扫。令牌不进入配置、日志、`argv`、诊断包或备份。
- `secrets/plugins/` 的端口与令牌在停用、停机、重启、App 升级与重置后保持不变，只在卸载、删号或孤儿清扫时删除。
- `secrets/host-activation/state.json` 保存宿主 Claude Code 的激活记录，包含用于还原的原配置值，可能含凭据。扩展令牌的孤儿清扫不扫描此目录。
- `secrets/relay-presets/presets.json` 保存可复用的双跳前置中转预设（不升 `layout-version`，仍为 `3`）。目录固定 `0700`（校验非符号链接与属主并排除系统备份）、文件 `0600` 原子写入且总大小不超过 256 KiB；测试模式（`SecretStoreKind.memory`）仅驻留内存不落盘。独立子目录使其与顶层 `secrets/<account-id>.json` 及扩展令牌清扫完全隔离；解析失败时以防覆盖方式归档为 `presets.json.corrupt`（或带时间戳后缀，`0600`）并回退空列表，若归档失败则中止写入并保留原件。`secrets/relay-presets/presets.json` 预设库本身绝不进入备份与诊断包；若某环境已选用该中转链接作为自身的 `front`，则该环境自身的网络凭据遵循原有加密备份开关（`CCHBK01` 可选导出加密网络凭据，不导明文）。
- App 启动时确保 `plugins/sha256/` 是属主为当前用户、无符号链接组件的 `0755` 真实目录，未安装扩展时为空目录。构建 VM 时只给本次以 `fixed_node` 开机的账号附加只读 VirtioFS 设备 tag `cchplugins`（独立于 `cchshare`），校验失败则不附加，账号照常开机，扩展显示存储异常。`host_direct`、`offline`、待绑定账号与备份/恢复的离线临时 VM 不附加该设备；运行中从 `offline` 热绑定的账号须重启后才有该设备，运行时按构建时记录的 `pluginDeviceAttached` 判断。
- 客机以 `ro,nosuid,nodev,noexec` 挂载到 `/mnt/cchplugins`，不直接执行其中文件：复制前以挂载 ID 与 `fstatfs` 标志确认源目录仍来自已核验的 `noexec` 挂载，复制到客机本地 `/var/lib/cch-plugins/.store/<tree_sha256>/`（root 所有、只读），按宿主下发的树摘要核验后再执行；摘要不符拒绝启动。
- 客机扩展数据位于客机盘 `/var/lib/cch-plugins/<plugin-id>/`（专属用户 `0700`），不在 `/home/claude` 下，重置账号时与本地存储一起随客机盘清空。

完整规则见 [扩展契约](plugin.md)。

### 桌面应用与布局兼容

- 保留 `layout-version = 3`。桌面应用的库、缓存、签名信封、高水位及账号登记均有独立路径，旧 App 忽略这些宿主文件，既有 `config.json`、代理凭据和服务库读写照常。旧 App 不附加 `cchapps` 或握手，客机托管入口默认禁止启动。
- `apps/library.json` 包含 `version:1` 与 `entries`。每项含 `id`、`name`、可选 `description`、`state`（`cached` 或 `removing`）、`bundles:[{app_version,base_disk_id,manifest_sha256}]`，`removing` 可含待续做的 `pending_accounts` 账号 ID 列表。账号登记为 `{version:1,account_instance_uuid,disk_generation,disk_file_identity,never_admitted,apps:[{id,app_version,manifest_sha256}],pending_job?}`，其中 `disk_generation` 为本次账号盘的 UUID，重置或恢复时更换。`disk_file_identity` 为真实文件的 `{device,inode,birthtime_sec,birthtime_nsec}`，与 `disk_generation` 同步记录，跨重启的比对规则见 [跨重启的卷身份](#跨重启的卷身份)。`pending_job` 仅存 `{job_id,kind,id}`。账号实例 UUID 在同名重建时不可复用，账号软重启保持身份。客机 dpkg 状态和作业账本是装入的事实来源，宿主文件用于对账及 UI 投影。
- `never_admitted:true` 仅在本版本从已核验、未含应用的黄金盘新建磁盘代次时，在账号目录公开前原子登记。每次为该盘附加应用设备或放行应用装入/启动前，先在账号许可内持久写为 `false`，该磁盘代次不恢复为 `true`。已有盘的登记缺失（`ENOENT`）或缺少该字段均属历史未知，首次对账不能据此建立 `true`。已知空列表或卸载成功也不恢复该标记。导出使用该标记前，在账号许可内核对登记身份与 VM 构建时绑定的实际磁盘文件身份，拒绝仅凭路径或两处相同的磁盘代次字符串证明身份。
- 未知版本、解析、权限或类型错误保留原件，相关变更失败，原有桌面应用可受控退出，其他账号/应用域照常。宿主读回时核对账号、磁盘代次与本次 VM 绑定。删号随账号目录退役，重置和恢复不继承旧盘的应用登记，缓存可以保留。全局清理按当前登记和活跃租约判断可回收范围。
- 只读设备 `cchapps` 与账号共享、服务制品和底包制备设备各自独立。轮换版本只新增不可变摘要目录，发布前 staging 与断点不外露。规则见[桌面应用契约](desktop-app.md)。

### 跨重启的卷身份

macOS 在挂载时分配设备号，重启或重新挂载后同一卷的设备号可能改变。目录授权、账号盘登记和未决事务日志因此同时记录卷 UUID。卷必须能跨挂载保持 inode，否则视为没有卷 UUID。

| 记录 | 卷 UUID 的位置 |
|---|---|
| 共享目录授权 | `config.json` 的 `host_volume_uuid` |
| 账号盘登记 | `desktop-apps.json` 的扩展属性 `com.cchouse.disk-volume-uuid`。旧版拒绝 JSON 中的未知字段，JSON 结构因此不变 |
| 事务日志 | `op.json` 中升级记录的 `volume`，以及介质身份的 `volume` |

- 记录含卷 UUID 时，当前卷 UUID 必须相同，设备号可以不同。其余身份字段仍须一致：目录比对路径与 inode，账号盘比对 inode 与创建时间，重置收尾的介质比对 inode。确认共享时，若界面展示的目录带卷 UUID，确认瞬间的设备号、inode 与卷 UUID 都须一致。
- 记录不含卷 UUID 时，设备号必须与原记录一致。客户端恢复未决事务后、开放控制端口前，逐个检查已加载环境。在账号锁内仅为仍完整匹配的账号盘登记补写卷 UUID，跳过占用、事务未结或有其他许可的环境。普通开机在系统升级前复查，项目目录仍只在原有授权路径中独立核验。
- 只有扩展属性不存在或卷不支持扩展属性，才按不含卷 UUID 处理。属性长度错误、内容无法解析或读取失败时，登记视为不可读，不附加桌面应用设备，启动补写也不覆盖它。
- 取得卷 UUID 时必须在私有临时文件上写入并读回扩展属性。写入失败（包括不支持属性）时放弃替换并保留原登记。临时文件同步后再次检查，原子替换并同步目录。若提交后中断，下次按实际完整登记重新检查。
- 旧版记录若在补写前设备号已经改变，就没有证据证明仍是原对象，不能凭 inode 或创建时间认领。共享目录须由用户重新授权。账号盘登记仍视为失配。仅当旧登记没有卷 UUID、只有设备号改变、inode 与纳秒创建时间相同、当前卷提供 UUID 且无未决作业时，才可由使用者[授权当前环境](desktop-app.md#旧环境的桌面应用授权)。即使两个卷的文件编号、时间和安装清单完全相同，也不会自动认领。
- 新授权在停机、无磁盘占用、无恢复标记和未决事务时持桌面应用独占许可与账号锁提交。确认时和原子替换前重验完整登记、磁盘身份和许可。新登记保留 `account_instance_uuid` 和 `apps`，更新 `disk_generation`、磁盘身份和卷 UUID，设置 `never_admitted=false`。旧 VM 绑定、未决作业、停净证明和租约不得跨代沿用。旧事务日志仍按原证据恢复，无法确认则保留待处理。

### 备份暂存与恢复标记

`run/backup-stage-*` 暂存未加密的 Claude Code 与 Chromium 逻辑态归档。目录权限为 `0700`，App 尝试将其排除出系统备份。导出时向客机可写挂载，恢复时只读挂载。恢复预览返回重新选文件或退出弹窗时清理未使用的暂存。正在恢复的暂存由恢复任务结束后清理。App 启动时再次清扫残留。

`run/backup-link-up-<uuid>/`（`0700`，排除系统备份）仅由宿主访问、绝不挂载给客机，用于暂存待上传的 `.cchbackup` 密文，上传结束、取消或启动清扫时删除。`run/backup-link-dl-<sha256(link_id) 前 16 位>/`（`0700`，内部文件 `0600`）存放链接下载断点（`payload.cchbackup.part`、`state.json`，进度以 `.part` 实际文件长度为准）及全文件 SHA-256 校验通过后的本机完整副本（`payload.cchbackup`，晋升后删除 `download_token`）。完整副本不做按天数清扫，仅在完整恢复成功后，或用户在设置中选中并确认后删除；未完成断点超过 `expires_at` 后由启动清扫清理。各处清理只删确认属于该链接的文件：目录里有别的文件，断点与记录的大小、摘要不符，或断点本身是另一份完整备份时，启动清扫不改动、不删除。`$CCHOUSE_HOME/secrets/backup-links/<account-id>.json`（`0600` 原子写，不升 `layout-version`，不含密码）存放单账号活动链接撤销凭据与待核实激活记录，账号删除事务按代次与机器标识比对清理且不联网。参见 [备份链接客户端接口契约](backup-link.md)。

待写入客机登录态时，建号事务一并发布 `.restore-pending`。客机写入成功且 Chromium 暂停租约解除后删除该标记。失败或中断遗留的标记在账号概览提示恢复未完成。`.restored-folders.json` 随建号事务写入来源共享目录名的 JSON 数组，只供用户在目标机重新授权时参考。参见 [备份容器契约](backup-container.md)。

## 2. 账号配置 `config.json`（零明文敏感凭据）
```json
{
  "id": "work",
  "generation": 3,
  "display_name": "工作主力",
  "mac_address": "52:54:00:xx:xx:xx",
  "cpus": 4,
  "memory_mib": 4096,
  "network": "fixed_node",
  "proxy": {
    "mode": "single",
    "protocol": "socks5",
    "endpoint_label": "us-west-isp-01",
    "keychain_ref": "cchouse.proxy.work"
  },
  "last_probe": {
    "ip": "203.0.113.42",
    "location": "Los Angeles, US",
    "isp": "AT&T Residential",
    "latency_ms": 148,
    "checked_at": "2026-12-01T18:00:00Z",
    "timezone": "America/Los_Angeles"
  },
  "shared_folders": [
    {
      "id": "proj-1",
      "host_path": "/Users/example/projects/demo",
      "guest_mount": "/home/claude/share/demo",
      "read_only": false,
      "host_dev": 16777234,
      "host_ino": 12345678,
      "host_volume_uuid": "00000000-0000-4000-8000-000000000001",
      "sensitive_ack": false
    }
  ],
  "clipboard_sync": true,
  "same_path": false,
  "created_at": "2026-12-01T18:00:00Z"
}
```
- **出口时区字段兼容**：`last_probe.timezone` 为可选的 IANA 时区标识（经白名单校验，如 `"America/Los_Angeles"`、`"Asia/Tokyo"`）；旧版配置不含该字段或含非法值时均正常解码为缺省，旧版 App 亦忽略该新增字段，不升级 `layout-version`。
- **资源基线与兼容**：`cpus` 与 `memory_mib` 保留为兼容字段（新账号默认写入 `2` / `3072`）。实际开机资源在每次启动前按用途计算（普通用途 2 核 / 3072 MiB，桌面应用用途 4 核 / 6144 MiB，不回写 `config.json`），若旧账号配置高于目标值则按 `max` 保留不降配。`state.json` 不再读写旧 `default_tier` 字段，读取旧文件时自动忽略。
- **侧栏隐藏项**：`state.json` 的可选字段 `hidden_sidebar_items` 为字符串数组，每项为 `<账号 ID>.tab.application` 或 `<账号 ID>.service.<扩展 ID>`，只作用于当前数据目录。缺失或无法解析时全部显示，写入失败时新隐藏的项保持显示，不升级 `layout-version`。v0.1.45 和 v0.1.46 存在应用偏好域的 `sidebar.hidden.*` 只由当前构建的默认数据目录导入一次，写入 `state.json` 成功后删除旧记录；其他数据目录不读取、不改写。
- **目录身份防替换（TOCTOU）**：每个共享目录在授权与保存时必须记录规范化后的 `host_dev` 与 `host_ino`，并在卷可提供时记录 `host_volume_uuid`（选敏感目录且用户显式确认时写入 `sensitive_ack: true`），比对规则见[跨重启的卷身份](#跨重启的卷身份)；开机与热挂载前必须重新校验目录身份与敏感路径，不匹配即拒绝挂载并要求重新授权。
- **Mac 同路径**：`same_path` 缺省为 `false`。启用时只接受互不重叠的个人目录子文件夹及外置卷路径。宿主每次提交共享代次后重新确认同路径绑定，严格工作目录只使用已确认的绑定。见 [guest-vsock §2.3](guest-vsock.md#23-同路径挂载与图片剪贴板)。
- **凭据底线（M1b 最佳实践定案）**：
  - 代理完整 URI、用户名、密码、UUID、私钥等敏感字段**严禁写入 `config.json` 或任何日志**；
  - 统一通过 `SecretStore` 抽象存取：运行时默认使用 **`FileSecretStore`**（目录 `0700`、文件 `0600`、原子写入，绝不挂载进 VM、绝不进 Git），大多数单测使用 **`MemorySecretStore`**，崩溃测试使用隔离目录下的实际文件凭据；不引入会因 ad-hoc 签名反复弹窗的传统登录钥匙串（待 M3 具备 Developer ID 证书与 provisioning profile 后再按需扩展 Data Protection Keychain 实现）。
- **唯一硬件身份**：每个账号创建时生成独立随机单播本地管理 MAC（`02:xx:...` 或 `VZMACAddress.randomLocallyAdministered()`）与独立 `VZGenericMachineIdentifier`（持久化于 `config.json` base64 字段 `machine_id_b64`）。

## 3. 客机内目录约束（M0 实测锁定）
- **SQLite 活库一律留在客机本地 ext4 盘**：
  - Chromium Profile：`/home/claude/.config/chromium/`
  - Claude Code 数据与会话：`/home/claude/.claude/` 与 `/home/claude/.claude.json`
- **VirtioFS 共享目录仅放项目源码**：
  - 统一挂载在 `/mnt/share/<folder-name>`（单 VirtioFS `VZMultipleDirectoryShare` tag `cchshare`，在客机 `/etc/fstab` 自动挂载至 `/mnt/share`，绑定到 `/home/claude/share`）。
  - 扩展制品走独立只读设备 `cchplugins`（`/mnt/cchplugins`，`noexec`），不进入 `cchshare` 及其共享代次和同路径绑定。扩展进程在启动时获得私有传播的挂载命名空间，默认遮蔽 `/home/claude`、`/mnt/share`（含 `__cchouse_transfer__`）、`/Users`、`/Volumes`、`/mnt/cchbin`、`/mnt/cchclaude`、`/mnt/cchplugins`；[获准的 Magpie](plugin.md#31-运行用户与数据目录) 放行用户家目录与只读 Claude 程序，单独遮蔽用户共享目录和已有的 Chromium 资料、缓存目录。之后守护进程命名空间的挂载变化不传播进扩展。在线导出由账号独占许可持有扩展启动禁令，覆盖从撤流到传输共享移除并提交栅栏的整个窗口。
  - 桌面应用制品走账号 VM 的独立只读设备 `cchapps`，客机挂载到 `/mnt/cchapps`（`ro,nosuid,nodev,noexec`）。验证挂载后以 fd 复制到客机 ext4 的 root 私有 `/var/lib/cch-desktop/staging/<job_id>/`，摘要复核后离线装包。已安装的程序、Desktop profile、钥匙环与 dpkg 状态留在该账号客机 ext4。服务对应用制品、root 工作区与统一会话运行目录按[遮蔽表](plugin.md#35-挂载遮蔽与单向隔离)拒读。
  - 禁止将整个 `$HOME`、`~/.ssh`、`~/.aws` 等敏感目录默认挂载；UI 添加目录时如用户选择家目录或 `~/.ssh` 需弹窗警示。

## 4. `cch` CLI ↔ 宿主 App 本地控制协议（`run/control.sock`）
- 权限：`0600`（仅当前 macOS 用户可访问）。
- 协议：单连接首行 JSON 请求 + 响应（若命令是 `attach`、`attach_v2` 或 `ssh_proxy`，响应 `{ok:true}` 后同一条 socket 直接升级为与 vsock `1025` / `1026` 相同的二进制透传流）：
  - `{"cmd":"list"}` → 返回所有账号的 `id`、`display_name`、`state`（`online` / `offline` / `stopped` / `paused_disconnected`）和可选的 `lifecycle`（`starting` / `running` / `stopping` / `stopped`）。为兼容旧客户端，启停过渡期的 `state` 仍为 `stopped`。新 CLI 优先显示「启动中」「关机中」，其余情况（包括缺失或未知值）按 `state` 显示。
  - `{"cmd":"start","account":"work"}` / `{"cmd":"stop","account":"work"}`
  - `{"cmd":"attach","account":"work","cols":120,"rows":36,"cwd":null,"exec":[]}` → 若账号已关机则自动拉起（等待就绪），成功后同 socket 走 PTY 帧协议（同 `guest-vsock.md` §3）。
  - 仅新增目录且目标环境有已接通的内置或外部交互终端时，`folder_unshared` 响应附加 `share_interrupt_warning: true`。CLI 在原有询问中显示提醒，无需回传该字段。旧客户端忽略它，旧服务端省略它，授权规则保持不变。
  - `attach` 和 `attach_v2` 遇到尚未共享的可授权目录，返回 `folder_unshared`、`folder_path` 和 `share_token`（仍为 `dev:ino`）。规范路径与唯一一条失效记录的 `host_path` 逐字节相同时，确认后重新授权原记录，保留 ID、共享名和只读设置。多条匹配时拒绝并引导到「文件夹访问」。仅当原记录只读时，响应附带 `share_read_only: true`。CLI 显示只读提示并在 `share: "allow"` 时回传该标记。宿主提交前重新核对目录身份和权限，只读确认不得用于新增共享或改为读写。旧 CLI 不回传标记时仍沿用原记录权限。旧 App 未提供标记时，CLI 沿用读写提示，重试不附加字段。
  - 已有有效共享覆盖工作目录时，仍使用该共享。否则，若目录是失效只读共享的上级或子目录，或与该共享名称等价但字节不同，宿主在提示前及提交前都拒绝新增共享。逐组件比较时，Unicode 规范等价的写法视作同名。仅大小写不同时，用 `pathconf(_PC_CASE_SENSITIVE)` 查询该组件的父目录，只有明确区分大小写才视作不同名称。等价写法不自动重新授权。此限制与 `same_path` 开关无关，不改变失效可读写共享的处理方式。
  - `attach_v2` 的交互会话成功后返回仅供本次会话使用的 `paste_token`。终端检测到实际的 Ctrl-V 按键后，在另一连接发送 `paste_clipboard_image`，携带 `account` 和该令牌。响应 `disposition` 为 `passthrough`、`ready` 或 `cancelled`，可附 `notice`。图片经用户确认后由 App 直接发送给客机，控制 socket 只传递令牌和结果。
  - `{"cmd":"ssh_proxy","account":"work"}` → 成功后同 socket 裸字节透传至客机 `127.0.0.1:22`。
  - `plugin_list`、`plugin_on`、`plugin_off`、`plugin_add`、`plugin_rm` → 扩展管理，响应不含令牌，CLI 以 `account_flag`、`env_account` 字段透传 `-a` 与 `CCH_ACCOUNT` 原值，宿主在同一请求内按 `account_flag` > `env_account` > 默认账号 > 唯一账号解析，显式指定的账号不存在时不回落。字段与错误码见 [扩展契约 §8](plugin.md#8-控制协议cli-与界面投影)。


App 退出时先封闭操作准入，再结束已接收的控制请求和转发会话，等待账号 VM、准备运行环境的临时 VM 及宿主子进程退出。

更换节点会先关闭旧网络代次并撤流，凭据及配置提交且运行时采用新配置后再开启网络代次。首次写换绑意图失败后，只有手动重试确认意图缺失、原配置和原凭据一致，才为原节点开启新代次。

浏览器解绑时清除排队输入，浏览器、内置终端和 IME 在发送输入前复查账号操作准入。退出接管时取消控制连接中排队且尚未开始写入的交互帧。
