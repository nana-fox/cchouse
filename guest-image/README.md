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
| `manifest.json` | 镜像版本、校验和、`capabilities`、首次安装的 Claude Code 版本及 `release_policy`。公开底包的 `claude_code_version` 为 `null`，两项开发者预置标记均为 `false` |

## 发布和导入

构建默认使用公开配置。`CCH_INCLUDE_HOST_SSH_KEY=1` 会授权构建机公钥，`CCH_BAKE_CLAUDE=1` 会预装 Claude Code。两项都只用于本地开发，公开导出会拒绝这类底包和未声明发布策略的旧底包。

```bash
guest-image/export-release.sh --base /path/to/base --out dist --version v0.1.0-beta
scripts/base-unpack.sh dist/cchouse-base-v0.1.0-beta-arm64.tar.zst --out /path/to/empty/base
scripts/build-dmg.sh v0.1.0-beta --out dist
scripts/privacy-audit.sh --git-history
```

底包导出和命令行导入需要 `zstd` 和 Python 3.9 或更高版本。导入会读取归档旁的 `SHA256SUMS`，或使用 `--sha256` 指定文件。省略 `--out` 时安装到当前 cchouse 数据根的 `base/`。校验通过后一次性发布到新建或空目录。DMG 默认 ad-hoc 签名。发布者可指定 `CODESIGN_IDENTITY` 和 `NOTARY_PROFILE` 走 Developer ID 公证。

## 镜像内容

- **网络**：网卡按名称 `en*` 匹配，配置静态 `10.98.0.2/24`，网关和 DNS 都是 `10.98.0.1`，`dhcp6: false`，IPv6 在 sysctl 和内核参数两处关闭。cchouse 只给客机一块网卡，即 `cch-gateway` socketpair。
- **构建期网络**：构建用的临时 VM（`tool/` 里的 `cchimg provision`）用 NAT 安装 Debian 软件包。最后写入静态配置并禁用 cloud-init。cchouse.app 只在用户显式选择「本机网络」(host_direct) 的账号上挂 VZNAT，fixed_node / offline 仍用唯一的 FileHandle 网卡。
- **桌面**：X11 + Openbox（无边框、最大化）+ Chromium（2x 缩放，常驻重启）。`claude` 用户 tty1 自动登录后执行 `startx`。`setxkbmap altwin:ctrl_win` 让宿主 ⌘ 在客机里等同 Ctrl。`cch-resize-watch` 跟随窗口尺寸调整分辨率。
- **cch-guestd**：systemd 单元 `cch-guestd.service`，以 root 运行（`drop_caches` 需要），GUI 和 PTY 降权到 `claude`。监听 vsock 1024/1025/1026。
- **浏览器跳转**：`BROWSER=/usr/local/bin/cch-open-url`（`/etc/profile.d/cch.sh`、`/etc/environment`）。Claude Code 登录链接经 guestd 送到宿主，界面自动切到浏览器页。
- **Claude Code CLI**：第一次在客机执行 `claude` 或从宿主执行 `cch claude` 时，包装器在客机联网后调用官方安装器，把固定版本安装到 `~claude/.local/bin/claude` 并透传参数。离线时显示联网提示。guestd 的状态轮询不会启动安装。`~/.claude/settings.json` 的 statusLine 指向 `cch-statusline`，供 guestd 被动读取额度。
- **共享目录**：`/etc/fstab` 中为 `cchshare /mnt/share virtiofs rw,nofail`，对应 cchouse 的单个 `VZMultipleDirectoryShare`；`/mnt/share` 再 bind 到 `/home/claude/share`，每个共享文件夹在客机内为 `~/share/<别名>`（M2a），终端默认工作目录即 `~/share`。
- **网络模式（M2a）**：`cch-netmode.service` 在 `systemd-networkd` 之前运行。只有 host_direct 账号（VZNAT 网卡）会附带只读 virtiofs 标记 `cchnat`；检测到标记时写入 `/run/systemd/network/05-cch-nat.network` 走 DHCP，否则沿用上面的静态网关配置。fixed_node / offline 不受影响。旧底包没有该单元，host_direct 需要重建底包。
- **浏览器滚动**：`cch-chromium` 带 `--enable-smooth-scrolling`；宿主触控板精确滚动经 guestd `{"op":"scroll"}` 注入高精度滚轮事件。
- **SSH**：sshd 只监听 `127.0.0.1`，仅允许 `claude` 用密钥登录，经 vsock 1026 由 `cch ssh-proxy` 接入。公开底包没有预授权公钥，需在账号客机内自行授权公钥。
- **每个克隆的身份**：导出前删除 SSH host key（首次启动由 `cch-ssh-hostkeys.service` 重新生成）并清空 `/etc/machine-id`。MAC 与 `VZGenericMachineIdentifier` 由 cchouse 为每个账号随机生成。
- **启动**：`GRUB_TIMEOUT=0`，`console=hvc0`（cchouse 写入 `logs/console.log`）。

## 磁盘压测

```bash
guest-image/tests/soak-disk.sh                 # 3 台并发 × 5 轮
guest-image/tests/soak-disk.sh -n 4 -r 10 -w 180 -k 60
```

每轮用 `clonefile` 克隆底包，磁盘模式与 cchouse 相同（`.cached` + `.fsync`），不挂网卡。流程如下：

1. 经 guestd 的 vsock 1025 PTY 启动写入任务：随机大小文件，文件与目录 fsync 后才记入同样 fsync 过的账本。
2. 写入中途强制断电（`VZVirtualMachine.stop`）。
3. 重启后逐个校验账本里的 SHA256，并检查内核日志中的 ext4/I/O 错误。

全部通过时删除克隆盘。失败时保留在 `guest-image/.cache/soak-*` 供排查。


