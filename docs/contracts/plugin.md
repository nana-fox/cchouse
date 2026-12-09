# 客机扩展契约（Phase 1）

本契约冻结 Issue #217 v2 的 Phase 1 范围：**客机扩展底座 + 宿主回环代理 + 概览 `启动` 开关与就地复制连接信息**。PR-1 至 PR-6 按本文编码与验收，偏离须先改本文并经跨模型复审与作者批准。

Phase 1 不修改宿主机 `~/.claude/settings.json`，不提供无端口 CLI 扩展、浏览器面板扩展或自定义插件源。持久化「本机使用」（`cch plugin use` / `restore`）另立 Phase 2。文档、示例和夹具只使用扩展名 `hello-http`（见 [INV-OSS](#9-硬不变量)）。

相关契约：[vsock 协议](guest-vsock.md) · [存储布局](storage-layout.md) · [账号事务](account-txn.md) · [备份容器](backup-container.md) · [UX 规格](../ux/README.md#11-扩展phase-1)。

## 1. 术语与总体拓扑

| 术语 | 含义 |
|---|---|
| 扩展（plugin） | 一个经官方签名索引发布、按 SHA-256 内容寻址的制品，在客机内作为常驻 HTTP 服务运行。界面统称「扩展」 |
| 扩展库 | 宿主 `plugins/` 下已校验制品与安装登记，全局共享，与账号无关 |
| 启用意图 | 某账号是否希望运行某扩展，存于账号目录的独立文件（§6.3），与运行状态分开 |
| 运行实例 | 客机 `cch-guestd` supervisor 按 `plugin_sync` 拉起的一个进程树，由 `(guestd_boot_id, sync_generation, plugin_id)` 唯一标识 |
| 回环代理 | 宿主为每个「账号 × 扩展」在 `127.0.0.1:<host_port>` 提供的逐请求 HTTP/1.1 + SSE 代理 |

```text
外部客户端 ──HTTP/1.1──▶ 宿主 127.0.0.1:<host_port>（令牌鉴权、准入、头过滤）
                              │ 每个请求新建一条 vsock 1028 连接 + 握手
                              ▼
                     客机 cch-guestd supervisor（核验实例与端点归属）
                              │ TCP 127.0.0.1:<listen.port>
                              ▼
                     扩展进程（专属 UID、cgroup 限额、遮蔽用户数据）──出网──▶ 账号网关（固定节点）
```

扩展只在 `bootedMode == fixed_node` 的账号运行。其出网与账号内其他进程一样只走 `libcch_gateway.a` 唯一网卡，撤流时一并断网。

## 2. 制品与清单 `plugin.json`（`schema: 0`）

### 2.1 制品格式

- 制品为 gzip 压缩的 POSIX tar（ustar 或 pax），顶层必须恰有 `plugin.json` 与清单 `entry` 指向的可执行文件，可附其他只读资源。
- 制品不得包含安装、升级或卸载脚本。宿主与客机均不执行制品内除 `entry` 外的任何文件。
- 制品只面向 `linux-arm64` 客机，`entry` 为静态或仅依赖客机基础镜像 libc 的 ELF。

### 2.2 字段表（封闭）

`plugin.json` 为 UTF-8 JSON 对象，最大 16 KiB。解码规则：拒绝重复键、未知字段（任一层级）、`null`、类型不符、超长值。出现未知字段一律拒装，不做「忽略未知键」降级。

| 字段 | 类型 | 必填 | 约束 |
|---|---|---|---|
| `schema` | integer | 是 | 恰为 `0` |
| `id` | string | 是 | `^[a-z0-9][a-z0-9-]{0,31}$`，须等于签名索引条目的 `id` |
| `name` | string | 是 | 1–64 个 Unicode 标量，不含控制字符与 Unicode 双向格式字符（同 guest-vsock §2.1 邮箱规则的字符集） |
| `version` | string | 是 | 严格 `MAJOR.MINOR.PATCH`，各段为无前导零十进制，总长 ≤ 32 字节，须等于索引条目 `version` |
| `description` | string | 否 | ≤ 200 个 Unicode 标量，字符约束同 `name` |
| `arch` | string | 是 | 恰为 `linux-arm64` |
| `entry` | string | 是 | 制品内相对路径，组件规则同 §4.3，须为普通文件且模式为 `0755` |
| `args` | [string] | 否 | ≤ 32 项，每项 ≤ 256 UTF-8 字节，禁止 NUL。按字面传入，**不做任何模板、变量或 shell 展开** |
| `listen.port` | integer | 是 | 客机内 TCP 端口，`1024..=65535`，排除 `22` 与 `cch-guestd` 保留端口集（§3.4） |
| `health.path` | string | 是 | 以 `/` 开头，ASCII 可见字符，≤ 128 字节，不含 `?`、`#`、`..` 组件 |
| `health.interval_ms` | integer | 否 | `1000..=60000`，缺省 `5000` |
| `http.methods` | [string] | 是 | 非空子集，取自 `GET`、`HEAD`、`POST`、`PUT`、`PATCH`、`DELETE`，不重复 |
| `http.path_prefixes` | [string] | 是 | 1–16 项，每项以 `/` 开头、≤ 128 字节 ASCII 可见字符、不含 `?`、`#`、`%`、`..` 组件 |
| `http.extra_request_headers` | [string] | 否 | ≤ 16 项，HTTP token 字符小写名，不得落入 §5.4 的禁止集或逐跳头 |
| `http.response_types` | [string] | 是 | 非空子集，取自 `application/json`、`application/x-ndjson`、`text/event-stream`、`text/plain` |
| `capabilities` | [string] | 是 | 非空子集，取自 `http`、`sse`；含 `text/event-stream` 时须含 `sse` |
| `resources.memory_max_mib` | integer | 否 | `32..=1024`，缺省 `256` |
| `resources.cpu_max_pct` | integer | 否 | `10..=200`，写入 `cpu.max` 为 `<pct × 1000> 100000`，缺省 `100` |
| `resources.pids_max` | integer | 否 | `16..=512`，缺省 `128` |

**禁止声明**：任何环境变量名、环境模板或宿主路径（包括但不限于宿主机凭据变量与 `~/.claude` 路径）、UID/GID、挂载目标、代理目的地址、监听地址（固定为 `127.0.0.1`）、出网白名单、宿主机配置补丁。这些字段若出现即按未知字段拒装。

示例（仅供夹具使用）：

```json
{
  "schema": 0,
  "id": "hello-http",
  "name": "Hello HTTP",
  "version": "0.1.0",
  "arch": "linux-arm64",
  "entry": "bin/hello-http",
  "args": ["--quiet"],
  "listen": { "port": 8787 },
  "health": { "path": "/healthz" },
  "http": {
    "methods": ["GET", "POST"],
    "path_prefixes": ["/v1/"],
    "response_types": ["application/json", "text/event-stream"]
  },
  "capabilities": ["http", "sse"]
}
```

### 2.3 启动器注入的环境

客机启动器清空继承环境后只设置下列固定变量，扩展不能增删：

| 变量 | 值 |
|---|---|
| `PATH` | `/usr/local/bin:/usr/bin:/bin` |
| `HOME` | `/var/lib/cch-plugins/<id>` |
| `USER`、`LOGNAME` | 扩展专属用户名（§3.1） |
| `LANG` | `C.UTF-8` |
| `CCH_PLUGIN_ID` | 清单 `id` |
| `CCH_PLUGIN_PORT` | 清单 `listen.port` |
| `CCH_PLUGIN_DATA` | 同 `HOME` |

扩展的登录态由扩展自行保存在 `CCH_PLUGIN_DATA`，不得读取 `/home/claude/.claude` 或宿主任何文件。

## 3. 客机运行时（`cch-guestd` supervisor）

### 3.1 专属用户与数据目录

- 不修改 `guest-image`。随 App 更新的 `cch-guestd`（`/mnt/cchbin`）在首次需要时创建系统用户：名称 `cchp-<id>` 截断至 32 字节（与已存在用户冲突时拒启并报 `uid_conflict`），系统 UID 段，锁定密码，shell 为 `/usr/sbin/nologin`，无补充组，不在 `sudo`、`adm`、`claude` 等任何组。
- 已存在的同名用户须核验：UID 在系统段、无补充组、不在 `sudo` 组、shell 为 `nologin`、家目录为约定路径。任一不符即拒启，不修改既有用户。
- 数据目录 `/var/lib/cch-plugins/<id>/`：父目录 `/var/lib/cch-plugins` 为 `root:root 0755`，子目录为 `cchp-<id>:cchp-<id> 0700`。从 `/` 起以 `openat(O_DIRECTORY | O_NOFOLLOW)` 逐级打开，创建用 `mkdirat` 后 `fstat` 核验。已存在目录只核验类型、属主与模式，**禁止**递归 `chown` 或修改既有内容。任一组件为符号链接、属主或模式不符即拒启。
- 数据目录绝不位于 `/home/claude` 下。卸载与停用都保留该目录（§7）。

### 3.2 启动器

扩展不复用 `GuestUser.command` 与 `OPEN2` 会话路径，由 supervisor 的独立启动器按以下顺序在 `fork` 后、`execve` 前完成，任一步失败经 CLOEXEC 状态管道报告且不执行目标程序：

1. 进入该实例的委派 cgroup 叶子组（§3.3），先于任何降权与 `exec`。
2. 新建挂载命名空间并设为私有传播，执行 §3.5 的遮蔽。
3. 关闭除 stdin（`/dev/null`）、stdout/stderr（写入 supervisor 的有界日志管道）外的全部 fd。
4. `setgroups(0)`、`setresgid`、`setresuid` 降为专属 UID/GID，随后核对三组 ID 与补充组为空。
5. 清空能力集（含 ambient 与 bounding），`prctl(PR_SET_NO_NEW_PRIVS, 1)`，`prctl(PR_SET_DUMPABLE, 0)`。
6. 以 §2.3 的环境、`cwd = CCH_PLUGIN_DATA`，`execve` 经目录身份复核（§4.5）后的 `/mnt/cchplugins/<sha256>/<entry>` 与 `args`。

扩展 stdout/stderr 每实例最多保留最近 256 KiB 于客机内存，不转发宿主、不写入宿主日志。

### 3.3 `plugin_host` 能力探针

`cch-guestd` 启动时独立于 `cgroup_reap` 执行一次 `plugin_host` 探针，全部通过才在 `ping.capabilities` 报告 `plugin_host`：

1. systemd 已委派 cgroup v2，且委派子树的 `cgroup.subtree_control` 可启用 `memory`、`cpu`、`pids`。
2. 在探针专用叶子组写入 `memory.max`、`cpu.max`、`pids.max` 并逐一回读，值须精确一致。
3. 以与启动器相同的路径 `fork` 一个探针子进程，在降权前入组，核对 `/proc/<pid>/cgroup` 指向探针组。
4. 探针子进程派生一个脱离进程组的后代后退出，supervisor 通过 `cgroup.kill`（或逐个 `SIGKILL` 后 `cgroup.procs` 为空）回收全部后代，并成功 `rmdir` 探针组。
5. 探针的挂载命名空间退出后，宿主命名空间 `/proc/self/mountinfo` 无新增挂载。

未通过时 `plugin_host` 缺省，`plugin_sync` 对所有启用项返回 `unsupported`。账号的终端、浏览器、共享目录等常规功能不受影响。宿主据此显示「此账号环境暂不支持扩展」，提示重启或重置账号环境。旧盘只要随 App 更新的 `cch-guestd` 探针通过即可运行扩展。

### 3.4 端口与 supervisor 端点归属

- `listen.port` 限 `1024..=65535`，排除 `22` 与 `cch-guestd` 保留端口集。保留端口集为常量（Phase 1 为 `{22}` 加 `cch-guestd` 自身任何 TCP 监听端口，当前无 TCP 监听），新增客机内置 TCP 服务须同步更新本节。
- 同一账号内已运行扩展的 `listen.port` 互不相同。`plugin_sync` 中两个启用项端口冲突时，后者（按 `id` 字典序）返回 `port_conflict`，不重绑、不抢占。
- 实例启动后，supervisor 在健康检查前核验端点归属：`/proc/net/tcp` 中 `127.0.0.1:<port>` 的 `LISTEN` 项 UID 等于专属 UID，且该 socket inode 被该实例 cgroup 内某进程持有。核验失败视为 `endpoint_unverified`，停止实例。
- 扩展只能监听 `127.0.0.1`。在 `0.0.0.0`、`::` 或其他地址监听视为 `endpoint_unverified`。

### 3.5 文件系统遮蔽与单向隔离

扩展的私有挂载命名空间中：

- `/home/claude`、`/mnt/share`、`cch-guestd` 登记的全部同路径绑定目标、在线备份传输暂存目录（共享名 `__cchouse_transfer__` 及其客机挂载点）以 `tmpfs`（`ro,nosuid,nodev,noexec,mode=0000`）覆盖。
- `/mnt/cchbin` 同样遮蔽。`/mnt/cchplugins` 只读保留，`ro,nosuid,nodev`，不加 `noexec`（需执行制品）。
- `/run/cch-guestd`、IME 私有 socket 目录与 X11 socket 目录遮蔽。
- 遮蔽后以专属 UID 读取上述路径须得到 `EACCES`（或空目录），L2 以真实客机实测。

同路径绑定与共享代次在扩展运行期间变化时，supervisor 在 `share_fence_commit` 与 `sync_binds` 后对运行中实例重新应用遮蔽；无法证明遮蔽完整时停止实例并返回 `mask_failed`。在线导出开始挂载 `__cchouse_transfer__` 前，宿主先确认所有运行中实例的遮蔽覆盖该挂载点，否则先停扩展再导出。

**单向隔离声明**：客机 `claude` 用户具有 `sudo` 权限，因此扩展对 `claude` 用户不保密；本隔离只保证扩展读不到 `claude` 用户的数据与共享项目，前提是客机 root 未被扩展以外的因素攻破。用户文档必须如实写明这一点。

### 3.6 生命周期与健康

- 运行状态：`stopped → starting → running → stopping → stopped`，以及终态 `failed(code)`。`running` 要求：进程存活、端点归属核验通过、`GET <health.path>` 在 2 秒内返回 `2xx`。
- 健康检查由 supervisor 在客机内按 `health.interval_ms` 执行；连续 3 次失败转 `failed(unhealthy)` 并停止实例。崩溃或不健康后按 1、2、4、8、16 秒退避重启，5 次后保持 `failed` 直到下一次 `plugin_sync` 改变该项。
- 停止：向 cgroup 发 `SIGTERM`，3 秒后 `cgroup.kill`，确认 `cgroup.procs` 为空并 `rmdir` 叶子组，挂载命名空间随进程退出释放。`cch-guestd` 重启时先回收所有残留扩展 cgroup，再响应 `ping`。

## 4. 供应链：官方离线签名索引与安全装载

### 4.1 索引来源

- 唯一官方索引地址为 `https://cchouse.app/plugins/index.json`。App 仅在用户打开「扩展」弹窗或执行 `cch plugin ls --remote`（Phase 1 不提供）时按需拉取，走宿主网络，`URLSession` 使用 ephemeral 配置，无 Cookie、无缓存、无后台轮询、无遥测、不附加任何查询参数或标识头。
- 界面文案明示「下载经本机网络，运行时经账号代理」。
- 官网上线该静态 JSON 及离线签署流程是正式发布前置依赖。L1 先以仓库内本地签名夹具（测试私钥只在测试目录生成，公钥通过测试注入，不进入发布构建）验证，上线后补真实 HTTPS 实测。

### 4.2 签名信封与受签 payload

```json
{
  "payload": "<base64url，无填充>",
  "signatures": [{ "key_id": "<16 位小写十六进制>", "sig": "<base64url，无填充，64 字节>" }]
}
```

- 信封与 payload 均拒绝未知字段、重复键与 `null`。信封最大 1 MiB。`signatures` 为 1–4 项。
- 签名算法 Ed25519。签名消息为 ASCII `cchouse-plugin-index-v1` + `0x00` + payload 原始字节。`key_id` 为公钥 SHA-256 的前 8 字节十六进制。App 内置 1–2 把公钥（支持轮换），至少一项签名由内置公钥验证通过才接受，未知 `key_id` 忽略。
- payload 解码后为：

| 字段 | 约束 |
|---|---|
| `format` | 恰为 `cchouse-plugin-index` |
| `version` | 恰为 `1` |
| `serial` | uint64，≥ 1 |
| `issued_at`、`expires_at` | RFC 3339 UTC（以 `Z` 结尾，秒精度）。`issued_at < expires_at`，跨度 ≤ 90 天。本机时间晚于 `expires_at` 或早于 `issued_at − 5 分钟` 均拒绝 |
| `plugins` | ≤ 256 项，`id` 唯一 |
| `plugins[].id`、`.name`、`.version` | 规则同 §2.2 |
| `plugins[].sha256` | 64 位小写十六进制 |
| `plugins[].size` | 1 至 64 MiB 的压缩归档字节数 |
| `plugins[].url` | 规范化后的 `https://` URL：主机小写、无 userinfo、无非默认端口、无 fragment、路径无 `..`、≤ 2048 字节 |
| `plugins[].min_app_version` | 可选，`MAJOR.MINOR.PATCH`。高于当前 App 时列表显示为不可安装 |

### 4.3 高水位与防回滚

- `plugins/index-state.json`（`0600` 原子写）记录 `{version:1, serial, payload_sha256, issued_at}`。
- 新索引须满足 `serial > 已存 serial`，或 `serial == 已存 serial` 且 `payload_sha256` 相同；否则拒绝并报 `index_rollback`，列表保持上次结果或空。
- 先持久化新高水位，再把索引交给界面。状态文件缺失视为 `serial = 0`；存在但损坏（解析失败、权限不符、类型不是普通文件）时拒绝官方索引并报 `index_state_corrupt`，保留原件，不自动重置。
- 下载制品的 HTTP 重定向最多 3 次，且只允许到 `https://`。下载体超过索引 `size` 立即中止。

### 4.4 安全解包

1. 下载写入 `plugins/part/<sha256>.part`（`0600`），支持断点续传；完成后以 `O_NOFOLLOW` 打开**同一个** fd，校验长度与 SHA-256，再从该 fd 起点解压。校验与解压之间不重新打开路径。
2. 在 `plugins/part/<uuid>.staging/`（`0700`，私有空目录）中解包。限制：解压后总量 ≤ 256 MiB、条目 ≤ 1024、深度 ≤ 8、单组件 ≤ 255 字节、路径 ≤ 1024 字节。
3. 只接受普通文件与目录。拒绝符号链接、硬链接、设备、FIFO、socket、GNU sparse/longlink、pax/SCHILY/LIBARCHIVE `xattr` 与 ACL 扩展头、绝对路径、空组件、`.`、`..`、NUL、反斜杠与控制字符。
4. 模式只接受文件 `0644`/`0755`、目录 `0755`，含 setuid、setgid、sticky 或组/他人写位即拒绝。
5. **APFS 路径别名防护**：所有条目路径按 Unicode NFC 规范化后再做大小写折叠（Unicode default case folding），折叠结果重复即拒绝；同时要求原始路径已是 NFC。
6. 读取顶层 `plugin.json` 并按 §2.2 校验，`id`、`version` 与签名索引条目一致，`entry` 存在且为 `0755` 普通文件。
7. 文件设为 `0444`（`entry` 为 `0555`）、目录 `0555`，`fsync` 后以 `renameat` 原子发布为 `plugins/sha256/<sha256>/`。目标已存在时按同一规则重新核验其内容一致，否则拒装并保留原件。

### 4.5 只读 VirtioFS `cchplugins`

- VM 创建时添加独立 `VZVirtioFileSystemDeviceConfiguration`，tag `cchplugins`，共享宿主 `plugins/sha256/` 整个目录且 `readOnly = true`。它不属于 `cchshare` 的 `VZMultipleDirectoryShare`，不参与共享代次栅栏与同路径绑定。
- 仅 `fixed_node` 账号的 VM 附加该设备；`host_direct`、`offline`、待绑定账号与备份/恢复的离线临时 VM 不附加。运行中由 `offline` 热绑定为 `fixed_node` 的账号，须重启后才能运行扩展。
- 客机由 `cch-guestd` 以 root 挂载到 `/mnt/cchplugins`，选项 `ro,nosuid,nodev`。每次 `execve` 前从挂载根以 `O_NOFOLLOW` 逐级打开 `<sha256>/` 与 `entry`，核验 `<sha256>/plugin.json` 的 `id`、`version` 与 `plugin_sync` 下发值一致，并以 `execveat(fd, "", …, AT_EMPTY_PATH)` 执行已打开的文件，确保执行路径不来自未核验的旧副本。
- 宿主在删除制品目录前，须确认所有引用它的账号实例已停止（§7.2）。

## 5. vsock `1028` 与宿主回环代理

### 5.1 `plugin_sync`（vsock `1024` 控制消息）

宿主以全量对账方式下发：

```json
{"id":"7","op":"plugin_sync","guestd_boot_id":"…","sync_generation":12,
 "plugins":[{"id":"hello-http","version":"0.1.0","sha256":"…","enabled":true}]}
```

- `sync_generation` 由宿主按账号单调递增分配，宿主重启后从 `1` 重新开始，以 `guestd_boot_id` 区分实例。客机拒绝 `guestd_boot_id` 不符或 `sync_generation` 不大于已接受值的请求（`stale_generation`）。
- `plugins` ≤ 32 项，`id` 唯一，未知字段一律拒绝。**不接受**可执行路径、UID、挂载目标、端口或代理目的地址，客机只从 `/mnt/cchplugins/<sha256>/plugin.json` 读取清单。
- 未出现或 `enabled:false` 的项被停止；空数组停止全部扩展。
- 响应回显 `guestd_boot_id`、`sync_generation`，并给出 `results:[{id, state, code?}]`，`state` 取 `starting`、`running`、`stopped`、`failed`。顶层 `ok:false` 仅用于实例或代次不符、整批格式非法。
- 客机通过事件 `plugin_state {guestd_boot_id, sync_generation, id, state, code?}` 推送状态变化。宿主只采用当前代次的事件。

| `code` | 含义 |
|---|---|
| `unsupported` | 未通过 `plugin_host` 探针 |
| `manifest_invalid` | 挂载内清单缺失、不符合 §2.2 或与下发值不一致 |
| `uid_conflict` | 专属用户冲突或核验失败 |
| `data_dir_invalid` | 数据目录路径、类型、属主或模式不符 |
| `port_conflict` | 端口与其他启用扩展冲突或落入保留集 |
| `mask_failed` | 遮蔽未完成或无法证明完整 |
| `spawn_failed` | 启动器步骤失败 |
| `endpoint_unverified` | 端点归属核验失败 |
| `unhealthy` | 健康检查连续失败或退避耗尽 |

### 5.2 `1028` 握手

- `cch-guestd` 在 `VMADDR_CID_ANY` 监听 `1028`，只接受对端 CID 为 `VMADDR_CID_HOST`（`2`）的连接，其余立即关闭。
- 宿主每个 HTTP 请求新建一条连接，首行为 UTF-8 JSON + `\n`，≤ 1 KiB，2 秒内必须到达：

```json
{"v":1,"guestd_boot_id":"…","sync_generation":12,"plugin_id":"hello-http"}
```

- 未知字段拒绝。客机核对 `guestd_boot_id` 与当前实例一致、`sync_generation` 等于当前已接受代次、该扩展处于 `running` 且端点归属核验有效，然后连接 `127.0.0.1:<listen.port>`，**连接后**再次核对 `/proc/net/tcp` 中该连接服务端一侧的 UID 为专属 UID，通过后回复 `{"ok":true}\n` 并进入双向裸字节拷贝。
- 失败时回复 `{"ok":false,"code":"<code>"}\n` 并关闭，`code` 取 `stale_generation`、`not_running`、`endpoint_unverified`、`busy`、`protocol_error`。回复不包含路径、端口或扩展输出。
- 每个扩展最多 32 条并发 `1028` 连接，全局 256 条；超出返回 `busy`。任一端 EOF 半关闭，`plugin_sync` 停止或代次推进时客机关闭该扩展全部 `1028` 连接。

### 5.3 故障隔离

`1028` 监听与每条转发运行在独立任务中，其 accept 或 I/O 错误只记录并继续，**不得**以 `?` 传播进与 `1024/1025/1026` 共用的 `try_join!`。`1028` 绑定失败时只禁用扩展转发（`plugin_host` 仍可报告但 `plugin_sync` 返回 `not_running`），控制、终端与 SSH 通道照常服务。L0 以注入的 `1028` 监听错误断言其余三条通道存活。

### 5.4 宿主 HTTP/1.1 + SSE 代理

**监听**

- 每个「账号 × 扩展」一个 listener，只绑定 `127.0.0.1:<host_port>`，从不绑定 `0.0.0.0`、`::` 或其他地址。宿主进程内由单一注册表持有全部真实 `bind` socket，同一端口只允许一个持有者。
- `host_port` 首次启用时由内核在 `127.0.0.1:0` 分配并写入令牌文件（§6.2），此后跨停机、重启与 App 升级保持不变。注册表与全部令牌文件中已被其他账号引用的端口绝不复用。
- 重启后端口被其他进程占用时，该扩展显示「端口被占用」并保持不监听，**不悄悄迁移或改绑**。Phase 1 只能通过卸载后重装换端口。
- listener 只在准入成立（§5.5）时存在，撤流时关闭。

**请求校验（每个请求独立进行，含 keep-alive 上的后续请求）**

使用成熟的 HTTP/1.1 解析实现，按以下顺序校验，任一失败即返回固定错误并关闭连接：

1. 请求行与头部合计 ≤ 16 KiB，≤ 64 个头，10 秒内读完。拒绝 HTTP/1.0、HTTP/2 前言、`CONNECT`、`TRACE`、`OPTIONS`、绝对形式或 authority 形式请求目标。
2. framing：同时存在 `Content-Length` 与 `Transfer-Encoding`、多个 `Content-Length`、`Transfer-Encoding` 不是恰为 `chunked`、头名含空白或使用 obs-fold 均拒绝（`400`）。
3. `Host` 规范化后须恰为 `127.0.0.1:<host_port>` 或 `localhost:<host_port>`（`421`）。
4. 出现 `Origin`、任一 `Sec-Fetch-*`、`Upgrade`、`Connection: upgrade`、`Proxy-*`、`Forwarded`、`X-Forwarded-*` 即拒绝（`403`）。
5. 认证：恰有一个 `Authorization: Bearer <token>`，以常量时间比较与当前令牌版本比对（`401`，附 `WWW-Authenticate: Bearer`，不含 realm 细节）。多个 `Authorization` 头视为歧义（`400`）。
6. 方法属于清单 `http.methods`（`405`），路径以 `http.path_prefixes` 之一开头且规范化后不含 `..`、`//`、编码的 `/` 或 NUL（`404`）。
7. 请求体 ≤ 8 MiB（`413`）。

**转发请求**：认证通过后重建请求头，只保留白名单 `Accept`、`Content-Type`、`Content-Length`、`Cache-Control`、`Last-Event-ID`、`User-Agent`、`X-Request-Id` 与清单 `http.extra_request_headers`，设置 `Host: 127.0.0.1:<listen.port>`、`Accept-Encoding: identity`、`Connection: close`。`Authorization`、`x-api-key`、`Cookie`、`Proxy-*` 无论是否在白名单中都强制剥离。chunked 请求体按新 framing 重新分块。

**转发响应**

- 只接受状态 `200–299`（不含 `101`）、`400–599`。`1xx` 丢弃（`100 Continue` 由宿主处理），`3xx` 与 `101` 替换为 `502`。
- `Content-Type` 主类型须属于清单 `http.response_types`，否则 `502`。
- 剥离 `Set-Cookie`、`Location`、`Access-Control-*`、`Alt-Svc`、`Strict-Transport-Security` 与全部逐跳头（`Connection`、`Keep-Alive`、`Proxy-*`、`TE`、`Trailer`、`Transfer-Encoding`、`Upgrade`）。追加 `Cache-Control: no-store` 与 `X-Content-Type-Options: nosniff`。
- 响应头 ≤ 16 KiB。非 SSE 响应体 ≤ 32 MiB，按块流式转发。`text/event-stream` 零整段缓存，逐块即收即发。

**并发与超时**

| 项 | 上限 |
|---|---|
| 每「账号 × 扩展」客户端连接 | 32（超出 `429`） |
| 每「账号 × 扩展」并发 SSE 流 | 8（超出 `429`） |
| 全局客户端连接 | 256 |
| 上游连接 + 握手 | 5 秒（`504`） |
| 上游响应头 | 60 秒（`504`） |
| 非 SSE 空闲 | 60 秒 |
| SSE 空闲 | 600 秒 |
| 客户端 keep-alive 空闲 | 30 秒 |
| 慢客户端单次写入停滞 | 15 秒后断开两端 |

**错误响应**：固定 `Content-Type: application/json`，正文恰为 `{"error":"<code>"}`，`code` 取 `bad_request`、`unauthorized`、`forbidden`、`not_found`、`method_not_allowed`、`misdirected`、`too_large`、`too_many`、`unavailable`、`bad_gateway`、`timeout`。错误正文、日志与诊断绝不反射令牌、请求路径、查询参数、请求头值或请求体。

### 5.5 复合准入与撤流

**准入**（listener 存在、每个请求开始转发前、以及异步 connect 与 `1028` 握手完成后各复查一次）须同时成立：

1. 账号配置的 `network == fixed_node`，且当前 VM 实际 `bootedMode == fixed_node`。
2. 账号生命周期允许：`AccountTxn` 处于 `idle`，非删除、重置、换节点、退出中；非备份/恢复临时启动。
3. 网关已连接，当前 `arming epoch` 等于本次准入记录的 epoch，`NetGate` 未处于暂停或撤流。
4. 当前 VM 的 `guestd_boot_id` 与 `ping` 一致，`guestd` Ready，扩展状态为 `running` 且属于当前 `sync_generation`。
5. listener 与令牌版本仍为当前版本（停用、卸载或删除会推进版本）。

准入检查、连接入册与撤销在每账号同一个有序执行域（与 `NetGate` 撤流同一串行域）中完成，保证撤流开始后不再有新连接入册。

**撤流触发**：换节点、操作拒绝或回滚、静默失联确认（见 [网络设计](../designs/41-silent-loss.md)）、Xray 退出、宿主换网或失联、暂停、关机、停机、App 退出、`guestd` 重启（`guestd_boot_id` 变化）、扩展停用、卸载、删号、账号切换为 `host_direct`。

**撤流动作**：从触发点按单调钟计时，**≤ 1 秒**内完成：封闭新转发；关闭该账号所有扩展 listener 或使其进入暂停态（见下）；关闭全部客户端 fd、`1028` fd、keep-alive 连接与在途 SSE 流，直到末字节发出且 fd 关闭。撤流只影响触发账号，另一账号的并发 SSE 不得中断。

**暂停态**：网关暂停（`已暂停联网`）期间 listener 保留端口，但对每个新请求立即返回 `503 {"error":"unavailable"}` 并关闭连接，不打开 `1028`。网关恢复且 epoch 推进后，重新满足全部准入条件才恢复转发。关机、停用、卸载与删号则关闭 listener。

**永不启动扩展的状态**：`host_direct`、`offline`、待绑定代理、备份/恢复的离线临时启动。运行中的账号切换为 `host_direct` 前必须先完成撤流并下发空 `plugin_sync`。

## 6. 数据布局与凭据

### 6.1 布局策略（冻结：保留 `layout-version = 3`）

- 不升级 `layout-version`。旧版 App 打开含扩展数据的数据根仍可正常使用账号，只是不运行扩展。
- 扩展的全部持久状态存于旧版不会读写的独立文件，**不向 `config.json` 增加字段**，避免旧版 `AccountConfig` 回写时丢弃。
- 每份启用状态与令牌文件绑定一个不可复用的**账号实例 UUID**（`account_instance_uuid`，随启用状态文件首次创建时生成，随账号目录移动或删除）。同名重建账号得到新 UUID，旧令牌不会被误认。

新增路径（详见 [存储布局](storage-layout.md)）：

| 路径 | 权限 | 内容 |
|---|---|---|
| `plugins/.lock` | `0600` | 全局扩展库锁（flock） |
| `plugins/library.json` | `0600` 原子写 | `{version:1, plugins:[{id, version, sha256, source:"official"\|"local", installed_at}]}` |
| `plugins/index-state.json` | `0600` 原子写 | 签名高水位（§4.3） |
| `plugins/sha256/<sha256>/` | 目录 `0555`、文件 `0444`/`0555` | 只读制品，`cchplugins` 共享源 |
| `plugins/part/` | `0700` | 下载断点 `<sha256>.part` 与 `<uuid>.staging/` |
| `accounts/<account-id>/plugins.json` | `0600` 原子写 | 启用意图（§6.3） |
| `secrets/plugins/<account-id>/<plugin-id>.json` | 目录 `0700`、文件 `0600` 原子写 | 稳定端口与令牌（§6.2） |

### 6.2 令牌文件

```json
{"version":1,"account_instance_uuid":"…","plugin_id":"hello-http","host_port":49321,"token":"cchp_…","token_version":1}
```

- `token` 为 `cchp_` + 32 字节安全随机数的 base64url（无填充）。按「账号目录 / 扩展文件」分层存放，账号 ID 与扩展 ID 都可含连字符也不产生歧义。
- 正常停机、重启、App 升级保持端口与令牌不变。Phase 1 不提供轮换令牌入口；卸载或删号后重新启用生成新令牌。
- 令牌**不得**进入 `config.json`、`plugins.json`、`library.json`、任何日志、进程 `argv`、`DiagnosticsExporter` 诊断包、`.cchbackup`、vsock 消息或客机。界面默认遮盖，`cch plugin ls` 默认不输出明文。
- 复制令牌（或含令牌的连接信息）沿用 `BackupPassphraseClipboard` 模式：写入 `org.nspasteboard.TransientType` 与私有标记 `com.cchouse.plugin-token`，宿主→客机剪贴板同步跳过带私有标记的条目，60 秒后仅在仍持有原标记且 `changeCount` 未变时清理。
- 加载时核验目录与文件类型、属主、权限，`account_instance_uuid` 须等于该账号 `plugins.json` 中的值；不符视为孤儿，不用于监听，由 §7.4 的清扫处理。

### 6.3 启用意图文件

```json
{"version":1,"account_instance_uuid":"…","plugins":{"hello-http":{"enabled":true}}}
```

- 与 `config.json` 并列，在同一账号许可内原子写入。未知 `version` 时该账号扩展保持停用并提示升级，不改写原文件。
- 只记录用户意图。实际运行状态是投影（§8.3），不持久化。
- 关闭 `启动` 只写 `enabled:false` 并停止客机服务，保留客机数据目录与令牌文件。

## 7. 生命周期与事务

### 7.1 加锁顺序

全局扩展库锁（`plugins/.lock`）→ 账号许可（`AccountTxn`，多个账号按账号 ID 字典序）→ 每账号扩展有序执行域（与 `NetGate` 撤流同一串行域）。

- 持有账号许可的路径**不得**再等待扩展库锁。需要两者的操作（卸载、删号）必须先取库锁再取账号许可。
- 只读扩展库的路径（列出、启动时对账）在库锁下读取快照后释放，不跨 `await` 持有。

### 7.2 安装与卸载

- **安装**（官方 `安装` 或 `cch plugin add`）：库锁下完成下载、校验、解包与原子发布，再原子更新 `library.json`。已安装同 `id` 不同版本时，Phase 1 拒绝并提示先移除（不做原地升级）。本地 `add` 不推进也不覆盖官方高水位，在 `library.json` 记为 `source:"local"`。
- **卸载**（`移除` 或 `cch plugin rm`）：取库锁 → 在 `library.json` 标记 `removing` 冻结新启用 → 依次取各账号许可，撤流、下发不含该项的 `plugin_sync` 并确认 `stopped`，删除该账号的令牌文件并移除 `plugins.json` 中该项 → 全部确认后删除 `plugins/sha256/<sha256>/` 并从 `library.json` 移除。任一账号未确认停止时保留制品与 `removing` 标记，下次启动续做。客机数据目录 `/var/lib/cch-plugins/<id>/` 不在卸载时删除（Phase 1 不跨入客机删除用户数据）。

### 7.3 停用、停机与重置

- **停用**：撤流（§5.5）→ 写 `enabled:false` → 下发 `plugin_sync`。端口与令牌保留。
- **停机 / 重启 / App 退出**：撤流先于 VM 停止，保留启用意图、端口与令牌，开机后按意图自动对账。
- **重置**：重置清空客机盘，扩展客机数据随之清空；宿主启用意图、端口与令牌保留，重置完成并开机后重新对账。

### 7.4 删除账号

严格遵循 [账号事务契约](account-txn.md)：

1. 取库锁与账号许可，撤流并关闭该账号全部扩展 listener，确认停机。
2. 删除准备阶段在删除日志记录 `plugins.json` 的 `account_instance_uuid`（文件不存在时记为空）。
3. 将账号目录排他改名到 `.deleting-<op_id>/removed-account`，**即提交**。`plugins.json` 随目录移走。
4. 提交后按记录的实例 UUID 幂等清理 `secrets/plugins/<account-id>/` 中 `account_instance_uuid` 匹配的令牌文件，目录为空时删除。若同名账号已重建且其 `plugins.json` 实例 UUID 不同，不触碰新账号的令牌。
5. 改名失败或回滚时不删除任何令牌。清理失败维持已删除，按删除记录重试。

**孤儿清扫**：启动恢复后，`secrets/plugins/<account-id>/` 下 `account_instance_uuid` 与该账号当前 `plugins.json` 不一致、或账号不存在且无匹配的未结删除记录的文件，在对应账号许可内删除。此规则同时覆盖旧版 App 删号遗留的令牌。

### 7.5 备份与恢复

`CCHBK01` 保持 `format_version = 1`，不包含扩展制品、库状态、启用意图、端口、令牌与客机扩展数据目录。恢复的账号扩展全部停用。离线临时启动的导出/恢复 VM 不附加 `cchplugins`、不运行扩展；在线导出期间扩展被 §3.5 遮蔽，无法访问 `__cchouse_transfer__`。

## 8. 控制协议、CLI 与界面投影

### 8.1 `run/control.sock` 请求

沿用单行 JSON 请求与 `{"ok":true,…}` / `{"ok":false,"error":"…","code":"…"}` 响应。账号解析按 §8.2 在宿主同一请求内原子完成。

| `cmd` | 参数 | 成功返回 |
|---|---|---|
| `plugin_list` | 无 | `{plugins:[{id, name, version, source, accounts:[{account, enabled, state}]}]}`，**不含**端口与令牌 |
| `plugin_on` | `plugin`、`account?` | `{account, plugin, state, host:"127.0.0.1", port}`，不含令牌 |
| `plugin_off` | `plugin`、`account?` | `{account, plugin, state:"stopped"}` |
| `plugin_add` | `path`（本机绝对路径，由宿主以 `O_NOFOLLOW` 打开） | `{plugin, version, sha256}` |
| `plugin_rm` | `plugin` | `{plugin}` |

`state` 取 §8.3 的投影值。新增错误码：

| `code` | 含义 |
|---|---|
| `plugin_not_found` | 扩展未安装 |
| `plugin_invalid` | 清单、归档或签名校验失败 |
| `plugin_busy` | 扩展正在安装、卸载或另一操作持有锁 |
| `plugin_unsupported` | 账号环境不支持扩展（无 `plugin_host`） |
| `plugin_not_allowed` | 账号网络模式不是独立代理，或处于待绑定 |
| `port_in_use` | 稳定端口被占用 |
| `account_ambiguous` | 多账号且未指定、无默认账号，`extra.accounts` 列出可选 ID |

既有 `bad_request`、`not_found`、`busy`、`timeout`、`state_write_failed` 保持原语义。

### 8.2 CLI

```text
cch plugin ls                         列出已安装扩展与各账号状态（不输出令牌）
cch plugin on <扩展> [-a <账号>]       在账号启用并启动扩展，输出 127.0.0.1:<端口>
cch plugin off <扩展> [-a <账号>]      停用
cch plugin add <本地包>                本地开发安装（.tar.gz），不冒充官方
cch plugin rm <扩展>                   全局卸载
```

- 别名 `cch p`。不改变 `cch claude`、`cch-claude`、`cch attach` 语义。
- **账号名兼容**：只有 `plugin` 或 `p` 后紧跟 `ls`、`on`、`off`、`add`、`rm` 之一时才走扩展子命令；`cch attach plugin`、`cch attach p -- …` 等以 `plugin`/`p` 为账号 ID 的既有写法不受影响。
- **选号优先级**：`-a <账号>` > `CCH_ACCOUNT` > 显式默认账号 > 唯一可用账号。多账号且未设默认时宿主返回 `account_ambiguous`，CLI 列出账号清单。CLI 只透传 `-a` 与 `CCH_ACCOUNT` 原值，解析在宿主同一请求内完成。
- **退出码**：成功 `0`，参数错误 `2`，其余失败 `1`。
- 令牌明文 Phase 1 只能在 App 界面复制，CLI 不提供打印令牌的命令。

### 8.3 状态投影

账号 × 扩展的显示状态由 `vmState`、`guestd` Ready、网关代次、实际 `bootedMode`、`plugin_host` 与扩展状态共同投影，**不将网络暂停伪装为用户关闭**：

| 条件（按序取首个成立） | `state` | 概览文案 | `启动` 开关 |
|---|---|---|---|
| 账号网络为 `offline` 或待绑定 | `not_allowed` | 绑定代理后可用 | 关、禁用 |
| 账号网络为 `host_direct` | `not_allowed` | 本机网络不可用 | 关、禁用 |
| 账号操作进行中或正在关机 | 保持上一状态 | 沿用账号操作门控原因 | 禁用 |
| 意图停用 | `stopped` | 未启动 | 关 |
| VM 已关机 | `waiting_vm` | 开机后启动 | 开 |
| VM 开机中或 `guestd` 未 Ready | `starting` | 正在启动… | 开 |
| 无 `plugin_host` | `unsupported` | 此账号环境暂不支持 | 开、禁用 |
| 网关暂停 | `paused` | 已暂停联网 | 开 |
| 端口被占用 | `port_in_use` | 端口被占用 | 开 |
| 扩展 `starting` | `starting` | 正在启动… | 开 |
| 扩展 `failed` | `failed` | 启动失败 | 开 |
| 扩展 `running` 且准入成立 | `running` | `127.0.0.1:<端口>` + 令牌（遮盖） | 开 |

## 9. 硬不变量

| 编号 | 内容 |
|---|---|
| **INV-GUEST** | 扩展以独立启动器、非 `sudo` 专属 UID、`no_new_privs`、委派 cgroup 限额与专属 `0700` HOME 运行，遮蔽 `/home/claude`、`/mnt/share`、同路径绑定与备份暂存；`1028` 绑定 `VMADDR_CID_HOST` 与 `(guestd_boot_id, sync_generation, plugin_id)` 及 supervisor 核验的端点，故障隔离不拖停控制通道；无 `plugin_host` 拒启 |
| **INV-LISTEN** | 代理仅绑 `127.0.0.1`（全局唯一真实 `bind`）；逐请求校验方法/路径、常量时间令牌、`Host`，拒绝 `Origin`/`Sec-Fetch-*`/升级/歧义 framing；转发前剥离凭据头；响应侧禁跳转与 `Set-Cookie`，错误不反射敏感信息 |
| **INV-GATE** | 转发准入 = 复合健康代次；撤流后 `≤ 1s` 停止新转发并切断两端 fd 与在途 SSE，另一账号并发 SSE 不断流；`host_direct`/`offline`/待绑定/离线备份启动永不启扩展 |
| **INV-ARTIFACT** | 官方索引须经内置 Ed25519 公钥离线验签与持久化单调 `serial` 防回滚；归档单次打开校验 `sha256`、安全解包（含 APFS 路径别名防护）并原子发布；`cchplugins` 只读挂载并复核目录身份；零安装脚本 |
| **INV-SECRET** | 令牌按 `secrets/plugins/<account>/<plugin>.json`（`0600`）分层存储并绑定实例 UUID；复制走私有剪贴板标记；不进 `config.json`、日志、`argv`、诊断包与 `.cchbackup` |
| **INV-LIFECYCLE** | 删号、卸载、停用与重置按事务提交点有序执行撤流、清理与回滚，兼容同名重建账号与旧版数据访问边界，加锁顺序固定 |
| **INV-OSS** | 开源仓文档、示例与夹具只用 `hello-http`，零第三方私有名称、私有仓库名与本机绝对路径，`scripts/privacy-audit.sh` 零发现 |

## 10. 验证矩阵（L0–L3）

| 层级 | 含义 |
|---|---|
| L0 | 单元与属性测试（`cargo test`、`swift test`），CI 必跑 |
| L1 | 宿主集成：真实文件系统、本地签名夹具、本地 HTTP 回环，CI 必跑 |
| L2 | 真机：Apple Silicon、官方底包、隔离 `CCHOUSE_HOME`，含现行镜像与旧盘 |
| L3 | 端到端人工核验与渲染截图（`ux-live-audit.sh`） |

| 不变量 | L0 | L1 | L2 | L3 | PR |
|---|---|---|---|---|---|
| INV-GUEST | 清单封闭字段与禁止字段拒装；端口范围与保留集；用户核验拒绝既有 `sudo` 成员；`plugin_sync` 拒未知字段与旧代次；`1028` 非宿主 CID、坏握手、旧实例拒绝；注入 `1028` 错误后 `1024/1025/1026` 存活 | — | 现行镜像与旧盘：`plugin_host` 探针、`memory.max`/`cpu.max`/`pids.max` 回读、脱离后代回收、无挂载泄漏；以专属 UID 读 `/home/claude`、`/mnt/share`、同路径目标与 `__cchouse_transfer__` 得 `EACCES`；`guestd` 重启回收；扩展监听 `0.0.0.0` 被拒 | — | PR-1 |
| INV-LISTEN | RFC 负例（双 framing、obs-fold、HTTP/1.0、绝对 URI、Host 不符）；keep-alive 逐请求鉴权；常量时间比较；凭据头剥离；3xx/`Set-Cookie`/非白名单类型替换；错误正文固定且不含输入 | 本地回环端到端：`hello-http` 替身 + SSE 逐事件；仅 `127.0.0.1` 可连 | 真机 `lsof` 核验无 `*:` 监听 | 外部客户端复制地址与令牌实测 | PR-3 |
| INV-GATE | 准入复合条件逐项置假；撤流与入册同域串行；`host_direct` 切换先撤流 | 替身网关事件驱动撤流计时 | 双账号并发 SSE：暂停、换节点、Xray 退出、失联各自 `≤ 1s`（单调钟至末字节与 fd 关闭）且另一账号不断流；暂停期 `503`；`host_direct`、`offline`、离线备份启动不监听 | 暂停 / 换节点 / 关机撤流端到端 | PR-3 |
| INV-ARTIFACT | 篡改签名、未知 `key_id`、过期、`serial` 回滚、同 `serial` 异摘要、损坏高水位；摘要/长度不符；符号链接、硬链接、设备、`..`、绝对路径、xattr、特权 mode、NFC/大小写别名全拒装 | 本地签名夹具拉取、校验、解包、原子发布；中断续传 | `cchplugins` 只读、`ro,nosuid,nodev`；替换宿主制品后执行前复核失败 | 官网索引上线后真实 HTTPS 安装 | PR-2 |
| INV-SECRET | 令牌文件 `0600`/目录 `0700`；`ls` 与诊断包、日志、`argv` 零令牌；剪贴板私有标记与 60 秒清理；`.cchbackup` 不含令牌 | 真实文件系统权限回放；`privacy-audit` 扫隔离输出 | — | 复制令牌不同步进客机 | PR-3、PR-5 |
| INV-LIFECYCLE | 删号提交前后崩溃回放、实例 UUID 不匹配不删、同名重建；卸载冻结与续做；加锁顺序无死锁；旧版删号遗留孤儿清扫 | `AccountCrashTests` 扩展 `SIGKILL` 断点 | 停机/重启保留端口与令牌；重置后重新对账 | 卸载与删号端到端 | PR-3 |
| INV-OSS | — | `scripts/privacy-audit.sh` 零发现 | — | — | 每个 PR |

CLI（PR-4）另须 L0：`plugin`/`p` 账号名兼容、选号优先级、退出码、`ls` 零令牌、`cch claude`/`cch-claude` 零回归。界面（PR-5）按 [UX 规格](../ux/README.md#11-扩展phase-1) 刷新 L2 矩阵与 L3 快照。

## 11. PR 拆分与依赖

`PR-0（本文）→ (PR-1 ∥ PR-2) → PR-3 → (PR-4 ∥ PR-5) → PR-6 → 集中验收`，始终 ≤ 3 条无冲突并行线。

| PR | 分支 | 档位 | 文件边界 |
|---|---|---|---|
| PR-0 | `docs/plugin-contracts` | T1（含 T3 边界，须跨模型复审 + 作者批准冻结项） | `docs/contracts/*`、`docs/ux/README.md` |
| PR-1 | `feat/guestd-plugin-host` | T3 | `rust/cch-guestd/` |
| PR-2 | `feat/plugin-artifact-store` | T3 | 宿主制品库、验签、解包、`VMFactory` `cchplugins` |
| PR-3 | `feat/plugin-loopback-proxy` | T3 | `CCHCore` 协议、`GuestProtocol`、`AccountRuntime`、`NetGate`、代理、`secrets/plugins/`、事务、`ControlServer` |
| PR-4 | `feat/cli-plugin-commands` | T2 | `cli/` |
| PR-5 | `feat/ui-plugins` | T2 | UI、UX 矩阵与快照 |
| PR-6 | `docs/plugins-guides` | T1 | 用户与开发者指南（仅 `hello-http`）、中英文 README |

最后一个 PR 合并后，由另一位按实际合并 SHA 跑完 L2 全套与 L3 端到端（官方索引安装 → `启动` → 复制连接实测 → 暂停/换节点/关机撤流 → 卸载与删号事务），附真机证据关单。
