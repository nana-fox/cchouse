# 存储布局、凭据与本地控制契约（M1 冻结版）

## 1. 宿主机目录结构
所有应用数据默认存放于 `~/Library/Application Support/cchouse/`（可通过环境变量 `CCHOUSE_HOME` 覆盖，便于测试隔离）：

```text
~/Library/Application Support/cchouse/
├── state.json                  # 全局设置（当前选中账号、窗口偏好、剪贴板开关）
├── base/
│   ├── debian13-arm64.raw      # 黄金只读基础盘（APFS clonefile 源，只读权限）
│   ├── debian13-arm64.efi      # 黄金 EFI 变量模板
│   └── manifest.json           # 版本号、SHA256、构建时间
├── accounts/
│   └── <account-id>/           # account-id 为小写 slug（如 work、personal），满足 ^[a-z0-9][a-z0-9-]{0,31}$
│       ├── config.json         # 账号元数据（见 §2）
│       ├── disk.raw            # clonefile 派生的独立客机磁盘（12 GiB 稀疏盘）
│       ├── efi.nvram           # clonefile 派生的独立 EFI 变量盘
│       └── logs/               # gateway.log / xray.log / console.log（不含代理密码）
└── run/
    ├── control.sock            # 宿主 App 监听的本地 Unix domain socket（chmod 0600），供 `cch` CLI 调用
    └── <account-id>.sock       # 预留单账号专用 socket
```

> 软链便捷路径：首次启动时将 `~/.cchouse/run` 指向上述 `run/` 目录（或 `cch` CLI 统一按 `CCHOUSE_HOME` → `~/Library/Application Support/cchouse/run/control.sock` 查找），不污染用户主目录。

## 2. 账号配置 `config.json`（零明文敏感凭据）
```json
{
  "id": "work",
  "display_name": "工作主力",
  "mac_address": "52:54:00:xx:xx:xx",
  "cpus": 4,
  "memory_mib": 4096,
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
  - 统一通过 `SecretStore` 抽象存取：运行时默认使用 **`FileSecretStore`**（`$CCHOUSE_HOME/secrets/<account-id>.json`，目录 `0700`、文件 `0600`、原子写入，绝不挂载进 VM、绝不进 Git），测试使用 **`MemorySecretStore`**；不引入会因 ad-hoc 签名反复弹窗的传统登录钥匙串（待 M3 具备 Developer ID 证书与 provisioning profile 后再按需扩展 Data Protection Keychain 实现）。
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
