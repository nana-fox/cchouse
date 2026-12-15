> [!NOTE]
> **历史归档文档**：本文记录早期里程碑的规划或复盘快照，已被现行代码与 [L1 规格](../../../ux/README.md) 取代，仅作历史参考。

# cchouse 全项目审查（提交 97e3e76，只读）

审查方式：读代码 + 在临时导出副本（`git archive 97e3e76`，临时 `CCHOUSE_HOME`）上实测。仓库本身没有任何改动（`git status` 干净）。
没做的：没有启动真实虚拟机，也没有做 GUI 真机演练；Rust 网关只看了核心不变式，没逐行审；guest-image 没有深入审。

## 实测基线

- `scripts/ci-native.sh test`（干净导出，`CCH_HOSTILE=1`）：exit 0。Rust 79 个测试通过（gateway 56 / nethelper 8 / guestd 15）；Swift app 368 个，其中 1 个跳过（`testOfficialArchiveInstallsSparse`，要官方底包，只在每周定时任务里跑）；CLI 15 个；`-warnings-as-errors`，0 warning。
- `scripts/privacy-audit.sh`：0 finding。
- 临时探针测试（只写在导出副本里的 `ReviewProbeTests.swift`，没进仓库）确认了下文标「实测确认」的 3 个生命周期问题。

---

## 1. 安全与隔离边界

**结论：结构合理。** 防护是分层的：VMFactory 只允许一张网卡，并做 `assertIsolation` 校验；`NetGate` 在锁内把「关闸」和「换代」一起做，`arm` 也在同一把锁内；Xray 配置在构造时禁止 freedom/direct 出站，入站只监听 loopback，默认出站是 blackhole；FolderPolicy 用 `O_NOFOLLOW` + `F_GETPATH` + inode 钉住目录，VZ 挂载后再复核一次；进程级 flock；control.sock 校验对端 uid；客机行协议有长度上限；客机发来的 URL 只在客机浏览器里打开。**没找到 P0/P1。**

- **P2（读代码推断）本机网络模式下账号之间可以横向互通。** `VMFactory.swift:83-84` 所有 host_direct 账号都用 `VZNATNetworkDeviceAttachment`，也就是共用 macOS 的 vmnet NAT 子网（通常是 192.168.64.0/24）。触发：两个账号都选「本机网络」。影响：A 账号的客机能直接访问 B 账号客机上监听的端口，也能访问宿主在桥接地址上监听 0.0.0.0 的服务。现有文案只说了「不隔离出口 IP」，没提这一点。建议：在概览「网络」卡片或文档里补一句；长期可以考虑给 host_direct 也走网关做出口直连，这样 L2 仍然隔离。
- **P2（读代码推断）读写共享的项目目录是一条客机到宿主的执行通道。** 共享目录默认读写（`FolderPolicy.makeFolder` 的 `readOnly: false`）。触发：客机里跑了恶意依赖，往项目里写 `.git/hooks/*`、`.envrc`、`.vscode/tasks.json`。影响：用户之后在宿主上跑 git 或打开 IDE 时，这些代码会在宿主执行。这是设计内的取舍，但安全边界文档里没写。建议：在 README 安全边界和「选择共享目录」那句提示里点明；可以加一个可选「只读共享」开关。

## 2. 账号生命周期状态机（重点）

**结论：局部正确，整体结构不合理。** 现在是「三个各自为政的小事务 + 内存许可 + 全局锁 + 只在启动时恢复」。经过 4 轮修补，已经走日志的三条路径（重置、升级、绑定）在单步上基本闭合了。但模型本身不收敛，每加一个操作、一个字段或一个日志格式，都会重新打开交错矩阵。这就是为什么每轮审查都能找到新问题，而且多数是旧版本就有的。

### 现状画像（读代码）

