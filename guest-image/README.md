# guest-image · cchouse 黄金镜像

`build.sh` 生成所有账号共用的 Debian 13 ARM64 底包。新建账号时，cchouse 用 APFS `clonefile` 从它派生独立磁盘。

```bash
guest-image/build.sh                 # → ~/Library/Application Support/cchouse/base/
guest-image/build.sh --out DIR       # 指定输出目录；已有底包时加 --force 才替换
CCHOUSE_HOME=/tmp/x guest-image/build.sh
```

前提：Apple Silicon、联网、已构建 `rust/target/linux/aarch64-unknown-linux-musl/release/{cch-guestd,cch-open-url}`（或用 `CCH_GUESTD_DIR` 指定）。首次约 15–30 分钟。

## 产物

| 文件 | 说明 |
|---|---|
| `debian13-arm64.raw` | 12 GiB 稀疏盘 |
| `debian13-arm64.efi` | EFI 变量盘 |
| `manifest.json` | 镜像版本、本地磁盘 ID、介质校验和及开发构建选项 |

## App 内置运行环境

App 按 `app/Resources/runtime-manifest.json` 下载和校验组件，使用本目录 `files/` 制作种子盘，在无网卡的临时客机安装。App 与 guestd 一同发布。维护者更新清单使用 `scripts/generate-manifest.py`，候选验收见 [发布手册](../docs/releases/README.md)。

选用 Debian 官方云镜像时，维护者手工从官方 HTTPS 获取镜像、JSON 和 SHA512SUMS，核对长度与 SHA-512，再从同一文件计算 SHA-256。镜像来源依赖 Debian 官方 TLS，云镜像没有 Debian 独立签名。正式 App 的签名保护内置清单，下载后按清单校验再解包。离线安装包的长度与 SHA-256 来自验签通过的 Debian 软件源索引。

新系统组件准备完成后，新建和重置才使用新模板。在此之前，两者仍使用本机原有模板。已有环境保留独立磁盘，升级 App 不会替换内核和系统库。重置会清空原环境。最早一代环境补齐桌面功能时仍按旧清单核对原有系统包，只更新受管文件和 Chromium 两包，继续匹配旧版系统库对应的 Claude Desktop 安装清单。

本目录的 `build.sh` 用于单独调试客机。指定隔离的 `--out`。构建脚本的 SSH 公钥与 Claude Code 预置开关只用于本地调试。


## 镜像内容

