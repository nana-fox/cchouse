# 存储布局、凭据与本地控制契约

## 1. 宿主机目录结构

应用默认使用 `~/Library/Application Support/cchouse/`。可用 `CCHOUSE_HOME` 启动独立实例或隔离测试。同一个数据根由单实例负责恢复与写入。启动遇到无标记的非空目录、旧 CLI 痕迹或不支持的布局版本时拒绝写入。

```text
<CCHOUSE_HOME>/
├── layout-version               # 当前为 1
├── state.json                   # 选中账号、默认账号、窗口和全局偏好
├── base/
│   ├── debian13-arm64.raw        # 黄金盘，APFS clonefile 源
│   ├── debian13-arm64.efi        # 黄金 EFI 模板
│   ├── manifest.json            # 版本、构建时间、能力与介质 SHA-256
│   └── .archive-sha256          # 通过校验的底包归档 SHA-256（目录导入可以没有）
├── claude-bin/
│   ├── current                  # 当前验证通过的版本
│   ├── versions/<version>/      # claude、manifest.json
│   ├── .install.lock            # 缓存安装互斥
│   └── .install-<uuid>/         # 下载、解压和发布前校验的临时工作区
├── accounts/
│   ├── .creating-<uuid>/        # 尚未发布的新账号
│   ├── .deleting-<uuid>/        # 已从列表移出、等待清理的账号
│   └── <account-id>/
│       ├── config.json          # 账号元数据（见 §2）
│       ├── disk.raw             # 独立 12 GiB 稀疏客机盘
│       ├── efi.nvram            # 独立 EFI 变量盘
│       ├── logs/                # gateway.log、xray.log、console.log
│       ├── nat-marker/          # 本机网络模式的只读挂载标记
│       ├── .fixed-node-locked   # 固定节点的永久单向锁
│       ├── .fixed-node-binding.json
│       ├── .reset-new/          # 当前重置日志
│       ├── .reset-old/          # 只读兼容的旧重置日志
│       ├── .upgrade/            # 短期迁移共享区，可包含登录态
│       ├── .upgrade-old/        # 升级日志与原介质
│       └── .{reset-new,reset-old,upgrade-old}.retired/
├── secrets/
│   ├── <account-id>.json        # 活动代理凭据
│   └── .<account-id>.replacement # 换节点待提交凭据
└── run/
    ├── app.lock                 # flock，保证一个数据根只有一个应用实例
    ├── control.sock             # 本机同 UID 控制入口（0600）
    ├── <account-id>.sock        # 预留
    ├── xray-<owner>.pid         # 清理本实例遗留代理进程
    ├── base-resume.plist        # 底包续传状态（0600）
    ├── base-download-*         # 下载中的底包归档
    └── base-staging-<uuid>/     # 底包解包、校验、原子交换工作区
```

账号 ID 满足 `^[a-z0-9][a-z0-9-]{0,31}$`。正常名称按 `accounts/` 的目录项占用，未能加载的账号也占用 ID。只有真实默认根目录的非测试运行可创建 `~/.cchouse/run` 便捷链接，现有外部项不覆盖。

### 账号提交点与恢复

| 操作 | 工件与提交点 | 下次启动 |
| --- | --- | --- |
| 新建 | 在 `.creating-<uuid>/` 写日志目录、克隆磁盘与 EFI，并写账号配置和必要的节点锁。固定节点凭据先落到 `secrets/<account-id>.json`。排他改名为正式账号目录即提交。 | 清扫未发布目录与确证无主的凭据。检查规范路径及同一小写 ID 的目录项，用配置 ID 核验别名归属。归属已确认或未能确认的别名占用 ID 并保留活动凭据，启动提示恢复规范名称。 |
| 删除 | 排他改名为 `.deleting-<uuid>/` 即提交。随后先删凭据，再删目录。 | 中断后重试清理。若原 ID 已归其他正式账号，其凭据保留。删除后的清理错误会报告，账号仍从列表移出。 |
| 绑定固定节点或更换节点 | `.fixed-node-binding.json` 保存原配置、目标配置和 `ready`，都不含凭据。首次绑定先写活动凭据。更换节点先写 `.replacement`，持久写入 `ready` 后原子改名为活动凭据。随机事务 UUID 同时记录在意图与凭据中，重试须核对一致。然后写锁和目标配置，清理意图。 | `ready` 之前撤销，已固定的账号保留原凭据。`ready` 之后重复提交。意图暂时不可访问时保留暂存凭据，任何挂起意图都阻止普通加载和启动。|
| 重置 | `.reset-new/` 保存原 `config.json`、`old-disk.raw`、`old-efi.nvram`（如有）、暂存 `disk.raw` 和 `efi.nvram`。先写 `state=prepared`，更新配置后写 `installing`，再分别通过 `replacement.tmp` 原子换入磁盘和 EFI。旧版 `.reset-old/` 可含待恢复的原介质。 | `prepared` 恢复原配置，`installing` 完成换盘。没有阶段的重置暂存尚未改动活动文件。 |
| 升级 | `.upgrade/claude-home.tgz.part` 原子改名为 `claude-home.tgz`。先完整暂存升级日志（相同 `.upgrade-old.retired` 名称），再发布为 `.upgrade-old/`。记录原 `config.json`、`state`、原 `disk.raw`、`efi.nvram` 或 `no-efi`、`retains-backups`。状态依次为 `swapping`、`swapped`、`committing`。新盘须启动并连上 guestd，再按需恢复并验证凭据。 | `swapping` 与 `swapped` 回滚，原介质留存到恢复配置落盘。使用 `replacement.tmp` 回放。 `committing` 清理旧盘。旧版仅当阶段确认缺失、有空的 `retains-backups`、无备份介质、原配置与活动配置一致且原盘与 EFI 布局完整时，退役准备目录。阶段读取错误、未知或证据不足时保留原件并提供「在访达中显示」。|