- **持久状态散在 13 类以上的工件里**，还没有统一的模式：`config.json`、`.fixed-node-locked`、`.fixed-node-binding.json`（带 `ready`）、`.reset-new/{state,config.json,old-disk.raw,old-efi.nvram,disk.raw,efi.nvram,replacement.tmp}`、`.reset-old`（旧格式）、`.upgrade-old/{state,config.json,disk.raw,efi.nvram,no-efi,retains-backups}`、`*.retired`、`.upgrade/`（客机可写的暂存区）、`nat-marker/`、`secrets/<id>.json`。Day 0 契约 `docs/contracts/storage-layout.md` 从 v0.1.2 起就没更新过，上面这些工件一个都没写进去。
- **三套日志格式，三个恢复函数**（`AccountStore.swift:228-297` 绑定、`364-492` 重置、`494-699` 升级），还有两套旧格式兼容。其中升级用 mtime 比较来推断「是否已经回滚过」（`legacyRollbackAlreadyRestored`，`AccountStore.swift:675-699`），这是一个明显的坏味道。恢复之间靠互相检查来防冲突（`recoverBinding` 拒绝在 reset/upgrade 未完成时执行，等等），而且有固定顺序（`recoverInterruptedUpgrades`，`714-753`）。
- **互斥有三层，彼此不对齐**：①内存里的 `OperationPermit`（`AccountRuntime.swift:335-406`，只在 MainActor 上存在）；②`baseLock`（NSLock，只包住 create/reset/upgradeTarget/beginUpgrade 和底包提交，`AccountStore.swift:10`）；③`load/save` 里检查磁盘标记（`178-226`）。**Store 的修改 API 不要求带许可**：`NodeSheet.swift:299/344` 直接调 `store.create`；ControlServer 的 `.share` 在任何操作期间都能调 `rt.addFolder` 去写配置（`ControlServer.swift:225`）。正确性全靠每个调用方都记得包一层 `runStoppedOperation`。
- **「这个账号现在能不能动」由 5 处以上的判定拼出来**：`lifecycleRefusal`（内存 + 磁盘混合，`AccountRuntime.swift:400-406`）、`load()` 的守卫、`canApplyNodeBinding`、`requireStopped/upgradeCanChangeDisks`、`AppModel.lifecycleAllowed/upgradeAvailable`。
- **配置有两份真相**：内存里的 `AccountRuntime.config`（`@Published var`，外部可写）和磁盘上的 `config.json`。写入点有 6 个以上（runtime 的 `recordProbe/setFolders/setClipboardSync/start`，store 的 reset/upgrade/rollback/binding/migrate，以及 AppModel），全部是整份文档覆盖、后写者赢，没有版本号或 CAS。现在靠主线程串行和网络代际守卫没出事，但这是潜在隐患。
- **恢复只在启动时跑**：会话内一次失败，就留下日志加一句「请重启 cchouse」（`AccountRuntime.swift:402-403`、`AccountStore.swift:416-418`），同时账号被锁住。
- **日志外的修改操作**：create、delete、换节点（fixed→fixed）、文件夹、剪贴板、探测结果。下面三个问题全部出在这里。

### 问题