> 安全：客机内 `serial-getty@hvc0` 已 mask，串口控制台不提供登录。

## #89 Phase 0 离线装盘

`runtime-manifest.json` 和 APT 静态索引 `Packages.gz` 锁定 Debian ARM64 云镜像上安装
`files/cch-packages` 所需的增量包。生成器使用该原始镜像的 dpkg 状态和
`--no-install-recommends --download-only`，使已满足的依赖留在云镜像里。它对照 APT
验签后的索引校验每个文件的大小和 SHA-256，保留 main/security 来源和 `arm64`/`all`
架构。两个 Claude Code 哈希和大小分别来自同一版本的原始及 zstd 官方清单。
`disk_id` 是其余 manifest 字段按键名排序、紧凑序列化后计算的 SHA-256。
`gzip -dc guest-image/Packages.gz` 可查看索引文本。索引保留 APT 解依赖所需字段和
软件包哈希，其余上游说明字段由正式 Debian 源提供。

以下命令使用 Apple Silicon 的 VZ 和 APFS。先准备 `archive` 为本地的锁定 Debian 归档，
`guest_bins` 为交叉编译的两支 Linux ARM64 ELF 所在目录。所有工作磁盘及二进制缓存
都保留在独立临时目录。以下步骤从仓库根执行。

```bash
set -euo pipefail
umask 077
work=$(mktemp -d /tmp/cch-spike-89-XXXXXX)
archive=/path/to/debian-13-generic-arm64-20261130-2678.tar.xz
guest_bins=/path/to/linux-arm64-release
snapshot=20261203T000000Z
expected_sha=$(sed -n 's/^DEBIAN_SHA512="\([0-9a-f]*\)"$/\1/p' guest-image/build.sh)
test "$(shasum -a 512 "$archive" | cut -d' ' -f1)" = "$expected_sha"
cp -c "$archive" "$work/"
/usr/bin/tar -xJf "$work/$(basename "$archive")" -C "$work"
truncate -s 12G "$work/disk.raw"
cp -c "$work/disk.raw" "$work/resolve.raw"

swift build --package-path guest-image/tool --scratch-path "$work/swift" -c release --arch arm64
tool="$(swift build --package-path guest-image/tool --scratch-path "$work/swift" -c release --arch arm64 --show-bin-path)/cchimg"
codesign --force --sign - --entitlements guest-image/tool/cchimg.entitlements "$tool"

mkdir "$work/resolved"
guest-image/scripts/make-spike-seed.sh resolve "$work/resolve.iso" \
  "$(stat -f %z "$work/$(basename "$archive")")" "$snapshot"
"$tool" resolve --disk "$work/resolve.raw" --efi "$work/resolve.efi" \
  --seed "$work/resolve.iso" --manifest-output "$work/resolved" --serial-log "$work/resolve.serial"
cmp "$work/resolved/repo/runtime-manifest.json" guest-image/runtime-manifest.json
cmp "$work/resolved/repo/Packages.gz" guest-image/Packages.gz

guest-image/scripts/make-spike-seed.sh offline "$work/seed.iso" "$guest_bins"
"$tool" provision --disk "$work/disk.raw" --efi "$work/disk.efi" \
  --seed "$work/seed.iso" --offline-repo "$work/resolved/repo" \
  --kernel "$work/resolved/boot/vmlinuz" --initrd "$work/resolved/boot/initrd.img" \
  --root-partuuid "$(cat "$work/resolved/boot/root-partuuid")" --serial-log "$work/provision.serial"

mkdir -m 755 "$work/cchbin"
install -m 0755 "$guest_bins/cch-guestd" "$guest_bins/cch-open-url" "$work/cchbin/"
for clone in a b; do
  cp -c "$work/disk.raw" "$work/$clone.raw"
  cp -c "$work/disk.efi" "$work/$clone.efi"
done
"$tool" verify-clone --disk "$work/a.raw" --efi "$work/a.efi" \
  --serial-log "$work/a.serial" --guest-bin "$work/cchbin" | tee "$work/a.log"
"$tool" verify-clone --disk "$work/b.raw" --efi "$work/b.efi" \
  --serial-log "$work/b.serial" | tee "$work/b.log"
for field in machine-id ssh-rsa ssh-ecdsa ssh-ed25519; do
  a=$(sed -n "s/^CCH-CLONE $field=//p" "$work/a.log")
  b=$(sed -n "s/^CCH-CLONE $field=//p" "$work/b.log")
  test -n "$a" && test -n "$b" && test "$a" != "$b" || exit 1
done
```

生成器的联网 VM 向固定 Debian snapshot 请求签名索引和软件包，并向官方 Claude Code
发布服务获取锁定版本的两个清单。历史有效期校验由各 snapshot 源独立关闭。
它把同一云镜像的内核与 initrd 复制到独立目录供本次
spike 使用。Debian 的 `cloud-init-network.service` 排在 `wait-online` 之后。
离线构建时用 VZ Linux boot loader 的 `systemd.mask` 参数提前屏蔽等待单元，
随后 seed 的 `bootcmd` 写入磁盘上的 mask。验证克隆继续使用普通 EFI 启动。

装盘 VM 只有可写系统盘、只读 NoCloud seed、只读 `cchdeb` 和只输出的
`hvc0`。APT 将临时 sources、索引和包缓存放在 `/run`，装完校验 Debian
原始 sources 的 SHA-256。宿主确认串口出现 `CCH-PROVISIONED`、脚本退出码
为 0、VM 正常关机才返回成功。验证克隆使用真实 guestd 的 vsock PTY 检查
`/proc/<pid>/exe`、SSH host key、X11、Openbox、Chromium 和 Debian sources。
记录数据后删除本次专用临时目录中的 VM 磁盘、EFI、seed 和下载缓存。