只有完成提交或恢复后才把日志目录改名为 `.retired` 再清理。升级准备阶段复用该名称，活动日志出现时已经包含合法阶段。原子写生成的同目录临时文件通常即时清除。启动清扫凭据目录中的中断写入临时文件。待提交凭据同时核对规范路径与别名下的换绑意图。意图存在、意图无法读取或候选目录归属未明时保留待提交凭据。凭据及暂存凭据只存在于宿主的 `secrets/`，不进入诊断包或共享。

本机网络账号的旧 VM 确认停止且固定节点绑定提交后，删除空的 `nat-marker/`。启动恢复完成后也清理固定节点和离线账号的空标记目录。清理失败只写日志，已提交的配置仍然有效。

## 2. 账号配置 `config.json`（零明文敏感凭据）
```json
{
  "id": "work",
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
    "checked_at": "2026-12-01T18:00:00Z"
  },
  "shared_folders": [
    {
      "id": "proj-1",
      "host_path": "/Users/example/projects/demo",
      "guest_mount": "/mnt/share/demo",
      "read_only": false,
      "host_dev": 16777234,
      "host_ino": 12345678,
      "sensitive_ack": false
    }
  ],
  "clipboard_sync": true,
  "created_at": "2026-12-01T18:00:00Z"
}
```
- **目录身份防替换（TOCTOU）**：每个共享目录在授权与保存时必须记录规范化后的 `host_dev` 与 `host_ino`（选敏感目录且用户显式确认时写入 `sensitive_ack: true`）；开机与热挂载前必须重新校验目录身份与敏感路径，不匹配即拒绝挂载并要求重新授权。
- **凭据底线（M1b 最佳实践定案）**：
  - 代理完整 URI、用户名、密码、UUID、私钥等敏感字段**严禁写入 `config.json` 或任何日志**；
  - 统一通过 `SecretStore` 抽象存取：运行时默认使用 **`FileSecretStore`**（目录 `0700`、文件 `0600`、原子写入，绝不挂载进 VM、绝不进 Git），大多数单测使用 **`MemorySecretStore`**，崩溃测试使用隔离目录下的实际文件凭据；不引入会因 ad-hoc 签名反复弹窗的传统登录钥匙串（待 M3 具备 Developer ID 证书与 provisioning profile 后再按需扩展 Data Protection Keychain 实现）。
- **唯一硬件身份**：每个账号创建时生成独立随机单播本地管理 MAC（`02:xx:...` 或 `VZMACAddress.randomLocallyAdministered()`）与独立 `VZGenericMachineIdentifier`（持久化于 `config.json` base64 字段 `machine_id_b64`）。

## 3. 客机内目录约束（M0 实测锁定）
- **SQLite 活库一律留在客机本地 ext4 盘**：
  - Chromium Profile：`/home/claude/.config/chromium/`
  - Claude Code 数据与会话：`/home/claude/.claude/` 与 `/home/claude/.claude.json`
- **VirtioFS 共享目录仅放项目源码**：
  - 统一挂载在 `/mnt/share/<folder-name>`（单 VirtioFS `VZMultipleDirectoryShare` tag `cchshare`，在客机 `/etc/fstab` 自动挂载至 `/mnt/share`）。
  - 禁止将整个 `$HOME`、`~/.ssh`、`~/.aws` 等敏感目录默认挂载；UI 添加目录时如用户选择家目录或 `~/.ssh` 需弹窗警示。

## 4. `cch` CLI ↔ 宿主 App 本地控制协议（`run/control.sock`）
- 权限：`0600`（仅当前 macOS 用户可访问）。
- 协议：单连接首行 JSON 请求 + 响应（若命令是 `attach` 或 `ssh-proxy`，响应 `{ok:true}` 后同一条 socket 直接升级为与 vsock `1025` / `1026` 相同的二进制透传流）：
  - `{"cmd":"list"}` → 返回所有账号 `id`、`display_name`、三态（`online` / `stopped` / `paused_disconnected`）。
  - `{"cmd":"start","account":"work"}` / `{"cmd":"stop","account":"work"}`
  - `{"cmd":"attach","account":"work","cols":120,"rows":36,"cwd":null,"exec":[]}` → 若账号已关机则自动拉起（等待就绪），成功后同 socket 走 PTY 帧协议（同 `guest-vsock.md` §3）。
  - `{"cmd":"ssh_proxy","account":"work"}` → 成功后同 socket 裸字节透传至客机 `127.0.0.1:22`。


升级期间，只有持有当前升级许可的迁移流程可访问客机。已接收或连接中的 CLI PTY/SSH 和内置终端会话会阻止开始升级。升级接管后公开的终端、浏览器、共享修改与启动请求均被拒绝。App 退出时先封闭操作准入，再结束已接收的控制请求和转发会话，最后停 VM。普通开机发现磁盘存在未决升级记录时拒绝启动。

升级流程持有许可期间，CLI 返回「正在升级环境，请等待完成后再操作」，包括磁盘已交换、升级尚未提交的阶段。

更换节点会先关闭旧网络代次并撤流，凭据及配置提交且运行时采用新配置后再开启网络代次。首次写换绑意图失败后，只有手动重试确认意图缺失、原配置和原凭据一致，才为原节点开启新代次。

浏览器解绑时清除排队输入，浏览器、内置终端和 IME 在发送输入前复查账号操作准入。升级或退出接管时取消控制连接中排队且尚未开始写入的交互帧。升级访问客机前等待已经开始写入的帧完整送出。
