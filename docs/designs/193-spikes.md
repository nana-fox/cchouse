# #193 阶段 1.5 实测：VirtioFS 共享身份/挂载生命周期与官方 Claude Code 贴图链路

基线为 `v0.1.15`（`d54cb8b`）。同名共享热替换后，客机 inode 变化可用于识别旧节点是否失效，目标目录身份仍须单独核验。任一共享表重赋都会使本次试验中的旧子目录挂载和工作目录失效。官方 Claude Code `2.1.334` 在协商 kitty 键盘协议后接受两种 Ctrl-V 编码，实际通过两次 `xclip` 调用完成 X11 贴图。本文依据隔离真机实测交接记录整理，供阶段 1 PR-2 和阶段 2 实施与验收。 [Issue #193](https://github.com/nana-fox/cchouse/issues/193)

## 1. 实验环境

| 层 | 版本与配置 |
| --- | --- |
| 宿主 | Apple Silicon macOS（`arm64`），APFS，`Virtualization.framework`，真实 `VZVirtioFileSystemDevice`，tag 为 `cchshare`，运行中替换 `VZMultipleDirectoryShare` |
| 客机 | Debian GNU/Linux `13.8`，`Linux 6.12.118+deb13-arm64 aarch64` |
| 终端与剪贴板 | 客机 PTY，Xvfb/Openbox，`DISPLAY=:0`，`/usr/bin/xclip` `0.13`，受控的终端应答及 X11 CLIPBOARD owner |
| Claude Code | 官方 Linux ARM64 `2.1.334`。离线运行，用不可达的本地占位端点完成项目目录首次信任引导，无真实账号凭据 |

试验使用 `mktemp -d` 下的独立 `CCHOUSE_HOME` 和一次性客机。交接确认临时 VM、进程和试验目录已清理。复测时可沿用 [m1-gate 的底包安全克隆方式](../../scripts/m1-gate.sh) 和 [客机镜像说明](../../guest-image/README.md)，从官方 `linux-arm64` 发行物取得同版二进制，按官方清单核验摘要后放入隔离客机。本次交接保留了脱敏轨迹与结果摘要。实验宿主 macOS 的具体版本、二进制校验回执和逐次采样日志未随记录交付。

## 2. Spike A.1 · 同名共享的客机身份判据

在两个 APFS 测试目录 `dir1`、`dir2` 分别放入标记文件 `one`、`two`。运行中将它们依次作为同名 `proj` 重新赋值给 `dev.share`，并加一轮同目录重赋对照。客机约每 20 ms 对 `/mnt/share/proj` 重新 `open + fstat/statx`，比较 `st_dev`、`st_ino`、挂载 ID、`stx_btime` 与标记文件，分别观察不清缓存、立即清缓存和约 800 ms 后清缓存。宿客时钟校准 RTT 为 0.9–3.3 ms，setter 在 0–1 ms 返回。表中耗时以本轮赋值为起点。

| 轮次 | 共享指向 | `drop_caches` | 客机 inode | 过渡期 | 首次见到目标 | `stx_btime` 纳秒后缀 |
| --- | --- | --- | --- | --- | --- | --- |
| 0 | `dir1 → dir2` | 无 | `8 → 10` | +18 ms 见短暂 `ENOENT` | 929 ms | `…278258` |
| 1 | `dir2 → dir1` | 立即，+6 ms ack | `10 → 12` | 无 `ENOENT` | 17 ms | `…209508` |
| 2 | `dir1 → dir2` | 延迟，+803 ms | `12 → 14` | 0 ms 起见 `ENOENT` | 193 ms，早于 drop | `…278258` |
| 3 | `dir2 → dir1` | 无 | `14 → 17` | +13 ms 起见 `ENOENT` | 913 ms | `…209508` |
| 4 | `dir1 → dir2` | 立即，+9 ms ack | `17 → 19` | 无 `ENOENT` | 21 ms | `…278258` |
| 5 | `dir2 → dir1` | 延迟，+804 ms | `19 → 21` | +12 ms 起见 `ENOENT` | 235 ms，早于 drop | `…209508` |
| 6 | `dir1 → dir1` | 立即，+5 ms ack | `21 → 24` | 无 `ENOENT` | 8 ms | `…209508` |

多共享目录且未立即清缓存的扩展观测记录了 70–350 ms 的 `ENOENT` 窗口，较慢的轮次在 465–929 ms 收敛。立即清缓存的三轮在 8–21 ms 可见，两个延迟清缓存的轮次在 193–235 ms 自行收敛。setter 返回和清缓存 ack 均早于部分采样所见的目标节点。

客机 inode 在七轮中逐次增大，由 VirtioFS/FUSE 分配。同一个宿主目录回挂或重赋也会得到新 inode。宿主的 APFS inode 仍供宿主授权检查使用。两组目录的 `statx.stx_btime` 与宿主 APFS 创建时间精确一致，回挂、重赋也保持同一时间。交接只保留了时间后缀，未保留宿主 inode 及每轮 `st_dev`、`mnt_id` 的数值。单调性是这次运行的观测，跨挂载或重启不依赖数值大小。

### 阶段 1 PR-2 的提交判据

1. 客机启动时关闭 `host_path` 的 `OPEN2` 准入。`share_fence_begin` 按 `(guestd_boot_id, tx_id, generation)` 关栅并与目录打开及启动提交互斥。客机用 `O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC` 从已验证的 `/mnt/share` 根打开旧共享并记录 `prev_ino[name]`。宿主收到完整匹配的确认后，才重赋 `dev.share` 并复核目录的 `isStillShareable`。
2. `share_fence_commit` 带同一三元组与期望快照。客机先清一次缓存，随后在 **2 秒总预算**内每 **20–25 ms** 重新打开并核对完整快照。新增项须打开为目录且 `st_dev` 与已验证共享根一致，同时核对所属 VirtioFS 挂载。原有同名项须满足 `st_ino != prev_ino[name]`。宿主若已提交 `expected_btime_ns`，则用同一目录 fd 读取 `statx`、校验 `STATX_BTIME` 有效位并比对完整时间。曾存在且确已移除的名字应由 `openat` 返回 `ENOENT`。期望存在的项若返回 `ENOENT`，继续重试。
3. `inode` 变化证明客机已看到新节点。同名换到另一宿主目录时，还须确认新节点指向预期目录。本次两目录的完整出生时间可区分，组合使用新 inode 与匹配出生时间即可。若时间精度不足、缺失或相同，须有能区分目标的代次标记，或保持关闭并报错。新增项和移除项也须在同一已核验快照中成立。`drop_caches` ack、单独的 `st_dev` 或一次短暂 `ENOENT` 均不足以提交整张共享表。
4. 三元组不符、控制通道断开、确认丢失、guestd 重启或超时，均保持关栅。宿主以最新已核验快照重新走完整事务。客机只有在命中当前已提交的实例与共享代次时才准入。

## 3. Spike A.2 · 同路径挂载的离屏加固和失败回滚

对 `rw` 和 `readOnly` 的 VirtioFS 源分别试验。发布目标是客机受控空目录，路径示例为 `/Users/example/projA`。

1. **新挂载 API。** 持有无跟链打开的共享根 fd。用 `open_tree(dfd, "", AT_EMPTY_PATH | AT_NO_AUTOMOUNT | AT_SYMLINK_NOFOLLOW | OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC)` 得到游离挂载树。以 `mount_setattr(tree_fd, "", AT_EMPTY_PATH, …)` 设置 `MOUNT_ATTR_NOSUID | MOUNT_ATTR_NODEV`，只读时额外设置 `MOUNT_ATTR_RDONLY`，传播设置为 `MS_PRIVATE`。此时 `fstatvfs(tree_fd)` 可回读 `ST_NOSUID | ST_NODEV` 及需要的 `ST_RDONLY`，`statx(STATX_MNT_ID_UNIQUE)` 返回独立的挂载 ID。该内核对尚未挂入命名空间的树调用 `statmount` 返回 `ENOENT`。用 `move_mount(tree_fd, "", target_parent_dfd, target_leaf, MOVE_MOUNT_F_EMPTY_PATH)` 一次发布，并以 `/proc/self/mountinfo` 核对最终的 `ro` 或 `rw`、`nosuid,nodev` 和传播属性。
2. **旧挂载 API。** 将源 `MS_BIND` 到 `0700`、仅 root 可进入的私有 tmpfs 暂存目录，再按 `MS_REMOUNT | MS_BIND | MS_NOSUID | MS_NODEV` 重挂，只读时加 `MS_RDONLY`。以 `MS_PRIVATE` 设置传播，回读挂载选项，再用 `MS_MOVE` 发布。发布前失败时卸载并清理暂存点。

| 检查 | 结果 |
| --- | --- |
| `rw` 源按 `ro` 发布 | `mountinfo` 显示 `ro`，写入报 `EROFS` |
| 宿主 `readOnly` 源在客机按 `rw` 作对照 | 写入被 VirtioFS 拒绝，返回 `EPERM`。生产挂载仍显式保留客机 `ro` |
| 两条路径的加固选项 | 全部组合的最终挂载均见 `nosuid,nodev` |
| 新 API 在 `open_tree` 前、`mount_setattr` 前、回读后且 `move_mount` 前失败 | 目标一直为空、未挂载（`exposed = false`）。已创建的游离树随 fd 关闭释放 |
| `move_mount` 成功后模拟记账失败 | 一度发布的是已加固挂载。立即 `umount2(MNT_DETACH)` 后目标回到空目录，无残留。发布后的账务失败须回滚，阶段 2 在对账确认前保持准入关闭 |

**传播取决于目标父挂载。** 试验的 Debian 根挂载为 `shared`。即使游离树已设为 `MS_PRIVATE`，将其移动到该父挂载下仍生成新的 `shared:N` 对等组。旧式 `MS_MOVE` 从非私有父挂载移动时返回 `EINVAL`。在 `/Users`、`/Volumes` 先建立 `root:root 0755` 的受控私有锚点并显式设置 `MS_PRIVATE`，发布后挂载才保持 `private`，`mountinfo` 无传播组，普通用户在锚点内抢建条目返回 `EACCES`。

阶段 2 优先采用新 API。guestd 独立校验受控前缀和不重叠路径，逐层用 `openat(O_NOFOLLOW)` 管理 root 创建的空挂载点，核验私有父挂载后才发布。阶段 2 的故障用例应覆盖两条路径的每个失败点及发布后的回滚。

## 4. Spike A.3 · 热重赋、旧 cwd 与重启接管

把 `/mnt/share/projA` 发布到 `/Users/example/projA`，让驻留进程分别从同路径挂载、`/mnt/share/projA` 和 `~/share/projA` 持有 cwd 及文件、目录 fd。宿主依次热添加无关 `projB`、热移除 `projB`、原样重赋只含 `projA` 的共享表。每次替换后清缓存，并比较驻留进程、新进程及模拟重启后对挂载表的核验。

| 对象 | 三种重赋的观测 |
| --- | --- |
| 整树挂载 `/mnt/share`、`~/share` | `mountinfo` 中 `root = /`，共享路径可重新查找 |
| 子目录挂载 `/Users/example/projA` | `mountinfo` 的根立即变为 `/projA//deleted`。新进程 `chdir` 返回 `ENOENT`，直接覆盖 `move_mount` 也返回 `ENOENT` |
| 保持旧 cwd 的进程 | `getcwd()` 仍返回原路径文本。约 100–200 ms 后，`readdir(".")`、`open("./file")` 返回 `ENOENT` |
| 切换前已打开的文件或目录 fd | FUSE 缓存约 0.7–1.0 s 后刷新，继续读取或 `fstat` 返回 `ENOENT` |
| 新进程在重建后 `chdir` | 先 `umount2(MNT_DETACH)` 卸载旧绑定，再离屏加固并发布，新进程立即恢复 |

本组失效的实际 errno 为 **`ENOENT`**，未观察到 `ESTALE`。原样重赋也会让旧对象失效，三个位置的 cwd 都受影响。路径文本仍存在不能证明旧 cwd 可用，重新发布也不会替换进程已持有的 fd。

**重启接管。** 客机初始挂载命名空间内的挂载表在 guestd 进程重启后仍可扫描。只对账受管路径中 `fstype = virtiofs`、`source = cchshare` 且根路径匹配当前共享快照的条目。识别并清理受管范围内带 `//deleted` 后缀的失效绑定。源和目标均重新无跟链打开并检查 inode、出生时间及实际可达的挂载。与 `mountinfo` 首列比对须用 `STATX_MNT_ID`，`STATX_MNT_ID_UNIQUE` 可另作实例标识。源与绑定本身拥有不同的挂载 ID。若路径被上层挂载遮蔽，须先确认挂载归属，避免卸载外来挂载。只有源和目标指向同一目录对象且 `nosuid,nodev`、`ro/rw`、私有传播都与预期相符才幂等复用。其余已确认归属的失效挂载先卸载再原子发布。

**阶段 2 刷新范围。** 有 `dev.share` 重赋时，等新共享根收敛，再在同一提交事务内对全部受管共享执行 `sync_binds`。移除旧绑定并从当前源重新加固发布，逐项核验后才提交栅栏。任何失败项不得用于严格 attach。共享变更前提示用户，已有会话在共享内的工作目录可能失效，需要重新进入目录或重开会话。

## 5. Spike B · 官方 Claude Code 的终端协商与 X11 贴图

在隔离客机 PTY 启动官方 Linux ARM64 `2.1.334`，固定 `TERM=xterm-256color`，分别模拟普通终端和支持 kitty 键盘协议的终端应答。X11 CLIPBOARD owner 分别提供 852 B PNG、787,252 B PNG 和 `UTF8_STRING`。观测 PTY 控制序列、按键结果、`xclip` 参数、`SelectionRequest` 及输出摘要。

本文的 `CSI` 是字节前缀 `ESC [`。传统 Ctrl-V 为 `16`（十六进制），kitty 编码 `CSI 118;5 u` 为 `1b 5b 31 31 38 3b 35 75`。

| 端点 | 探测应答 | 启动输出 | Ctrl-V 结果 |
| --- | --- | --- | --- |
| 普通终端 | 仅应答 DA1 | `CSI ?25h`、`?2004h`（bracketed paste）、`?2031h`、`?1004h`（焦点）、`?1049h`（备用屏）、`?1000h`、`?1002h`、`?1003h`、`?1006h`（鼠标）、`?25l`。探测 `CSI >0q`（XTVERSION）及 `CSI ?u` | `0x16` 出现 `Pasting…` → `[Image#1]`。单独发送 `CSI 118;5u` 未触发贴图 |
| kitty 协商终端 | `CSI ?0u`、`DCS >\|kitty(…) ST`、DA1 | 除上述模式，跟踪到 `CSI <u`、`CSI >5u`（压入 flags 5）、`CSI >4;2m`（modifyOtherKeys 2）及 `CSI ?2026h`、`CSI ?2026l`（同步输出） | `CSI 118;5u` 与 `0x16` 均触发 `Pasting…` → `[Image#1]`。大小 PNG 的 `xclip` 标准输出均与选区数据的 SHA-256 匹配 |

普通模式正常退出时记录到 `CSI ?1006l`、`?1003l`、`?1002l`、`?1000l`、`?25h`、`?1004l`、`?1049l`、`>4m`、`?2031l`、`?2004l`、`?1016l`、`?7h`。kitty 协商模式退出另见 `CSI <u` 与 `CSI >4m`，用于退栈及复位 modifyOtherKeys。此处是模拟应答记录，真实 Ghostty、iTerm2、WezTerm、kitty 客户端逐项组合，以及输入拆帧、并帧和 bracketed paste 内容边界仍待实机或协议夹具覆盖。

### X11 请求顺序与阶段 2 接入

| 顺序 | Claude Code 的进程调用 | X11 观测 |
| --- | --- | --- |
| 1 | `xclip -selection clipboard -o -t TARGETS` | `SelectionRequest(target=TARGETS)` |
| 2，PNG | `xclip -selection clipboard -o -t image/png` | `SelectionRequest(target=image/png)`。852 B PNG 走一次属性返回。787,252 B PNG 走 INCR，由 12 个 65,536 B 块、820 B 尾块和 0 B 结束块构成。重组字节 SHA-256 一致 |
| 2，纯文本对照 | `xclip -selection clipboard -o` | 当 `TARGETS` 只提供 `UTF8_STRING` 时走普通文本读取 |

`x11.rs` 已有 CLIPBOARD owner、`TARGETS` 响应、自持有过滤和 64 KiB INCR 状态机，当前响应的是文本。这次真实 `xclip` 与可控图片 owner 的交互证明现有状态机可复用。图片 owner 需按负载声明 `image/png`，直传属性和 INCR 数据块（含零长结束块）使用同一 target，INCR 起始的大小声明保留 `INCR` 类型。沿用 `Owner::ours` 自持有过滤，避免文本同步回环。 [当前 X11 实现](../../rust/cch-guestd/src/linux/x11.rs)

一次贴图有两个独立的 selection 请求。图片数据须跨 `TARGETS` 保留，并响应请求方删除属性后触发的后续 `PropertyNotify`。直传在成功写完属性后标记消费，INCR 在成功写入 0 B 结束块并完成该传输后标记消费。超时（贴图令牌建议 30 秒）、授权失效或新贴图覆盖时清理。阶段 2 尚须验证真实 guestd 图片 owner 和宿主 App 链路。宿主读图须经 App 前台、目标账号 VM 粒度授权，受 3 MiB 总预算和 1 MiB 分块上限约束，客机确认选区就绪后才透传按键。按键字节只触发授权请求。

### 阶段 1 PR-2 的终端复位

带内探测能在固定的 `TERM=xterm-256color` 下启用增强键盘编码。`RawTTY.restore()` 应根据实际客机输出跟踪 `CSI >Nu`、`CSI <u` 的栈深度、`CSI >4;Nm`、备用屏、鼠标、焦点和 bracketed paste 的开关。异常退出也应结束尚未关闭的同步输出（`CSI ?2026l`）。解析需跨帧保持状态，并继续执行 Issue 规定的剪贴板控制序列剥离。按键检测覆盖分片与粘连，并区分键盘 Ctrl-V 和 bracketed paste 正文中的同字节内容。 [Issue #193 的终端契约](https://github.com/nana-fox/cchouse/issues/193)