- **P1（实测确认，单测探针）固定节点换节点不是事务。** `AccountRuntime.swift:744-746` 先 `secrets.save(new)`，再 `store.save(config)`。触发：两次写之间崩溃，或者 config 写入失败（磁盘满、`ensureLayout` 拒绝、文件不可变）。实测：配置文件设成 immutable 后调用 `applyNewNode` → 抛错；之后磁盘上 secret 已经是新节点（`socks5://198.51.100.7`），`config.proxy.endpointLabel` 和内存里的仍然是旧节点（`192.0.2.1`）。影响：运行中的 VM 在下一次重连时（网络切换、健康检查失败、Xray 退出）会从 store 读到**新**节点，但 UI 还显示旧节点。旧的 `lastProbe.ip` 会触发「出口 IP 已变化」并暂停，用户一点「重试」，流量就固定走新节点，而标签一直是错的。这违背「每账号固定出口」的承诺。没有直连泄漏。建议：把 `BindingIntent` 扩成通用的「节点变更」意图（intent 里写 original/target，secret 先写到暂存名，ready 之后再改名并写配置），复用 `finishBinding` 的恢复逻辑。
- **P2（实测确认，单测探针）删除不是原子操作，失败或崩溃后留下僵尸账号。** `AccountStore.swift:755-759` 先删 secret，再原地递归删目录。实测：让 `logs/console.log` 不可删 → `delete` 抛错，目录里剩下 `.fixed-node-locked` 和 `logs/`，config、磁盘和 secret 都已经没了。重新加载后，每次启动都弹「以下账号未加载：…config.json 不存在」，这个名字也被占住。而 UI 无法删除一个没加载的账号，只能去访达里手动清理；会话内 runtime 还留在列表里，点启动只会报错。建议：先把 `accounts/<id>` 改名成 `accounts/.deleting-<uuid>`（这一步就是提交点），再删 secret 和目录；启动时清扫 `.deleting-*`。
- **P2（实测确认，模拟崩溃点）create 崩溃会留下没有 config 的目录，并永久占住这个名字。** `AccountStore.swift:329-341` 的顺序是建目录 → clone → 存 secret → 存 config。`NodeSheet.swift:127` 计算 `taken` 时只看已加载的 runtime。实测：在 clone 之后、存 config 之前模拟崩溃 → `loadAllReporting` 报失败；用同名再建一次会算出同一个 id（`gong-zuo-hao`），然后报「账号 gong-zuo-hao 已存在」，而 UI 里根本看不到这个账号；如果 secret 已经写了，还会留下孤儿 secret。建议：在 `accounts/.creating-<uuid>/` 里完整建好，再 `rename` 到 `accounts/<id>`；`taken` 改为取目录列表；启动时清扫 `.creating-*` 和孤儿 secret。

### 结构性判断：应该统一成「每账号操作事务 + 状态机」吗？现在离它多远？

**应该统一，而且离得不远，大约走了六成。** 最难的部分已经有了：分阶段日志和幂等恢复（重置和升级都做到了「先暂存、再标阶段、再替换」）、操作许可、`settleStart/beginStopping` 纯函数、`NetGate` 代际。缺的是**统一和强制**：一套日志模式、一个恢复入口、Store API 强制要求许可、create/delete/换节点纳入事务、会话内恢复、配置只有一个写入者、崩溃注入测试。

**最小可行切法**（增量做，每一步都能单独发版）：

0. **先有测试，再重构**：做一个 store 级的崩溃注入工具。把现有的 checkpoint 闭包推广到每一个修改磁盘的步骤，在子进程里执行操作，在第 k 步 `kill -9`，然后在新进程里跑恢复，并断言这些不变式：I1 账号要么能加载，要么被明确隔离并提供「在访达中显示」；I2 磁盘和 EFI 不会两份都丢；I3 有 `.fixed-node-locked` ⇒ config 是 fixed_node，并且不会用 NAT 启动；I4 secret 存在 ⇔ config 是 fixed_node；I5 不留孤儿目录和孤儿 secret。对 reset/upgrade/bind/create/delete/换节点的每个 k 都穷举一遍。这一步就能把「4 轮人工审查」变成机械门禁。
1. **`AccountTxn`（每账号一个，MainActor 串行）**：持有 permit、日志和 `recover()`。AccountStore 的修改 API 改成 internal，并且必须传 permit；UI 和 ControlServer 只能通过 txn 修改状态。`config` 统一走 `txn.mutateConfig { }`，磁盘上加 generation 做 CAS，`AccountRuntime.config` 改成只读投影。
2. **统一日志**：`accounts/<id>/.txn/op.json` = `{kind, phase, opId, before, target}` 加上工件目录。把现有三套阶段逻辑改写成各 kind 的 `forward(phase)/rollback(phase)`。旧格式（`.reset-old`、`.upgrade-old`、`.fixed-node-binding.json`）在启动时一次性导入，导入器保留一个版本。
3. **create/delete/换节点进事务**（就是上面的 P1 和两个 P2）。
4. **会话内恢复**：操作失败而且 VM 已停时，立刻调用同一个 `recover(id)`，不再要求「请重启 cchouse」。
5. **UI 门控从一个地方派生**：`(txn 状态, vmState) → AccountPhase/可用操作`，删掉散在 5 处的判定。同时把 `storage-layout.md` 更新成新的唯一格式。

