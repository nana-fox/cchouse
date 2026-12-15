> [!NOTE]
> **历史归档文档**：本文记录早期里程碑的规划或复盘快照，已被现行代码与 [L1 规格](../../ux/README.md) 取代，仅作历史参考。

# cchouse M2a 开发计划与分工契约（2026-12-02）

> 交互视觉基线：[docs/design-demo.html](../../design-demo.html)（已由维护者确认；其中添加项目文件夹弹窗在真 App 左侧采用原生 `NSOpenPanel`「选择文件夹…」按钮）。

## 1. M2a 目标（让 `cchouse` 成为每天顺手的主力工具）
1. **无固定 IP 建号（方案 B：离线建号 + 显式 `VZNAT` 本机网络）**
   - 保持 Rust 零直连网关 **零污染**（绝不在 `rust/cch-gateway` 增加直连出口）。
   - `AccountConfig` 新增 `network` 字段（向后兼容旧配置默认视为 `fixed_node`）：
     - `offline`：无固定节点，仍挂唯一 FileHandle 网卡 + 暂停网关（零外网）；配好节点过 3 步校验即可**热启用**转为 `fixed_node`。
     - `host_direct`：显式「本机网络（未隔离 IP）」，仅在 Swift `VMFactory` 显式 `host_direct` 分支挂单张 `VZNATNetworkDeviceAttachment`（`fixed_node` 与 `offline` 依然硬断言唯一 FileHandle 网卡、绝无 NAT！）；侧栏橙色圆点标注 `本机网络 · 未隔离 IP`，概览顶部展示克制醒目的橙色提示条 +「升级为固定节点」按钮；升级到 `fixed_node` 需重启 VM 并**单向锁死**（永不降级回 `host_direct`）。
     - `fixed_node`：现有零直连主力模式，断网只暂停、绝不直连回退。
2. **宿主机无缝切客机 Claude Code（`cch use` + `cch claude`）**
   - `state.json` 持久化 `default_account`；UI 侧栏/概览支持一键设为「默认账号」并显示轻量「默认」徽标。
   - `cch use <account>` 设置默认账号，`cch claude [args...]` 在宿主机当前项目目录直接拉起默认账号 VM 里的 Claude Code（复用现有 `control.sock` + `vsock 1025 PTY`，已关机自动开机，已开机 ≤5 秒直达，透传参数/中文/resize/Ctrl-C/退出码）。
3. **项目文件夹升级（默认 `~/share/` + 左右对照）**
   - 客机底层保留 `/mnt/share`（兼容既有挂载与安全授权链），同步在客机提供 `/home/claude/share`（`fstab` bind mount，旧克隆盘由 `cch-guestd` 开机补挂），`~/.claude` 与 SQLite 活库严守客机本地 ext4 盘。
   - 概览列表左右对照显示 `Mac 路径 → ~/share/<客机目录名>`（带一键复制客机路径 + hover 移除撤销）；点击「＋ 添加」弹左右对照弹窗（左侧原生 `NSOpenPanel`「选择文件夹…」，右侧 `~/share/<可编辑别名>`，校验 `[A-Za-z0-9._-]` 与重名）；终端默认 `cwd` 切到 `~/share`（若有共享目录）。
4. **联网体验与稳定性升级**
   - **向导 `dial_ip` 自动解析**：填域名节点时由 `cch-nethelper` 经物理网卡/DoH 解析一次公网 IPv4（拒绝 fake-ip 与保留网段），向导展示确认条后锁定，运行时依然零宿主 DNS。
   - **单跳 SOCKS5 / Trojan / SS 统一经 Xray + 物理网卡绑定**：消除裸 SOCKS5 绕过 Xray 导致 Clash TUN 下无法绑物理网卡的缺口（fail-closed，绑定失败报错不直连）。
   - **网关 DNS TTL 缓存**：在 `rust/cch-gateway/src/dns.rs` 加按代隔离的轻量 DNS 响应 TTL 缓存（暂停/换节点/停机立即清空），大幅降低跨洋两跳的重复 DNS 延迟。
   - **Xray pidfile 孤儿回收**：`XraySupervisor` 记录 pidfile，App 启动时清理上次异常崩溃遗留的孤儿 Xray 进程。
5. **浏览器鼠标滚动手感优化**
   - 客机 Chromium 启用 `--enable-smooth-scrolling`；宿主 `GuestDisplayView` 优化 `scrollWheel` 精确增量累积/映射，并验证经 vsock → `cch-guestd` `uinput REL_WHEEL_HI_RES` 的高阶平滑滚动路径（若真 VM 稳定则直接启用，否则回退精确增量映射）。

## 2. 目录归属与零冲突分工

| 负责人 | 归属目录 | 核心交付 |
|---|---|---|
| **Codex** | `rust/` | 1) `cch-gateway/src/dns.rs` 按代隔离 DNS TTL 缓存（含撤流清空单测）；<br>2) `cch-nethelper` 新增 `resolve-dial-ip`（物理网卡/DoH 解析并拒绝 fake-ip/保留地址）+ 将物理网卡 `sockopt.interface` 绑定扩展到全部单跳公网首跳（SOCKS5/Trojan/SS/VLESS，fail-closed）；<br>3) `cch-guestd` 开机幂等补挂 `/mnt/share` → `/home/claude/share`（bind mount），及可选 `uinput REL_WHEEL_HI_RES` 滚动事件支持（若内核/权限具备）；<br>4) 重编 macOS arm64 `libcch_gateway.a` + `cch-nethelper` 与 Linux `aarch64` 静态 `cch-guestd`。 |
| **Claude** | `app/`、`cli/`、`guest-image/`、`scripts/` | 1) `AccountConfig` `network.mode`（`fixed_node`/`offline`/`host_direct`）单向锁死迁移 + `VMFactory` 显式 `host_direct` `VZNAT` 分支（`fixed_node`/`offline` 硬断言不变）+ 单跳统一走 Xray + `XraySupervisor` pidfile 孤儿回收；<br>2) `cch use` / `cch claude` + `default_account` 持久化与 UI「默认」徽标；<br>3) `~/share/` 路径映射 + 概览/添加弹窗左右对照（左侧真 `NSOpenPanel`「选择文件夹…」）+ 终端默认 `~/share`；<br>4) 向导 3 模式切换 + `dial_ip` 自动解析确认条 + 侧栏/概览橙色本机网络提示条与离线空态引导（严格对齐 `docs/design-demo.html`）；<br>5) `GuestDisplayView` 滚动优化 + `guest-image` `fstab` bind mount `/home/claude/share` 与 Chromium `--enable-smooth-scrolling`。 |

## 3. 验收门禁（沿用 `AGENTS.md` 硬底线）
- **门禁 A**：Claude 与 Codex 双向交叉 Code Review（功能 + 架构 + 安全，重点核验 `host_direct` 绝不泄漏到 `fixed_node` 且单向锁死）。
- **门禁 B**：全量单测 + 真机无 mock 集成验收（在 `cchouse` 项目里由真机验收跑真实两跳/单跳、`cch use`/`cch claude`、`~/share/` 左右对照热挂载、离线/本机网络→固定节点升级、滚动手感与 5 页截图核验）。
