# 客机扩展契约（Phase 1）

本契约冻结 Issue #217 v2 的 Phase 1 范围：**客机扩展底座 + 宿主回环代理 + 概览 `启动` 开关与就地复制连接信息**。PR-1 至 PR-6 按本文编码与验收，偏离须先改本文并经跨模型复审与作者批准。

Phase 1 的回环代理可供客户端手动连接。Phase 2 增加宿主 Claude Code 的持久化使用与还原（`cch plugin use` / `unuse`，见 §8.4）。文档、示例和夹具只使用扩展名 `hello-http`（见 [INV-OSS](#9-硬不变量)）。

相关契约：[vsock 协议](guest-vsock.md) · [存储布局](storage-layout.md) · [账号事务](account-txn.md) · [备份容器](backup-container.md) · [UX 规格](../ux/README.md#11-扩展phase-1)。

**相对 #217 v2 的收紧**（经跨模型复审确定）：客机不直接执行 VirtioFS 上的制品，而是先复制到客机本地只读存储，按宿主下发的树摘要核验后再执行，所以 `cchplugins` 挂载加 `noexec`（§4.6）。`1028` 握手在三元组之外还绑定运行实例标识 `instance_id`（§5.3）。

## 1. 术语与总体拓扑

| 术语 | 含义 |
|---|---|
| 扩展（plugin） | 经官方签名索引发布（或本地开发安装）的制品，在客机内作为常驻 HTTP 服务运行。界面统称「扩展」 |
| 扩展库 | 宿主 `plugins/` 下已校验制品与安装登记，全局共享，与账号无关 |
| 启用意图 | 某账号是否希望运行某扩展，存于账号目录的独立文件（§6.3），与运行状态分开 |
| 运行实例 | supervisor 每次成功拉起扩展进程树时生成的记录，以随机 `instance_id` 标识，绑定 `(guestd_boot_id, sync_generation, plugin_id)`、cgroup 叶子、主进程和实例专属 `AF_UNIX` 端点目录 |
| 回环代理 | 宿主为每个「账号 × 扩展」在 `127.0.0.1:<host_port>` 提供的逐请求 HTTP/1.1 + SSE 代理 |
| 撤销域 | 每账号一个有序执行域，与 `NetGate` 撤流共用。扩展相关的准入、入册与撤销都在此域内串行完成（§5.6） |

```text
外部客户端 ──HTTP/1.1──▶ 宿主 127.0.0.1:<host_port>（令牌鉴权、准入、双向头过滤）
                              │ 每个请求新建一条 vsock 1028 连接 + 握手（含 instance_id）
                              ▼
                     客机 cch-guestd supervisor（核验实例、代次，并以 SO_PEERCRED 证明端点归属）
                              │ AF_UNIX /run/cch-plugins/<instance_id>/http.sock
                              ▼
                     扩展进程（按 §3.1 指定 UID、cgroup 限额、私有挂载命名空间）──出网──▶ 账号网关（固定节点）
```

扩展只在 `fixed_node` 账号、且该次开机已附加 `cchplugins` 设备时运行。其出网与账号内其他进程一样只走 `libcch_gateway.a` 唯一网卡，撤流时一并断网。

## 2. 制品与清单 `plugin.json`（`schema: 0`）

### 2.1 制品格式

- 制品为 gzip 压缩的 POSIX tar（ustar 或 pax），归档格式与解包规则见 §4.4。
- 顶层必须有普通文件 `plugin.json`（归档模式 `0644`）。清单 `entry` 指向的 ELF 可放在嵌套目录中（例如 `bin/hello-http`），归档模式须为 `0755`。其余文件为只读资源。
- 归档可在根目录提供 `icon.png`（普通文件，归档模式 `0644`）。用于显示的图标须为不超过 64 KiB 的正方形 PNG，边长为 1–512 像素。安装后以 `0444` 保存并纳入 `tree_sha256`。「扩展」弹窗的「服务」组优先显示已安装制品的图标，未安装、图标缺失或无法显示时使用名称首字。图标只影响显示。制品兼容 v0.1.20，沿用 `plugin.json`、`library.json` 和 `index.json` 的现行格式。
- 制品不得包含安装、升级或卸载脚本。宿主与客机均不执行制品内除 `entry` 外的任何文件，`entry` 须为 ELF（不接受 `#!` 脚本）。
- 制品只面向 `linux-arm64` 客机。

### 2.2 字段表（封闭）

`plugin.json` 为 UTF-8 JSON 对象，最大 16 KiB。解码规则：拒绝无效 UTF-8、BOM、重复键、任一层级的未知字段、`null`、类型不符和超长值。出现未知字段一律拒装，不做「忽略未知键」降级。

| 字段 | 类型 | 必填 | 约束 |
|---|---|---|---|
| `schema` | integer | 是 | 恰为 `0` |
| `id` | string | 是 | `^[a-z0-9][a-z0-9-]{0,31}$`。官方制品须等于签名索引条目的 `id` |
| `name` | string | 是 | 1–64 个 Unicode 标量，不含控制字符与 Unicode 双向格式字符（字符集同 guest-vsock §2.1 邮箱规则） |
| `version` | string | 是 | 严格 `MAJOR.MINOR.PATCH`，各段为无前导零十进制，总长 ≤ 32 字节。官方制品须等于索引条目 `version` |
| `description` | string | 否 | ≤ 200 个 Unicode 标量，字符约束同 `name` |
| `arch` | string | 是 | 恰为 `linux-arm64` |
| `entry` | string | 是 | 制品内相对路径，按 §4.4 的组件规则逐组件校验，原始字节须与归档中某个普通文件条目的路径完全一致（不经大小写或 Unicode 折叠匹配），该条目归档模式为 `0755` |
| `args` | [string] | 否 | ≤ 32 项，每项 ≤ 256 UTF-8 字节，禁止 NUL。按字面传入，**不做任何模板、变量或 shell 展开**。独立参数 `--cch-manage-v1` 声明管理通道。Magpie 另以 `--cch-console` 请求同用户模式（§5.1、§5.7） |
| `health.path` | string | 是 | 满足 §5.5 的路径规则，≤ 128 字节，不含查询串 |
| `health.interval_ms` | integer | 否 | `1000..=60000`，缺省 `5000` |
| `http.methods` | [string] | 是 | 非空子集，取自 `GET`、`HEAD`、`POST`、`PUT`、`PATCH`、`DELETE`，不重复 |
| `http.path_prefixes` | [string] | 是 | 1–16 项，每项满足 §5.5 的路径规则、以 `/` 结尾、≤ 128 字节 |
| `http.extra_request_headers` | [string] | 否 | ≤ 16 项，小写 HTTP token，不得落入 §5.5 的保留头集合 |
| `http.response_types` | [string] | 是 | 非空子集，取自 `application/json`、`application/x-ndjson`、`text/event-stream`、`text/plain` |
| `capabilities` | [string] | 是 | 非空子集，取自 `http`、`sse`。含 `text/event-stream` 时须含 `sse` |
| `resources.memory_max_mib` | integer | 否 | `32..=1024`，缺省 `256` |
| `resources.cpu_max_pct` | integer | 否 | `10..=200`，写入 `cpu.max` 为 `<pct × 1000> 100000`，缺省 `100` |
| `resources.pids_max` | integer | 否 | `16..=512`，缺省 `128` |

**禁止声明**：任何环境变量名、环境模板或宿主路径（包括但不限于宿主机凭据变量与 `~/.claude` 路径）、UID/GID、挂载目标、代理目的地址、监听地址或端口（模型入口由启动器指定，§3.6）、出网白名单、宿主机配置补丁。这些字段若出现即按未知字段拒装。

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

启动器清空继承环境后只设置下列固定变量，扩展不能增删：

| 变量 | 值 |
|---|---|
| `PATH` | `/usr/local/bin:/usr/bin:/bin` |
| `HOME` | 默认 `/var/lib/cch-plugins/<id>`，同用户模式为环境用户的家目录 |
| `USER`、`LOGNAME` | 运行用户名（§3.1） |
| `LANG` | `C.UTF-8` |
| `CCH_PLUGIN_ID` | 清单 `id` |
| `CCH_PLUGIN_SOCKET` | `/run/cch-plugins/<instance_id>/http.sock`（扩展须在此路径以 `AF_UNIX` `SOCK_STREAM` 监听 HTTP/1.1，§3.6） |
| `CCH_PLUGIN_DATA` | 同 `HOME` |
| `CCH_CONSOLE` | 仅获准的 Magpie 为 `1` |
| `XDG_CONFIG_HOME` | 仅同用户模式为 `/var/lib/cch-plugins/.user` |

扩展不得直接访问宿主文件。默认模式的登录态由扩展保存在 `CCH_PLUGIN_DATA`，禁止读取环境用户的 Claude 登录。获准的 Magpie 直接使用环境用户已有的登录和 Claude 程序，Mac 只接收目录摘要和模型响应。

## 3. 客机运行时（`cch-guestd` supervisor）

### 3.1 运行用户与数据目录

仅 §5.1 授权的 Magpie 以环境用户的 UID/GID 运行。工作目录和配置目录为 `/var/lib/cch-plugins/.user/magpie`（环境用户所有，`0700`）。首次启动在 root 管理的父目录内暂存旧目录 `.config/magpie/` 中的 `providers.json` 和 `providers.json.bak`，写完并同步后原子改名。中断后清理暂存重试。插件校验主文件，损坏时用有效备份恢复。旧目录原样保留，回退只用旧配置，再升级不合并两份修改。

其他情况采用以下默认规则。

- 不修改 `guest-image`。随 App 更新的 `cch-guestd`（`/mnt/cchbin`）在首次需要时创建系统用户：名称为 `cchp-` + `id`（超过 32 字节时拒启并报 `uid_conflict`），系统 UID 段，锁定密码，shell 为 `/usr/sbin/nologin`，无补充组，不在 `sudo`、`adm`、`claude` 等任何组。
- 已存在的同名用户须核验：UID 在系统段、无补充组、不在 `sudo` 组、shell 为 `nologin`、家目录为约定路径。任一不符即拒启，不修改既有用户。
- `/var/lib/cch-plugins` 为 `root:root 0755`。数据目录 `/var/lib/cch-plugins/<id>/` 为 `cchp-<id>:cchp-<id> 0700`。从 `/` 起以 `openat(O_DIRECTORY | O_NOFOLLOW)` 逐级打开，创建用 `mkdirat` 后 `fstat` 核验。已存在目录只核验类型、属主与模式，**禁止**递归 `chown` 或修改既有内容。任一组件为符号链接、属主或模式不符即拒启。
- 数据目录绝不位于 `/home/claude` 下。卸载与停用都保留该目录（§7）。
- 客机本地制品存储 `/var/lib/cch-plugins/.store/`（`root:root 0755`）见 §4.6。扩展 ID 不能以 `.` 开头，不会与之冲突。

### 3.2 cgroup 布局

cgroup v2 不允许启用了 domain 控制器的非根组内直接驻留进程，因此 `cch-guestd` 在其 systemd 委派的服务组内使用下列固定布局：

```text
/sys/fs/cgroup/system.slice/cch-guestd.service/   # 委派根，不驻留进程；subtree_control 启用 memory cpu pids
├── daemon/                                      # cch-guestd 自身及其非会话辅助进程
├── sessions/                                    # 不驻留进程，不需要控制器
│   └── cch-session-<pid>-<n>/                   # 现有 OPEN2 会话叶子（语义不变）
└── plugins/                                     # 不驻留进程；subtree_control 启用 memory cpu pids
    ├── probe-<guestd_boot_id>/                  # plugin_host 探针叶子
    └── <id>-<instance_id>/                      # 每个运行实例一个叶子，写入资源上限
```

- `cch-guestd` 启动后、创建任何子进程之前，把自身 PID 写入 `daemon/cgroup.procs`，再在委派根启用控制器。没有委派时保持现状（无会话叶子、无扩展），`cgroup_reap` 与 `plugin_host` 都不报告。
- 委派根或 `plugins/` 启用控制器失败只影响 `plugin_host`。会话叶子改建在 `sessions/` 下，`cgroup_reap` 自检照旧进行。
- 启动清扫：先回收旧布局中直接位于委派根下的 `cch-session-*` 叶子（旧版 guestd 遗留）与 `sessions/` 下的叶子，语义同现行会话回收。
- **扩展清扫（限时、只降级扩展）**：`plugins/` 下的叶子都属于已失效的 guestd 实例，在后台对每个叶子 `cgroup.kill`、轮询 `cgroup.events` 的 `populated 0` 后 `rmdir`。单叶子硬截止 2 秒，全部叶子合计硬截止 3 秒，按单调钟计时。超过截止仍有残留叶子时：保留该叶子（不重命名、不迁移进程），本次 guestd 生命周期内**不报告 `plugin_host`**。
- **清扫状态 `plugin_sweep_state`**（`ping` 与 `plugin_sync` 响应都携带，§5.1）：
  - `sweeping`：扩展清扫尚未结束（含新 guestd 的首次 `ping`）；
  - `clean`：已确认 `plugins/` 下除本生命周期创建的实例叶子与探针叶子外没有任何叶子，此后不再变化；
  - `residual`：截止时间到仍有旧叶子，此后不再变化；
  - `unknown`：无法核验（没有 cgroup 委派、`plugins/` 无法建立或读取）。旧版 guestd 不带该字段，宿主同样按 `unknown` 处理。

  只有 `clean` 能作为停止证明的前提；`sweeping`、`residual`、`unknown` 一律视为无停止证明（§5.1）。扩展清扫与探针都不阻塞 `ping`、`1024` 控制通道、`1025`/`1026` 或会话准入；这些通道在会话清扫完成后即照常开放（[guest-vsock](guest-vsock.md#22-两阶段共享代次栅栏) 的独立降级保证）。

### 3.3 启动器

扩展不复用 `GuestUser.command` 与 `OPEN2` 会话路径，由 supervisor 的独立启动器启动。父进程在 `fork` 前准备好：

- 扩展叶子目录 fd（`O_DIRECTORY | O_CLOEXEC`），叶子的 `memory.max`、`cpu.max`、`pids.max` 已写入并回读一致；
- 已核验的执行文件 fd（§4.6，`O_RDONLY | O_CLOEXEC`）与数据目录 fd（`O_DIRECTORY | O_CLOEXEC`）；
- 启动状态管道（`O_CLOEXEC`，写端交给子进程）；
- 实例端点目录 `/run/cch-plugins/<instance_id>/` 已创建（§3.6）。

**原子入组**：以 `clone3(CLONE_INTO_CGROUP)` 携带叶子目录 fd 创建子进程，子进程从诞生起就在叶子内。内核不支持 `CLONE_INTO_CGROUP` 时 `plugin_host` 不报告，不退回到 `fork` 后写入 `cgroup.procs`。

子进程依次执行，任一步失败都把一个错误码写入状态管道后 `_exit`，目标程序不会执行：

1. 新建挂载命名空间，递归设为私有传播，按 §3.5 完成遮蔽、安装过滤后的 procfs，并读取 `/proc/self/mountinfo` 核验。
2. `fchdir` 到数据目录 fd。
3. 关闭 fd：保留 0（`/dev/null`）、1 和 2（supervisor 的有界日志管道）、状态管道写端和执行文件 fd。仅为声明 §5.7 能力的扩展额外保留管理套接字 fd 3，其余全部关闭。状态管道写端和执行文件 fd 都带 `O_CLOEXEC`，`execveat` 成功时自动关闭。
4. 仍为 root 时，用 `PR_CAPBSET_DROP` 逐项清空 bounding set，清空 ambient 集，并确认 `PR_SET_KEEPCAPS` 为 0。
5. `setgroups(0, NULL)`、`setresgid`、`setresuid` 降为 §3.1 的目标 UID/GID，同用户模式也清空附加组。
6. 复核：`getresuid`/`getresgid` 三项都等于目标 ID，`getgroups` 为空，`capget` 的 effective/permitted/inheritable 为空，所有能力的 `PR_CAP_AMBIENT_IS_SET` 与 `PR_CAPBSET_READ` 均为 0。
7. `prctl(PR_SET_NO_NEW_PRIVS, 1)` 并以 `PR_GET_NO_NEW_PRIVS` 读回 1，`prctl(PR_SET_DUMPABLE, 0)`。
8. 以 §2.3 的环境调用 `execveat(exec_fd, "", argv, envp, AT_EMPTY_PATH)`。

父进程读状态管道：读到 EOF 表示 `exec` 成功，读到错误码表示启动失败（`spawn_failed` 或 `mask_failed`）。启动失败时父进程执行 §3.8 的停止流程回收叶子。

扩展 stdout/stderr 每实例最多保留最近 256 KiB 于客机内存，不转发宿主、不写入宿主日志。

### 3.4 `plugin_host` 能力探针

`cch-guestd` 在扩展清扫（§3.2）得到 `clean` 后于后台执行一次 `plugin_host` 探针，全部通过才在 `ping.capabilities` 报告 `plugin_host`。清扫为 `residual` 或 `unknown` 时不执行探针。清扫与探针完成前不报告该能力，此时收到的 `plugin_sync` 最多等待 6 秒（清扫 3 秒 + 探针 3 秒），之后按结果处理：未通过则所有启用项返回 `unsupported`。

探针**走与真实扩展相同的启动器**，只是用户换为 `nobody`，执行文件换为客机基础镜像的 `/bin/sh`（`-c 'setsid -f /bin/sleep 30; exec /bin/sleep 30'`），叶子为 `plugins/probe-<guestd_boot_id>`：

1. §3.2 布局建立成功，`plugins/cgroup.subtree_control` 含 `memory cpu pids`。
2. 在探针叶子写入 `memory.max`、`cpu.max`、`pids.max` 并逐一回读，值须精确一致。
3. 以 `CLONE_INTO_CGROUP` 启动，状态管道报告 `exec` 成功，`/proc/<pid>/cgroup` 指向探针叶子。
4. 探针进程以 `nobody` 运行，`NoNewPrivs: 1`，`CapBnd`/`CapEff`/`CapPrm`/`CapAmb` 全零（读 `/proc/<pid>/status`）。
5. 脱离会话的 `sleep` 后代也在探针叶子内；`cgroup.kill` 后 `cgroup.procs` 为空并成功 `rmdir`。
6. 探针前后宿主命名空间的 `/proc/self/mountinfo` 一致，无挂载泄漏。
7. `/mnt/cchplugins` 挂载核验（§4.6）通过。
8. 内核支持对 `AF_UNIX` 已连接 socket 读取 `SO_PEERPIDFD`（探针以一对本地 socket 实测）。不支持时 `plugin_host` 不报告。未附加 `cchplugins` 设备时探针在本项失败，`plugin_host` 不报告。
9. 以降权探针读取 root 持有的、已知存活的 `claude` 合成进程 PID，断言 PID 目录不可枚举、`cmdline` 打开失败且自身 `/proc/self` 可读。核验 §3.5 的会话 socket 边界。进程与会话入口探测不通过时不报告 `plugin_host`，真实实例也不执行。

探针总时限 3 秒。超时或失败时只清理探针叶子（`cgroup.kill`、等待清空至多 2 秒、`rmdir`），不触碰 `sessions/` 或其他叶子；残留叶子留给下次启动清扫。探针失败时 `plugin_sync` 对所有启用项返回 `unsupported`，账号的终端、浏览器、共享目录等常规功能不受影响。现行镜像与旧盘的可用性由 L2 实测。

### 3.5 挂载遮蔽与单向隔离

扩展在**启动时**获得自己的私有挂载命名空间（`mount(NULL, "/", NULL, MS_REC | MS_PRIVATE)`），在其中一次性完成遮蔽。之后宿主命名空间的挂载变化（共享代次栅栏、同路径绑定对账、在线导出的传输共享）**不会传播**进扩展命名空间，因此运行中的实例无需补遮蔽，也不存在切换窗口。

下表为默认规则。同用户 Magpie 放行环境用户家目录和只读的 `/mnt/cchclaude`，单独遮蔽家目录下已有的 `share`、`.config/chromium`、`.cache/chromium`，其余遮蔽不变。

| 客机路径 | 来源 | 扩展命名空间内 |
|---|---|---|
| `/home/claude` | 客机盘（含 `share` 绑定） | 遮蔽 |
| `/mnt/share` | `cchshare`（含 `__cchouse_transfer__`） | 遮蔽 |
| `/Users`、`/Volumes` | 同路径绑定的根 | 遮蔽。不存在时 supervisor 先以 `root:root 0755` 创建空目录再遮蔽 |
| `/mnt/cchbin` | `cchbin` | 遮蔽 |
| `/mnt/cchclaude` | `cchclaude` | 遮蔽 |
| `/mnt/cchplugins` | `cchplugins` | 遮蔽（扩展从客机本地存储执行，§4.6） |
| `/mnt/cchapps`、`/var/lib/cch-desktop` | 账号 VM 专用应用制品与 root 核验工作区 | 遮蔽，即使该 VM 无设备也遮蔽现有目录 |
| `/run/user` | 用户运行根，含统一 X 会话的 D-Bus、IBus/IME、Secret Service、portal 与托管应用激活入口 | 遮蔽整个根，覆盖晚创建的 UID 目录。不存在时 supervisor 先以 `root:root 0755` 创建 |
| `/run/cch-guestd`、IME 私有 socket 目录、`/tmp/.X11-unix` | 客机运行时 | 遮蔽 |
| `/proc` | 客机 PID 命名空间 | 在扩展私有挂载命名空间新挂 `procfs`，`hidepid=invisible,nosuid,nodev,noexec`，无豁免 GID |
| `/var/lib/cch-plugins/.store/<tree_sha256>/` | 客机本地核验副本 | 只读可见 |
| `/var/lib/cch-plugins/<id>/` | 扩展数据目录 | 专属用户可读写 |
| `/run/cch-plugins/<instance_id>/` | 实例端点目录（§3.6） | 本实例运行用户可读写；父目录 `0711` 不可列举 |
| 其他系统路径 | 客机盘 | 按普通文件权限 |

- 遮蔽方式：在路径上挂载 `tmpfs`（`ro,nosuid,nodev,noexec,mode=0000`，属主 root）。不存在的路径（除 `/Users`、`/Volumes`、`/run/user` 外）跳过。宿主新增的其他 VirtioFS 设备须同步加入此表，默认遮蔽。
- 核验：遮蔽后读取 `/proc/self/mountinfo`，要求所有挂载项都没有 `shared:` 或 `master:` 传播标记，且表中每个存在的遮蔽路径最上层挂载为上述 `tmpfs`。核验失败返回 `mask_failed`。
- procfs 使用新挂载实例，禁止改动客机原 `/proc`。复核过滤和挂载标志，遮蔽任何可访问的未过滤 procfs 别名，关闭继承的旧 procfs fd。以真实服务 UID 确认其他 UID 的进程目录不枚举、不能由已知 PID 读取其 `cmdline`（`ENOENT` 或 `EACCES`），并用合成回调验证最初 MIME 处理器和厂商入口两个窗口。路径遮蔽的 `EACCES` 判据继续适用于 tmpfs 项。 [Linux procfs 挂载选项](https://docs.kernel.org/filesystems/proc.html)
- 验收判据统一为：以运行 UID 对遮蔽路径执行 `opendir`、`open` 或访问其下任意子路径都得到 `EACCES`。L2 以真实扩展在两个时机实测：稳定运行时、共享代次栅栏与同路径绑定对账进行中及完成后。
- 统一会话和 `cchapps` 上线时，真实服务探针同时断言 `/mnt/cchapps`、应用工作区、用户 `bus` 和会话 socket 拒绝访问，覆盖 guestd 重启前后、新旧底包及设备挂载或共享变化。新会话根下晚到的 socket 不传播进扩展命名空间。详见[桌面应用契约](desktop-app.md)。
- 服务仍共享账号网络命名空间，挂载遮蔽对抽象 `AF_UNIX` 地址无效。统一会话的 D-Bus、IBus、portal、keyring 及应用控制入口仅可用受遮蔽的路径型 socket，禁止发布 `unix:abstract=`、`unix:tmpdir=` 或含抽象回退的地址。新会话关闭 Xorg 抽象 `local` 监听，保留路径型 X11 和 Xauthority。旧会话可有既有 Xorg 抽象监听，必须启用 Xauthority cookie 认证且无 `xhost` 放行规则。旧盘的应用准入按桌面契约探测。 [统一会话约束](desktop-app.md#4-统一-x-会话钥匙环与窗口)
- 在真实服务探针中枚举 `/proc/net/unix` 的 `@` 条目并按客机会话进程/套接字归属核对。新会话所列入口不得有抽象监听，负例由真实服务 UID 尝试连接。旧 Xorg 即使能建立抽象 socket 连接，无 cookie 的 X11 协议握手必须拒绝。未知的会话抽象监听或可访问的会话入口视为隔离失败。
- 在线导出期间不存在运行中的扩展（§7.5 启动禁令），因此「传输共享已挂载时的遮蔽」由**隔离探针**验证：测试夹具在宿主命名空间挂载一个代替 `__cchouse_transfer__` 的目录，再经同一启动器以专属 UID 启动测试进程，断言 `EACCES`。真实在线导出另行验证全程无扩展实例（§10）。两项互不替代：遮蔽是纵深防御，停净证明与启动禁令是导出的准入依据。

**单向隔离声明**。环境用户可访问扩展数据。默认模式下扩展看不到环境用户数据和共享项目。同用户 Magpie 能读写环境用户的登录、设置、项目和脚本，`hidepid` 不隔离同 UID 进程。直接遮挡共享路径和浏览器目录不能保证同一用户的进程、数据相互隔离。

### 3.6 实例端点（`AF_UNIX`，冻结）

所有扩展的模型端点都是实例目录中的 `AF_UNIX` 流 socket。默认禁止 TCP 监听。获准的 Magpie 主进程须在环境内 `127.0.0.1` 监听恰好一个动态端口，网页和工具回调共用它，由 Magpie 分别认证。绑定后通过 seccomp 禁止新监听，子进程也受限。Mac 不转发该端口，原有模型转发不变。

- `/run/cch-plugins/` 由 supervisor 创建，`root:root 0711`（可穿越、不可列举）。每次启动实例前，supervisor 以 `mkdirat` 创建 `/run/cch-plugins/<instance_id>/`，`fchown` 为 §3.1 的运行用户与组、模式 `0700`，并持有其目录 fd。路径含 128 位随机 `instance_id`，其他用户既不能列举也不能进入。
- 扩展在 `CCH_PLUGIN_SOCKET`（该目录下的 `http.sock`）上 `bind` 并 `listen`，在该 socket 上提供 HTTP/1.1。路径由启动器决定，清单不能声明。
- 不切换网络命名空间：扩展出网仍经客机默认路由走账号网关唯一网卡（§1），零直连与撤流断网语义不变。端点走 `AF_UNIX`，与网络命名空间无关。
- 纵深防御：默认模式下扩展专属 UID 持有的任何 TCP `LISTEN` socket（启动后与每次健康检查时扫描 `/proc/net/tcp`、`/proc/net/tcp6`）都使实例以 `endpoint_unverified` 停止。这一扫描不是归属证明，归属只由 §3.7 的内核凭据证明。 同用户模式按主进程持有的 socket inode 筛选监听项，忽略用户其他进程的监听。未见指定监听时不转正，运行后失去监听或出现额外监听即停止。
- 实例停止时删除该目录（§3.8）。新实例总是使用新目录，旧实例的 socket 路径不可复用。

### 3.7 运行实例与端点身份

supervisor 为每次成功启动生成运行实例记录：`instance_id`（16 字节随机数的 32 位小写十六进制）、`guestd_boot_id`、`started_generation`（使该实例启动的同步代次）、`plugin_id`、叶子目录 fd、主进程 pidfd、端点目录 fd、连接表与撤销标记。同一扩展的启动、拨号登记、拨号完成、撤销与状态事件都在该扩展的**串行域**（supervisor 内按 `plugin_id` 划分的单一任务队列）中执行。

**端点归属证明（内核强制，冻结）**：每次拨号 `connect` 成功后、转正之前，supervisor 对已连接的上游 socket 读取 `SO_PEERCRED`。Linux 对 `AF_UNIX` 流 socket 返回对端**监听 socket 执行 `listen()` 时**由内核记录的 `pid`、`uid`、`gid`，扩展无法伪造。须同时满足：

1. `uid` 与 `gid` 必须等于 §3.1 指定的运行身份。环境用户与 Magpie 共用 UID，仅凭 UID 无法判断实例，仍须逐连接验证下述 pidfd 与 cgroup。
2. 从同一已连接 socket 读取 `SO_PEERPIDFD`，得到内核对该监听进程的 pidfd（固定进程身份，不受 PID 复用影响）。依次：确认 pidfd 指向的进程存活（`pidfd_send_signal(pidfd, 0, NULL, 0)` 成功）；由该 pidfd 的 `fdinfo` 取 PID，读取 `/proc/<pid>/cgroup` 与 `/proc/<pid>/status`，要求叶子为当前实例叶子、实际 UID/GID 等于目标 UID/GID；读取后再次确认 pidfd 仍存活，以证明所读的 `/proc` 项属于同一进程。获取 pidfd 失败、进程已退出或任一项不符即判失败，不放宽。转正时（第 3 步）再次确认该 pidfd 存活。
3. 连接经 supervisor 持有的端点目录 fd 发起（`connect` 路径为 `/proc/self/fd/<dir_fd>/http.sock`），目录为当前实例所建且未被替换（`fstat` 的设备号与 inode 与创建时一致）。

无论监听者是否换绑，凭据、叶子或端点不符都拒绝转发。TCP 扫描不用于证明 Unix 端点归属。

**拨号**（健康检查与 `1028` 转发共用同一例程）：

1. **登记在途**（串行域内）：确认实例仍为当前实例且未撤销，创建非阻塞上游 socket，把它与对应的 `1028` fd（健康检查无此 fd）以 `dialing` 状态登记到实例连接表。之后撤销会关闭这些 fd。
2. 在串行域外非阻塞 `connect` 到实例端点（经端点目录 fd），限时 2 秒，随后按上述三项做端点归属证明。
3. **转正**（串行域内）：确认连接表项仍在、实例仍为当前且未撤销、端点归属证明通过；全部成立才把表项改为 `established` 并开始转发。否则关闭两端 fd，`1028` 回复 `stale_instance` 或 `endpoint_unverified`。
4. 任一步失败都从连接表移除并关闭该项的全部 fd。

**撤销与关闭回执**：实例撤销在串行域内依次执行：标记撤销（此后第 1、3 步失败）→ 对连接表中全部 `dialing` 与 `established` 项执行 `shutdown(SHUT_RDWR)` 并关闭 → 停止进程树（§3.8）→ 删除端点目录 → `rmdir` 叶子 → 发出 `plugin_state`（`state:"stopped"`，附旧 `instance_id`）。该事件即旧实例的**关闭回执**：发出时连接表为空、该实例已无进程、端点目录与叶子已删除。新实例只能在关闭回执之后启动，旧端点上未被 `accept` 的连接随进程退出而被复位。

### 3.8 生命周期与健康

- 运行状态：`starting`、`running`、`stopped`、`failed(code)`。`stopping` 只在客机内部使用，不对外报告。
- `running` 要求：主进程存活、监听符合当前模式（§3.6）、经拨号例程发出的 `GET <health.path>` 在 2 秒内返回 `2xx`。
- 健康检查按 `health.interval_ms` 执行，每次都走拨号例程；连续 3 次失败转 `failed(unhealthy)` 并停止实例。崩溃或不健康后按 1、2、4、8、16 秒退避重启，每次重启生成新的 `instance_id`；5 次后保持 `failed`，直到下一次 `plugin_sync` 改变该项。
- 停止流程：撤销实例（§3.7）→ 向叶子发 `SIGTERM` → 3 秒后 `cgroup.kill` → 确认 `cgroup.procs` 为空 → 删除端点目录 → `rmdir` 叶子，挂载命名空间随进程退出释放。全程上限 5 秒，超时报告 `failed(stop_timeout)`，叶子留给后续同步重试停止或下次启动清扫。只有叶子已删除才报告 `stopped`。
- `cch-guestd` 重启即全部实例失效：旧叶子由新进程的扩展清扫（§3.2）在截止时间内回收。`ping` 不等待扩展清扫，清扫期间报告 `plugin_sweep_state: "sweeping"`。宿主在得到 `clean` 之前不能把旧实例视为已停（§5.1 停止证明）；最终为 `residual` 或 `unknown` 时，需要停净的操作退回到停机路径。

## 4. 供应链：官方离线签名索引与安全装载

### 4.1 索引来源

- 唯一官方索引地址为 `https://cchouse.app/plugins/index.json`。App 只在用户打开「扩展」弹窗时按需拉取（CLI 不访问索引），走宿主网络，`URLSession` 使用 ephemeral 配置，无 Cookie、无缓存、无后台轮询、无遥测、不附加任何查询参数或标识头。索引请求**不跟随重定向**，非 `200` 即失败。
- 界面文案明示「下载经本机网络，运行时经账号代理」。
- 官网上线该静态 JSON 与离线签署流程是正式发布的前置依赖。L1 先用仓库内本地签名夹具验证：测试私钥只在测试目录生成，公钥由测试注入，不进入发布构建。上线后补真实 HTTPS 实测。
- v1 索引永久封闭。以后新增格式或制品种类，使用独立索引路径、签名域串和高水位。桌面应用索引与本节独立，见[桌面应用契约 §2](desktop-app.md#2-离线供应链)。

### 4.2 签名信封与受签 payload

```json
{
  "payload": "<base64url，无填充>",
  "signatures": [{ "key_id": "<16 位小写十六进制>", "sig": "<base64url，无填充，64 字节>" }]
}
```

- 信封最大 1 MiB，严格 UTF-8（拒绝 BOM），拒绝未知字段、重复键与 `null`。`signatures` 为 1–4 项。
- base64url 严格解码：字母表仅 `A–Z a–z 0–9 - _`，无填充、无空白，且重新编码后须与原串逐字节相同。
- 签名算法 Ed25519。签名消息为 ASCII `cchouse-plugin-index-v1`、一个 `0x00` 字节、payload 原始字节依次拼接。`key_id` 为公钥 SHA-256 前 8 字节的十六进制。App 内置 1–2 把公钥（支持轮换），至少一项签名由内置公钥验证通过才接受，未知 `key_id` 忽略。
- payload 为严格 UTF-8 JSON，规则同信封：

| 字段 | 约束 |
|---|---|
| `format` | 恰为 `cchouse-plugin-index` |
| `version` | 恰为 `1` |
| `serial` | uint64，≥ 1 |
| `issued_at`、`expires_at` | RFC 3339 UTC（以 `Z` 结尾，秒精度）。`issued_at < expires_at`，跨度 ≤ 90 天。本机时间晚于 `expires_at` 或早于 `issued_at − 5 分钟` 均拒绝 |
| `plugins` | ≤ 256 项，`id` 唯一 |
| `plugins[].id`、`.name`、`.version`、`.description` | 规则同 §2.2，`description` 可选 |
| `plugins[].sha256` | 64 位小写十六进制，压缩归档的摘要 |
| `plugins[].size` | 1 字节至 64 MiB 的压缩归档字节数 |
| `plugins[].url` | `https://` URL：主机小写、无 userinfo、无显式端口、无 fragment、路径无 `.`/`..` 段、≤ 2048 字节 |
| `plugins[].min_app_version` | 可选，`MAJOR.MINOR.PATCH`。高于当前 App 时列表显示为不可安装 |

### 4.3 高水位与防回滚

- `plugins/index-state.json`（`0600` 原子写）为 `{"version":1,"serial":N,"payload_sha256":"…","issued_at":"…"}`。读取时拒绝未知字段，要求普通文件、属主为当前用户、权限 `0600`、各字段合法。
- **比较并提交**：验签和时效检查通过后，在全局扩展库锁（§7.1）内读取高水位、比较、原子写入新值，然后释放锁，再把索引交给界面。接受条件：`serial > 已存 serial`，或 `serial == 已存 serial` 且 `payload_sha256` 相同。否则报 `index_rollback`。
- 状态文件缺失（`ENOENT`）视为 `serial = 0`。存在但损坏（解析失败、字段非法、类型或权限不符）时报 `index_state_corrupt`：保留原件，拒绝显示官方列表，拒绝官方安装，不自动重置。
- **列表与安装的边界（线性化点）**：弹窗记住所展示列表的 `(serial, payload_sha256, expires_at)`。官方安装在**同一次**库锁持有内完成「核对 → 下载 → 校验 → 解包 → 发布 → 登记」（§4.4、§7.2），期间不释放锁；索引比较提交同样需要库锁，因此安装持锁期间高水位不可能被推进。锁内两次核对：
  1. 取得库锁后立即重新读取高水位，须仍等于该 `(serial, payload_sha256)` 且当前时间未超过 `expires_at`；
  2. `renameat` 发布之前再次检查当前时间未超过 `expires_at`。这一次检查是安装授权的**线性化点**。

  任一项不成立即中止：提示「扩展列表已更新」或「扩展列表已过期」并重新拉取，丢弃 staging 与校验中的文件，保留 `.part` 供续传，不发布、不改 `library.json`。下载总时限 10 分钟，超时同样中止。安装持锁期间，新的索引拉取在提交阶段等待库锁，界面显示「正在安装…」。
- 本地 `cch plugin add` 与签名索引无关，不读取、不推进也不覆盖高水位。

### 4.4 下载与安全解包

**下载**：

- 制品 URL 的重定向至多 3 跳，每一跳都须满足 §4.2 的 URL 约束。下载体超过索引 `size` 立即中止。
- 下载写入 `plugins/part/<sha256>.part`（`0600`），可断点续传。只有持有库锁的安装任务写该文件。下载、校验、解包与发布处于同一次库锁持有内（§4.3）。

**校验到解包**：

1. 把 `.part` 原子改名为私有名 `plugins/part/<sha256>.verify-<uuid>`，此后没有任何路径会写入它。
2. 以 `O_RDONLY | O_NOFOLLOW` 打开，`fstat` 须为普通文件、属主为当前用户、`st_nlink == 1`。在**同一个 fd** 上校验长度与 SHA-256，随后 `lseek` 到 0 从同一 fd 解压，期间不再按路径打开。
3. 在 `plugins/part/<uuid>.staging/`（`0700`，私有空目录）中解包，限制：解压后总量 ≤ 256 MiB、条目 ≤ 1024、深度 ≤ 8、单组件 ≤ 255 字节、路径 ≤ 1024 字节。

**条目规则**：

- 只接受普通文件（`0`）与目录（`5`）类型。拒绝符号链接、硬链接、字符/块设备、FIFO、连续文件、GNU sparse、GNU longname/longlink 等其他类型。
- pax 扩展头只接受 `path`、`size`、`mtime`、`atime`、`ctime`、`uid`、`gid`、`uname`、`gname` 键，其余键（含 `linkpath`、`hdrcharset`、`comment`、`SCHILY.*`、`LIBARCHIVE.*`、`GNU.*` 及任何 `xattr`/ACL 键）与全局 pax 头（`g`）一律拒绝。属主与时间戳不落盘。
- 路径组件：拒绝绝对路径、空组件、`.`、`..`、NUL、反斜杠、控制字符和非 UTF-8；原始字节必须已是 Unicode NFC 形式。
- 模式只接受文件 `0644`/`0755`、目录 `0755`，含 setuid、setgid、sticky 或组/他人写位即拒绝。重复路径拒绝。

**APFS 路径别名防护**：

- 先在内存中按组件建树，**每个条目路径的每级前缀都算作隐式目录**。同一父节点下，组件按「NFC 后做 Unicode 默认大小写折叠」得到键；同一键对应两种原始拼写、同一键既是文件又是目录（包括隐式目录），都拒绝整个归档。
- 落盘时从 staging 根目录 fd 起逐级用 `mkdirat` 与 `openat(O_CREAT | O_EXCL | O_NOFOLLOW)` 独占创建，不经路径字符串拼接。
- 解包完成后逐目录 `readdir`，实际名称集合须与内存树中的原始拼写逐字节相等（数量与名称一致）。
- L1 在默认（不区分大小写）与区分大小写的 APFS 卷上各跑一遍同一组别名夹具。

**清单与树摘要**：

1. 读取顶层 `plugin.json` 并按 §2.2 校验，`entry` 存在且为归档模式 `0755` 的普通文件。官方制品的 `id`、`version` 须与签名索引条目一致；本地 `add` 只按清单自身校验。
2. 计算**树摘要** `tree_sha256`（下方冻结定义）。
3. 按发布模式设置权限，逐文件 `fsync`，再次检查 `expires_at`（§4.3 线性化点），以 `renameat` 原子发布为 `plugins/sha256/<sha256>/`，其中 `<sha256>` 为归档摘要。
4. 目标目录已存在时，按同一规则重新计算其树摘要，须等于本次结果，且根目录及所有成员的类型、模式、属主一致，否则拒装并保留原件。
5. 原子更新 `library.json`，记录 `sha256`（归档摘要）、`tree_sha256`、`entry` 与 `source`。`tree_sha256` 只存于宿主私有的 `library.json`，不写入共享目录。

**树摘要 `tree_sha256` 逐字节定义（冻结，宿主 Swift 与客机 Rust 共用）**：

1. **节点集合**：制品根目录本身**不**入串。每个文件条目、每个显式目录条目，以及每个条目路径的每级真前缀（隐式父目录）各成为一个节点。同一路径的显式目录与隐式目录合并为一个 `d` 节点。空目录只能以显式目录条目出现，同样是一个 `d` 节点。宿主从内存树（§4.4 APFS 防护）计算，客机从本地副本的实际目录树计算，两者节点集合定义相同。
2. **路径**：相对制品根的原始 UTF-8 字节，组件以单个 `/`（`0x2F`）连接，无前导 `/`、无尾随 `/`、无 `./`。
3. **排序**：按路径原始字节做无符号逐字节字典序（等价于 `memcmp`，短者为前缀时短者在前）。不按组件分组，不做大小写或 Unicode 折叠。
4. **记录**：每个节点一条，五个字段以单个 `0x00` 分隔，以单个 `0x0A` 结束：
   - 类型：ASCII `f`（文件）或 `d`（目录）；
   - 路径（第 2 条）；
   - 发布模式：恰 4 位 ASCII 八进制，含前导 `0`。文件为 `0444`，`entry` 为 `0555`，目录为 `0555`；
   - 长度：文件为内容字节数的 ASCII 十进制，无前导零（空文件为 `0`）；目录恒为 `0`；
   - 内容摘要：文件为内容 SHA-256 的 64 位小写十六进制；目录为空串（因此目录记录在 `0x00` 之后直接是 `0x0A`）。
5. `tree_sha256` 为全部记录按序拼接后的字节串的 SHA-256，64 位小写十六进制。空串不会出现（至少含 `plugin.json`）。

**共同测试向量**（PR-1 与 PR-2 的 L0 都须逐字节复现）：

| 路径 | 类型 | 内容（字节，C 转义） | 发布模式 |
|---|---|---|---|
| `plugin.json` | 文件 | `{"schema":0}\n`（13 字节） | `0444` |
| `bin/hello-http` | 文件（`entry`，`bin` 为隐式目录） | `hello-http\n`（11 字节） | `0555` |
| `share/doc/readme.txt` | 文件（`share`、`share/doc` 为隐式目录） | `hi\n`（3 字节） | `0444` |
| `share/empty` | 显式空目录 | — | `0555` |

序列化后的记录依次为（`<NUL>` 表示单字节 `0x00`，`<LF>` 表示单字节 `0x0A`，其余为 ASCII 原文）：

```text
d<NUL>bin<NUL>0555<NUL>0<NUL><LF>
f<NUL>bin/hello-http<NUL>0555<NUL>11<NUL>8209dd76e1471feef93af098db0edeca7c53cc6d750dddc8ea6e0e1921165135<LF>
f<NUL>plugin.json<NUL>0444<NUL>13<NUL>2136eb4010fed49f90265460ddc26eb8f61dcba7356ef97f4d7c0bcee9284806<LF>
d<NUL>share<NUL>0555<NUL>0<NUL><LF>
d<NUL>share/doc<NUL>0555<NUL>0<NUL><LF>
f<NUL>share/doc/readme.txt<NUL>0444<NUL>3<NUL>98ea6e4f216f2fb4b69fff9b3a44842c38686ca685f3f55dc48c5d3fb1107be4<LF>
d<NUL>share/empty<NUL>0555<NUL>0<NUL><LF>
```

总长 344 字节，期望 `tree_sha256 = b700151011400134bc56da6b9c06aa57e5f2008ef65266d8132529fc5ec3fd3b`。该向量只检验摘要算法，不是合法可安装制品（其 `plugin.json` 不满足 §2.2）。

信任链：签名索引的 `sha256` → 宿主对同一 fd 校验归档 → 宿主安全解包得出 `tree_sha256` → `plugin_sync` 下发 → 客机复制后独立重算（§4.6）。本地 `add` 的信任起点是用户提供的包，其余环节相同。

### 4.5 只读 VirtioFS `cchplugins`（宿主侧）

- App 启动时确保 `plugins/sha256/` 是真实目录：无符号链接组件、属主为当前用户、权限 `0755`，不存在则创建。尚未安装扩展时它是空目录。
- 构建 VM 配置时，只给 `config.network == fixed_node` 且本次以 `fixed_node` 开机的 VM 添加独立 `VZVirtioFileSystemDeviceConfiguration`：tag `cchplugins`，`VZSingleDirectoryShare` 指向 `plugins/sha256/`，`readOnly = true`。它不属于 `cchshare` 的 `VZMultipleDirectoryShare`，不参与共享代次栅栏与同路径绑定。
- 构建时 `plugins/sha256/` 校验失败：VM 不附加该设备照常开机，账号其余功能不受影响，扩展投影为 `store_unavailable`（§8.3）。
- `host_direct`、`offline`、待绑定账号与备份/恢复的离线临时 VM 不附加该设备。运行中从 `offline` 热绑定为 `fixed_node` 的账号本次开机没有该设备，须重启后才能运行扩展。运行时以 VM 构建时记录的 `pluginDeviceAttached` 判断，**不能**用会被热绑定改写的 `bootedMode` 代替。

### 4.6 客机本地核验存储（客机侧）

- `cch-guestd` 以 root 挂载 tag `cchplugins` 到 `/mnt/cchplugins`，选项 `ro,nosuid,nodev,noexec`。挂载核验：`mountinfo` 中该挂载点文件系统类型为 `virtiofs`、来源为 `cchplugins`、带 `ro`、`nosuid`、`nodev`、`noexec`，且为该挂载点最上层挂载。核验通过后记录该行的挂载 ID `verified_mnt_id`。核验失败时 `plugin_host` 不报告。
- **源目录来源确认**：每次复制都从 `/` 起以 `openat(O_DIRECTORY | O_NOFOLLOW)` 逐级打开 `/mnt/cchplugins` 得到根 fd，要求：
  - `statx(STATX_MNT_ID)` 的挂载 ID 等于 `verified_mnt_id`；
  - `fstatfs` 的 `f_type` 为 virtiofs（FUSE 魔数），`f_flags` 同时含 `ST_RDONLY`、`ST_NOSUID`、`ST_NODEV`、`ST_NOEXEC`。

  之后打开的 `<sha256>/` 目录及其下每个文件与目录，`statx` 挂载 ID 都须等于 `verified_mnt_id`（不跨入其他挂载）。任一不符返回 `artifact_mismatch`，不复制。
- `plugin_sync` 为每个启用项下发 `sha256`、`tree_sha256` 与 `entry`。客机按下列规则取得本地副本：
  1. **命中已核验副本**：`.store/<tree_sha256>/` 已存在，且**本次 guestd 生命周期内**已由第 3 步或本步核验通过（内存记录），直接使用，不读取 `/mnt/cchplugins`。此时宿主共享目录之后的任何替换都不影响执行内容。
  2. **本地副本未经本次核验**（guestd 重启后首次使用）：只按**本地副本自身内容**重算树摘要并核对属主与模式，相符则记为已核验并使用；不符则整体删除，转第 3 步冷复制。
  3. **冷复制**：按上条确认源目录来源后，从 `/mnt/cchplugins/<sha256>/` 根 fd 起以 `O_NOFOLLOW` 逐级只读打开，只接受普通文件与目录，规模上限同 §4.4。复制到 `/var/lib/cch-plugins/.store/.tmp-<随机>/`（`root:root 0700`），模式按发布模式设置，按**写入本地后的副本**计算树摘要。结果须等于下发的 `tree_sha256`，否则返回 `artifact_mismatch`、删除临时目录、**拒绝启动**。冷复制从不因存在同名旧副本而跳过核对。
  4. 逐文件 `fsync`，属主保持 root，目录改为 `0555`，以 `renameat` 发布为 `.store/<tree_sha256>/` 并记为已核验。
- 执行文件 fd：从 `.store/<tree_sha256>/` 根 fd 起以 `O_NOFOLLOW` 逐级打开 `entry`（`O_RDONLY | O_CLOEXEC`），`fstat` 须为 root 所有、模式 `0555`、`st_nlink == 1` 的普通文件，ELF 魔数正确。启动器用该 fd `execveat`（§3.3），宿主侧之后的任何变化都不影响已核验副本。
- 不再被任何启用项引用的 `.store/` 目录在 `plugin_sync` 完成后删除。

## 5. vsock 协议与宿主回环代理

### 5.1 `plugin_sync`（vsock `1024` 控制消息）

请求：

```json
{"id":"7","op":"plugin_sync","guestd_boot_id":"…","sync_generation":12,
 "plugins":[{"id":"hello-http","version":"0.1.0","sha256":"…","tree_sha256":"…","entry":"bin/hello-http","enabled":true}],
 "stop_ids":["…"]}
```

- 全量对账：启动启用项；停止未出现或 `enabled:false` 的项；空数组停止全部扩展。`plugins` ≤ 32 项，`id` 唯一，任一层级的未知字段拒绝。
- guestd 同时报告 `plugin_host`、`plugin_manage_v1` 和 `plugin_console` 时，宿主才可在单项中发送 `console:true`。仅限来自官方索引且清单声明 `--cch-console` 的 `magpie`。仅开发版允许本地 Magpie 参与测试。guestd 复核 ID 和已验证的清单参数。省略即默认模式，旧 App、未重启的旧 guestd 和正式版手装包均不授权。没有 `CCH_CONSOLE` 时供应商保持只读，订阅带工具请求在启动 CLI 前返回 400。
- `stop_ids` 可选，≤ 256 个唯一 `id`（规则同 §2.2），列出宿主需要逐项取得停止证明的扩展，不得与 `plugins` 中 `enabled:true` 的项重叠（重叠即 `protocol_error`）。客机把它们与未启用项同样处理：在账本中则停止，不在账本中则报告 `absent`。
- **不接受**可执行路径、UID、挂载目标、端口或代理目的地址。清单只从客机本地核验副本读取，须与下发的 `id`、`version`、`entry` 一致。
- `sync_generation` 为 uint64，须严格大于客机已接受的值。宿主按账号单调分配：同一 `guestd_boot_id` 下延续计数；控制通道重连后以 `max(本地已发值, ping.plugin_sync_generation) + 1` 继续；ACK 丢失时以新代次重发同一全量列表，不复用旧代次。`guestd_boot_id` 变化即从 `1` 开始。

响应 envelope：

| 结果 | 形状 |
|---|---|
| 整批失败 | `{id, ok:false, error:"…", code}`，`code` 取 `protocol_error`、`stale_instance`、`stale_generation`、`busy`。客机状态不变 |
| 整批受理 | `{id, ok:true, guestd_boot_id, sync_generation, forward_ready:bool, plugin_sweep_state, results:[{id, state, instance_id?, code?}]}` |

- **停止账本**：客机为当前 `guestd_boot_id` 维护内存账本，只记录本生命周期内**实际进入过启动流程**（含启动失败）或被停止过的扩展 `id` 及其最终状态（`running`、`stopped`、`failed(code)`）。仅出现在 `stop_ids` 中、从未启动过的 `id` **不入账**，每次查询都报告 `absent`，重试结果一致。账本上限 1024 项（超出时整批返回 `protocol_error`，宿主退回停机路径）。账本只随 guestd 重启清空，不因某次同步移除该项而遗忘。
- `results` 覆盖**请求 `plugins` 中的全部项 ∪ `stop_ids` ∪ 账本中的全部项**，每个 `id` 恰一条。因此 ACK 丢失后宿主以新代次重发同一请求时，此前已停止的项仍逐项报告 `stopped`，停止证明可重复取得。
- `absent`：该 `id` 本 guestd 生命周期内从未进入启动流程（不在账本中），因此本生命周期内不存在它的任何实例；只被查询不会改变这一结论。只有在同一响应的 `plugin_sweep_state == "clean"` 时，`absent` 才能排除上一生命周期遗留的进程。
- `results` 中**未出现**的 `id` 不代表任何结论；空账本、空 `results` 都不能证明任何扩展已停，宿主须把目标放进 `stop_ids` 显式取得逐项结果。
- 客机在所有应停止的项都完成停止流程（§3.8，各自上限 5 秒）后才回复。被停止或此前已停止的项报告 `stopped`（叶子已删除、连接表为空、监听已关闭），停止超时报告 `failed` + `stop_timeout`；后续每次不启用该项的同步都重试停止其残留叶子。
- 启用项在回复时可为 `starting`、`running`（附 `instance_id`）或 `failed`（附 `code`）。之后的变化通过事件推送。
- **未变启用项的代次归属**：新代次中 `id`、`version`、`sha256`、`tree_sha256`、`entry` 均未变且仍启用的项，**不重启**，沿用原实例与原 `instance_id`，在结果中以新代次报告。任一字段变化即停止旧实例（取得关闭回执，§3.7）后再启动新实例。
- **宿主采纳规则**：宿主按账号记录 `acked_generation`（收到的最大成功响应代次）。同一控制连接上，客机先写出代次 `g` 的响应，再写出任何标注 `g` 的事件。宿主收到代次 `g` 的响应后，以其 `results` 整体替换各项状态与 `instance_id`；之后只采纳 `guestd_boot_id` 为当前值且 `sync_generation ≥ acked_generation` 的事件，旧代次事件丢弃。事件携带新 `instance_id` 时（崩溃退避重启），宿主先按 §5.6 撤销旧实例票据，再记录新 `instance_id`。
- `forward_ready` 表示 `1028` 监听当前可用（§5.4）。

**停止证明**：宿主认定某扩展在某账号已停，只接受下列之一：
1. 当前 `guestd_boot_id` 下某次成功响应同时满足：`plugin_sweep_state == "clean"`，且该项在 `results` 中为 `stopped` 或 `absent`。证明绑定该响应的 `(guestd_boot_id, sync_generation)`，并只对其后不再启用该项的状态有效；
2. `vmState == .stopped`。

`failed(stop_timeout)`、`plugin_sweep_state` 为 `sweeping`/`residual`/`unknown`、`results` 中缺少该项、`guestd_boot_id` 变化本身、无响应或控制通道断开都不构成停止证明。新 guestd 首次 `ping` 通常为 `sweeping`：宿主以新代次带 `stop_ids` 重发，直到响应为 `clean`（清扫截止 3 秒，§3.2），或为 `residual`/`unknown` 时按无证明处理。需要停止证明的操作（停用、卸载、在线导出、切换为本机网络）在取不到证明时按各自规则返回失败或退回停机路径。

事件 `plugin_state`：`{event:"plugin_state", guestd_boot_id, sync_generation, id, state, instance_id?, code?}`，每次实例状态变化或 `instance_id` 更换时发送，`sync_generation` 为发送时客机已接受的代次。`stopped` 事件附被停实例的 `instance_id`，作为关闭回执（§3.7）。事件 `plugin_forward`：`{event:"plugin_forward", guestd_boot_id, ready:bool}`。

`ping` 新增字段 `plugin_sync_generation: uint64`（未接受过为 `0`）与 `plugin_sweep_state`（`clean`、`sweeping`、`residual`、`unknown`，§3.2；缺省按 `unknown`）。

**宿主下发约束**：每次 `plugin_sync` 都在账号撤销域内、**发送时刻**按当前内存状态计算期望集合，不使用排队时的快照。期望集合只含同时满足下列条件的项：
- 库项为 `installed`；
- 账号 `plugins.json` 可读且该项 `enabled:true`；
- 账号未持有扩展启动禁令（§7.5）；
- 满足 §5.4 的 L 条件 1–3。

普通对账、控制通道重连、guestd 重启后的重新对账与排队的重试都遵守这一约束。

| 项级 `code` | 含义 |
|---|---|
| `unsupported` | 未通过 `plugin_host` 探针 |
| `artifact_mismatch` | 本地副本树摘要与下发值不符，或共享目录内容缺失、类型异常 |
| `manifest_invalid` | 本地副本清单不符合 §2.2 或与下发值不一致 |
| `uid_conflict` | 专属用户冲突或核验失败 |
| `data_dir_invalid` | 数据目录路径、类型、属主或模式不符 |
| `mask_failed` | 遮蔽或遮蔽核验失败 |
| `spawn_failed` | 启动器其他步骤失败 |
| `endpoint_unverified` | 端点目录创建失败、监听不符合 §3.6，或端点归属证明与转正复核失败 |
| `unhealthy` | 健康检查连续失败或退避耗尽 |
| `stop_timeout` | 停止流程超过 5 秒 |

**关机**：VM 停止即全部实例停止，宿主以 `vmState == stopped` 作为停净依据，不需要客机回执。

### 5.2 `1028` 握手

- `cch-guestd` 在 `VMADDR_CID_ANY` 监听 `1028`，只接受对端 CID 为 `VMADDR_CID_HOST`（`2`）的连接，其余立即关闭。
- 宿主每个 HTTP 请求新建一条连接。首行为严格 UTF-8 JSON 对象加 `\n`，≤ 1 KiB，须在 2 秒内到达：

```json
{"v":1,"guestd_boot_id":"…","sync_generation":12,"plugin_id":"hello-http","instance_id":"…"}
```

- 字段恰为以上五个：`v` 为整数 `1`，`guestd_boot_id` 与 `instance_id` 为 32 位小写十六进制，`sync_generation` 为 ≥ 1 的 uint64，`plugin_id` 满足 §2.2。重复键、未知字段、类型不符、超长、超时均为 `protocol_error`。
- 客机核对 `guestd_boot_id` 为当前实例、`instance_id` 是该扩展当前处于 `running` 的实例，且 `sync_generation` 满足「该实例的 `started_generation` ≤ `sync_generation` ≤ 当前已接受代次」（宿主填入其 `acked_generation`）。不相关的后续同步不会使已在用的实例失效。然后走拨号例程（§3.7）：`1028` fd 与上游 fd 先以 `dialing` 登记，拨号完成后在串行域内复核再转正。
- 成功回复 `{"ok":true}\n`，之后双向裸字节拷贝。失败回复 `{"ok":false,"code":"…"}\n` 后关闭，`code` 取 `protocol_error`、`stale_instance`、`stale_generation`、`not_running`、`endpoint_unverified`、`busy`。回复行 ≤ 256 字节，不包含路径、端口或扩展输出。
- 限额：尚未完成握手的连接全局 ≤ 16 条，超出时直接关闭（不回复）；已转发连接每个扩展 ≤ 32 条、全局 ≤ 256 条，超出回复 `busy`。
- 取消：宿主任何时刻关闭连接，客机即关闭对应上游 fd 并从连接表移除。任一端 EOF 时半关闭另一端。实例撤销时连接按 §3.7 关闭。

### 5.3 `1028` 故障隔离

`1028` 的监听与每条转发运行在独立任务中，其 accept 或 I/O 错误只记录并继续，**不得**以 `?` 传播进与 `1024/1025/1026` 共用的 `try_join!`。

`1028` 绑定失败时每 5 秒重试，`forward_ready` 为 `false` 并推送 `plugin_forward`。期间 `plugin_sync` 照常启动扩展和健康检查，宿主据此投影为 `unavailable`（§8.3）。绑定恢复后推送 `ready:true`。控制、终端与 SSH 通道不受影响。L0 以注入的 `1028` 监听错误断言其余三条通道存活。

### 5.4 两个条件：可监听与可转发

宿主为每个「账号 × 扩展」分别判定：

**可监听 L**（listener 存在，本机连接可被接受）须同时成立：

1. 扩展在 `library.json` 中为 `installed`，账号 `plugins.json` 可读且该项 `enabled:true`。
2. `config.network == fixed_node`，VM 为 `running`，且本次开机 `pluginDeviceAttached == true`。
3. 账号未处于删除、重置、退出中，App 未进入 `quitting`。
4. 稳定端口已成功绑定。

**可转发 F** 须在 L 之外同时成立：

1. 网关已连接，当前 `arming epoch` 已 armed 且未暂停或撤流。
2. `guestd` Ready，`guestd_boot_id` 与最近 `ping` 一致，`forward_ready == true`。
3. 扩展有 `running` 的实例，宿主已按 §5.1 采纳规则记录其 `instance_id`。
4. 无扩展启动禁令（在线导出，§7.5）、换节点或其他持有账号许可的写操作在进行。

**行为**：L 不成立时关闭 listener（连接被拒绝）。两者都成立才转发。L 成立而 F 不成立时，按两条互相独立的判据处理：

- **判据一（旧连接）**：F 由成立变为不成立的事件按 §5.6 在 ≤ 1 秒内关闭全部已登记连接，包括空闲 keep-alive、静默 SSE 与正在握手的连接。这些连接**不写** `503`，直接关闭。若某个已有连接上的请求在撤流动作之前开始、核对票据时已失效，同样直接关闭，不写响应。
- **判据二（新连接）**：F 不成立期间 accept 的新连接，读取并校验第一个请求后返回 `503`（`HEAD` 请求按 §5.5 不带正文）并关闭，不打开 `1028`。本地原因见 §5.5。

L0 分别断言：F 变假时既有空闲 keep-alive 被关闭且未收到任何字节；F 为假时新连接收到 `503`，listener 仍在监听。

### 5.5 宿主 HTTP/1.1 代理规则

**监听**

- 每个「账号 × 扩展」一个 listener，只绑定 `127.0.0.1:<host_port>`，从不绑定 `0.0.0.0`、`::` 或其他地址。宿主进程内由单一注册表持有全部真实 `bind` socket，同一端口只允许一个持有者。
- `host_port` 首次启用时由内核在 `127.0.0.1:0` 分配并写入令牌文件（§6.2），此后跨停用、停机、重启与 App 升级保持不变。注册表与全部令牌文件中已被其他账号引用的端口绝不复用。
- 端口被其他进程占用时，该扩展投影为 `port_in_use` 并保持不监听，**不悄悄迁移或改绑**。Phase 1 只能卸载后重装来换端口。

**请求规则**（每个请求独立判定，包括 keep-alive 上的后续请求；任一失败即返回固定错误并关闭连接）：

1. 使用严格的 HTTP/1.1 解析器（RFC 9112）。请求行与头部合计 ≤ 16 KiB，≤ 64 个头，10 秒内读完。只接受 `HTTP/1.1`，拒绝 HTTP/1.0、HTTP/2 前言、`CONNECT`、`TRACE`、`OPTIONS` 与非 origin-form 的请求目标（`400`）。
2. framing：同时出现 `Content-Length` 与 `Transfer-Encoding`、多个或非法 `Content-Length`、`Transfer-Encoding` 不恰为 `chunked`、头名非 token 或含空白、obs-fold、裸 CR 都拒绝（`400`）。chunked 请求体带非空 trailer 拒绝（`400`）。`GET`/`HEAD` 带非零请求体拒绝（`400`）。
3. `Host` 恰有一个，值（主机部分大小写不敏感，端口必须出现）等于 `127.0.0.1:<host_port>` 或 `localhost:<host_port>`（`421`）。
4. `Connection` 的 token 只允许 `keep-alive`、`close`，出现其他 token 拒绝（`400`）。出现 `Upgrade`、`HTTP2-Settings`、`TE`、`Origin`、`Referer`、任一 `Sec-*`、任一 `Proxy-*`、`Forwarded`、任一 `X-Forwarded-*`、`Via` 拒绝（`403`）。`Expect` 只允许 `100-continue`，由宿主处理，其他值返回 `417`。
5. **认证**：唯一载体是恰好一个 `Authorization` 头，方案 `Bearer`（大小写不敏感）后跟恰一个空格与令牌，令牌须匹配 `^cchp_[A-Za-z0-9_-]{43}$`，以常量时间与当前令牌比较（`401`，附 `WWW-Authenticate: Bearer`，不含 realm 细节）。多个 `Authorization` 头视为歧义（`400`）。`x-api-key`、`Cookie` 永不作为认证依据，转发前强制剥离。
6. **路径**：只解析一次，转发与匹配使用同一字节串，宿主不做任何规范化或解码改写。路径为 ASCII，以 `/` 开头，只含 RFC 3986 `pchar` 与 `/`。拒绝 `//`、`.` 或 `..` 段、反斜杠、`%2F`/`%2f`、`%5C`/`%5c`、`%2E`/`%2e`、`%00` 与不完整的百分号编码（`400`）。查询串 ≤ 4 KiB，按原样转发。片段不允许。
7. 方法属于清单 `http.methods`（`405`）；路径以某个 `http.path_prefixes` 开头（`404`）。
8. 请求体 ≤ 8 MiB（`413`）。

**转发请求**：认证通过后重建请求头，只保留白名单 `Accept`、`Content-Type`、`Content-Length`、`Cache-Control`、`Last-Event-ID`、`User-Agent`、`X-Request-Id` 与清单 `http.extra_request_headers`，再设置 `Host: localhost`、`Accept-Encoding: identity`、`Connection: close`。`Authorization`、`x-api-key`、`Cookie` 无论如何都不转发。chunked 请求体按新 framing 重新分块。上游连接与请求一一对应，从不复用。

**保留头集合**（`http.extra_request_headers` 不得包含，也不会被转发）：`host`、`authorization`、`proxy-authorization`、`proxy-authenticate`、`proxy-connection`、`cookie`、`cookie2`、`set-cookie`、`x-api-key`、`origin`、`referer`、`forwarded`、`via`、`x-real-ip`、`connection`、`keep-alive`、`te`、`trailer`、`transfer-encoding`、`upgrade`、`http2-settings`、`expect`、`content-length`、`content-encoding`、`accept-encoding`、`www-authenticate`、`alt-used`，以及前缀 `sec-`、`proxy-`、`x-forwarded-`、`cch-` 开头的全部名称。

**响应规则**（同样使用严格解析器）：

1. 状态行须为 `HTTP/1.1`。`100 Continue` 与其他 `1xx` 丢弃，`101`、任何 `3xx`（含 `304`）、带 `Upgrade` 头的响应**替换**为 `502`。
2. framing 与请求规则 2 相同，违反即 `502`。
3. `Content-Type`：有响应体时其主类型须属于清单 `http.response_types`，否则 `502`；无响应体时可缺省，出现时同样须属于白名单。
4. **逐跳与禁止字段（剥离后其余照常转发，不替换响应）**：先解析上游全部 `Connection` 头的逗号分隔 token，剥离以这些 token 命名的全部字段（大小写不敏感）；再剥离固定集合 `Connection`、`Keep-Alive`、`Proxy-*`、`TE`、`Trailer`、`Transfer-Encoding`、`Upgrade`、`Set-Cookie`、`Set-Cookie2`、`Location`、`Content-Location`、`Refresh`、`Access-Control-*`、`Alt-Svc`、`Strict-Transport-Security`、`WWW-Authenticate`。`Set-Cookie` 与 `Location` 只剥离，不导致 `502`。最后追加 `Cache-Control: no-store` 与 `X-Content-Type-Options: nosniff`。
5. **对客户端的分帧**（宿主重新分帧，表中按序取第一行）：

| 上游响应 | 宿主读取 | 对客户端 |
|---|---|---|
| 状态 `204`（**先于**按请求方法判断，对 `HEAD` 请求同样适用） | 只读到头部结束，随即关闭上游，不等待、不读取其后任何字节 | 上游头部含任何 `Content-Length`（包括 `0`）或 `Transfer-Encoding` 即替换为 `502`（仅凭头部即可判定）；否则不发这两个头，不写正文。头部之后的多余字节既不读取也不等待，不影响结果 |
| 对 `HEAD` 请求的其他响应 | 只读到头部结束，随即关闭上游，其后字节不读取 | 若上游恰有一个合法 `Content-Length` 则原值保留，否则不发 `Content-Length`；**从不**发 `Transfer-Encoding`；不写任何正文字节 |
| 合法 `Content-Length: N` | 恰读 `N` 字节 | `Content-Length: N`，`N` 超过上限直接 `502` |
| `Transfer-Encoding: chunked` | 按块读取，trailer 段读取后**丢弃** | `Transfer-Encoding: chunked`，以 `0\r\n\r\n` 结束，不写任何 trailer |
| 两者皆无（以关闭定界） | 读到上游 EOF | `Transfer-Encoding: chunked` |

6. 响应头 ≤ 16 KiB。非 SSE 响应体 ≤ 32 MiB，按块流式转发。`text/event-stream` 零整段缓存，逐块即收即发。
7. **请求侧对应规则**：请求的 `Connection` 只允许 `keep-alive`/`close`（请求规则 4），转发时按白名单重建，因此不存在需要按列名剥离的请求字段；请求 trailer 非空即 `400`（请求规则 2），上游请求从不携带 trailer。
8. **中途失败**：响应头已发给客户端后，若上游提前 EOF、长度不符、chunked 非法、超限、超时或撤流，宿主直接关闭客户端连接，不写 chunked 结束块，不拼接错误正文，该连接不再复用。只有响应完整交付后才保持 keep-alive。

**并发与超时**

| 项 | 上限 |
|---|---|
| 每「账号 × 扩展」客户端连接 | 32（超出 `429`） |
| 每「账号 × 扩展」并发 SSE 流 | 8（超出 `429`） |
| 全局客户端连接 | 256 |
| 上游 `1028` 连接 + 握手 + 拨号 | 5 秒（`504`） |
| 上游响应头 | 60 秒（`504`） |
| 非 SSE 空闲 | 60 秒 |
| SSE 空闲 | 600 秒 |
| 客户端 keep-alive 空闲 | 30 秒 |
| 每方向待写缓冲 | 256 KiB，满则停止读取对端 |
| 慢客户端单次写入停滞 | 15 秒后断开两端 |

**503 来源**。代理在鉴权、来源和路径校验之后才暴露拒绝原因。本机 503 带 `X-CCHouse-Reason`，正文含 `error=unavailable`、`source=cchouse` 和 `reason`。原因限定为 `offline`、`inactive`、`switching`、`stopped` 或 `unknown`。关机已撤掉监听时没有 HTTP 回包。上游同名头剥除，符合策略的上游 503 维持状态码、正文和既有响应过滤。上游 503 格式不支持时仍拒绝转发，回 502 并标注 `unsupported_response`。每个监听仅在内存保留最近一次 503 的时间、阶段、状态码与枚举原因，不保存地址、头、正文、凭据或对话。无法判定时显示未知。

**错误响应**（上述 503 及格式不支持的附加说明除外）。代理自产的错误（含 `502`、`504`、`4xx`）对非 `HEAD` 请求固定 `Content-Type: application/json`、`Content-Length` 与正文 `{"error":"<code>"}`；对 `HEAD` 请求发送相同的状态行，并保留该状态在本节规定的全部响应头（如 `Content-Type`、`401` 的 `WWW-Authenticate: Bearer`），只省略 `Content-Length`、`Transfer-Encoding` 与正文，然后关闭连接。正文中的 `code` 取 `bad_request`、`unauthorized`、`forbidden`、`not_found`、`method_not_allowed`、`misdirected`、`expectation_failed`、`too_large`、`too_many`、`unavailable`、`bad_gateway`、`timeout`。错误正文、日志与诊断绝不反射令牌、请求路径、查询参数、请求头值或请求体。

### 5.6 撤销域与撤流

**准入票据**：每条客户端连接在 accept 时（读请求之前）就在账号撤销域内登记，并取得票据 `(listener_epoch, arming_epoch, forward_epoch, guestd_boot_id, instance_id, token_version)`。每个请求开始转发前、`1028` 连接建立后、握手回复到达后，都在撤销域内核对票据仍等于当前值，不等即关闭全部相关 fd，不转发。

- `forward_epoch` 为账号 × 扩展的内存计数，F 的任一条件由成立变为不成立时递增：`forward_ready` 变为 `false`、取得扩展启动禁令或其他账号写许可、取得该扩展的编辑许可、宿主对该扩展采纳的实例状态离开 `running`。
- `sync_generation` 不在票据内：未变启用项跨代次沿用同一实例（§5.1），不相关的同步不打断其连接；实例更换由 `instance_id` 覆盖。

**扩展编辑许可**：启用、停用与卸载的逐账号清理使用 `.configurePlugin`，与其他账号写操作共用互斥许可。编辑期间取消尚未发出的扩展对账，从转发路由和新同步的启用集合中排除正在编辑的扩展，其他扩展的转发及终端、浏览器、SSH 的会话准入与已有连接照常。持有许可期间，已关机的 VM 不能开始开机，普通关机也会被拒绝。启用写入意图后先释放许可，再等待状态投影。停用及需要停止证明的卸载清理在许可内等待，释放时按当前意图重新对账。

**失效事件与入域**（每个事件都在账号撤销域内推进对应字段，并立即执行撤流动作）：

| 事件 | 推进 | 计时起点 |
|---|---|---|
| listener 关闭（L 不成立） | `listener_epoch` | 宿主做出关闭决定 |
| 网关撤流、暂停、换节点、Xray 退出、换网、静默失联确认 | `arming_epoch` | `NetGate` 撤流触发点 |
| 控制通道断开、`ping` 显示新 `guestd_boot_id` | `guestd_boot_id`（置为未知） | 宿主读到新 `ping` 或判定断开 |
| `plugin_forward` 为 `false` 或响应中 `forward_ready:false` | `forward_epoch` | 宿主读到该消息 |
| 采纳到新 `instance_id`，或实例状态离开 `running` | `instance_id` / `forward_epoch` | 宿主读到该响应或事件 |
| 启动禁令、其他账号写许可 | `forward_epoch` | 取得禁令或许可 |
| 扩展编辑许可 | 被编辑扩展的 `forward_epoch` | 取得许可 |
| 停用、卸载、删号 | `listener_epoch` | 进入撤销域 |
| 令牌重新生成（Phase 1 无入口） | `token_version` | 写入新令牌 |

撤流动作对**全部已登记连接**生效，不区分是否正有数据：空闲 keep-alive 连接、静默的 SSE 流、正在握手或拨号的 `1028` fd 都在同一动作中关闭，不等待下一个请求或下一字节到来才核对票据。

**入册范围**：客户端 fd、正在建立中的 `1028` fd（发起 connect 之前登记）、握手中的连接、keep-alive 空闲连接、SSE 流，以及两个方向的待写缓冲，都属于同一撤销域。任何异步完成回调都先进入撤销域核对票据，因此旧 epoch 的晚到结果无法复活转发。

**撤流触发**：上表全部事件，以及操作拒绝或回滚、静默失联确认（见 [网络设计](../designs/41-silent-loss.md)）、关机、停机、App 退出、账号切换为 `host_direct`。

**撤流动作**：在撤销域内先推进相应字段（使所有票据失效），再对已登记的全部 fd 执行 `shutdown(SHUT_RDWR)` 并关闭，丢弃待写缓冲。若 L 也不再成立，同时关闭 listener；L 仍成立时 listener 保留，此后的新请求按 §5.4 得到 `503`。从上表计时起点按单调钟计时，到最后一个 fd 关闭须 **≤ 1 秒**。撤流只影响触发账号（`forward_epoch` 与 `instance_id` 只影响对应扩展），另一账号的并发 SSE 不得中断。

**永不启动扩展的状态**：`host_direct`、`offline`、待绑定代理、备份/恢复的离线临时启动、持有扩展启动禁令的在线导出窗口。运行中的账号切换为 `host_direct` 前，必须先撤流并下发空 `plugin_sync`，取得停止证明（§5.1）。

### 5.7 供应商查询与打开控制台（vsock `1024`）

- 新 guestd 在报告 `plugin_host` 时一并报告 `plugin_manage_v1`。扩展通过清单参数 `--cch-manage-v1` 声明支持。启动器为每个实例创建独立的 Unix 流套接字对，子端为 fd 3，父端只在 guestd 内持有。扩展先确认对端为 UID 0，再设 `FD_CLOEXEC`。探针及未声明的包没有这个通道。旧组件仍可推理，旧包查询返回 `unsupported`。推理端口不接受管理操作。
- 外层请求为 `{"id":"1","op":"plugin_manage","plugin_id":"magpie","instance_id":"0123456789abcdef0123456789abcdef","action":"recheck","body":{}}`。动作有 `inspect`（读取）、`recheck`（重新检测）和 `console`（在环境浏览器打开当前实例）。guestd 核对当前可转发实例，把前四个字段换成每实例递增的正整数 `seq`。UTF-8 单行 JSON，含换行请求最多 16 KiB、响应最多 64 KiB，拒绝重复键及未知字段。
- 查询成功回包示例为 `{"seq":1,"ok":true,"body":{"revision":"0123456789abcdef0123456789abcdef","models":"empty","complete":true,"total":0,"providers":[]}}`。失败回包只有 `seq`、`ok:false` 和 `code`（`storage` 或 `unavailable`）。外层将 `seq` 换回 `id`，失败另带同值 `error`，允许 `invalid`、`unsupported`。不回传错误原文。
- `revision` 与行 `id` 为 32 位小写十六进制，修订号随手动配置变化，行标识在实例内稳定。行仅含唯一 `id`、内置名称 `name`、`source`（configured / discovered）、`kind`（api / subscription / other）、布尔 `enabled` 和 `model_count`（非负 Int32，未知为 null）。不传账号、地址、密钥、用户填写的名称。按固定顺序返回前 min(total, 32) 项，`total` 为非负 Int32。`models` 只能是 unknown / empty / available。只有 `complete` 为真且列表为空才能确认未识别到供应商。只有同时满足 `complete=true`、`total=0`、`models=empty` 时，详情页才禁用新接入。断开不受影响。识别结果不替代接入测试。
- 每实例最多一个在途请求。guestd 的读取、重检时限分别为 5、10 秒，应用为 8、13 秒。应用离开页面时取消未提交请求，已发出时丢弃结果，下一笔在前一笔结束后开始计时。发送和回包时均核对连接及实例，转发撤销后不接受旧结果。迟到的完整帧按序丢弃，残帧超时、错序、未知序号及非法帧只停用本实例的管理通道。
- 仅同用户模式接受 `console`。guestd 在 5 秒内读取 fd 3 的字符串 `body`，核对当前实例、主进程持有的端口和严格格式 `http://127.0.0.1:<port>/?k=<32 位小写十六进制>` 后交环境浏览器。App 只收成功或失败，等待 10 秒。登录链接可能留在浏览历史，Cookie 可能进入备份，同一环境的其他回环服务也可能收到 Cookie。每次启动随机生成新密钥，关闭标签不会注销，停止实例后旧凭据失效。

## 6. 数据布局与凭据

### 6.1 布局策略（冻结：保留 `layout-version = 3`）

- 不升级 `layout-version`。旧版 App 打开含扩展数据的数据根仍可正常使用账号，只是不运行扩展。
- 扩展的全部持久状态存于旧版不会读写的独立文件，**不向 `config.json` 增加字段**，避免旧版 `AccountConfig` 回写时丢弃。
- 每份启用状态与令牌文件都绑定一个不可复用的**账号实例 UUID**（`account_instance_uuid`）。它在该账号首次写入 `plugins.json` 时生成，随账号目录移动或删除。同名重建账号得到新 UUID，旧令牌不会被误认。

新增路径（详见 [存储布局](storage-layout.md)）：

| 路径 | 权限 | 内容 |
|---|---|---|
| `plugins/.lock` | `0600` | 全局扩展库锁（flock） |
| `plugins/library.json` | `0600` 原子写 | 安装登记（§6.4） |
| `plugins/index-state.json` | `0600` 原子写 | 签名高水位（§4.3） |
| `plugins/sha256/<sha256>/` | 根 `0755`；制品目录 `0555`、文件 `0444`/`0555` | 只读制品，`cchplugins` 共享源 |
| `plugins/part/` | `0700` | 下载断点 `<sha256>.part`、校验中的 `<sha256>.verify-<uuid>`、解包暂存 `<uuid>.staging/` |
| `accounts/<account-id>/plugins.json` | `0600` 原子写 | 启用意图（§6.3） |
| `secrets/plugins/<account-id>/<plugin-id>.json` | 目录 `0700`、文件 `0600` 原子写 | 稳定端口与令牌（§6.2） |
| `secrets/host-activation/state.json` | 目录 `0700`、文件 `0600` 原子写 | 宿主激活的原配置快照、暂存的模型设置与已应用值指纹（§8.4） |

### 6.2 令牌文件

```json
{"version":1,"account_instance_uuid":"…","plugin_id":"hello-http","host_port":49321,"token":"cchp_…","token_version":1}
```

- `token` 为 `cchp_` 加 32 字节安全随机数的 base64url（无填充，43 字符）。按「账号目录 / 扩展文件」分层存放，账号 ID 与扩展 ID 都可含连字符也不产生歧义。
- `token_version` 只在令牌重新生成时递增。Phase 1 不提供轮换入口，令牌文件只在首次启用时创建，在卸载、删号或孤儿清扫时删除。**停用、停机、重启、App 升级与重置都保留同一端口与令牌。**
- listener 自身另有内存中的 `listener_epoch`，每次打开或关闭 listener 递增，用于使旧连接票据失效（§5.6），与 `token_version` 无关。
- 令牌**不得**进入 `config.json`、`plugins.json`、`library.json`、任何日志、进程 `argv`、`DiagnosticsExporter` 诊断包、`.cchbackup`、vsock 消息或客机。界面默认遮盖，`cch plugin ls` 不输出明文。
- 复制令牌沿用 `BackupPassphraseClipboard` 模式：写入 `org.nspasteboard.TransientType` 与私有标记 `com.cchouse.plugin-token`，宿主→客机剪贴板同步跳过带私有标记的条目，60 秒后仅在仍持有原标记且 `changeCount` 未变时清理。
- 加载时核验目录与文件类型、属主、权限，`account_instance_uuid` 须等于该账号 `plugins.json` 中的值，否则不用于监听，按 §7.6 处理。

### 6.3 启用意图文件

```json
{"version":1,"account_instance_uuid":"…","plugins":{"hello-http":{"enabled":true}}}
```

- 与 `config.json` 并列，在同一账号许可内原子写入，严格解码（拒绝未知字段）。只记录用户意图，实际运行状态是投影（§8.3），不持久化。
- **键存在语义**：`plugins` 对象中存在某个 `<plugin_id>` 键（无论 `enabled` 为 `true` 或 `false`）表示该扩展已安装到此环境；无此键表示该扩展未安装到此环境（不新增 JSON 字段）。停用不删除键，环境级移除删除该键。
- 读取结果分三种：

| 结果 | 处理 |
|---|---|
| 不存在（`ENOENT`） | 该账号未启用任何扩展，尚无实例 UUID。首次启用时创建 |
| 可读且 `version == 1`、内容合法 | 正常使用 |
| 未知 `version`、解析失败、权限或类型不符、其他 I/O 错误 | 该账号扩展全部视为停用并显示「扩展设置无法读取」；保留原件与该账号全部令牌文件，不改写，孤儿清扫跳过该账号 |

第三种再细分两类，删号时分别说明，都**不得**按「不存在」处理：

- **没有读取权限**：账号目录或文件打不开、读取出错，或属主、权限不是本人 `0600`。只说明如何恢复权限，不提供修复。
- **内容损坏**：本人 `0600` 普通文件但内容不合法；符号链接、硬链接、非普通文件或超限同样归此类，但读不到可核对的内容。
- **归属核对**（仅内容损坏且读到内容时）：在账号锁内，该 ID 无未完成的账号事务与旧版残留，`secrets/plugins/<id>/` 下每份令牌都可解析，且其实例 UUID 要么等于损坏文件中仍可读出的 `account_instance_uuid`，要么属于同名账号未结删除记录的 `plugin_instance`；读不出 UUID 时只允许令牌全部属于未结删除记录。损坏文件声称的 UUID 若正属于未结删除记录，视为无法核对。
- **修复**：仅在核对通过、且用户确认所见的同一份内容后执行。损坏原件另存为同目录 `plugins.json.damaged-<uuid>`（`0600`），再原子写入 `{"version":1,"account_instance_uuid":<核对出的 UUID，无则新生成>,"plugins":{}}`，即该账号扩展全部停用；不动任何令牌、端口或本机接入。确认后内容有变则拒绝修复。核对不通过时保留原件与全部令牌，提示用备份替换后重试。

### 6.4 安装登记 `library.json`

```json
{"version":1,"plugins":[{"id":"hello-http","version":"0.1.0","name":"Hello HTTP","description":"…",
  "sha256":"…","tree_sha256":"…","entry":"bin/hello-http","source":"official","state":"installed","installed_at":"…"}]}
```

- `source` 取 `official`、`local`；`state` 取 `installed`、`removing`。`id` 唯一，同一 `id` 只能有一项。`name`、`description` 取自已安装制品的清单。
- `removing` 项可带 `pending_accounts: [账号 ID]`（字典序、唯一），记录卸载时 `plugins.json` 无法读取、尚未清理启用项与令牌的账号（§7.4）。`installed` 项不得带该字段。
- 解析失败或未知 `version` 时保留原件，扩展功能整体不可用，不影响账号其他功能。此时无法构造任何「账号 × 扩展」行，界面使用概览级投影（§8.3）。
- 宿主内存持有 `library.json` 的当前目录状态，只在库锁内更新，并在落盘成功后立即生效。运行时准入（打开 listener、计算 `plugin_sync` 期望集合）一律在撤销域内读取这份内存状态，确认库项仍为 `installed`，不使用开机或对账开始时读取的快照。

## 7. 生命周期与事务

### 7.1 加锁顺序

全局扩展库锁（`plugins/.lock`）→ 账号许可（`AccountTxn`，多个账号按账号 ID 字典序）→ 账号撤销域。

- 持有账号许可的路径**不得**再等待扩展库锁。需要两者的操作（启用、卸载、删号）必须先取库锁再取账号许可。
- 只读扩展库的路径（弹窗列表、开机对账）在库锁下读取快照后释放，不跨 `await` 持有。

### 7.2 安装与官方扩展原地升级

- 官方「安装」或 `cch plugin add`：在同一次库锁持有内完成核对、下载、校验、解包、原子发布（§4.3、§4.4），再原子更新 `library.json`。
- 新安装遇到已有同 `id` 的库项时拒绝，含 `removing` 项和本地 `add` 与官方扩展重名的情形。原地升级由扩展管理界面发起，目标必须是当前有效的已验签索引中兼容当前 App 的更高版本，库项须为 `installed`。目标归档摘要须与当前包不同。无论安装途径和运行状态，点「更新…」均须确认一次「更新 <名称>？」，说明已安装此服务的环境都会使用新版。仅 `official` 库项可走常规更新。文件导入的 `local` 库项须在同一次确认中绑定当前库项与更新目标（见下文）。安装途径不能证明原包由谁制作。命令行不提供此操作。

原地升级在同一把扩展库锁内完成：

1. **准备**。手动包先核对确认时的库项（含来源、状态、版本和摘要）与目标版本、摘要。任一变化即停止。核对索引的授权、有效期和版本，按安装流程下载并验证新制品，发布到其摘要目录。库项仍指向旧制品。如果已有宿主接入记录，新制品还须支持宿主 Claude Code 接口（§8.4），否则在撤流前拒绝升级。
   **Magpie 更新前检查**。两种来源的旧包都在停旧实例前按环境 ID 顺序检查所有运行且有该服务设置键的环境，包含已停用的键。不改变开关，不开机，不关闭原转发。检查时使用扩展编辑的环境许可，阻止导出、重置、关机和重启，不暂停正式实例或对账，不影响终端、浏览器、服务页和输入。没有环境安装时直接更新缓存。已装环境全部关机时提示先启动一个。设置、许可或客机能力无法确认，或环境集合、会话发生变化时不换包。其他服务没有空目录启动约定，沿用原流程。

   仅在客机声明 `plugin_trial_v1` 且清扫完毕时，发送 `plugin_trial`（`id`、`op`、`guestd_boot_id`、单个 `item`，格式同同步项，限 `magpie` 且 `enabled:true`，两端拒绝 `console:true`）。用已校验制品、独立低权限用户和空临时目录试启，遮蔽正式数据根，使用独立网络命名空间及原有限额。禁止同用户模式，不接触环境家目录、旧配置和 `.user/magpie`。无管理通道、转发、正式账本或同步代次变化。每次健康检查前后读取试启进程网络空间的 TCP 和 TCP6 表，任何 LISTEN 均拒绝，无法核对也不放行。进程退出或发现监听立即失败。首次健康通过前的未就绪不计失败次数，首次通过后累计三次本地健康失败即失败，连续两次通过且仍存活才算健康。试启检查间隔最长 5 秒。准备和健康检查共用 35 秒，另留 5 秒停净。确认进程启动后，健康检查到期仍未通过则返回 `healthy:false`。准备阶段超时、控制断开或无回包仍视为结果不明。控制断开也须清理。仅在进程组和临时目录清除后回复 `ok:true`、原启动标识、`sha256`、`tree_sha256`、`clean:true` 和布尔 `healthy`。宿主每个环境等待至多 45 秒，取消后不再推进。结果不明或任一未通过时保留原库与服务，尽力清理暂存。此检查不覆盖依赖原数据的运行或换包后晚发失败。
2. **停止旧实例**。按账号 ID 字典序取得账号许可，关闭该扩展的运行和转发准入。对未关机且已启用该扩展、或本次开机可能启动过该扩展的账号取得停止证明。账号忙、扩展设置无法读取、停止失败或取消时，释放许可并按旧库项恢复对账，尽力清理未被旧库引用的新制品。
3. **提交**。先原子写入步骤 5 的前版记录，再原子替换 `library.json` 中的同一条记录，保持 `installed`。保留启用意图、端口、令牌、宿主接入记录及客机扩展数据。释放许可和发布新库视图在同一个主线程执行段内完成，后续对账使用新制品。
4. **处理写入失败**。重读目录。仍是旧目录时维持旧版。若新版已可见，尝试写回旧目录，成功则恢复旧版。确认主库仍是旧版后尽力恢复先前的旁路记录。两次写入之间中断，旧包仍为当前版本，更早的回退记录可能丢失。无法确认提交或回滚结果时保留两个制品，显示「无法读取已安装的扩展」。点「重试」或重新启动时按磁盘记录恢复。
5. **保留直接前版**。不改变 `library.json` v1。在同一库锁内原子写入 `plugins/rollback.json`（0600，`version:1`），`entries` 按服务 ID 各存一条 `replaced_sha256`、`previous`（完整旧库项）、`updated_at`。写失败时按上一步恢复。再次更新只清理更旧的未引用树。启动清扫保护与当前已安装库项摘要匹配、清单和树摘要验证通过的直接前版。确认前版丢失、损坏或记录过期才使记录失效。完整读取后若解码失败或版本不受支持，在库锁内将原文件改名为 `plugins/rollback.json.invalid`，仅保留最近一份，随后按空记录继续启动或更新。权限、I/O 等原因导致读取结果不明，或无法留存原文件时，暂不显示入口，不覆盖原记录，不提交更新，跳过本次孤树清扫。全局移除先写主库移除标记再清除该记录。
6. **用户确认回退**。已开机且启用服务的任一环境出现 `runtimeAvailability == .failed` 时，若前版有效则提示「回退到旧版…」。暂停、端口冲突和单次请求失败不触发回退。确认后持库锁重验记录、摘要、文件权限、清单和宿主接入兼容性，再按步骤 2 停服，先提交恢复后的主库，再清除记录并尽力清理被替换的包。不会自动降级、循环切包或回滚客机数据。

### 7.3 启用、停用与环境级移除

- **启用**：取库锁 → 确认该扩展在 `library.json` 中为 `installed`（`removing` 时返回 `plugin_busy`）→ 取环境许可 → 确认环境允许（§8.3）→ 首次时创建 `plugins.json`（生成实例 UUID）与令牌文件（分配端口）→ 写 `enabled:true` → 释放锁 → 对账（满足 L 时打开 listener 并下发 `plugin_sync`）。库锁覆盖确认到写入的全过程，卸载冻结后不会再有晚到的启用。
- **停用**：环境许可内先撤流 → 若 `plugins.json` 中不存在该 `id` 键（或文件不存在），为空操作（不新建键、不创建或改写原文件字节）；存在该键且为 `enabled:true` 时写 `enabled:false` → 下发 `plugin_sync` 并取得停止证明（§5.1），并自动还原宿主激活（如有）。端口、令牌与客机扩展数据保留。返回值与 VM 过渡态的等待边界见 §8.1。
- **环境级移除**（`PluginManager.remove(_:from:)`，用于「扩展管理…」环境模式移除）：与停用共用同一库锁、环境许可、撤流、停止证明与宿主激活自动还原链路，但改为从该环境 `plugins.json` 中**删除该 `id` 键**（不写入 `enabled:false`；键不存在时同样不改写文件）。若自动还原宿主设置失败，键仍保持已删除，并沿用「扩展已停止，原设置未恢复」提示。保留该环境的令牌、端口、客机扩展数据、其他环境的设置与本机全局扩展缓存包（不触发全局 `removing` 冻结）。

### 7.4 卸载

本节是卸载的唯一规则，[账号事务契约](account-txn.md#扩展清理) 只引用本节。

1. 取库锁，把 `library.json` 中该项改为 `removing`（内存与磁盘同时生效，§6.4），冻结新启用。此后撤销域内计算的期望集合不再包含该项；标记之前已经发出的同步由第 2 步的停止同步在同一撤销域内覆盖。
2. 按账号 ID 字典序逐个取账号许可：撤流 → 关闭该扩展 listener → 取得该项的停止证明（§5.1：VM 运行中则下发不含该项、且 `stop_ids` 含该项的 `plugin_sync`，该账号本生命周期从未启用过它时得到 `absent`；VM 为 `.stopped` 直接成立；VM 为 `.starting`/`.stopping` 时等待其到达 `.running` 或 `.stopped` 后再取，上限 30 秒）。然后按该账号 `plugins.json` 的读取结果（§6.3）分别处理：
   - 不存在：删除该账号该扩展的令牌文件（如有）。
   - 可读：删除令牌文件，从 `plugins.json` 移除该项。
   - 无法读取：**不删除令牌、不改写 `plugins.json`**，保留原件，把账号 ID 加入该项的 `pending_accounts`。该账号的扩展本就全部视为停用，停止证明仍须取得。
3. 全部账号都取得停止证明后删除 `plugins/sha256/<sha256>/`。`pending_accounts` 为空时从 `library.json` 移除该项；非空时保留 `removing` 项，返回部分完成（界面「正在移除」，提示修复扩展设置）。
4. 任一账号未取得停止证明时保留制品与 `removing` 标记，返回失败。
5. **续做**：每次启动恢复（在对账任何账号之前），以及任一 `pending_accounts` 中的账号 `plugins.json` 恢复可读之后，都在库锁下续做第 2、3 步。续做时 `pending_accounts` 中的账号若已不存在则直接移出。续做期间新建的同名账号没有该项启用意图，第 2 步对其为空操作。`removing` 项存在期间同 `id` 的安装与启用都返回 `plugin_busy`。

客机数据目录 `/var/lib/cch-plugins/<id>/` 不在卸载时删除（Phase 1 不跨入客机删除用户数据）。

### 7.5 停机、重置、换节点与备份

- **停机 / 重启 / App 退出**：撤流先于 VM 停止，保留启用意图、端口与令牌，开机后按意图自动对账。
- **重置**：重置清空客机盘，客机扩展数据与本地存储随之清空；宿主启用意图、端口与令牌保留，重置完成并开机后重新对账。
- **换节点**：按既有顺序先撤流（扩展转发随网络代次撤销），新网络代次开放后 F 重新成立。
- **`CCHBK01`** 保持 `format_version = 1`，不包含扩展制品、库状态、启用意图、端口、令牌与客机扩展数据目录。恢复的账号扩展全部停用。离线临时启动的导出/恢复 VM 不附加 `cchplugins`，不运行扩展。
- **在线导出的扩展启动禁令**：禁令是账号的内存标志，由导出的账号独占操作许可（`beginOperation(.exportBackup)`）持有，窗口如下：
  1. 取得导出许可后、做任何传输共享操作之前，在撤销域内设置禁令，并**取消**尚未发出的对账与排队重试；已经发出但尚未应答的同步不撤回，其效果由第 2 步代次更大的空同步覆盖（客机按代次串行处理，空同步同时停止退避重启中的项）。从此刻起宿主不再发出含启用项的同步，客机也不会因宿主请求启动新实例。F 随之不成立（`forward_epoch` 推进，§5.6），撤流；之后新请求得到 `503`。
  2. 确认账号**零实例**。本次开机未附加 `cchplugins` 时可直接放行。已附加设备时，若已确认客机缺少 `plugin_host`，且本次 VM 开机以来从未下发含启用项的同步，也可直接放行。客机能力缺失本身不足以放行，已下发过启用项的 VM 即使 guestd 重启也须取得停止证明。需要停止证明时，下发 `plugins: []` 的 `plugin_sync`（不带 `stop_ids`，不受其 256 项上限约束），在 10 秒内取得 `plugin_sweep_state == "clean"` 且 `results`（此时即完整账本）每一项都是 `stopped` 的响应。`clean` 保证本生命周期之外没有扩展进程，账本覆盖本生命周期进入过启动流程的全部实例。无法确认零实例时中止导出并报告「无法暂停扩展」。此时尚未挂载传输共享，清除禁令、释放许可并按意图重新对账。
  3. 向 `cchshare` 加入 `__cchouse_transfer__`，执行导出。
  4. 禁令持有期间，普通对账、控制通道重连、guestd 重启后的重新对账、排队的重试一律按空期望集合下发，不会启动任何扩展；listener 保持（L 成立时），新请求得到 `503`。
  5. 导出清理（`AccountBackupCoordinator.cleanupResources`）移除传输共享，且对应 `share_fence_commit` 成功之后，才清除禁令，再释放许可并按意图重新对账。
  6. 移除传输共享或提交栅栏失败时，沿用现有退路：清理流程以 `stopForBackup` 停止 VM，禁令保持到 `vmState == .stopped` 后才清除，再释放许可。

  **时序保证**：从第 1 步取得许可并设置禁令起，不会启动新实例；从第 2 步取得零实例证明起，直到第 5 步（或第 6 步 VM 确认停止）完成，该账号保证零实例。传输共享只在零实例区间内挂载。

  禁令只存于内存，VM 生命周期不超过 App 进程，因此 App 退出或崩溃时 VM 一并停止，无需持久化。

### 7.6 删除账号与孤儿清扫

删除严格遵循 [账号事务契约](account-txn.md#扩展清理)：

1. 取库锁与账号许可，撤流并关闭该账号全部扩展 listener，确认停机。
2. 删除准备阶段在 `op.json` 的 `artifacts.plugin_instance` 写入 `plugins.json` 的 `account_instance_uuid`。文件不存在时省略该键；文件无法读取（§6.3 第三种）时拒绝删号并按细分说明：没有读取权限时提示恢复权限；内容损坏且归属核对通过时，经单独确认先修复（§6.3）再按可读文件删号；无法核对时保留原件并提示用备份替换。
3. 将账号目录排他改名到 `.deleting-<op_id>/removed-account`，**即提交**，`plugins.json` 随目录移走。
4. 提交后，在同一账号锁内：确认 `accounts/<id>` 不存在，或存在但其 `plugins.json` 实例 UUID 不同；然后删除 `secrets/plugins/<id>/` 中 `account_instance_uuid` 等于记录值的令牌文件，目录为空时删除。新账号的令牌不受影响。
5. 改名失败或回滚时不删除任何令牌。提交后清理失败维持已删除，按删除记录重试。代理凭据与扩展令牌都清理完毕后才退役删除记录。
6. `artifacts.plugin_instance` 缺失（无扩展的账号，或旧版 App 改写日志时丢弃了该键）时跳过第 4 步，由孤儿清扫处理。

**孤儿清扫**：启动恢复完成后，对每个 `secrets/plugins/<id>/`，在对应账号许可内：

- 账号存在且 `plugins.json` 可读：删除实例 UUID 不等于当前值的令牌文件。
- 账号存在且 `plugins.json` 不存在：删除该目录下全部令牌文件（无法属于当前实例）。
- 账号存在且 `plugins.json` 无法读取：跳过，保留全部文件。
- 账号不存在且没有指向该 ID 的未结删除记录：删除全部令牌文件。
- 令牌文件本身无法解析：保留原件并记录诊断（不含内容），不删除。

此规则同时覆盖旧版 App 删号遗留的令牌。

## 8. 控制协议、CLI 与界面投影

### 8.1 `run/control.sock` 请求

沿用单行 JSON 请求与 `{"ok":true,…}` / `{"ok":false,"error":"…","code":"…"}` 响应。

| `cmd` | 参数 | 成功返回 |
|---|---|---|
| `plugin_list` | 无 | `{plugins:[{id, name, version, source, state:"installed"\|"removing", accounts:[{account, enabled, state, active:bool, ownership?, runtime_availability?}]}]}`，**不含**端口与令牌 |
| `plugin_on` | `plugin`、`account_flag?`、`env_account?` | `{account, plugin, state, host:"127.0.0.1", port, listening:bool}`，不含令牌 |
| `plugin_off` | `plugin`、`account_flag?`、`env_account?` | `{account, plugin, state:"stopped"}` |
| `plugin_use` | `plugin`、`account_flag?`、`env_account?`、`replace_loopback?`（确认替换的本机地址，`*` 表示任意；省略或 `null` 为不替换） | `{account, plugin, waiting_for_vm:bool, replaced_loopback?, stashed_keys:[…], model_action?}`，新接入须在线，`waiting_for_vm` 恒为 false，`replaced_loopback` 为已备份并替换的本机地址，`stashed_keys` 为本次暂存的模型设置键名（§8.4） |
| `plugin_unuse` | 无 | `{kept_keys:[…]}`，列出保留的手动修改键名。解除失效记录时也报告未还原的两项连接设置键名 |
| `plugin_add` | `path`（本机绝对路径，由宿主以 `O_NOFOLLOW` 打开） | `{plugin, version, sha256}` |
| `plugin_rm` | `plugin` | `{plugin, pending_accounts?}` |

单个账号的 `state` 仍按 §8.3 投影。`plugin_list` 另提供两个可选字段，供卡片和 `cch plugin ls` 区分本机配置与当前转发能力。

- `ownership` 取值为 `unconfigured`（本行无接入）、`verified`（两项连接设置及端点均核实）、`partial`（仅一项匹配）、`drifted`（两项均不匹配）、`missing`（设置文件或目录已删除）、`restore_pending`（写入中断或凭据失效）或 `unknown`（无法安全核实）。记录归属不明时，不将任一行推断为已接入或未配置。
- `runtime_availability` 取值为 `stopped`、`starting`、`stopping`、`paused`、`port_in_use`、`failed`、`unavailable` 或 `forwarding`。只有 VM 运行、固定节点获准、当前客机会话及服务就绪、宿主代理实际允许转发时才是 `forwarding`。编辑、撤流和关机期间不能依据保留的上一阶段或仍在监听的端口判定可用。
- 兼容旧 CLI 的 `active` 仅在 `ownership == verified` 且 `runtime_availability == forwarding` 时为真。旧宿主仅返回 `active:true` 时，新 CLI 显示「接入待核对」。旧宿主未返回 `active` 或返回假时沿用原有账号状态，不附加接入说明。

`kept_keys` 与 `stashed_keys` 只校验形状：字符串数组、去重、不超过 512 项，每项为纯 ASCII 且匹配 `^[A-Za-z][A-Za-z0-9_]{0,127}$`，不限定为已知键名。该上限大于宿主激活可报告的键名数量与长度（§8.4）。CLI 收到无 `stashed_keys` 的响应（旧版 App）时不输出暂存行。CLI 与 App 应同版本使用。

`plugin_rm` 全部完成时只返回 `ok:true` 与 `plugin`。部分完成时同样返回 `ok:true`，并附 `pending_accounts`，其值为非空、去重且按字典序排列的账号 ID 字符串数组。该扩展保留 `removing` 状态，待账号设置清理后完成卸载（见 §7.4）。

**账号解析**（宿主在同一请求内原子完成）：

- `account_flag` 为 CLI `-a` 的原值，`env_account` 为 `CCH_ACCOUNT` 的原值。字段缺失与 `null` 等价。CLI 已把空的 `CCH_ACCOUNT` 视为未设置，不发送该字段。
- 优先级：`account_flag` > `env_account` > `state.json` 中的默认账号 > 唯一账号。
- 显式给出的 `account_flag` 或 `env_account` 不存在时返回 `not_found`，**不**回落到下一级。默认账号指向已不存在的账号时视为未设置。
- 没有任何账号时返回 `not_found`。多个账号且无默认账号时返回 `account_ambiguous`，`extra` 为 `{"accounts":["…"]}`（账号 ID 按字典序）。

**`on`/`off` 语义**：

两者都先写入意图，再按写入时 `AccountRuntime.VMState` 处理。所有等待都按单调钟计时，等待中 VM 状态变化时按新状态所在行继续，总时长仍受同一上限约束：

| `VMState` | `plugin_on` | `plugin_off` |
|---|---|---|
| `.stopped` | 立即返回 `state:"waiting_vm"`，不自动开机 | 立即返回 `stopped`（VM 已确认停止即停止证明） |
| `.starting` | 等待投影离开 `starting`，上限 30 秒，返回当时状态 | 等待 VM 到达 `.running` 并取得停止证明，或到达 `.stopped`，上限 30 秒 |
| `.running` | 等待投影离开 `starting`，上限 30 秒，返回当时状态 | 撤流后下发 `plugin_sync` 并等待停止证明，上限 10 秒 |
| `.stopping` | 立即返回 `state:"waiting_vm"` | 等待 VM 到达 `.stopped`，上限 30 秒 |

- `plugin_on` 的 `port` 始终返回稳定端口，`listening` 表示当前是否满足 L。等待超时返回 `timeout`，意图仍已写入。
- `plugin_off` **只在**取得停止证明（§5.1）或 VM 确认为 `.stopped` 后返回 `stopped`。客机报告 `failed(stop_timeout)` 时返回 `busy`；等待超时返回 `timeout`。两种失败下意图都已为停用，后续同步继续重试停止。
- 账号操作许可被其他操作持有（含在线导出）时，两者都返回 `busy`，不写意图。

新增错误码：

| `code` | 含义 |
|---|---|
| `plugin_not_found` | 扩展未安装 |
| `plugin_invalid` | 清单、归档或签名校验失败 |
| `plugin_busy` | 扩展正在安装或卸载，或另一操作持有库锁 |
| `plugin_unsupported` | 账号环境不支持扩展（无 `plugin_host`） |
| `plugin_not_allowed` | 账号网络模式不是独立代理，或处于待绑定 |
| `plugin_test_failed` | `plugin_use` 接入测试失败，如环境未就绪、没有可用模型或回答无效。具体原因见 `error`，超时仍返回 `timeout` |
| `plugin_cancelled` | 扩展操作被取消，例如在 `plugin_use` 测试期间取消接入 |
| `plugin_host_interface_unavailable` | 清单的 HTTP 策略不提供 Claude Code 接口 |
| `plugin_settings_unreadable` | 该账号 `plugins.json` 或 `library.json` 无法读取 |
| `port_in_use` | 稳定端口被占用 |
| `account_ambiguous` | 多账号且未指定、无默认账号 |

既有 `bad_request`、`not_found`、`busy`、`timeout`、`state_write_failed` 保持原语义。

### 8.2 CLI

```text
cch plugin ls                                    列出已安装扩展与各账号状态（不输出令牌）
cch plugin on <扩展> [-a <账号>]                  在账号启用扩展，输出 127.0.0.1:<端口>
cch plugin off <扩展> [-a <账号>]                 停用
cch plugin use <扩展> [-a <账号>] [--force]       测试并接入宿主 Claude Code，会发一条可能计费的短消息
cch plugin unuse                                 还原宿主 Claude Code 设置，支持 App 退出后执行
cch plugin add <本地包>                           本地开发安装（.tar.gz），不冒充官方
cch plugin rm <扩展>                              全局卸载
```

- 别名 `cch p`。CLI 不访问签名索引，也没有 `--remote` 选项。
- **与 `Command.parse` 的兼容**：仅当 `plugin` 或 `p` 后紧跟 `ls`、`on`、`off`、`use`、`unuse`、`add`、`rm` 之一时才走扩展子命令。单独的 `cch plugin`、`cch p` 显示扩展帮助。`cch p help`、`cch p --help`、`cch p -h` 同样显示帮助，退出码 `0`。后接其他词或选项（含 `cch p -- …`）报参数错误，退出码 `2`。这两个词不会进入同名账号，名为 `plugin` 或 `p` 的账号用 `cch attach plugin`、`cch attach p -- …` 进入。`cch claude`、`cch-claude` 不变。
- `-a` 只能出现在 `on`、`off`、`use` 的扩展参数之后，须带值。
- `--force` 仅用于 `use`，确认替换用户配置的本机地址（§8.4）。
- **退出码**：成功 `0`；参数错误 `2`（未知动词后的多余参数、缺少扩展名、`-a` 缺值或账号 ID 语法非法、`CCH_ACCOUNT` 语法非法、`add` 路径为空）；宿主返回 `account_ambiguous` 也为 `2`，并列出账号清单；其余宿主错误与连接失败为 `1`。
- 手动配置时从 App 界面复制令牌。CLI 输出和控制协议只传递状态或键名。

### 8.3 状态投影

**概览级投影（先于逐行投影）**：`library.json` 无法读取（§6.4）时不构造任何「账号 × 扩展」行。账号卡只显示一行「扩展库无法读取」（红色），不显示开关；「扩展管理…」弹窗显示同一提示，不显示列表与安装入口；`plugin_list`、`plugin_on`、`plugin_off`、`plugin_use`、`plugin_add`、`plugin_rm` 均返回 `plugin_settings_unreadable`。没有可构造的行时，任何账号都不打开扩展 listener，也不下发启用项。

**概览行可见性（先于逐行投影）**：在 `library.json` 可读的前提下，概览「扩展」卡片仅展示当前环境 `plugins.json` 中**存在该扩展键**的库项（`enabled:true` 或 `enabled:false` 均展示；无此键不出行，`removing` 状态也按键存在判定）。当当前环境 `plugins.json` 无法读取且全局库非空时，故障绝不隐藏，仍为每个库项展示第 2 行「扩展设置无法读取」。

账号 × 扩展的显示状态由下列输入共同决定，**不将网络暂停伪装为用户关闭**：`library.json` 项状态、`plugins.json` 可读性与意图、`config.network`、扩展启动禁令（在线导出）、账号操作门控、`vmState`、本次开机 `pluginDeviceAttached` 及其原因、`guestd` Ready、`plugin_host`、网关 armed 与暂停状态、端口绑定结果、`forward_ready`、实例状态。按序取第一个成立的行，最后一行兜底，保证每种组合都有输出。「当前意图」指 `plugins.json` 中该项的 `enabled` 值：

| # | 条件 | `state` | 概览文案 | 「启动」开关 |
|---|---|---|---|---|
| 1 | 库项为 `removing` | `removing` | 正在移除… | 当前意图、禁用 |
| 2 | 该账号 `plugins.json` 无法读取 | `settings_unreadable` | 扩展设置无法读取 | 关、禁用 |
| 3 | 网络为 `offline` 或待绑定代理 | `not_allowed` | 绑定代理后可用 | 关、禁用 |
| 4 | 网络为 `host_direct` | `not_allowed` | 本机网络不可用 | 关、禁用 |
| 5 | 账号持有扩展启动禁令（在线导出，含其独占操作许可的整个窗口） | `paused` | 正在导出备份 | 当前意图、禁用 |
| 6 | 其他账号操作进行中或正在关机 | 沿用上一状态 | 沿用账号操作门控原因 | 当前意图、禁用 |
| 7 | 意图为停用 | `stopped` | 未启动 | 关 |
| 8 | VM 已关机 | `waiting_vm` | 开机后启动 | 开 |
| 9 | VM 开机中 | `starting` | 正在启动… | 开 |
| 10 | VM 运行中，本次开机以 `offline` 启动后热绑定（无设备） | `restart_required` | 重启后可用 | 开 |
| 11 | VM 运行中，宿主扩展存储校验失败（无设备） | `store_unavailable` | 扩展存储异常 | 开 |
| 12 | `guestd` 未 Ready，或尚无已受理的 `plugin_sync` | `starting` | 正在启动… | 开 |
| 13 | 无 `plugin_host` | `unsupported` | 此账号环境暂不支持 | 开、禁用 |
| 14 | 网关暂停 | `paused` | 已暂停联网 | 开 |
| 15 | 网关尚未 armed | `starting` | 正在连接… | 开 |
| 16 | 端口被占用 | `port_in_use` | 端口被占用 | 开 |
| 17 | 实例 `failed`（含 `artifact_mismatch` 等项级码） | `failed` | 启动失败 | 开 |
| 18 | `forward_ready == false` | `unavailable` | 暂不可用 | 开 |
| 19 | 实例 `running` 且 L、F 均成立 | `running` | 运行中 | 开 |
| 20 | 其他（含实例 `starting`、尚未收到当前代次结果） | `starting` | 正在启动… | 开 |

概览首行显示图标、名称、上表状态与运行开关（无障碍名称「启动 <名称>」）。第 19 行通过「更多操作」复制回环地址与令牌。令牌经私有剪贴板标记复制，60 秒后清除。支持宿主接入的已安装扩展根据 manifest 显示「测试并接入本机 Claude Code」并提示短消息可能计费。运行开关关闭时不提供新接入，关机时提示先打开环境。已接入时保持勾选，VM 关机或暂时无法读取 manifest 时仍可取消勾选并按 §8.4 还原。主开关开启且可接入时，其他账号的激活显示为「当前：<账号>」。

测试期间显示「正在测试」并可取消。已经配置的服务显示「接入本机 Claude Code」，可随时取消勾选。只有配置核实且当前允许转发时显示「已接入」，否则显示「暂不可用」。需要核对或恢复时显示「需要处理」并保留恢复入口。

### 8.4 宿主 Claude Code 激活

- `cch plugin use <id> [-a <account>] [--force]` 和界面共用判定。沿用 `on` 的账号解析和服务启用意图，仅允许已开机、独立网络已连通的环境新接入。不以环境内 Claude Code 登录为前提。等待就绪不持有编辑许可或文件锁，最多 30 秒。失败保留运行意图，既有接入不因关机或断网自动解除。
- 明确操作后，先核对宿主设置和替换确认，再经同一回环端口、Bearer、转发准入和客机路由请求 `GET /v1/models`（5 秒）。要求清单允许该路径和 `application/json`，并支持 `POST /v1/messages`、`text/event-stream` 和 `anthropic-version`。仅匹配 `data[].id` 中的 Claude 型号，可含服务商前缀。列表缺失、空或无匹配即停止。
- 保留顶层 `model` 原值，用它对应的精确 ID 验证，不去掉服务商前缀，不做家族、版本或日期近似匹配。接入期间手动新增、替换的 `env.ANTHROPIC_MODEL` 也必须匹配，二者有冲突或无法确认时拒绝切换。模型名称只在本机匹配，仅向服务发送目录中已有的 ID。按 Claude Code 2.1.358 回环实测，`opus`、`sonnet`、`haiku`、`fable` 分别对应 `claude-opus-5-6`、`claude-sonnet-5-6`、`claude-haiku-5-5`、`claude-fable-5-2`。匹配时去除末尾 `[1m]`。未指定时实测默认是 `claude-opus-5-6`。其他版本的别名和默认值可能不同。未核实的 `opusplan`、`default` 等别名不做推测。
- 没有选择时，测试目录中的默认 ID。仅首次接入或当前顶层值仍匹配应用初始值，且目录缺少默认 ID 时，按 Sonnet、Haiku、Opus、Fable 顺序选可用的初始模型，同族优先较高数字版本。通过后写顶层 `model` 供用户直接改选。原初始值不再需要时移除。已有接入但选择缺失时不补写，若默认 ID 不可用则拒绝切换。
- 再核验后仅 POST 一次，携带一个无参、无副作用的 `connection_check` 工具定义，流式发送「只回复 OK」，允许前置思考块，思考本身不算回答，含思考最多 1024 token、15 秒，不重试、不带项目或对话。总预算 50 秒。要求 200、完整 HTTP 分帧、SSE 消息正常起止且无错误，收到非空文本或完整的 `connection_check` 调用（停止原因为 `tool_use`）。不会执行工具或回传结果。因长度停止时仅接受已答完整 OK。不将测试模型写到 `env.ANTHROPIC_MODEL`。其他模型、外部覆盖设置和工具执行不在验证范围内。
- 同一目标并发请求拒绝，其他目标取代旧操作。提交时重取库锁，在状态锁与设置目录锁内比对设置、记录与操作标识，在原子替换前再核对环境身份、启动、网络、转发实例、服务意图、凭据、操作和取消状态。测试过程不落接入记录。状态锁文件中的随机操作标识用于识别跨进程断开，包括无接入记录时的断开。
- 配置目标为宿主的 `~/.claude/settings.json`。此版本按 home 定位，忽略 `CLAUDE_CONFIG_DIR`。拒绝符号链接、非普通文件、非当前 UID 所有的文件、大于 1 MiB 的文件，以及包含注释、尾逗号、同一对象内仅按 Unicode 规范等价区分的重复键名或其他格式错误的 JSON。发生文件安全错误时，CLI 提示手动配置的回环地址和从 App 复制令牌的位置。
- 命令设置 `env.ANTHROPIC_BASE_URL`（`http://127.0.0.1:<port>`）和 `env.ANTHROPIC_AUTH_TOKEN`，并暂时移除 `env.ANTHROPIC_API_KEY`。发现顶层 `apiKeyHelper` 或为真的 `env.CLAUDE_CODE_USE_BEDROCK` / `env.CLAUDE_CODE_USE_VERTEX` 时，提示对应配置与扩展冲突，并附手动配置的回环地址。
- 已有接入记录时，当前地址、令牌须同时匹配已应用的指纹，记录也须匹配对应账号实例与当前扩展凭据。已移除的 API Key 若被重新加入，接入或切换时保留该值并报错。文件缺失、接入中断、两项连接均被改动或托管模型冲突时拒绝接入，须先核对或断开。仅一项仍匹配或设置无法安全读取时，保留文件及记录并报错。`--force` 也遵循这些校验。再次接入同一端点为幂等操作。切换到经核验的新端点时沿用原快照，新出现且尚未暂存的受管设置补入暂存，已有暂存的路由设置若被重新写入则拒绝切换，用户选择的两个模型键按上面的规则处理。
- 首次接入时，`env.ANTHROPIC_AUTH_TOKEN` 以 `cchp_` 开头表示其他数据根的接入，须先在原数据根执行 `cch plugin unuse`。若设置的是其他本机地址（`127.0.0.1`、`[::1]` 或 `localhost`），默认拒绝并只展示清洗后的 `scheme://host[:port]`。App 的「测试并接入」确认指定地址，CLI 的 `--force` 接受任一本机地址。确认的地址发生变化时，宿主按最新设置重新判断。确认后以当前设置建立原值快照。设置改写保留无关 JSON 键值，输出带缩进、按键名排序且以换行结尾的 JSON，并去除组和其他用户的权限。新文件为 `0600`。
- 命令同时暂存并移除原服务的路由设置，不区分原地址是否为本机地址。首次接入暂存旧服务的 `ANTHROPIC_MODEL`，顶层 `model` 单独校验和保留。这些设置为原端点指定模型、`/model` 选单或路由，留在设置中会让新会话请求扩展不支持的模型。受管键为：
  - `env` 固定键 `ANTHROPIC_MODEL`、`ANTHROPIC_DEFAULT_MODEL`、`ANTHROPIC_SMALL_FAST_MODEL`、`CLAUDE_CODE_SUBAGENT_MODEL`、`CLAUDE_CODE_AUTO_MODE_MODEL`、`CLAUDE_CODE_MAX_CONTEXT_TOKENS`；
  - `env` 键名族 `ANTHROPIC_DEFAULT_<档位>_MODEL`（档位为大写字母或数字，覆盖以后新增的档位）与 `ANTHROPIC_CUSTOM_MODEL_OPTION`，各自连同 `_NAME`、`_DESCRIPTION`、`_SUPPORTED_CAPABILITIES` 后缀；
  - 顶层 `modelPicker`、`modelOverrides`、`fallbackModel`、`advisorModel`。

  键名按字节比较，须为纯 ASCII 且不超过 128 字节；含非 ASCII 字符（如与 `K` 规范等价的 U+212A）或更长的键名不受管理，原样保留。一次激活连同沿用的暂存最多 256 项，超出时按不安全文件拒绝，不改写任何文件。

  不管理 `modelSettings`、`availableModels`、`deniedModels` 等策略与展示设置，以及 `CLAUDE_CODE_MAX_OUTPUT_TOKENS` 等不指定模型的变量，均原样保留。项目级 `.claude/settings.json`、`settings.local.json`、托管设置与 shell 导出不在范围内。成功时 App 提示已接入或已切换，CLI 输出列出全部暂存键名（不含值）。可选的 `model_action` 表示保留用户选择（`preserved`）或设置初始值（`initialized`）。
- 若 CLI 环境已设置上述任一 `ANTHROPIC_*` 键或受管模型变量，成功时只提示键名；shell 导出的模型变量会绕过已暂存的设置。官方说明中，普通 Claude Code 会话的 `env` 可覆盖同名 shell 导出，Claude Desktop 或自托管运行器的启动变量可优先。由于 `use` 删除了设置中的 `ANTHROPIC_API_KEY`，shell 导出的该键仍可能产生认证冲突。[Claude Code 设置参考](https://code.claude.com/docs/en/settings-reference#env)
- `$CCHOUSE_HOME/secrets/host-activation/state.json` 是数据根内的激活记录，由独立 `flock` 保护，在 `0700` 目录内按 `0600` 原子发布。版本 1 保存 `version`、`account`、`account_instance_uuid`、`plugin_id`、`token_version`、`settings_path`（绝对路径）、`previous` 和 `applied`。`previous` 逐键记录 `present`，存在时携带原值，可能含用户原有凭据。`applied` 只保存 `sha256:` 指纹，API Key 被主动移除时记录缺失指纹。首次激活记录原值，切换扩展或账号时沿用该快照。旧版有暂存时写版本 2：在版本 1 全部字段之外增加 `stash: {env:{…}, settings:{…}}`，只列激活前存在的受管设置及其原样 JSON 值（可能是对象、数组或 `null`）；临时状态含切换前记录时同时写 `pending.fallback_stash`。暂存键的已应用值恒为缺失，不另存指纹。无暂存时继续写版本 1，结构与旧版一致。读取时版本 1 不得含 `stash` 或 `fallback_stash`，版本 2 须含合法 `stash`，且 `fallback_stash` 与 `pending.fallback` 同时存在或同时缺失；`pending.fallback` 存在时须为对象，否则视为无法读取。版本 3 是旧版强制指定模型时的记录，`model_digest` 只表示旧版写入的 `env.ANTHROPIC_MODEL` 指纹。仍兼读原有 1、2、3 版记录及其暂存和回退状态。
- 版本 4 沿用版本 2 结构，`initial_model_digest` 专指应用写入的顶层 `model` 指纹。若观察到用户替换了历史暂存的模型键或删除了旧强制值，用 `preserve_absence` 记录不再补回的键名（仅 `model`、`ANTHROPIC_MODEL`）。新目标或回退目标需要这两项中的任一项时写版本 4，旧读取器拒绝操作，降级前须先断开。其他新记录按暂存情况写 1 或 2。断开时只移除仍匹配应用初始值的模型，保留手动修改及明确删除，历史暂存的原值沿用逐键还原规则。
- 启动时在原锁内先核对未决替换，确认仍归属当前接入、扩展已安装、账号与凭据匹配后才迁移旧版强制值。仅指纹仍相同才清除该环境键，设置与恢复记录按下述流程一起发布。值已改或已删时只更新恢复记录。迁移不请求模型。强制值仍匹配、顶层 `model` 缺失且没有明确删除保护时，将原本生效的强制值移到顶层 `model`，按版本 4 记录初始值指纹。已有选择不改，不把旧服务的暂存值放入当前连接。历史暂存导致的缺失无法与其间先改后删区分，保留原快照供断开还原。相同值的重新写入也无法与未改动区分。
- 所有数据根在同一个 `~/.claude/` 目录锁下串行激活或还原。设置改写使用同目录临时文件与 `fsync`。替换前重读文件并检查 inode、大小和 SHA-256，检测到修改时拒绝本次改写。原子替换后同步父目录。激活记录先保存用于恢复的临时状态（含切换前的完整记录及其 `previous`，以及改写前设置中地址与令牌的 SHA-256 指纹，用于判断替换是否已生效），后提交目标，以便处理两个文件写入之间的进程中断。临时状态还记录设置目录内暂存文件的名称 `staged_name`（纯 ASCII，恰为 `.host-activation-<UUID>.tmp`，否则视为无法读取），写入临时状态前先同步设置目录。核对时该文件仍在且 inode 与记录一致，说明替换未执行，回退到切换前的记录；文件已不在说明替换已执行，提交目标。查询该名称遇到文件缺失以外的错误时报 `io`，该名称被 inode 不同的文件或符号链接占据时报 `invalid_state`，两者都不改动临时状态与该目录项，留待重试。回退提交之后、再次确认 inode 一致才删除残留的暂存文件；`use` 改写失败时同样先还原激活记录再删除暂存文件。旧版临时状态没有 `staged_name`，仍按 inode 与地址、令牌指纹判断。`use` 只在内存中核对遗留的临时状态；设置在核验期间发生变化时，保留设置文件和激活记录。只有写操作及恢复流程可提交核对结果。
- 卡片与 `plugin_list` 对宿主接入只读核验。以非阻塞方式取得已有锁，只在内存中判断临时状态，不创建目录、文件或锁，不改写记录，不删除暂存文件。记录存在而锁缺失、锁忙、文件身份或内容在复读时改变均视为待核对。卡片监测设置文件与父目录的原地修改、替换、删除和重建，合并短时间内的事件，在后台复读并丢弃过期结果。显示卡片、激活 App、切换账号及接入写操作后刷新。所有写入仍须在写锁下独立复核。
- `cch plugin unuse` 无需指定账号或扩展，控制 socket 不存在或拒绝连接时由 CLI 在同一把锁下直接还原。文件或其目录已删除时，清除失效记录，保留文件缺失状态。文件可安全读写且地址和令牌均已离开旧接入时，保留两项当前的值或缺失状态，并报告其键名。两项均匹配时还原原地址和令牌。两种还原路径均将仍缺失的原 API Key 和暂存模型设置写回（明确删除的键除外），保留现有值，并报告已存在的 API Key 与不同于暂存值的模型设置键名。仅一项连接设置仍匹配、设置不可安全读取、核验期间文件变化或写回将超过 1 MiB 时，拒绝改写并保留记录。还原成功后移除激活记录。
- 复选框勾选态要求激活所指的扩展仍已安装并启用，当前连接地址和令牌两项均匹配，且账号、实例 UUID、扩展 ID、令牌版本及凭据指纹均可核实。停用扩展、移除扩展、删除账号，以及 App 启动时发现凭据失效或被清扫，均执行同一还原流程。停用时，若两项连接设置仍属于旧接入，还会核对记录与账号实例和凭据。启动清理也会解除完全失效的记录，即使账号凭据仍有效。扩展照常撤流及停止。停用若未能还原宿主设置，即使已取得停止证明也返回 `state_write_failed`，保留记录待用户核对后运行 `unuse` 重试。关机、App 退出、VM 停止及保留实例 UUID 的账号重置均保留激活。

## 9. 硬不变量

| 编号 | 内容 |
|---|---|
| **INV-GUEST** | 扩展经 `CLONE_INTO_CGROUP` 原子入组，以独立启动器、§3.1 的运行身份、清空的能力集、`no_new_privs`、委派 cgroup 限额与`0700` 数据目录 运行；在启动时建立的私有挂载命名空间中按 §3.5 遮蔽路径，只有获准的 Magpie 可见环境用户家目录和只读 Claude 程序；只执行客机本地按树摘要核验的副本；模型端点为实例专属 `0700` 目录中的 `AF_UNIX` socket，每次拨号以 `SO_PEERCRED`（UID/GID）与 `SO_PEERPIDFD`（存活且位于当前叶子）由内核证明归属，拨号前登记在途、完成后在串行域复核转正，撤销发出关闭回执；`1028` 绑定 `VMADDR_CID_HOST` 与 `(guestd_boot_id, sync_generation, plugin_id, instance_id)`，故障隔离不拖停控制通道；扩展清扫限时，以 `plugin_sweep_state` 报告 `sweeping`/`clean`/`residual`/`unknown`，残留只关闭 `plugin_host`；停止账本使停止证明可重复取得；无 `plugin_host` 拒启 |
| **INV-LISTEN** | 代理仅绑 `127.0.0.1`（全局唯一真实 `bind`）；逐请求严格校验 framing、唯一 `Host`、`Connection`、方法/路径与单一 `Bearer` 令牌（常量时间），拒绝 `Origin`/`Sec-*`/升级；转发前重建请求头并剥离凭据头；响应侧按 `Connection` 动态剥离逐跳字段、丢弃 trailer、剥离 `Set-Cookie` 与 `Location`，`3xx`/`101`/升级替换为 `502`，`204` 先于 `HEAD` 判定并拒绝任何 `Content-Length`/`Transfer-Encoding`，`HEAD` 响应与代理自产的 `HEAD` 错误均无正文且不分块，中途失败直接断开，错误不反射敏感信息 |
| **INV-GATE** | 区分可监听与可转发；准入票据与所有 fd、握手、keep-alive、SSE 和待写缓冲在同一撤销域登记；任一失效事件（含 `forward_ready` 变假与实例更换）入域后 `≤ 1s` 关闭全部登记 fd（含空闲 keep-alive 与静默 SSE，不写 `503`）；L 成立而 F 为假期间的新连接得到 `503`；另一账号并发 SSE 不断流；`host_direct`/`offline`/待绑定/离线备份启动永不启扩展；在线导出由独占许可持有扩展启动禁令：取得许可起不启动新实例，取得 `clean` 下的零实例证明后直至清理完成保证零实例，失败退回停机；停止证明只认 `plugin_sweep_state == "clean"` 下的逐项 `stopped`/`absent` 或 VM 已停 |
| **INV-ARTIFACT** | 官方索引须经内置 Ed25519 公钥离线验签，并在库锁内原子比较提交单调 `serial`；归档在同一 fd 上校验 `sha256` 后安全解包（逐组件含隐式父目录的 APFS 别名防护、独占创建、落盘名称复核）并原子发布；树摘要按逐字节冻结定义与共同向量计算，客机冷复制前确认源自已核验 `noexec` 挂载、复制后独立重算，不符拒启；安装在同一次库锁内完成核对至发布，发布前复核时效；`cchplugins` 只读 `noexec` 挂载；零安装脚本 |
| **INV-SECRET** | 令牌按 `secrets/plugins/<account>/<plugin>.json`（`0600`）分层存储并绑定实例 UUID；停用、停机与重置保留端口和令牌；复制走私有剪贴板标记；宿主使用仅按 §8.4 写入 Claude Code 设置，`secrets/host-activation/state.json` 在 `0700` 目录内以 `0600` 保存用于还原的原值（可能含原凭据与模型设置）和已应用值的指纹；凭据与激活记录不进 `config.json`、日志、`argv`、诊断包、vsock 与 `.cchbackup` |
| **INV-LIFECYCLE** | 删号、卸载、启用、停用与重置按事务提交点有序执行撤流、清理与回滚；加锁顺序固定；运行准入在撤销域内读取库项当前状态；卸载遇无法读取的设置保留原件与令牌并以 `pending_accounts` 续做；`on`/`off` 按 VM 状态有界等待，`off` 只凭停止证明成功 |
| **INV-OSS** | 开源仓文档、示例与夹具只用 `hello-http`，零第三方私有名称、私有仓库名与本机绝对路径，`scripts/privacy-audit.sh` 零发现 |

## 10. 验证矩阵（L0–L3）

| 层级 | 含义 |
|---|---|
| L0 | 单元与属性测试（`cargo test`、`swift test`），CI 必跑 |
| L1 | 宿主集成：真实文件系统（含区分大小写的 APFS 卷）、本地签名夹具、本地 HTTP 回环，CI 必跑 |
| L2 | 真机：Apple Silicon、官方底包、隔离 `CCHOUSE_HOME`，含现行镜像与旧盘 |
| L3 | 端到端人工核验与渲染截图（`ux-live-audit.sh`） |

| 不变量 | L0 | L1 | L2 | L3 | PR |
|---|---|---|---|---|---|
| INV-GUEST | 清单封闭字段与禁止字段拒装（含监听地址与端口）；用户核验拒绝既有 `sudo` 成员；`plugin_sync` 拒未知字段与旧代次；ACK 丢失后以新代次重发同一列表仍逐项得到 `stopped`（停止账本）；新 guestd 首次 `ping` 为 `sweeping` 时空同步与空账本都不构成停止证明，`sweeping`/`residual`/`unknown`/缺省字段均判无证明；`stop_ids` 中从未启动的项在 `clean` 下得 `absent`，重复查询仍为 `absent` 且不入账，与启用项重叠即 `protocol_error`；在线导出以 `plugins: []` 与完整账本证明零实例，不依赖 `stop_ids`；未变启用项跨代次保留 `instance_id`，响应先于同代次事件；拨号在途登记、转正前撤销则关闭两端、关闭回执晚于连接表清空；`1028` 非宿主 CID、坏握手（重复键、类型、超长、超时）、旧实例与旧 `instance_id` 拒绝；预鉴权限额；注入 `1028` 错误后 `1024/1025/1026` 存活；启动器步骤顺序与 fd 保留集；`SO_PEERCRED` 的 UID/GID 不符、`SO_PEERPIDFD` 获取失败或所指进程已退出（含 PID 已被叶子内另一进程复用）、叶子不符、端点目录被替换都拒绝转正 | — | 现行镜像与旧盘：cgroup 布局迁移后会话回收照旧；注入无法回收的旧扩展叶子时 `ping` 与控制通道照常可用，首次 `ping` 为 `sweeping`、3 秒后为 `residual` 且不报告 `plugin_host`；`plugin_host` 探针（控制器回读、`CLONE_INTO_CGROUP`、能力与 `NoNewPrivs` 读回、脱离后代回收、无挂载泄漏、3 秒时限）；以专属 UID 访问全部遮蔽路径得 `EACCES`，且在共享栅栏/同路径对账期间复测；**隔离探针**在挂载替代传输共享目录时以专属 UID 访问得 `EACCES`；扩展持有任意 TCP `LISTEN` 即 `endpoint_unverified`；扩展对自身监听 socket `shutdown`、重新 `listen` 或在端点目录换绑后，连接仍只被证明属于当前实例，其他普通 UID 无法进入 `0700` 的实例端点目录（父目录 `0711` 可穿越、只禁止列举）；**冷复制**时宿主制品被替换返回 `artifact_mismatch` 并拒启，**命中本次已核验副本**时替换宿主制品不影响执行内容，guestd 重启后本地副本按自身内容重算；`guestd` 重启回收 | — | PR-1 |
| INV-LISTEN | RFC 9110/9112 负例（双 framing、多 `Host`、obs-fold、裸 CR、HTTP/1.0、绝对 URI、非法百分号编码、`Connection` 其他 token、请求 trailer）；keep-alive 逐请求鉴权；常量时间比较；请求头白名单与保留头集合；响应 `Connection` 列名剥离、trailer 丢弃、`Set-Cookie`/`Location` 剥离后其余照常转发、3xx/101/非白名单类型替换为 `502`；`204`（含对 `HEAD` 的 `204`）带任何 `Content-Length` 或 `Transfer-Encoding` 仅凭头部即替换为 `502`，合法 `204` 头部后的多余字节不读取、不等待即交付；对 `HEAD` 的其他响应保留合法 `Content-Length`、不发正文与 `Transfer-Encoding`；代理自产错误对 `HEAD` 无正文但保留该状态的必带头：缺少或无效令牌的 `HEAD` 得到 `401` 与 `WWW-Authenticate: Bearer`，且零正文字节；以关闭定界的响应改为 chunked；响应中途 EOF、超限与长度不符断开连接；错误正文固定且不含输入 | 本地回环端到端：`hello-http` 替身 + SSE 逐事件；仅 `127.0.0.1` 可连 | 真机 `lsof` 核验无 `*:` 监听 | 外部客户端复制地址与令牌实测 | PR-3 |
| INV-GATE | 可监听与可转发逐项置假（含 `pluginDeviceAttached`、启动禁令）；**判据一**：F 变假时既有空闲 keep-alive 被关闭且未收到任何字节；**判据二**：listener 保留而 F 为假时新连接得到 `503`；`forward_ready` 变假、实例更换、`guestd_boot_id` 变化各自关闭空闲 keep-alive 与静默 SSE；票据在每个异步完成点复核；撤流时全部入册 fd 关闭、待写缓冲丢弃；启动禁令下重连、guestd 重启与排队重试的期望集合均为空；`host_direct` 切换先取停止证明 | 替身网关事件驱动撤流计时 | 双账号并发 SSE：暂停、换节点、Xray 退出、失联各自 `≤ 1s`（单调钟至最后一个 fd 关闭）且另一账号不断流；暂停期 `503`；`forward_ready` 变假后静默 SSE `≤ 1s` 关闭；`host_direct`、`offline`、离线备份启动不监听；**真实在线导出**从取得零实例证明起至传输共享移除并提交栅栏，客机无扩展实例（撤流到取得证明之间允许实例仍在停止）；许可前已排队的重试被取消、已发同步被空同步覆盖；期间重启 guestd 也不启动扩展，结束后恢复；注入移除失败时退回停机 | 暂停 / 换节点 / 关机撤流端到端 | PR-3 |
| INV-ARTIFACT | 篡改签名、非规范 base64url、未知 `key_id`、过期、`serial` 回滚、同 `serial` 异摘要、损坏高水位；列表后高水位推进或过期时拒装；摘要/长度不符；链接、设备、`..`、绝对路径、非白名单 pax 键、特权 mode、非 NFC、完整路径与隐式父目录的大小写/Unicode 别名、文件/目录冲突全拒装；树摘要按 §4.4 共同向量逐字节复现（含隐式目录、空目录、嵌套 `entry`）；安装持锁期间索引提交阻塞、发布前过期即中止 | 本地签名夹具拉取、校验、解包、原子发布；默认与区分大小写 APFS 卷落盘复核；中断续传；同名目录已存在时复核 | `cchplugins` 挂载选项核验；未装扩展时空共享根 | 官网索引上线后真实 HTTPS 安装 | PR-2、PR-1 |
| INV-SECRET | 令牌文件 `0600`/目录 `0700`；停用与重置保留端口和令牌；`ls`、诊断包、日志、`argv` 零令牌；剪贴板私有标记与 60 秒清理；`.cchbackup` 不含令牌 | 真实文件系统权限回放；`privacy-audit` 扫隔离输出 | — | 复制令牌不同步进客机 | PR-3、PR-5 |
| INV-LIFECYCLE | 删号提交前后崩溃回放、`plugin_instance` 缺失与旧版日志兼容、实例 UUID 不匹配不删、同名重建；`plugins.json` 损坏时保留原件与令牌；卸载冻结、晚到启用被拒、中断续做；卸载遇无法读取的设置进入 `pending_accounts`、修复后续做；运行中账号从未启用过目标扩展时经 `stop_ids` 得到 `absent` 完成卸载，不卡在 `removing`；对账快照读取后卸载标记生效则不再下发该项；`on`/`off` 在 `.starting`/`.stopping`/`.stopped`/`.running` 各自的返回与超时；加锁顺序无死锁；孤儿清扫各分支 | `AccountCrashTests` 扩展 `SIGKILL` 断点 | 停机/重启保留端口与令牌；重置后重新对账 | 卸载与删号端到端 | PR-3 |
| INV-OSS | — | `scripts/privacy-audit.sh` 零发现 | — | — | 每个 PR |

CLI（PR-4）另须 L0：`plugin`/`p` 与同名账号的区分（单独运行显示帮助，`cch p -- …` 报错，`cch attach p` 进入账号）、`account_flag`/`env_account` 原值透传与宿主解析各分支、退出码、`ls` 零令牌、`cch claude`/`cch-claude` 零回归。界面（PR-5）按 [UX 规格](../ux/README.md#11-扩展phase-1) 刷新 L2 矩阵并补齐离屏渲染校验，不提交渲染 PNG。§8.3 全部 20 行与「扩展库无法读取」概览级投影由 L2 文本矩阵（`UXMatrixTests`）逐行覆盖；离屏渲染（`UXSnapshotTests`）覆盖其中的代表性状态与失败态，清单见 [UX 规格 §11.4](../ux/README.md#114-l2--l3-覆盖)。

## 11. PR 拆分与交接

`PR-0（本文）→ (PR-1 ∥ PR-2) → PR-3 → (PR-4 ∥ PR-5) → PR-6 → 集中验收`，始终 ≤ 3 条无冲突并行线。

| PR | 分支 | 档位 | 文件边界 |
|---|---|---|---|
| PR-0 | `docs/plugin-contracts` | T1（含 T3 边界，须跨模型复审 + 作者批准冻结项） | `docs/contracts/*`、`docs/ux/README.md` |
| PR-1 | `feat/guestd-plugin-host` | T3 | `rust/cch-guestd/` |
| PR-2 | `feat/plugin-artifact-store` | T3 | 宿主制品库、验签、解包、树摘要、`VMFactory` `cchplugins` |
| PR-3 | `feat/plugin-loopback-proxy` | T3 | `CCHCore` 协议、`GuestProtocol`、`AccountRuntime`、`NetGate`、代理、`secrets/plugins/`、事务、`ControlServer` |
| PR-4 | `feat/cli-plugin-commands` | T2 | `cli/` |
| PR-5 | `feat/ui-plugins` | T2 | UI、UX 矩阵与离屏渲染校验 |
| PR-6 | `docs/plugins-guides` | T1 | 用户与开发者指南（仅 `hello-http`）、中英文 README |

**PR-1 与 PR-2 的交接格式**：二者以本文 §4.4 的树摘要算法、§4.5 的共享根布局（`plugins/sha256/<sha256>/`）、§4.6 的挂载选项与本地存储规则、§5.1 的 `plugin_sync` 字段与停止账本为唯一接口。§4.4 的共同测试向量（期望 `tree_sha256 = b7001510…c3fd3b`）须同时出现在 PR-1 的 Rust 测试与 PR-2 的 Swift 测试中，先合入者以夹具文件提交，后合入者引用同一份。

最后一个 PR 合并后，由另一位按实际合并 SHA 跑完 L2 全套与 L3 端到端（官方索引安装 → `启动` → 复制连接实测 → 暂停/换节点/关机撤流 → 在线导出 → 卸载与删号事务），附真机证据关单。