## 3. 底包与升级

**结论：结构合理。** 官方 URL 强制使用内置 SHA；先整包校验，再在解压时边解边哈希；解压大小有上限，稀疏文件写成空洞；暂存后用 `renamex_np(RENAME_SWAP)` 原子切换；克隆和底包切换共用 `baseLock`；升级目标先确认再在执行时复核（`UpgradeTarget`）。用户自己导入的底包能自报能力，这是设计内的取舍。

- **P2（读代码推断）没有登录态的升级会直接提交，新磁盘一次都没启动过。** `UpgradeMigration.swift:181`：`hadLoginState == false` 时直接 `succeed` → `commitUpgrade` 删掉旧磁盘。触发：客机里没有 `~/.claude` 的账号点「升级环境」。影响：新底包在这个账号上如果起不来，旧盘已经没了（文档允许丢弃未迁移文件，但「回不去」这一点没有说明）。建议：提交前至少启动一次，等到 guestd 就绪再提交。
- **P2（读代码推断）升级备份期间，客机对宿主数据根内的 `.upgrade/` 有读写权限，而且没有大小上限。** `AccountRuntime.swift:879-884` 加上 `UpgradeMigration.swift:141`。触发：被入侵的客机在最长 600 秒的备份窗口里往里写满数据。影响：可以撑满宿主磁盘（没有越权，宿主端用 lstat 读取，并且不跟随符号链接）。建议：对暂存目录做配额检查（轮询大小，超限就中止），或者改成从客机流式读回。

## 4. 发布流程

**结论：构建部分合理，「唯一发布口」没有闭环。** 好的地方：干净的 Rust 构建、发版前清理 Swift 产物、Xray 用 SHA 固定版本、版本号和 commit 核验、Developer ID 签名、公证和 stapler、install.sh 固定团队 ID。

- **P1（读代码确认）发布这一步不在 `release.sh` 里，可以被绕过，也无法追溯。** 所有脚本里都没有 `git tag`、`git push` 或 `gh release`（已 grep 确认）；`release.sh` 只是在本地产出 DMG 和 SHA256SUMS（`release.sh:130-145`），之后由人手动打 tag、手动上传。触发：任何人手动 `gh release upload` 任意 DMG；或者 tag 打在别的 commit 上（DMG 里的 `CCHGitCommit` 和 tag 没有绑定关系）。影响：AGENTS「唯一发布口」只是口头约定；用户拿到的产物和验证过的产物之间没有强制关联。建议：验证通过后由 `release.sh` 在 HEAD 打带注释的 tag 并推送，再 `gh release create --verify-tag` 上传**同一份** DMG、SHA256SUMS 和 smoke 日志，最后重新下载并比对摘要；或者改成 CI 发布任务，只接受它自己产出的资产。
- **P1（读代码确认）「上一版旧底包升级」验证名不副实，发版门禁里从来不启动虚拟机。** `release-smoke.sh:31-33` 的 `outdated` 场景用的是 `ReleaseBaseSmoke.seedOutdatedBase`（`ReleaseBaseSmoke.swift:68-89`）造出来的 64 MiB、只有一个空 MBR 的假底包，而不是上一版真实的发布底包；三个场景都没有建账号去走 `UpgradeMigration`，也没有启动任何 VM、网关或 guestd。影响：AGENTS 发布红线 #5 只是形式上满足了；升级和登录态保留这条最容易出事的路径，在发版前没有真组件验证。建议：按固定的 SHA 下载上一版底包 → 建账号并写入假的 `~/.claude` → 安装新底包 → 走升级 → 断言登录文件保留。这需要一个无头的生命周期工具，见第 5 节。
- **P2 签名核验只要求「任意 Developer ID」，没有锁定团队 ID。** `release.sh:121-123`，而 install.sh 要求团队是 `LTLULSL8A2`。触发：`CODESIGN_IDENTITY` 选到了另一个团队的证书。影响：发版通过，但用户用 install.sh 安装时失败。建议：在要求里加上 `certificate leaf[subject.OU] = "LTLULSL8A2"`。
- **P2 可追溯性偏弱，而且只在开始时检查一次工作区是否干净。** `build-app.sh:56` 和 `release.sh:118` 只记 7 位短 SHA；`release.sh:35` 只在开始时查一次 `git status`。在 AGENTS 的多 worker 同仓模式下，构建过程中有别的 worker 改了文件，也不会被发现。建议：写入完整 SHA，同时写入 Rust、Xray、底包的固定值；签名前再检查一次 `git status --porcelain` 和 HEAD 有没有变。