- **网络**：网卡按名称 `en*` 匹配，配置静态 `10.98.0.2/24`，网关和 DNS 都是 `10.98.0.1`，`dhcp6: false`，IPv6 在 sysctl 和内核参数两处关闭。cchouse 只给客机一块网卡，即 `cch-gateway` socketpair。
- **构建期网络**：构建用的临时 VM（`tool/` 里的 `cchimg provision`）用 NAT 安装 Debian 软件包。最后写入静态配置并禁用 cloud-init。cchouse.app 只在用户显式选择「本机网络」(host_direct) 的账号上挂 VZNAT，fixed_node / offline 仍用唯一的 FileHandle 网卡。
- **桌面**：X11 + Openbox（无边框、最大化）+ Chromium（2x 缩放，常驻重启）。`claude` 用户 tty1 自动登录后执行 `startx`。`setxkbmap altwin:ctrl_win` 让宿主 ⌘ 在客机里等同 Ctrl。`cch-resize-watch` 跟随窗口尺寸调整分辨率。
- **cch-guestd**：systemd 单元 `cch-guestd.service`，以 root 运行（`drop_caches` 需要），GUI 和 PTY 降权到 `claude`。监听 vsock 1024/1025/1026。
- **浏览器跳转**：`BROWSER=/usr/local/bin/cch-open-url`（`/etc/profile.d/cch.sh`、`/etc/environment`）。Claude Code 登录链接经 guestd 送到宿主，界面自动切到浏览器页。
- **Claude Code CLI**：第一次在客机执行 `claude` 或从宿主执行 `cch claude` 时，包装器在客机联网后调用官方安装器，把固定版本安装到 `~claude/.local/bin/claude` 并透传参数。离线时显示联网提示。guestd 的状态轮询不会启动安装。`~/.claude/settings.json` 的 statusLine 指向 `cch-statusline`，供 guestd 被动读取额度。
- **共享目录**：`/etc/fstab` 中为 `cchshare /mnt/share virtiofs rw,nofail`，对应 cchouse 的单个 `VZMultipleDirectoryShare`；`/mnt/share` 再 bind 到 `/home/claude/share`，每个共享文件夹在客机内为 `~/share/<别名>`（M2a），终端默认工作目录即 `~/share`。
- **GTK 文件选择器**：多目录 virtiofs 虚拟根在查询创建时间时可能缺少基本属性，使 GIO 报 `ERANGE`。仅 `xdg-desktop-portal-gtk.service` 对 `statx` 返回 `ENOSYS`，让 Debian 13 的 glibc 回退到 `fstatat`。该服务及其子进程不再获取创建时间。guestd、Desktop 和终端的系统调用保持不变。底包沿用原配置，新旧环境均由 guestd 在正常开机时刷新未修改的默认配置。已运行的门户在下次启动时生效。
- **网络模式（M2a）**：`cch-netmode.service` 在 `systemd-networkd` 之前运行。只有 host_direct 账号（VZNAT 网卡）会附带只读 virtiofs 标记 `cchnat`；检测到标记时写入 `/run/systemd/network/05-cch-nat.network` 走 DHCP，否则沿用上面的静态网关配置。fixed_node / offline 不受影响。
- **浏览器关机与标签恢复**。支持关机准备的宿主在撤网后立即请求浏览器正常退出，与原有 2.6 秒标签保存窗口并行。ACPI 最多额外等 500 毫秒。guestd 暂停支持该流程的包装器，只给 Chromium 主进程发 SIGHUP，让网络服务提交持久 Cookie。只在退出前实时确认有浏览器窗口（含最小化）、且退出完成后才以普通用户创建一次性空目录 `~/.cch-restore-session`。准备等待超过 2.8 秒时，有关机监听的系统在收尾确认未强杀后补建，缺少监听的老底包可能无法恢复标签。下次启动时，包装器把空目录原子改名为 `~/.cch-restore-session.pending`，为关机时的新标记腾出原路径。若启动途中关机时包装器已暂停，待用标记会保留到下次开机。只有偏好文件没有更晚更新且退出为 `Normal` 时才接受请求。浏览器启动失败、退出或已有其他浏览器占用配置时，包装器只清除待用标记。原有 `SessionEnded` 路径仍有效。两者都要求存在保存的普通会话，尊重用户启动偏好。窗口查询失败或超过 120 毫秒时只尝试保存登录。没有确认窗口且首次未发出信号时，在同一等待预算内延后 500 毫秒复查一次，处理关窗后刚启动的空白浏览器。主动关闭最后一页，或浏览器单独崩溃、被强杀后，包装器不会凭旧的 `Normal` 再次恢复。若整机中断，或关机时包装器已暂停而浏览器被强杀，偏好文件尚未更新时，下次开机仍可能重试恢复。老底包缺少关机监听时，若浏览器先退出且未保存新状态，仍可能丢失标签。仅使用单一默认配置且未指定启动方式时，崩溃后包装器移除已识别的崩溃会话快照，让 Chromium 从空白页开始，不显示手动恢复气泡。已记入历史的网页可以从历史记录找回，新标签可在正常关机后恢复。多配置或指定了启动方式时，仍可能需要手动关闭恢复提示，才能保存新标签。检查失败时不强制恢复。包装器不改写偏好、历史或 Cookie，备份不含标记或 Sessions。旧 guestd 或旧包装器沿用原关机方式，首次退出仍可能丢掉未落盘的登录状态。页面要求确认离开、下载未完成或浏览器卡死时，超时会继续关机，最新登录或标签仍可能丢失。
- **导出备份**。已关机环境临时离线启动时，先给浏览器最多 8 秒恢复窗口，避免在启动中途暂停。桌面仍未就绪时继续原导出流程，标签可能丢失。导出通过 `chromium_pause` 的 `for_export` 请求同样的主进程 SIGHUP，等待退出后才复制。等候上限 10 秒，不确认退出就中止导出，guestd 明确撤销暂停后在线环境继续运行。取消运行中环境的导出时，等待已发出的暂停请求返回，取得租约就先归还，明确拒绝则解冻。使用支持恢复的包装器时，若通知退出后、写标记前控制连接断开，guestd 在原时限内等浏览器退出并尝试写好标记，再回滚暂停，不发放租约。若此时已开始关机，则由关机流程确认未强杀后再写标记。宿主无法确认暂停状态时仍按现有流程关机。仍运行旧包装器时不写恢复标记，标签可能丢失。已获兼容许可的旧 guestd 仍走旧流程，可能漏掉刚写的 Cookie。导入不请求恢复源标签。租约、静默复检和归档范围不变。
- **浏览器滚动**：`cch-chromium` 带 `--enable-smooth-scrolling`；宿主触控板精确滚动经 guestd `{"op":"scroll"}` 注入高精度滚轮事件。
- **SSH**：sshd 只监听 `127.0.0.1`，仅允许 `claude` 用密钥登录，经 vsock 1026 由 `cch ssh-proxy` 接入。公开底包没有预授权公钥，需在账号客机内自行授权公钥。
- **每个克隆的身份**：导出前删除 SSH host key（首次启动由 `cch-ssh-hostkeys.service` 重新生成）并清空 `/etc/machine-id`。MAC 与 `VZGenericMachineIdentifier` 由 cchouse 为每个账号随机生成。
- **启动**：`GRUB_TIMEOUT=0`，`console=hvc0`（cchouse 写入 `logs/console.log`）。

## 磁盘压测

```bash
guest-image/tests/soak-disk.sh                 # 3 台并发 × 5 轮
guest-image/tests/soak-disk.sh -n 4 -r 10 -w 180 -k 60
```

每轮用 `clonefile` 克隆底包，磁盘模式与 cchouse 相同（`.cached` + `.fsync`），仅接入无出口的隔离测试网卡。流程如下：

1. 经 guestd 的 vsock 1025 PTY 启动写入任务：随机大小文件，文件与目录 fsync 后才记入同样 fsync 过的账本。
2. 看到写入开始后计时，中途强制断电（`VZVirtualMachine.stop`）。写入提前结束算失败。
3. 重启后逐个校验账本里的 SHA256，并检查内核日志中的 ext4/I/O 错误。
4. 从日志核对写入、断电、校验的先后，并确认本轮写入了新文件。对不上算失败。

全部通过时删除克隆盘。失败时保留在 `guest-image/.cache/soak-*` 供排查。


> 安全：客机内 `serial-getty@hvc0` 已 mask，串口控制台不提供登录。