## 5. 测试有效性

**结论：单元层很密，但关键路径没有真组件测试，而且有一批假绿。** CI 全绿是实测的，但不能证明生命周期正确。

- **P1（读代码确认）生命周期没有任何真组件测试。** 唯一的真 VM 门禁 `m1-gate.sh` 的 L2 只覆盖新建、启动、出口、VirtioFS、剪贴板，不覆盖重置、升级、绑定、重启、删除，也没有操作中途 `kill -9`（已 grep 确认）。控制协议里也没有生命周期命令（`ControlProtocol.swift:26-39`），所以这些路径根本没法自动化。所有生命周期测试都是 store 级的，用字符串代替磁盘（`"old-disk"`），加上 `FakeHost`。影响：这正是 4 轮审查都靠人眼找交错问题的根源。建议：做第 2 节第 0 步的崩溃注入工具；再加一个仅调试构建可用的无头入口（`--lifecycle-harness`，或 Debug 构建才有的控制命令），让 m1-gate L2 跑「建账号 → 绑定 → 升级 → 恢复阶段 kill -9 → 重新启动」。
- **P1（读代码确认）约 28 处断言是在 grep 源码文本。** 比如 `UXSnapshotTests.swift:215-218` 的 `testResetStagesDisksBeforeSavingConfiguration`，名字说的是「先暂存磁盘再存配置」，实际只断言源码里出现了 `recoverInterruptedReset` 这个标识符；`:189-194` 的绑定测试也只断言字符串存在（`attachment = nil` 等）；`V012HostTests.swift:23-33` 断言 `.disabled(!model.canCreateAccount)` 这段文本存在。分布：UXSnapshot 16 处、V012Host 5 处、V014UI 5 处、Issue6 3 处。影响：任何恰好包含这些字符串的实现都能通过；把它们当作「修前失败 → 修后通过」的证据是无效的。建议：涉及生命周期和隔离的几条改成行为测试（用 checkpoint 断言顺序），其余可以删掉，或者降级为 lint。
- **P2 L3 快照从来不做比对。** `UXSnapshotTests.swift:546-553` 在非更新模式下只断言 PNG 存在、宽高大于 0。影响：任何 UI 回归都不会让它变红，AGENTS「改 UI 必须同步快照」没有强制力。建议：在固定的 CI 镜像上做带容差的像素比对或感知哈希比对，至少要比较尺寸和布局框。
- **P2 部分矩阵是字面量，不是生成的。** `UXMatrixTests.swift:160-179` 的 node-binding 矩阵是手写的行，`fixedNodePublished` 不是由代码算出来的；`:126-152` 的 account-operation 矩阵只测了内存许可，漏了 `.delete`，也没覆盖磁盘挂起状态（resetPending、bindingPending、upgradeState、lifecycleBlock）。建议：由真正的门控函数生成，并且覆盖磁盘状态。

## 6. UI 与 docs/ux 一致性、可维护性

**结论：设置页和节点表单按规格驱动，做得好；其余面没有矩阵约束，核心类是上帝对象。**

- **P2 矩阵只覆盖设置页、节点表单和确认文案**（`UI/Specs/` 下只有两个 Spec）。最大的 UI 面（`Tabs.swift` 715 行：概览和账号菜单；`RootView.swift` 595 行；偏好设置）只有截图没有 L2 矩阵，截图又不做比对（见第 5 节）。所以概览和菜单的状态变化实际上没有护栏。建议：给概览和账号菜单抽出 `OverviewSpec`，由 `(txn 状态, vmState, base 状态)` 派生。
- **P2 职责混杂、逻辑重复。** `AccountRuntime.swift`（995 行）同时管 VM 生命周期、网络武装、文件夹、剪贴板、UpgradeHost 和显示；`AppModel.swift`（892 行）；`NodeSheet.swift`（1023 行，后台探测逻辑和 View 混在一起）。生命周期门控在 5 处以上重复，见第 2 节。建议：随重构拆出 `AccountTxn`、`NetworkArming`、`FolderShares`，把 `NodeWizard` 移出 View 文件。
- **P2 文档漂移。** `docs/contracts/storage-layout.md` 停在 v0.1.2，第 2 节列出的工件都不在里面；`README.md:21` 还写着下载 `cchouse-v0.1.4-arm64.dmg`（当前是 0.1.6）。

---

## 建议的重构/修复路线

**先修（v0.1.7 内，都是局部改动，不依赖重构）：**
1. 换节点事务化（P1，第 2 节）：复用 BindingIntent 和 `finishBinding`，大约 100 行。它直接关系到「每账号固定出口」这个产品承诺。
2. create 和 delete 改成「改名即提交」（两个 P2，第 2 节），加上启动清扫；`taken` 改为看目录列表。
3. 发布口闭环（P1，第 4 节）：tag、上传、回读校验都放进 `release.sh`，同时锁定团队 ID。
4. 生命周期相关的源码 grep 测试换成行为测试（P1，第 5 节，只改 reset 和绑定那几条）。
5. 「真实上一版底包 → 升级」的发版验证（P1，第 4 节）：如果无头工具在 0.1.7 赶不上，至少要做一次人工真机演练并留截图，并在发布说明里如实写明这一项是手工验证。

**要重构的**：第 2 节的 0–5 步。顺序是先做崩溃注入工具（第 0 步），再做 `AccountTxn` 和强制许可（第 1 步），然后统一日志（第 2 步），会话内恢复（第 4 步），UI 门控派生（第 5 步）。重构期间冻结新的生命周期功能和新的磁盘工件。

**v0.1.7 应该在重构前发布吗？应该，但有前提。** 理由：
- 97e3e76 修的问题多数是已发布版本就有的，0.1.6 的用户现在就暴露在这些问题下，早发早止损。
- 这次审查没有发现隔离被突破或静默丢数据的 P0。剩下的已知问题都会失败关闭，而上面「先修」的 1–4 项都是局部小改动。
- 重构至少要 1–2 周，自身也带风险。先发一个稳定版本，正好给日志迁移提供一个固定的旧格式基线。

前提：按 AGENTS 门禁 #4（盲审 P0/P1 零豁免），上面的 P1 要先修完再复审；0.1.7 不要再引入新的日志格式（`.creating-` 和 `.deleting-` 前缀除外）。另外，如果连一次真机生命周期演练（建账号 → 绑定 → 升级 → 恢复阶段 kill -9 → 重新启动）都做不了，就应该推迟发版。
