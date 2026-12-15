# 隔离容器「环境」与底座「系统组件」术语规格（#461）

**已确认** · 基线 `origin/main` @ `caaa36ed85e6c3623ebf37c6a46144b143ab3029` · [需求](https://github.com/nana-fox/cchouse/issues/461)

本规格面向后续全量文案切换单，目标是将客户端中表示本地隔离容器的「账号 / 账号环境」统一改为「环境」，与容器内登录的「Claude 账号」彻底解耦；同时将底座镜像残留的「运行环境」统一收口为「系统组件」。本文仅规定用户可见文案与验收材料，不改数据格式、不迁历史数据、不破 CLI/协议契约。

> 前置解耦说明：本单（#461）已完成 4 处硬编码中文错误文案匹配的结构化重构（`GuestChannel`/`GuestDisplayView`/`GuestIME`、`AppModel` 启动恢复分类、`BackupSheets` 陈旧令牌死分支清理、`Maintenance` 诊断 `node_missing` 新旧双词兼容），后续按本文逐行改文案时不会触发逻辑退化。

---

## 1. 概念边界、高频入口与防撞词规则

### 1.1 四类概念边界

| 概念 | 统一用语 | 英文（`README.en.md`） | 说明 |
|---|---|---|---|
| 本地隔离容器 | **环境**（首次介绍可称「隔离环境」） | `environment`（复数 `environments`） | 原「账号」「账号环境」一律收口为「环境」，避免「账号环境」冗余叠词 |
| 底座虚拟机镜像 | **系统组件**（首次可注「cchouse 系统组件」，技术说明可称「基础镜像」） | `system components` / `base image` | 原「运行环境」全部收口为「系统组件」；**Claude Code 保持单列**，不并入「系统组件」 |
| Anthropic 账户 | **Claude 账号** / **Claude 订阅账号** | `Claude account` / `Claude accounts` | 保留不变，明确「在独立环境里登录 Claude 账号」的层级关系 |
| 平台自身账户声明 | **无云端账号** / **无需注册 cchouse 账号** | `No cchouse account` | 保留不变，说明产品免注册、无云端账号 |

### 1.2 高频 UI 入口总表

| 位置 | 原文 | 新文 |
|---|---|---|
| 侧边栏分组标题 | `账号` | `环境` |
| 侧边栏新建按钮 | `+ 新建账号`（`Text("新建账号")`） | `+ 新建环境`（`Text("新建环境")`） |
| 顶部菜单栏 | `账号 → 新建账号… / 从备份恢复账号…` | `环境 → 新建环境… / 从备份恢复环境…` |
| 状态栏汇总 / 空列表 | `N 个账号在线` / `暂无账号` | `N 个环境在线` / `暂无环境` |
| 环境「…」更多菜单 | `设为命令行默认账号` / `重启账号` / `重置账号…` / `删除账号…` | `设为命令行默认环境` / `重启环境` / `重置环境…` / `删除环境…` |
| 工作区关机占位 | `账号已关机` | `环境已关机` |
| 概览卡片标题 | `Claude 账号` | `Claude 账号`（**保留**，指登录态） |

### 1.3 防撞词 / 防叠词与语义精度规则（强制执行）

1. **`DesktopAppSpec` 底座更新提示**：`baseUpdating` 改为 `所有环境关机后，系统组件会自动完成更新`（明确要求「关机」而非「关闭窗口」，且不出现「运行环境」）。
2. **`NodeSheet` 表单标签与自动编号**：
   - 新建向导表单标签（`NodeSheet.swift:468`）**保留** `名称`（弹窗标题已是「新建环境」，不再重复）；重命名页（`RenameAccountSheet.swift:25–26`）与恢复页（`BackupSheets.swift:531–532`）使用 `环境名称`。
   - 自动编号（`NodeSheet.swift:159–160`）改为 `环境 \(n)`，且 **`while existing.contains("环境 \(n)")` 去重条件与返回值必须同步修改**；保留 `AccountID.make(forDisplayName:taken:)` 的拼音转换与 `account-N` 兜底逻辑，并补充旧名（如 `账号 1`）与新名（`环境 N`）共存的单元测试。
3. **`AccountBackupCoordinator` 恢复空名兜底**：`suggestedDisplayName`（`AccountBackupCoordinator.swift:655`）空名兜底改为 `恢复的环境`（避免拼接 `（恢复）` 后出现「已恢复环境（恢复）」叠词）。
4. **`ExtensionsSpec` 确认标签**：`HostConnectConfirmationSpec.accountLabel`（`ExtensionsSpec.swift:476`）改为 `目标环境：\(accountDisplayName)`（避免默认名 `环境 1` 拼出「环境 环境 1」叠词）。
5. **`AccountStore` 核实提示**：`mediaBackupPermissionDenied`（`AccountStore.swift:64–65`）润色为：`committed ? "新状态已生效" : "已恢复到操作前状态"`，整句改为 `环境 \(id) 的当前数据已核实，\(settlement)。清理已确认的旧备份时权限不足。请在访达中查看备份目录，解除阻碍后重启 cchouse 重试。环境暂不可用。`（避免机械替换成「环境的当前环境」）。
6. **`AccountStatusSpec` 状态栏计数语义**：`statusBarTitle`（`AccountStatusSpec.swift:61`）改为 `\(online) 个环境在线`，**严格保持仅统计绿点（`.online`）且断网项（`.disconnected`）优先展示**，不得改为运行中 VM 总数。
7. **`Command.swift` 按次选号**：`cch-claude` 帮助行（`Command.swift:24`）中的「按次选号」改为「按次指定环境」。

---

## 2. 界面与规格逐文件清单（`app/Sources/CCHouseKit/UI/**`）

以下 Swift 文件路径相对 `app/Sources/`，行号取基线 `origin/main` @ `caaa36e`。同一行多处展示字面量拆行列出；纯开发注释不作为用户可见文本变更项（实现时可按需随手同步）。

### 2.1 视图文件（`CCHouseKit/UI/*.swift`）

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `CCHouseKit/UI/BackupSheets.swift:103` | `导出账号备份` | `导出环境备份` | 改 | 导出弹窗标题 |
| `CCHouseKit/UI/BackupSheets.swift:122` | `账号：\(rt.config.displayName)` | `环境：\(rt.config.displayName)` | 改 | 导出摘要当前对象 |
| `CCHouseKit/UI/BackupSheets.swift:237` | `在其他设备的 cchouse 中按 ⇧⌘R，或从菜单栏选择「账号 → 从备份恢复账号…」，粘贴链接并输入密码。` | `在其他设备的 cchouse 中按 ⇧⌘R，或从菜单栏选择「环境 → 从备份恢复环境…」，粘贴链接并输入密码。` | 改 | 与顶部菜单栏名称同步 |
| `CCHouseKit/UI/BackupSheets.swift:435` | `账号环境未返回有效的浏览器暂停令牌` | —（已于 #461 删除） | 删 | 陈旧死分支已在 #461 清理 |
| `CCHouseKit/UI/BackupSheets.swift:531` | `账号名称` | `环境名称` | 改 | 恢复页表单标签（§1.3 规则 2） |
| `CCHouseKit/UI/BackupSheets.swift:532` | `账号名称` | `环境名称` | 改 | 恢复页输入框占位 |
| `CCHouseKit/UI/BackupSheets.swift:619` | `前往账号` | `前往环境` | 改 | 恢复完成兜底按钮 |
| `CCHouseKit/UI/DesktopAppWorkspace.swift:35` | `仅更新账号「\(account)」中的应用。\n\(current) → \(target)` | `仅更新环境「\(account)」中的应用。\n\(current) → \(target)` | 改 | 桌面应用单环境更新确认 |
| `CCHouseKit/UI/Dialogs.swift:8` | `账号目录「\(directory)」与其中的账号「\(account)」不匹配。请在访达中核对原件。` | `环境目录「\(directory)」与其中的环境「\(account)」不匹配。请在访达中核对原件。` | 改 | 目录归属冲突提示 |
| `CCHouseKit/UI/Dialogs.swift:10` | `账号「\(id)」已锁定为独立网络，当前网络配置不一致。请恢复原有的网络配置。` | `环境「\(id)」已锁定为独立网络，当前网络配置不一致。请恢复原有的网络配置。` | 改 | 独立网络锁定校验 |
| `CCHouseKit/UI/Dialogs.swift:17` | `请为独立网络账号填写网络地址。` | `请为独立网络环境填写网络地址。` | 改 | 独立网络配置校验 |
| `CCHouseKit/UI/Dialogs.swift:84` | `将清空账号内文件和登录状态，保留网络配置和项目文件夹授权。` | `将清空环境内文件和登录状态，保留网络配置和项目文件夹授权。` | 改 | 重置确认说明（保留 `DesktopAppUX.backupExclusions` 拼接） |
| `CCHouseKit/UI/Dialogs.swift:86` | `此账号及其中的文件将永久删除，不可恢复。Mac 上已授权的项目文件夹会保留。` | `此环境及其中的文件将永久删除，不可恢复。Mac 上已授权的项目文件夹会保留。` | 改 | 删除确认说明 |
| `CCHouseKit/UI/Dialogs.swift:88` | `此账号的扩展设置已损坏，经核对属于此账号。` | `此环境的扩展设置已损坏，经核对属于此环境。` | 改 | 损坏扩展设置修复确认 |
| `CCHouseKit/UI/Dialogs.swift:89` | `修复会停用此账号的全部扩展，随后删除此账号及其中的文件。只清理此账号的扩展凭据，其他账号不受影响。` | `修复会停用此环境的全部扩展，随后删除此环境及其中的文件。只清理此环境的扩展凭据，其他环境不受影响。` | 改 | 损坏扩展设置修复范围说明 |
| `CCHouseKit/UI/Dialogs.swift:92` | `需要恢复账号` | `需要恢复环境` | 改 | 启动恢复异常弹窗标题 |
| `CCHouseKit/UI/ExtensionsSheet.swift:183` | `\(ExtensionsSheetSpec.updateFailed)。账号正在执行其他操作。` | `\(ExtensionsSheetSpec.updateFailed)。环境正在执行其他操作。` | 改 | 扩展更新忙时提示 |
| `CCHouseKit/UI/NodeSheet.swift:159` | `账号 \(n)`（去重条件） | `环境 \(n)` | 改 | 自动编号去重与返回同步（§1.3 规则 2） |
| `CCHouseKit/UI/NodeSheet.swift:160` | `账号 \(n)`（返回值） | `环境 \(n)` | 改 | 自动编号默认名（§1.3 规则 2） |
| `CCHouseKit/UI/NodeSheet.swift:167` | `已有同名账号「\(t)」，换一个名称吧` | `已有同名环境「\(t)」，换一个名称吧` | 改 | 重名实时校验 |
| `CCHouseKit/UI/NodeSheet.swift:360` | `正在创建账号环境…` | `正在创建环境…` | 改 | 精简「账号环境」 |
| `CCHouseKit/UI/NodeSheet.swift:361` | `正在启动账号…` | `正在启动环境…` | 改 | 创建后启动阶段 |
| `CCHouseKit/UI/NodeSheet.swift:468` | `名称` | `名称` | 保留 | 新建页表单标签不叠词（§1.3 规则 2） |
| `CCHouseKit/UI/PreferencesSheet.swift:80` | `运行环境` | `系统组件` | 改 | 底座镜像统一收口为「系统组件」 |
| `CCHouseKit/UI/PreferencesSheet.swift:81` | `缺少运行环境，暂无法新建、恢复或重置账号` | `缺少系统组件，暂无法新建、恢复或重置环境` | 改 | 同上 |
| `CCHouseKit/UI/PreferencesSheet.swift:82` | `准备运行环境…` | `准备系统组件…` | 改 | 按钮文案同步 |
| `CCHouseKit/UI/PreferencesSheet.swift:193` | `在 Mac 终端启动账号里的 Claude Code` | `在 Mac 终端启动环境里的 Claude Code` | 改 | CLI 入口副标题 |
| `CCHouseKit/UI/RenameAccountSheet.swift:24` | `重命名账号` | `重命名环境` | 改 | 弹窗标题 |
| `CCHouseKit/UI/RenameAccountSheet.swift:25` | `账号名称` | `环境名称` | 改 | 重命名页表单标签（§1.3 规则 2） |
| `CCHouseKit/UI/RenameAccountSheet.swift:26` | `账号名称` | `环境名称` | 改 | 重命名页占位 |
| `CCHouseKit/UI/RenameAccountSheet.swift:29` | `仅修改显示名称，终端命令与账号数据保持不变。` | `仅修改显示名称，终端命令与环境数据保持不变。` | 改 | 重命名说明 |
| `CCHouseKit/UI/RenameAccountSheet.swift:69` | `账号名称已变化，请关闭后重试` | `环境名称已变化，请关闭后重试` | 改 | 并发修改冲突 |
| `CCHouseKit/UI/RenameAccountSheet.swift:86` | `账号配置已变化，请关闭后重试` | `环境配置已变化，请关闭后重试` | 改 | `staleConfig` |
| `CCHouseKit/UI/RenameAccountSheet.swift:88` | `账号已不存在` | `环境已不存在` | 改 | `notFound` |
| `CCHouseKit/UI/RenameAccountSheet.swift:90` | `账号正在执行其他操作，暂无法重命名` | `环境正在执行其他操作，暂无法重命名` | 改 | 事务忙时拒绝 |
| `CCHouseKit/UI/RootView.swift:84` | `账号` | `环境` | 改 | 侧栏分组标题 |
| `CCHouseKit/UI/RootView.swift:97` | `新建账号` | `新建环境` | 改 | 侧栏 `+ 新建环境` 按钮 |
| `CCHouseKit/UI/RootView.swift:275` | `重启账号` | `重启环境` | 改 | 按钮 tooltip |
| `CCHouseKit/UI/RootView.swift:286` | `正在准备运行环境…` | `正在准备系统组件…` | 改 | 顶部横幅准备中 |
| `CCHouseKit/UI/RootView.swift:286` | `运行环境未就绪，暂无法新建、恢复或重置账号。` | `系统组件未就绪，暂无法新建、恢复或重置环境。` | 改 | 顶部横幅未就绪 |
| `CCHouseKit/UI/RootView.swift:291` | `准备运行环境…` | `准备系统组件…` | 改 | 顶部横幅按钮 |
| `CCHouseKit/UI/RootView.swift:344` | `cch claude 使用此账号` | `cch claude 使用此环境` | 改 | 默认徽标 tooltip |
| `CCHouseKit/UI/RootView.swift:588` | `重启账号` | `重启环境` | 改 | 启动失败重连 tooltip |
| `CCHouseKit/UI/Tabs.swift:54` | `备份恢复未完成，登录状态可能不完整。需要重新恢复时，从账号菜单删除后再恢复。` | `备份恢复未完成，登录状态可能不完整。需要重新恢复时，从环境菜单删除后再恢复。` | 改 | 恢复未完成提示 |
| `CCHouseKit/UI/Tabs.swift:162` | `Claude 账号` | `Claude 账号` | 保留 | Anthropic 账户卡片标题（§1.1） |
| `CCHouseKit/UI/Tabs.swift:502` | `请先启动账号，再检测网络。` | `请先启动环境，再检测网络。` | 改 | 概览网络检测前置 |
| `CCHouseKit/UI/Tabs.swift:530` | `在账号内使用与 Mac 相同的绝对路径（支持 Git worktree）` | `在环境内使用与 Mac 相同的绝对路径（支持 Git worktree）` | 改 | 同路径挂载说明 |
| `CCHouseKit/UI/Tabs.swift:794` | `账号已关机` | `环境已关机` | 改 | 关机占位标题 |
| `CCHouseKit/UI/Tabs.swift:1012` | `首次运行 Claude Code 时，在终端按回车接受默认主题，再选择已有的 Claude 订阅账号登录，等待内置浏览器自动打开即可。` | `首次运行 Claude Code 时，在终端按回车接受默认主题，再选择已有的 Claude 订阅账号登录，等待内置浏览器自动打开即可。` | 保留 | 指 Anthropic 的 Claude 订阅账号（§1.1） |

### 2.2 界面规格文件（`CCHouseKit/UI/Specs/*.swift`）

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `CCHouseKit/UI/Specs/AccountMenuSpec.swift:16` | `设为命令行默认账号` | `设为命令行默认环境` | 改 | 环境「…」菜单 |
| `CCHouseKit/UI/Specs/AccountMenuSpec.swift:18` | `重启账号` | `重启环境` | 改 | 环境「…」菜单 |
| `CCHouseKit/UI/Specs/AccountMenuSpec.swift:22` | `重置账号…` | `重置环境…` | 改 | 环境「…」菜单 |
| `CCHouseKit/UI/Specs/AccountMenuSpec.swift:23` | `删除账号…` | `删除环境…` | 改 | 环境「…」菜单 |
| `CCHouseKit/UI/Specs/AccountStatusSpec.swift:61` | `\(online) 个账号在线` | `\(online) 个环境在线` | 改 | 状态栏标题（保留仅计绿点与断网优先，§1.3 规则 6） |
| `CCHouseKit/UI/Specs/AccountTxnStatus.swift:4` | `正在创建账号…` | `正在创建环境…` | 改 | 事务状态 |
| `CCHouseKit/UI/Specs/AccountTxnStatus.swift:5` | `正在删除账号…` | `正在删除环境…` | 改 | 事务状态 |
| `CCHouseKit/UI/Specs/AccountTxnStatus.swift:7` | `正在重置账号…` | `正在重置环境…` | 改 | 事务状态 |
| `CCHouseKit/UI/Specs/AccountTxnStatus.swift:8` | `正在重启账号…` | `正在重启环境…` | 改 | 事务状态 |
| `CCHouseKit/UI/Specs/BackupSheetSpec.swift:15` | `新建账号` | `新建环境` | 改 | 入口弹窗标题 |
| `CCHouseKit/UI/Specs/BackupSheetSpec.swift:17` | `恢复账号` | `恢复环境` | 改 | 入口弹窗恢复态标题 |
| `CCHouseKit/UI/Specs/BackupSheetSpec.swift:17` | `返回新建账号` | `返回新建环境` | 改 | 返回按钮提示与旁白 |
| `CCHouseKit/UI/Specs/BackupSheetSpec.swift:43` | `前往账号` | `前往环境` | 改 | 部分恢复主按钮 |
| `CCHouseKit/UI/Specs/BackupSheetSpec.swift:54` | `仅备份账号配置和已有登录状态，其他文件请另存。` | `仅备份环境配置和已有登录状态，其他文件请另存。` | 改 | 导出范围说明 |
| `CCHouseKit/UI/Specs/BackupSheetSpec.swift:55` | `仅备份账号配置和已有登录状态（含加密的网络凭据），其他文件请另存。` | `仅备份环境配置和已有登录状态（含加密的网络凭据），其他文件请另存。` | 改 | 含网络凭据的导出范围说明 |
| `CCHouseKit/UI/Specs/BackupSheetSpec.swift:80` | `账号正在关机，请稍候。` | `环境正在关机，请稍候。` | 改 | 导出忙时拒绝 |
| `CCHouseKit/UI/Specs/ClaudeCardSpec.swift:57` | `Claude Code 账号` | `Claude Code 账号` | 保留 | 指已登录的 Claude Code 账户（§1.1） |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:144` | `重启账号后可用` | `重启环境后可用` | 改 | 桌面应用行状态 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:145` | `账号内存不足` | `环境内存不足` | 改 | 桌面应用行状态 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:181` | `账号已关机` | `环境已关机` | 改 | 桌面应用行状态 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:219` | `这个账号建得较早，暂时装不了` | `这个环境建得较早，暂时装不了` | 改 | 旧镜像兼容提示 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:220` | `可先导出备份，再恢复到新账号以使用桌面应用。` | `可先导出备份，再恢复到新环境以使用桌面应用。` | 改 | 旧镜像迁移引导 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:221` | `新建账号后可安装` | `新建环境后可安装` | 改 | 无环境时的目录引导 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:222` | `现有账号建得较早，新建或恢复账号后可安装` | `现有环境建得较早，新建或恢复环境后可安装` | 改 | 全旧环境时的目录引导 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:223` | `运行环境更新中，关闭所有账号后自动完成` | `所有环境关机后，系统组件会自动完成更新` | 改 | 防歧义「关机 vs 关窗」并收口「系统组件」（§1.3 规则 1） |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:224` | `运行环境更新失败，请重试` | `系统组件更新失败，请重试` | 改 | 底座更新失败 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:225` | `Mac 空间不足，运行环境更新已暂停` | `Mac 空间不足，系统组件更新已暂停` | 改 | 底座更新空间不足前缀 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:243` | `启动账号后自动更新，之后可安装` | `启动环境后自动更新，之后可安装` | 改 | 关机环境自动升级提示 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:244` | `重启账号后可安装` | `重启环境后可安装` | 改 | 运行中环境重启升级提示 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:247` | `账号内系统文件被改过，已跳过自动更新` | `环境内系统文件被改过，已跳过自动更新` | 改 | 升级跳过原因 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:250` | `账号磁盘与桌面应用登记不一致，请关机后导出备份，再恢复到新账号。` | `环境磁盘与桌面应用登记不一致，请关机后导出备份，再恢复到新环境。` | 改 | 磁盘不一致告警 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:252` | `账号磁盘与桌面应用登记不一致，请先将此账号关机再导出备份。` | `环境磁盘与桌面应用登记不一致，请先将此环境关机再导出备份。` | 改 | 在线导出拒绝 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:253` | `加密备份不含桌面应用资料、服务扩展数据和账号内的其他文件，请先另存。` | `加密备份不含桌面应用资料、服务扩展数据和环境内的其他文件，请先另存。` | 改 | 备份排除范围 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:254` | `所有账号将移除此应用，账号内的应用资料会保留。` | `所有环境将移除此应用，环境内的应用资料会保留。` | 改 | 移除桌面应用确认 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:255` | `应用可访问此账号环境中的浏览器、Claude Code 数据及已授权的项目文件夹。` | `应用可访问此环境中的浏览器、Claude Code 数据及已授权的项目文件夹。` | 改 | 精简「账号环境」 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:256` | `需要重启此账号以增加内存，请先保存工作。` | `需要重启此环境以增加内存，请先保存工作。` | 改 | 内存升级提示 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:262` | `首次安装会先更新系统组件（约 1 分钟）。` | `首次安装会先更新系统组件（约 1 分钟）。` | 保留 | 已使用「系统组件」 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:290` | `无法确认桌面应用已退出，请先将此账号关机再导出。` | `无法确认桌面应用已退出，请先将此环境关机再导出。` | 改 | 导出前关机要求 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:320` | `账号内空间不足（需 \(formatGB(bytes))）` | `环境内空间不足（需 \(formatGB(bytes))）` | 改 | 环境磁盘字节不足 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:321` | `请在此账号的终端或浏览器中清理不需要的文件，释放后会自动复查并可重试。` | `请在此环境的终端或浏览器中清理不需要的文件，释放后会自动复查并可重试。` | 改 | 清理引导 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:325` | `账号内可用文件数不足（需 \(inodes) 个）` | `环境内可用文件数不足（需 \(inodes) 个）` | 改 | inode 不足 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:326` | `请在此账号的终端中删除大量小文件或临时目录，释放后会自动复查并可重试。` | `请在此环境的终端中删除大量小文件或临时目录，释放后会自动复查并可重试。` | 改 | inode 清理引导 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:330` | `账号内空间不足（需 \(formatGB(bytes))，\(inodes) 个可用文件数）` | `环境内空间不足（需 \(formatGB(bytes))，\(inodes) 个可用文件数）` | 改 | 字节与 inode 均不足 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:331` | `请在此账号的终端或浏览器中清理不需要的文件与缓存目录，释放后会自动复查并可重试。` | `请在此环境的终端或浏览器中清理不需要的文件与缓存目录，释放后会自动复查并可重试。` | 改 | 清理引导 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:341` | `未能读取账号内可用空间，请确认账号运行正常或重启账号，恢复后会自动复查并可重试。` | `未能读取环境内可用空间，请确认环境运行正常或重启环境，恢复后会自动复查并可重试。` | 改 | 空间检测失败 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:356` | `重启账号后可用` | `重启环境后可用` | 改 | 动作错误 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:357` | `账号内空间不足，请在此账号的终端或浏览器中清理不需要的文件后重试` | `环境内空间不足，请在此环境的终端或浏览器中清理不需要的文件后重试` | 改 | 动作错误 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:358` | `登录钥匙环不可用，请重启此账号` | `登录钥匙环不可用，请重启此环境` | 改 | 动作错误 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:360` | `账号操作进行中` | `环境操作进行中` | 改 | 动作错误 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:365` | `空间检测失败，请确认磁盘与账号状态正常后重试` | `空间检测失败，请确认磁盘与环境状态正常后重试` | 改 | 动作错误 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:366` | `账号操作进行中` | `环境操作进行中` | 改 | 动作错误 |
| `CCHouseKit/UI/Specs/ExtensionsSpec.swift:216` | `所有账号将停用此扩展，已有数据会保留。` | `所有环境将停用此扩展，已有数据会保留。` | 改 | 移除服务扩展确认 |
| `CCHouseKit/UI/Specs/ExtensionsSpec.swift:294` | `账号操作进行中` | `环境操作进行中` | 改 | 扩展行门禁兜底 |
| `CCHouseKit/UI/Specs/ExtensionsSpec.swift:299` | `上次接入中断，无法确定账号。请先核对本机 Claude Code 设置。确认无需保留后，在终端运行 cch plugin unuse。` | `上次接入中断，无法确定环境。请先核对本机 Claude Code 设置。确认无需保留后，在终端运行 cch plugin unuse。` | 改 | 中断接入指引 |
| `CCHouseKit/UI/Specs/ExtensionsSpec.swift:415` | `重启账号后可用` | `重启环境后可用` | 改 | 扩展行状态 |
| `CCHouseKit/UI/Specs/ExtensionsSpec.swift:421` | `这个账号建得较早，暂时用不了扩展` | `这个环境建得较早，暂时用不了扩展` | 改 | 旧环境扩展不可用 |
| `CCHouseKit/UI/Specs/ExtensionsSpec.swift:476` | `账号 \(accountDisplayName)` | `目标环境：\(accountDisplayName)` | 改 | 避免「环境 环境 1」叠词（§1.3 规则 4） |
| `CCHouseKit/UI/Specs/ExtensionsSpec.swift:478` | `新会话将使用账号「\(accountDisplayName)」的 \(pluginName)。原设置会自动备份，断开后恢复。` | `新会话将使用环境「\(accountDisplayName)」的 \(pluginName)。原设置会自动备份，断开后恢复。` | 改 | 接入本机 Claude Code 确认 |
| `CCHouseKit/UI/Specs/NodeSheetSpec.swift:59` | `新建账号` | `新建环境` | 改 | 新建向导标题 |
| `CCHouseKit/UI/Specs/OnboardingSpec.swift:51` | `新建账号` | `新建环境` | 改 | 欢迎页主按钮 |
| `CCHouseKit/UI/Specs/OnboardingSpec.swift:89` | `多个 Claude 账号，同时在线不串号` | `多个 Claude 账号，同时在线不串号` | 保留 | 指 Anthropic 的 Claude 账号（§1.1） |
| `CCHouseKit/UI/Specs/OnboardingSpec.swift:95` | `支持为每个账号单独设置出口，断开时自动暂停联网。` | `支持为每个环境单独设置出口，断开时自动暂停联网。` | 改 | 引导页网络隔离说明 |
| `CCHouseKit/UI/Specs/OnboardingSpec.swift:114` | `每个账号可单独设置出口，请核对 IP；断开时暂停联网。` | `每个环境可单独设置出口，请核对 IP；断开时暂停联网。` | 改 | 引导页独立网络说明 |

---

## 3. 应用核心层与底层核心库逐文件清单（`app/Sources/CCHouseKit/*.swift` 与 `app/Sources/CCHCore/*.swift`）

### 3.1 `CCHouseKit/*.swift`

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `CCHouseKit/AccountBackupCoordinator.swift:58` | `正在准备账号环境…` | `正在准备环境…` | 改 | 导出进度 |
| `CCHouseKit/AccountBackupCoordinator.swift:118` | `正在创建隔离账号磁盘…` | `正在创建隔离环境磁盘…` | 改 | 恢复进度 |
| `CCHouseKit/AccountBackupCoordinator.swift:119` | `正在离线启动新账号环境…` | `正在离线启动新环境…` | 改 | 恢复进度 |
| `CCHouseKit/AccountBackupCoordinator.swift:206` | `账号环境内的服务版本已过期，请先重启该账号后再导出备份。` | `环境内的服务版本已过期，请先重启该环境后再导出备份。` | 改 | 导出前置校验 |
| `CCHouseKit/AccountBackupCoordinator.swift:210` | `内置浏览器暂停已超时或账号环境中途重启，导出已中止，未生成备份文件。` | `内置浏览器暂停已超时或环境中途重启，导出已中止，未生成备份文件。` | 改 | 租约失效 |
| `CCHouseKit/AccountBackupCoordinator.swift:213` | `导出已中止，账号环境已关机。未能确认浏览器已暂停，请重试导出。` | `导出已中止，环境已关机。未能确认浏览器已暂停，请重试导出。` | 改 | 暂停浏览器失败且已关机 |
| `CCHouseKit/AccountBackupCoordinator.swift:215` | `账号环境已关机。` | `环境已关机。` | 改 | 清理失败关机结果 |
| `CCHouseKit/AccountBackupCoordinator.swift:215` | `未能确认账号环境已关机，账号操作仍被锁定。` | `未能确认环境已关机，环境操作仍被锁定。` | 改 | 清理失败未确认关机 |
| `CCHouseKit/AccountBackupCoordinator.swift:218` | `未能确认临时账号环境已关机，导出已中止，账号操作仍被锁定。` | `未能确认临时环境已关机，导出已中止，环境操作仍被锁定。` | 改 | 临时环境未确认关机 |
| `CCHouseKit/AccountBackupCoordinator.swift:222` | `账号 ID 格式无效，只能包含小写字母、数字和连字符。` | `环境 ID 格式无效，只能包含小写字母、数字和连字符。` | 改 | ID 校验（内部类型与目录仍保留） |
| `CCHouseKit/AccountBackupCoordinator.swift:224` | `账号 ID「\(id.rawValue)」已被占用，请修改后重试。` | `环境 ID「\(id.rawValue)」已被占用，请修改后重试。` | 改 | ID 占用 |
| `CCHouseKit/AccountBackupCoordinator.swift:230` | `可前往该账号查看；如需完整登录态，请删除该账号后重新从备份恢复。` | `可前往该环境查看；如需完整登录态，请删除该环境后重新从备份恢复。` | 改 | 部分恢复指引 |
| `CCHouseKit/AccountBackupCoordinator.swift:232` | `账号「\(name)」已创建，但登录态恢复已取消。\(tail)` | `环境「\(name)」已创建，但登录态恢复已取消。\(tail)` | 改 | 恢复取消 |
| `CCHouseKit/AccountBackupCoordinator.swift:234` | `账号「\(name)」已创建，但登录态恢复未完成：\(reason)\n\(tail)` | `环境「\(name)」已创建，但登录态恢复未完成：\(reason)\n\(tail)` | 改 | 恢复未完成 |
| `CCHouseKit/AccountBackupCoordinator.swift:324` | `账号正在执行其他操作，暂无法导出备份` | `环境正在执行其他操作，暂无法导出备份` | 改 | 导出忙时拒绝 |
| `CCHouseKit/AccountBackupCoordinator.swift:383` | `未找到当前账号的网络凭据，无法连同网络导出` | `未找到当前环境的网络凭据，无法连同网络导出` | 改 | 缺少网络凭据 |
| `CCHouseKit/AccountBackupCoordinator.swift:655` | `已恢复账号` | `恢复的环境` | 改 | 恢复空名兜底，避开「已恢复环境（恢复）」叠词（§1.3 规则 3） |
| `CCHouseKit/AccountBackupCoordinator.swift:811` | `账号环境的 Chromium 主版本（\(targetMajor)）低于备份来源版本（\(sourceMajor)），未导入登录态。` | `环境的 Chromium 主版本（\(targetMajor)）低于备份来源版本（\(sourceMajor)），未导入登录态。` | 改 | 浏览器版本降级保护 |
| `CCHouseKit/AccountBackupCoordinator.swift:813` | `账号环境内的服务版本已过期，未导入登录态。` | `环境内的服务版本已过期，未导入登录态。` | 改 | 服务过期 |
| `CCHouseKit/AccountBackupCoordinator.swift:815` | `内置浏览器暂停已超时或账号环境中途重启，无法确认登录状态已完整写入。` | `内置浏览器暂停已超时或环境中途重启，无法确认登录状态已完整写入。` | 改 | 写入中断 |
| `CCHouseKit/AccountBackupCoordinator.swift:833` | `无法获取账号恢复操作权限` | `无法获取环境恢复操作权限` | 改 | 事务租约失败 |
| `CCHouseKit/AccountBackupCoordinator.swift:1071` | `账号环境未在运行，无法执行命令` | `环境未在运行，无法执行命令` | 改 | 命令执行前置 |
| `CCHouseKit/AccountRuntime.swift:184` | `账号未响应` | `环境未响应` | 改 | 启动超时 |
| `CCHouseKit/AccountRuntime.swift:185` | `已绑定网络，账号未响应` | `已绑定网络，环境未响应` | 改 | 绑定后启动超时 |
| `CCHouseKit/AccountRuntime.swift:186` | `账号磁盘文件系统损坏` | `环境磁盘文件系统损坏` | 改 | 客机文件系统损坏 |
| `CCHouseKit/AccountRuntime.swift:338` | `账号环境已停止` | `环境已停止` | 改 | 运行态取消 |
| `CCHouseKit/AccountRuntime.swift:1071` | `账号环境当前运行模式与所需模式不一致` | `环境当前运行模式与所需模式不一致` | 改 | 启动模式冲突 |
| `CCHouseKit/AccountRuntime.swift:1080` | `账号环境当前运行模式与所需模式不一致` | `环境当前运行模式与所需模式不一致` | 改 | 启动模式冲突 |
| `CCHouseKit/AccountRuntime.swift:1096` | `请等待账号环境停止` | `请等待环境停止` | 改 | 关机中启动拒绝 |
| `CCHouseKit/AccountRuntime.swift:1162` | `该账号尚未绑定网络，请先点击「绑定网络」` | `该环境尚未绑定网络，请先点击「绑定网络」` | 改 | 未绑定启动拒绝 |
| `CCHouseKit/AccountRuntime.swift:1164` | `没有找到该账号的代理信息（\(store.secrets.kind.label)），请点击「更换」重新设置网络` | `没有找到该环境的代理信息（\(store.secrets.kind.label)），请点击「更换」重新设置网络` | 改 | 保留「代理信息」具体指代，且受 #461 `node_missing` 新旧双词覆盖 |
| `CCHouseKit/AccountRuntime.swift:1277` | `账号环境已停止` | `环境已停止` | 改 | 启动让渡中止 |
| `CCHouseKit/AccountRuntime.swift:1485` | `账号环境未能停止，请重启 cchouse` | `环境未能停止，请重启 cchouse` | 改 | 停机卡死 |
| `CCHouseKit/AccountRuntime.swift:1648` | `账号环境尚未停止，磁盘未更改` | `环境尚未停止，磁盘未更改` | 改 | 磁盘修改前置 |
| `CCHouseKit/AccountRuntime.swift:1694` | `账号环境未能停止，请重启 cchouse` | `环境未能停止，请重启 cchouse` | 改 | 生命周期拒绝 |
| `CCHouseKit/AccountRuntime.swift:1697` | `账号不存在` | `环境不存在` | 改 | 生命周期拒绝 |
| `CCHouseKit/AccountRuntime.swift:1698` | `账号操作已取消` | `环境操作已取消` | 改 | 生命周期拒绝 |
| `CCHouseKit/AccountRuntime.swift:1701` | `正在恢复账号环境` | `正在恢复环境` | 改 | 生命周期拒绝 |
| `CCHouseKit/AccountRuntime.swift:1703` | `正在恢复账号环境，请重启 cchouse` | `正在恢复环境，请重启 cchouse` | 改 | 生命周期拒绝 |
| `CCHouseKit/AccountRuntime.swift:1704` | `账号有未完成的操作，暂不可用` | `环境有未完成的操作，暂不可用` | 改 | 生命周期拒绝 |
| `CCHouseKit/AccountRuntime.swift:1719` | `账号环境异常停止` | `环境异常停止` | 改 | VM 异常退出前缀 |
| `CCHouseKit/AccountRuntime.swift:2146` | `网络连接未能及时重置，已暂停联网。请关机后重新启动账号。` | `网络连接未能及时重置，已暂停联网。请关机后重新启动环境。` | 改 | 网关撤流失败提示 |
| `CCHouseKit/AccountRuntime.swift:2443` | `没有找到该账号的代理信息（\(store.secrets.kind.label)）` | `没有找到该环境的代理信息（\(store.secrets.kind.label)）` | 改 | 受 #461 `node_missing` 新旧双词覆盖 |
| `CCHouseKit/AccountRuntime.swift:2522` | `请等账号环境启动或关机后再绑定网络` | `请等环境启动或关机后再绑定网络` | 改 | 绑定准入 |
| `CCHouseKit/AccountRuntime.swift:2526` | `账号正在执行其他操作` | `环境正在执行其他操作` | 改 | 绑定互斥 |
| `CCHouseKit/AccountRuntime.swift:2530` | `未找到正在运行的账号环境` | `未找到正在运行的环境` | 改 | 热绑定前置 |
| `CCHouseKit/AccountRuntime.swift:2773` | `暂时无法读取登录状态，请切换页面重试或重启账号` | `暂时无法读取登录状态，请切换页面重试或重启环境` | 改 | Claude 状态拉取重试耗尽 |
| `CCHouseKit/AccountRuntime.swift:2848` | `当前账号环境不支持「保持相同路径」` | `当前环境不支持「保持相同路径」` | 改 | 同路径能力检查 |
| `CCHouseKit/AccountRuntime.swift:2871` | `本次启动时文件夹不在原位置，重启账号环境后可用` | `本次启动时文件夹不在原位置，重启环境后可用` | 改 | 同路径挂载恢复 |
| `CCHouseKit/AccountRuntime.swift:2948` | `账号环境未运行，无法挂载备份目录` | `环境未运行，无法挂载备份目录` | 改 | 备份目录挂载前置 |
| `CCHouseKit/AccountStore.swift:40` | `账号目录 \(d) 与配置中的账号 \(c) 不一致，已拒绝加载` | `环境目录 \(d) 与配置中的环境 \(c) 不一致，已拒绝加载` | 改 | 目录/配置一致性 |
| `CCHouseKit/AccountStore.swift:41` | `请输入账号名称` | `请输入环境名称` | 改 | 空名校验 |
| `CCHouseKit/AccountStore.swift:43` | `已有同名账号「\(name)」，换一个名称吧` | `已有同名环境「\(name)」，换一个名称吧` | 改 | 重名校验 |
| `CCHouseKit/AccountStore.swift:45` | `账号 \(id) 已锁定使用独立网络。当前网络设置与锁定状态不一致，请恢复为独立网络` | `环境 \(id) 已锁定使用独立网络。当前网络设置与锁定状态不一致，请恢复为独立网络` | 改 | 独立网络锁校验 |
| `CCHouseKit/AccountStore.swift:46` | `账号 \(id) 有未完成的重置，暂不可用` | `环境 \(id) 有未完成的重置，暂不可用` | 改 | 未完成重置 |
| `CCHouseKit/AccountStore.swift:47` | `账号 \(id) 有未完成的网络绑定，暂不可用` | `环境 \(id) 有未完成的网络绑定，暂不可用` | 改 | 未完成绑定 |
| `CCHouseKit/AccountStore.swift:48` | `账号目录含旧版（v0.1.7 及更早）未完成操作的残留，已拒绝加载并保留原件` | `环境目录含旧版（v0.1.7 及更早）未完成操作的残留，已拒绝加载并保留原件` | 改 | 旧残留拒绝 |
| `CCHouseKit/AccountStore.swift:51` | `账号目录 \(name) 的大小写与 \(id) 不一致，请在访达中改为 \(id)。` | `环境目录 \(name) 的大小写与 \(id) 不一致，请在访达中改为 \(id)。` | 改 | 大小写别名提示 |
| `CCHouseKit/AccountStore.swift:53` | `账号目录 \(name) 与 \(id) 的归属有冲突。请在访达中保留原件，确认后仅保留正确的 \(id) 目录。` | `环境目录 \(name) 与 \(id) 的归属有冲突。请在访达中保留原件，确认后仅保留正确的 \(id) 目录。` | 改 | 目录冲突提示 |
| `CCHouseKit/AccountStore.swift:56` | `未找到运行环境，请先在 cchouse 中完成首次准备` | `未找到系统组件，请先在 cchouse 中完成首次准备` | 改 | 底座缺失提示 |
| `CCHouseKit/AccountStore.swift:57` | `账号 \(id) 已存在` | `环境 \(id) 已存在` | 改 | 重复创建 |
| `CCHouseKit/AccountStore.swift:58` | `账号 \(id) 有未完成的操作，暂无法执行` | `环境 \(id) 有未完成的操作，暂无法执行` | 改 | 事务冲突 |
| `CCHouseKit/AccountStore.swift:59` | `账号 \(id) 配置已更新，请按当前配置重试` | `环境 \(id) 配置已更新，请按当前配置重试` | 改 | 过期配置 |
| `CCHouseKit/AccountStore.swift:62` | `账号 \(id) 已移出列表，清理失败：\(reason)。重启 cchouse 将重试。` | `环境 \(id) 已移出列表，清理失败：\(reason)。重启 cchouse 将重试。` | 改 | 删除后清理失败 |
| `CCHouseKit/AccountStore.swift:64–65` | `committed ? "新环境已生效" : "已恢复到操作前的环境"` / `账号 \(id) 的当前环境已核实，\(settlement)。清理已确认的旧备份时权限不足。请在访达中查看备份目录，解除阻碍后重启 cchouse 重试。账号暂不可用。` | `committed ? "新状态已生效" : "已恢复到操作前状态"` / `环境 \(id) 的当前数据已核实，\(settlement)。清理已确认的旧备份时权限不足。请在访达中查看备份目录，解除阻碍后重启 cchouse 重试。环境暂不可用。` | 改 | 润色避免「环境的当前环境」（§1.3 规则 5） |
| `CCHouseKit/AccountStore.swift:66` | `账号 \(id) 不存在` | `环境 \(id) 不存在` | 改 | 未找到 |
| `CCHouseKit/AccountStore.swift:571` | `账号操作记录目录类型或权限异常` | `环境操作记录目录类型或权限异常` | 改 | 事务目录校验 |
| `CCHouseKit/AccountStore.swift:590` | `无法读取账号操作记录` | `无法读取环境操作记录` | 改 | 事务文件校验 |
| `CCHouseKit/AccountTxn.swift:11` | `创建账号` | `创建环境` | 改 | 事务显示名 |
| `CCHouseKit/AccountTxn.swift:12` | `删除账号` | `删除环境` | 改 | 事务显示名 |
| `CCHouseKit/AccountTxn.swift:14` | `重置账号` | `重置环境` | 改 | 事务显示名 |
| `CCHouseKit/AccountTxn.swift:15` | `重启账号` | `重启环境` | 改 | 事务显示名 |
| `CCHouseKit/AccountUpgrade.swift:16` | `账号磁盘空间不足，还需 \(gb) GB` | `环境磁盘空间不足，还需 \(gb) GB` | 改 | 升级空间检查 |
| `CCHouseKit/AccountUpgrade.swift:20` | `此账号无法自动更新，已保留原环境。请重新启动账号。` | `此环境无法自动更新，已保留原状。请重新启动环境。` | 改 | 避免「原环境」与「环境」重复 |
| `CCHouseKit/AppDelegate.swift:493` | `正在安全关闭 \(running) 个账号环境…` | `正在安全关闭 \(running) 个环境…` | 改 | 退出 HUD |
| `CCHouseKit/AppDelegate.swift:633` | `账号` | `环境` | 改 | 顶部菜单栏主菜单名 |
| `CCHouseKit/AppDelegate.swift:634` | `新建账号…` | `新建环境…` | 改 | 菜单项 `⌘N` |
| `CCHouseKit/AppDelegate.swift:635` | `从备份恢复账号…` | `从备份恢复环境…` | 改 | 菜单项 `⇧⌘R` |
| `CCHouseKit/AppDelegate.swift:827` | `暂无账号` | `暂无环境` | 改 | 状态栏空列表 |
| `CCHouseKit/AppModel.swift:284` | `以下账号的网络绑定恢复失败，暂不加载：\n` | `以下环境的网络绑定恢复失败，暂不加载：\n` | 改 | 启动恢复已于 #461 结构化分流，不依赖前缀 |
| `CCHouseKit/AppModel.swift:292` | `以下账号的重置恢复失败，暂不加载：\n` | `以下环境的重置恢复失败，暂不加载：\n` | 改 | 同上 |
| `CCHouseKit/AppModel.swift:296` | `以下账号有未完成的操作需要处理，暂不加载：\n` | `以下环境有未完成的操作需要处理，暂不加载：\n` | 改 | 同上 |
| `CCHouseKit/AppModel.swift:307` | `以下账号未加载：\n` | `以下环境未加载：\n` | 改 | 启动加载失败 |
| `CCHouseKit/AppModel.swift:310` | `账号清理未完成，重启 cchouse 将重试：\n` | `环境清理未完成，重启 cchouse 将重试：\n` | 改 | 启动清理失败 |
| `CCHouseKit/AppModel.swift:312` | `账号列表无法读取` | `环境列表无法读取` | 改 | 目录枚举失败 |
| `CCHouseKit/AppModel.swift:640` | `账号设置已变化，请重新绑定网络，或将此账号关机后再启动。` | `环境设置已变化，请重新绑定网络，或将此环境关机后再启动。` | 改 | 绑定重试配置变化 |
| `CCHouseKit/AppModel.swift:763` | `从备份恢复账号（⇧⌘R）` / `新建账号（⌘N）` | `从备份恢复环境（⇧⌘R）` / `新建环境（⌘N）` | 改 | 入口 tooltip |
| `CCHouseKit/AppModel.swift:805` | `请等待账号操作完成` | `请等待环境操作完成` | 改 | 底座操作阻塞提示 |
| `CCHouseKit/AppModel.swift:807` | `有账号在运行，请先关机` | `有环境在运行，请先关机` | 改 | 底座更新前关机要求 |
| `CCHouseKit/AppModel.swift:850` | `Claude Code 已就绪（\(version)），所有账号共用` | `Claude Code 已就绪（\(version)），所有环境共用` | 改 | 共享缓存完成轻提示 |
| `CCHouseKit/AppModel.swift:1239,1465,1482,1520` | `正在更新系统组件…` | `正在更新系统组件…` | 保留 | 已使用「系统组件」 |
| `CCHouseKit/AppModel.swift:1375` | `账号状态已变化，请重试` | `环境状态已变化，请重试` | 改 | 桌面应用操作前置 |
| `CCHouseKit/AppModel.swift:1466` | `正在重启账号…` | `正在重启环境…` | 改 | 桌面应用内存重启进度 |
| `CCHouseKit/AppModel.swift:1467` | `正在启动账号…` | `正在启动环境…` | 改 | 桌面应用首次安装启动进度 |
| `CCHouseKit/AppModel.swift:1728` | `账号状态已变化，请重试` | `环境状态已变化，请重试` | 改 | 终端连接前置 |
| `CCHouseKit/AppModel.swift:1740` | `账号状态已变化，请重试` | `环境状态已变化，请重试` | 改 | 终端重连前置 |
| `CCHouseKit/AppModel.swift:1750` | `请等待账号操作完成` | `请等待环境操作完成` | 改 | 关机拒绝兜底 |
| `CCHouseKit/AppModel.swift:1772` | `请等待账号操作完成` | `请等待环境操作完成` | 改 | 重启拒绝兜底 |
| `CCHouseKit/AppModel.swift:1884` | `已将 \(rt.config.displayName) 设为默认账号（cch claude）` | `已将 \(rt.config.displayName) 设为默认环境（cch claude）` | 改 | 设为默认成功反馈 |
| `CCHouseKit/AppModel.swift:1886` | `设为默认账号失败` | `设为默认环境失败` | 改 | 设为默认失败前缀 |
| `CCHouseKit/AppModel.swift:2054` | `账号环境可读写所选文件夹。` | `环境可读写所选文件夹。` | 改 | 文件夹选择面板说明 |
| `CCHouseKit/AppModel.swift:2253` | `剪贴板内容编码后超过 1 MiB，未同步到账号环境` | `剪贴板内容编码后超过 1 MiB，未同步到环境` | 改 | 剪贴板超限轻提示 |
| `CCHouseKit/AppUpdater.swift:178` | `升级账号环境` | `升级环境` | 改 | 更新推迟原因 |
| `CCHouseKit/AppUpdater.swift:181` | `准备运行环境` | `准备系统组件` | 改 | 更新推迟原因 |
| `CCHouseKit/AppUpdater.swift:206` | `关闭运行中的账号并更新？` | `关闭运行中的环境并更新？` | 改 | 应用更新关机确认标题 |
| `CCHouseKit/AppUpdater.swift:210` | `将安全关闭 \(runningCount) 个账号环境后更新，请先保存工作。` | `将安全关闭 \(runningCount) 个环境后更新，请先保存工作。` | 改 | 应用更新关机确认正文 |
| `CCHouseKit/ControlServer.swift:368` | `账号不存在：\(req.account?.rawValue ?? "")` | `环境不存在：\(req.account?.rawValue ?? "")` | 改 | CLI 控制接口错误 |
| `CCHouseKit/ControlServer.swift:400` | `账号环境未能停止，请重启 cchouse` | `环境未能停止，请重启 cchouse` | 改 | `stop` 兜底 |
| `CCHouseKit/ControlServer.swift:408` | `账号环境未能停止，请重启 cchouse` | `环境未能停止，请重启 cchouse` | 改 | `stop` 兜底 |
| `CCHouseKit/ControlServer.swift:411` | `请等待账号操作完成` | `请等待环境操作完成` | 改 | `stop` 忙时拒绝 |
| `CCHouseKit/ControlServer.swift:464` | `账号环境剪贴板无变化` | `环境剪贴板无变化` | 改 | 剪贴板等待超时 |
| `CCHouseKit/ControlServer.swift:472` | `设为默认账号失败：\(error)` | `设为默认环境失败：\(error)` | 改 | `use` 写入失败 |
| `CCHouseKit/ControlServer.swift:539` | `当前账号状态暂不支持粘贴图片` | `当前环境状态暂不支持粘贴图片` | 改 | 剪贴板图片粘贴前置 |
| `CCHouseKit/ControlServer.swift:581` | `图片粘贴已取消，账号环境或会话已变化` | `图片粘贴已取消，环境或会话已变化` | 改 | 传输中途取消 |
| `CCHouseKit/ControlServer.swift:607` | `账号环境未确认图片传输` | `环境未确认图片传输` | 改 | 客机未确认 |
| `CCHouseKit/ControlServer.swift:624` | `图片传输失败：账号环境未确认图片已就绪` | `图片传输失败：环境未确认图片已就绪` | 改 | 客机未就绪 |
| `CCHouseKit/ControlServer.swift:655` | `账号环境未运行` | `环境未运行` | 改 | `ssh-proxy` 前置 |
| `CCHouseKit/ControlServer.swift:668` | `当前目录尚未共享给该账号` | `当前目录尚未共享给该环境` | 改 | `attach` 未共享目录 |
| `CCHouseKit/ControlServer.swift:692` | `账号环境未运行` | `环境未运行` | 改 | `attach` 前置 |
| `CCHouseKit/ControlServer.swift:909` | `账号环境终端已取消或暂时不可用` | `环境终端已取消或暂时不可用` | 改 | 会话拒绝 |
| `CCHouseKit/ControlServer.swift:910` | `账号正在更新系统组件，等待超时，请稍后重试` | `环境正在更新系统组件，等待超时，请稍后重试` | 改 | 升级等待超时（保留「系统组件」） |
| `CCHouseKit/ControlServer.swift:1046` | `当前账号状态暂不支持粘贴图片` | `当前环境状态暂不支持粘贴图片` | 改 | 图片粘贴拒绝 |
| `CCHouseKit/ControlServer.swift:1089` | `账号环境终端服务不可用` | `环境终端服务不可用` | 改 | PTY 连接失败 |
| `CCHouseKit/DiagnosticsExporter.swift:76` | `包含：App 版本、macOS/机型/架构、显示缩放、运行环境 manifest 摘要、各账号非敏感状态、Xray 固定类别日志、路由摘要、磁盘占用。` | `包含：App 版本、macOS/机型/架构、显示缩放、系统组件 manifest 摘要、各环境非敏感状态、Xray 固定类别日志、路由摘要、磁盘占用。` | 改 | 诊断包 README 说明 |
| `CCHouseKit/DiagnosticsExporter.swift:77` | `不包含：secrets/ 节点密钥和扩展令牌、节点链接与 host:port、任何 IP 地址（含网关）、邮箱、账号显示名、共享文件夹路径、错误原文（仅类别码）、账号环境控制台输出。` | `不包含：secrets/ 节点密钥和扩展令牌、节点链接与 host:port、任何 IP 地址（含网关）、邮箱、环境显示名、共享文件夹路径、错误原文（仅类别码）、环境控制台输出。` | 改 | 诊断包脱敏清单 |
| `CCHouseKit/DiagnosticsExporter.swift:78` | `磁盘占用按 APFS 克隆统计：各账号与运行环境共享数据块，实际总占用远小于各项之和。` | `磁盘占用按 APFS 克隆统计：各环境与基础镜像共享数据块，实际总占用远小于各项之和。` | 改 | 技术磁盘说明称「基础镜像」（§1.1） |
| `CCHouseKit/DiagnosticsExporter.swift:79` | `账号以 account-1、account-2… 编号。` | `环境以 account-1、account-2… 编号。` | 改 | 说明对象改为「环境」，脱敏键名 `account-N` 保留（§6） |
| `CCHouseKit/GuestChannel.swift:18` | `账号环境通信通道未就绪` | `环境通信通道未就绪` | 改 | vsock 缺失 |
| `CCHouseKit/GuestChannel.swift:303` | `账号环境连接已断开` | `环境连接已断开` | 改 | 已于 #461 绑定 `.disconnected`，不破坏滚动分类 |
| `CCHouseKit/GuestChannel.swift:390` | `账号操作期间暂停发送输入` | `环境操作期间暂停发送输入` | 改 | 已于 #461 绑定 `.interactionsPaused`，不破坏滚动/IME 分类 |
| `CCHouseKit/GuestChannel.swift:393` | `账号环境尚未就绪` | `环境尚未就绪` | 改 | 已于 #461 绑定 `.notReady`，不破坏滚动/IME 分类 |
| `CCHouseKit/GuestChannel.swift:415` | `账号环境响应超时` | `环境响应超时` | 改 | 已于 #461 绑定 `.timedOut`，不破坏滚动/IME 分类 |
| `CCHouseKit/GuestDisplayView.swift:486–489` | `transientErrors` 4 条硬编码中文 | —（已于 #461 删除） | 删 | 已改用 `GuestChannelError.isTransientScrollError` |
| `CCHouseKit/GuestExec.swift:66` | `账号环境命令超时` | `环境命令超时` | 改 | 客机执行超时 |
| `CCHouseKit/GuestExec.swift:89` | `无法向账号环境发送命令` | `无法向环境发送命令` | 改 | 客机执行发送失败 |
| `CCHouseKit/GuestExec.swift:95` | `账号环境命令连接中断` | `环境命令连接中断` | 改 | 客机执行连接中断 |
| `CCHouseKit/GuestExec.swift:100` | `账号环境命令失败` | `环境命令失败` | 改 | 客机执行兜底错误 |
| `CCHouseKit/MaintenanceCenter.swift:83` | `- 运行环境版本：\(runtime)` | `- 系统组件版本：\(runtime)` | 改 | 复制版本信息模板（与 `bug_report.md` 同步） |
| `CCHouseKit/PTYHandshake.swift:16` | `账号环境协议版本或所需能力不匹配，请升级并重启账号` | `环境协议版本或所需能力不匹配，请升级并重启环境` | 改 | PTY 握手不兼容 |
| `CCHouseKit/PTYHandshake.swift:18` | `账号环境终端服务响应超时或已断开` | `环境终端服务响应超时或已断开` | 改 | PTY 握手超时 |
| `CCHouseKit/PluginManager.swift:488` | `这个账号建得较早，暂时用不了扩展` | `这个环境建得较早，暂时用不了扩展` | 改 | 扩展 CLI/控制层错误 |
| `CCHouseKit/PluginManager.swift:493` | `请指定账号` | `请指定环境` | 改 | 多环境未指定目标 |
| `CCHouseKit/PluginManager.swift:494` | `账号不存在` | `环境不存在` | 改 | 未找到目标 |
| `CCHouseKit/PluginManager.swift:495` | `账号忙或扩展仍在停止，请稍后重试` | `环境忙或扩展仍在停止，请稍后重试` | 改 | 扩展忙时拒绝 |
| `CCHouseKit/PluginSettings.swift:257` | `此账号的扩展设置没有读取权限。原文件已保留，未清理任何扩展数据。` | `此环境的扩展设置没有读取权限。原文件已保留，未清理任何扩展数据。` | 改 | 权限错误 |
| `CCHouseKit/PluginSettings.swift:260` | `此账号的扩展设置已损坏，且无法确认剩余的扩展凭据属于此账号。` | `此环境的扩展设置已损坏，且无法确认剩余的扩展凭据属于此环境。` | 改 | 凭据归属无法确认 |
| `CCHouseKit/PluginSettings.swift:262` | `此账号的扩展设置已损坏，请先修复再删除。` | `此环境的扩展设置已损坏，请先修复再删除。` | 改 | 删除前修复提示 |
| `CCHouseKit/ShareFenceCoordinator.swift:250` | `账号环境未确认同路径挂载` | `环境未确认同路径挂载` | 改 | 同路径挂载对账 |
| `CCHouseKit/ShareFenceCoordinator.swift:256` | `当前账号环境不支持「保持相同路径」` | `当前环境不支持「保持相同路径」` | 改 | 能力不支持 |
| `CCHouseKit/ShareFenceCoordinator.swift:333` | `账号环境未确认同路径挂载` | `环境未确认同路径挂载` | 改 | 对账未确认 |
| `CCHouseKit/ShareFenceCoordinator.swift:341` | `账号环境未确认同路径挂载` | `环境未确认同路径挂载` | 改 | 对账未确认 |
| `CCHouseKit/ShareFenceCoordinator.swift:345` | `账号环境未能挂载同路径` | `环境未能挂载同路径` | 改 | 挂载失败兜底 |
| `CCHouseKit/VMFactory.swift:130` | `账号 \(id.rawValue) \(label) \(url.lastPathComponent) 缺失或不是普通文件，请恢复该文件或删除账号` | `环境 \(id.rawValue) \(label) \(url.lastPathComponent) 缺失或不是普通文件，请恢复该文件或删除环境` | 改 | VM 启动介质缺失 |
| `CCHouseKit/VMResourcePlan.swift:83` | `无法启动账号环境：账号配置中的处理器或内存数值无效。` | `无法启动环境：环境配置中的处理器或内存数值无效。` | 改 | 资源配置校验 |
| `CCHouseKit/VMResourcePlan.swift:85` | `无法启动账号环境：所需处理器核心数（\(requested) 核）超出这台 Mac 支持的范围（\(min)–\(max) 核）。` | `无法启动环境：所需处理器核心数（\(requested) 核）超出这台 Mac 支持的范围（\(min)–\(max) 核）。` | 改 | CPU 超限 |
| `CCHouseKit/VMResourcePlan.swift:87` | `无法启动账号环境：所需内存（\(Self.formatMemory(UInt64(requestedMiB)))）超出这台 Mac 支持的范围（\(Self.formatMemory(minMiB))–\(Self.formatMemory(maxMiB))）。` | `无法启动环境：所需内存（\(Self.formatMemory(UInt64(requestedMiB)))）超出这台 Mac 支持的范围（\(Self.formatMemory(minMiB))–\(Self.formatMemory(maxMiB))）。` | 改 | 内存超限 |
| `CCHouseKit/VMResourcePlan.swift:89` | `这台 Mac 当前内存压力过高，已暂缓启动账号环境，请先关闭部分应用或账号后再试。` | `这台 Mac 当前内存压力过高，已暂缓启动环境，请先关闭部分应用或环境后再试。` | 改 | 内存压力准入 |
| `CCHouseKit/VMResourcePlan.swift:91` | `需要重启此账号以增加内存，请先保存工作。` | `需要重启此环境以增加内存，请先保存工作。` | 改 | 内存升级提示 |
| `CCHouseKit/ZstdStream.swift:39` | `运行环境压缩数据损坏（\(String(cString: ZSTD_getErrorName(r)))）` | `系统组件压缩数据损坏（\(String(cString: ZSTD_getErrorName(r)))）` | 改 | 底座镜像解压错误 |

### 3.2 `CCHCore/*.swift`

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `CCHCore/AttachCwd.swift:107` | `当前目录未共享，已在账号环境的家目录（~）运行。之后可在 cchouse 的「项目文件夹」里添加。` | `当前目录未共享，已在环境的家目录（~）运行。之后可在 cchouse 的「项目文件夹」里添加。` | 改 | 未共享工作目录提示 |
| `CCHCore/AttachCwd.swift:123` | `当前目录无法共享（\(error)），已在账号环境的家目录（~）运行。` | `当前目录无法共享（\(error)），已在环境的家目录（~）运行。` | 改 | 共享失败降级提示 |
| `CCHCore/AttachCwd.swift:160` | `已在账号环境的家目录（~）运行。` | `已在环境的家目录（~）运行。` | 改 | 敏感目录拒绝尾注 |
| `CCHCore/AttachCwd.swift:163` | `「\(path)」是你的整个家目录（含密钥与浏览器数据），不会共享给账号环境；\(tail)请 cd 到具体项目文件夹再运行。` | `「\(path)」是你的整个家目录（含密钥与浏览器数据），不会共享给环境；\(tail)请 cd 到具体项目文件夹再运行。` | 改 | 家目录安全拒绝 |
| `CCHCore/BackupContainer.swift:149` | `账号 CPU 或内存配置无效` | `环境 CPU 或内存配置无效` | 改 | 备份清单校验 |
| `CCHCore/BackupContainer.swift:155` | `只有使用独立网络的账号才能携带网络凭据` | `只有使用独立网络的环境才能携带网络凭据` | 改 | 备份清单校验 |
| `CCHCore/FolderPolicy.swift:86` | `请输入账号环境内目录别名` | `请输入环境内目录别名` | 改 | 目录别名空值 |
| `CCHCore/FolderPolicy.swift:111` | `这是 cchouse 的数据目录、其中的子目录或包含它的上级目录（内有网络凭据），任何情况下都不能共享给账号环境。` | `这是 cchouse 的数据目录、其中的子目录或包含它的上级目录（内有网络凭据），任何情况下都不能共享给环境。` | 改 | 数据目录安全拒绝 |
| `CCHCore/FolderPolicy.swift:113` | `「\(name)」存放密钥或凭据，共享后账号环境可直接读取。确定要共享吗？` | `「\(name)」存放密钥或凭据，共享后环境可直接读取。确定要共享吗？` | 改 | 敏感目录二次确认 |
| `CCHCore/GitWorktreeDiagnostic.swift:40` | `提示：当前目录是 Git worktree，主仓库（\(displayMain)）不在当前账号的共享目录内，账号环境中 Git 操作可能受限；请将主仓库目录一并加入共享（若 .git 使用 Mac 绝对路径，还需开启「保持相同路径」或改用相对 worktree 路径）。` | `提示：当前目录是 Git worktree，主仓库（\(displayMain)）不在当前环境的共享目录内，环境中 Git 操作可能受限；请将主仓库目录一并加入共享（若 .git 使用 Mac 绝对路径，还需开启「保持相同路径」或改用相对 worktree 路径）。` | 改 | worktree 诊断提示 |
| `CCHCore/GitWorktreeDiagnostic.swift:46` | `提示：当前目录是 Git worktree，与主仓库（\(displayMain)）位于不同共享目录；未开启「保持相同路径」时账号环境中 Git 可能无法定位主仓库（请为该账号开启「保持相同路径」，或改为共享二者的共同父目录并使用相对 worktree 路径）。` | `提示：当前目录是 Git worktree，与主仓库（\(displayMain)）位于不同共享目录；未开启「保持相同路径」时环境中 Git 可能无法定位主仓库（请为该环境开启「保持相同路径」，或改为共享二者的共同父目录并使用相对 worktree 路径）。` | 改 | worktree 诊断提示 |
| `CCHCore/GitWorktreeDiagnostic.swift:49` | `提示：当前目录是 Git worktree，.git 指向 Mac 绝对路径（\(displayMain)）；未开启「保持相同路径」时账号环境中 Git 可能无法定位主仓库（可在 Mac 上运行 git worktree repair --relative-paths，或为该账号开启「保持相同路径」）。` | `提示：当前目录是 Git worktree，.git 指向 Mac 绝对路径（\(displayMain)）；未开启「保持相同路径」时环境中 Git 可能无法定位主仓库（可在 Mac 上运行 git worktree repair --relative-paths，或为该环境开启「保持相同路径」）。` | 改 | worktree 诊断提示 |
| `CCHCore/GuestIME.swift:127` | 硬编码中文字符串比较 | —（已于 #461 解耦） | 删 | 已改用 `GuestChannelError.isSilentIMECommitError` |
| `CCHCore/Maintenance.swift:157` | `node_missing` 匹配词表 | 保留旧「账号」词并同时匹配新「环境」词（已于 #461 完成） | 保留+扩充 | 诊断归类非展示文本，兼容新旧历史日志 |
| `CCHCore/NetGate.swift:9` | `网络已撤销（账号正在关机或已换代）` | `网络已撤销（环境正在关机或已换代）` | 改 | 网关撤流错误 |
| `CCHCore/PluginControl.swift:75` | `账号已关机，服务不可用` | `环境已关机，服务不可用` | 改 | 扩展控制层状态 |
| `CCHCore/SecretStore.swift:216` | `无法确认替换凭据属于本次代理变更，已保留账号原件` | `无法确认替换凭据属于本次代理变更，已保留环境原件` | 改 | 凭据替换安全兜底 |
| `CCHCore/UserErrorFormatter.swift:194` | `账号环境启动或运行异常` / `请重试或重启账号；若反复出现，请导出诊断包查看详情。` | `环境启动或运行异常` / `请重试或重启环境；若反复出现，请导出诊断包查看详情。` | 改 | VZ 错误用户摘要与恢复建议 |

---

## 4. CLI 与客机脚本逐文件清单（`cli/Sources/**` 与 `guest-image/files/claude`）

以下路径相对仓库根目录。**环境变量 `CCH_ACCOUNT` 与参数 `-a` 保持原名，不新增 `-e` 或 `CCH_ENV` 别名**（详见 §6）。

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `cli/Sources/cch/main.swift:81` | `没有已校验的 Claude Code 版本缓存。请在 cchouse 中准备运行环境或启动目标账号。` | `没有已校验的 Claude Code 版本缓存。请在 cchouse 中准备系统组件或启动目标环境。` | 改 | 无缓存提示 |
| `cli/Sources/cch/main.swift:118` | `cchouse 返回了不兼容的会话确认，请升级 cchouse 并重启账号。` | `cchouse 返回了不兼容的会话确认，请升级 cchouse 并重启环境。` | 改 | 会话协议不兼容 |
| `cli/Sources/cch/main.swift:140` | `当前 cchouse 或账号环境不支持所需会话协议，请升级 cchouse 并重启账号。` | `当前 cchouse 或环境不支持所需会话协议，请升级 cchouse 并重启环境。` | 改 | 会话协议不支持 |
| `cli/Sources/cch/main.swift:164` | `CCH_ACCOUNT 指定的账号不存在。` | `CCH_ACCOUNT 指定的环境不存在。` | 改 | 保留环境变量名 `CCH_ACCOUNT` |
| `cli/Sources/CCHCLI/AttachSession.swift:247` | `账号环境会话出错` | `环境会话出错` | 改 | 终端会话错误兜底 |
| `cli/Sources/CCHCLI/AttachSession.swift:265` | `已中止账号会话` | `已中止环境会话` | 改 | 二次信号强制中止 |
| `cli/Sources/CCHCLI/AttachSession.swift:273` | `账号会话未在信号宽限期内退出` | `环境会话未在信号宽限期内退出` | 改 | 信号宽限期超时 |
| `cli/Sources/CCHCLI/AttachSession.swift:278` | `信号未能写入账号会话` | `信号未能写入环境会话` | 改 | 信号写入失败 |
| `cli/Sources/CCHCLI/AttachSession.swift:310` | `无法写入账号会话` | `无法写入环境会话` | 改 | 标准输入写入失败 |
| `cli/Sources/CCHCLI/AttachSession.swift:324` | `账号会话在返回退出状态前已断开` | `环境会话在返回退出状态前已断开` | 改 | 提前断开 |
| `cli/Sources/CCHCLI/Client.swift:19` | `请用 -a 指定账号 ID。` | `请用 -a 指定环境 ID。` | 改 | 保留 `-a` 选项名 |
| `cli/Sources/CCHCLI/Client.swift:21` | `可选账号：` | `可选环境：` | 改 | 多环境提示 |
| `cli/Sources/CCHCLI/Command.swift:22` | `  cch <账号 ID> [-- 命令 参数…]  打开该账号的终端（未开机会自动开机），在当前目录运行` | `  cch <环境 ID> [-- 命令 参数…]  打开该环境的终端（未开机会自动开机），在当前目录运行` | 改 | `cch --help` |
| `cli/Sources/CCHCLI/Command.swift:23` | `  cch claude [参数…]             在默认账号里运行 claude（参数与退出码原样透传）` | `  cch claude [参数…]             在默认环境里运行 claude（参数与退出码原样透传）` | 改 | `cch --help` |
| `cli/Sources/CCHCLI/Command.swift:24` | `  cch-claude [参数…]             直接运行 claude，可用 CCH_ACCOUNT 按次选号` | `  cch-claude [参数…]             直接运行 claude，可用 CCH_ACCOUNT 按次指定环境` | 改 | 替换「按次选号」（§1.3 规则 7） |
| `cli/Sources/CCHCLI/Command.swift:29–30` | `当前目录还没共享给该账号时，cch 会先问「共享并在这里运行？[Y/n]」：选 Y 记住并进入，\n选 n 则在账号环境的家目录（~）运行。家目录本身与存放密钥的目录不会从终端共享。` | `当前目录还没共享给该环境时，cch 会先问「共享并在这里运行？[Y/n]」：选 Y 记住并进入，\n选 n 则在环境的家目录（~）运行。家目录本身与存放密钥的目录不会从终端共享。` | 改 | `cch --help` |
| `cli/Sources/CCHCLI/Command.swift:32` | `  cch use [<账号 ID>]            查看 / 设置默认账号（cch claude 的目标）` | `  cch use [<环境 ID>]            查看 / 设置默认环境（cch claude 的目标）` | 改 | `cch --help` |
| `cli/Sources/CCHCLI/Command.swift:33` | `  cch list                       列出账号 ID 与状态` | `  cch list                       列出环境 ID 与状态` | 改 | `cch --help` |
| `cli/Sources/CCHCLI/Command.swift:34–36` | `cch start/stop/ssh-proxy <账号 ID>` | `cch start/stop/ssh-proxy <环境 ID>` | 改 | `cch --help` |
| `cli/Sources/CCHCLI/Command.swift:37` | `  cch attach <账号 ID>           同 cch <账号 ID>（账号 ID 与子命令重名时用，如 plugin / claude / use）` | `  cch attach <环境 ID>           同 cch <环境 ID>（环境 ID 与子命令重名时用，如 plugin / claude / use）` | 改 | `cch --help` |
| `cli/Sources/CCHCLI/Command.swift:41` | `  cch plugin ls                  列出已安装扩展与各账号状态（别名 cch p）` | `  cch plugin ls                  列出已安装扩展与各环境状态（别名 cch p）` | 改 | `cch --help` |
| `cli/Sources/CCHCLI/Command.swift:42–44` | `cch plugin on/off/use <扩展> [-a <账号 ID>]` | `cch plugin on/off/use <扩展> [-a <环境 ID>]` | 改 | 保留 `-a` 选项 |
| `cli/Sources/CCHCLI/Command.swift:49` | `SSH：ssh -o ProxyCommand='cch ssh-proxy <账号 ID>' -o StrictHostKeyChecking=accept-new claude@cch-<账号 ID>` | `SSH：ssh -o ProxyCommand='cch ssh-proxy <环境 ID>' -o StrictHostKeyChecking=accept-new claude@cch-<环境 ID>` | 改 | SSH 示例占位 |
| `cli/Sources/CCHCLI/Command.swift:56` | `cch \(c) 需要账号 ID（运行 cch list 查看）` | `cch \(c) 需要环境 ID（运行 cch list 查看）` | 改 | 缺少参数 |
| `cli/Sources/CCHCLI/Command.swift:57` | `无效的账号 ID：\(a)（小写字母、数字或 -，最多 32 位；运行 cch list 查看）` | `无效的环境 ID：\(a)（小写字母、数字或 -，最多 32 位；运行 cch list 查看）` | 改 | 参数校验 |
| `cli/Sources/CCHCLI/Command.swift:195` | `还没有账号。在 cchouse 里新建一个。` | `还没有环境。在 cchouse 里新建一个。` | 改 | `cch list` 空列表 |
| `cli/Sources/CCHCLI/Command.swift:213` | `默认账号：\(account)\(suffix)` | `默认环境：\(account)\(suffix)` | 改 | `cch use` 查看 |
| `cli/Sources/CCHCLI/Command.swift:218` | `已将 \(account)（\(displayName)）设为默认账号（cch claude）` | `已将 \(account)（\(displayName)）设为默认环境（cch claude）` | 改 | `cch use <id>` 设置 |
| `cli/Sources/CCHCLI/Command.swift:220` | `已将 \(account) 设为默认账号（cch claude）` | `已将 \(account) 设为默认环境（cch claude）` | 改 | `cch use <id>` 设置 |
| `cli/Sources/CCHCLI/Command.swift:226` | `还没有账号。请先打开 cchouse 完成准备并创建第一个账号。` | `还没有环境。请先打开 cchouse 完成准备并创建第一个环境。` | 改 | 无环境提示 |
| `cli/Sources/CCHCLI/Command.swift:230` | `尚未设置默认账号：先运行 cch use <账号 ID>（运行 cch list 查看），或在 cchouse 账号菜单点「设为命令行默认账号」。` | `尚未设置默认环境：先运行 cch use <环境 ID>（运行 cch list 查看），或在 cchouse 环境菜单点「设为命令行默认环境」。` | 改 | 未设默认提示 |
| `cli/Sources/CCHCLI/Command.swift:235` | `尚未设置默认账号。用 cch use <账号 ID> 设置（运行 cch list 查看）。` | `尚未设置默认环境。用 cch use <环境 ID> 设置（运行 cch list 查看）。` | 改 | `cch use` 未设默认提示 |
| `cli/Sources/CCHCLI/Command.swift:275` | `正在启动账号环境…` | `正在启动环境…` | 改 | attach 等待提示 |
| `cli/Sources/CCHCLI/Command.swift:276` | `提示：当前目录未共享，已在账号环境的家目录（~）运行` | `提示：当前目录未共享，已在环境的家目录（~）运行` | 改 | 未共享工作目录兜底 |
| `cli/Sources/CCHCLI/Command.swift:294` | `当前目录 \(path) 还没有共享给 \(account)。共享后账号环境可以读写这个文件夹（之后不再询问）。\n共享并在这里运行？[Y/n] ` | `当前目录 \(path) 还没有共享给 \(account)。共享后环境可以读写这个文件夹（之后不再询问）。\n共享并在这里运行？[Y/n] ` | 改 | 交互式共享询问 |
| `cli/Sources/CCHCLI/Invocation.swift:61` | `CCH_ACCOUNT 不是有效的账号 ID` | `CCH_ACCOUNT 不是有效的环境 ID` | 改 | 保留 `CCH_ACCOUNT` |
| `cli/Sources/CCHCLI/PluginCommand.swift:17` | `  cch plugin ls                                   列出已安装扩展与各账号状态（别名 cch p）` | `  cch plugin ls                                   列出已安装扩展与各环境状态（别名 cch p）` | 改 | `cch plugin --help` |
| `cli/Sources/CCHCLI/PluginCommand.swift:18–20` | `[-a <账号 ID>]` | `[-a <环境 ID>]` | 改 | 保留 `-a` |
| `cli/Sources/CCHCLI/PluginCommand.swift:26` | `说明：可用 -a <账号 ID> 或环境变量 CCH_ACCOUNT 指定账号（运行 cch list 查看账号 ID）。` | `说明：可用 -a <环境 ID> 或环境变量 CCH_ACCOUNT 指定环境（运行 cch list 查看环境 ID）。` | 改 | 保留 `-a` 与 `CCH_ACCOUNT` |
| `cli/Sources/CCHCLI/PluginCommand.swift:27` | `如存在名为 plugin 或 p 的账号，请使用 cch attach plugin / cch attach p。` | `如存在名为 plugin 或 p 的环境，请使用 cch attach plugin / cch attach p。` | 改 | 子命令重名说明 |
| `cli/Sources/CCHCLI/PluginCommand.swift:183` | `\(id) 正在移除。待清理账号：\(accounts)。修复这些账号的扩展设置后将继续卸载。` | `\(id) 正在移除。待清理环境：\(accounts)。修复这些环境的扩展设置后将继续卸载。` | 改 | 卸载阻塞提示 |
| `cli/Sources/CCHCLI/PluginCommand.swift:257` | `重启账号后可用` | `重启环境后可用` | 改 | 扩展 CLI 状态 |
| `guest-image/files/claude:36` | `请在账号环境中以普通用户运行 claude，安装只写入用户目录。` | `请在环境中以普通用户运行 claude，安装只写入用户目录。` | 延后 | 客机 `claude` 包装脚本；`v0.1.37` 不换底包，延后到下次底包更新统一落地（避免与现有 `base/` `disk_id` 漂移） |
| `guest-image/files/claude:61` | `无法连接 Claude Code 官方安装服务。请先为账号环境联网，再运行 claude。` | `无法连接 Claude Code 官方安装服务。请先为环境联网，再运行 claude。` | 延后 | 同上；下次底包更新时联动 `guest-image/tests/test-first-use-claude.sh:116` 同步改断言 `请先为环境联网` |
| `guest-image/files/claude:68` | `Claude Code 安装失败。请检查账号环境的网络后重试。` | `Claude Code 安装失败。请检查环境的网络后重试。` | 延后 | 同上 |

---

## 5. 对外文档与 Issue 模板逐文件清单

### 5.1 `README.md`

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `README.md:5` | `**在一台 Mac 上同时使用多个 Claude 账号。每个账号都有独立的浏览器、终端、登录状态和磁盘。**` | `**在一台 Mac 上同时使用多个 Claude 账号。每个隔离环境都有独立的浏览器、终端、登录状态和磁盘。**` | 改 | 保留「Claude 账号」，首次介绍容器称「隔离环境」（§1.1） |
| `README.md:7` | `无需注册 cchouse 账号` | `无需注册 cchouse 账号` | 保留 | 平台免注册声明（§1.1） |
| `README.md:10` | `alt="cchouse 概览中的账号、额度、网络和项目文件夹"` | `alt="cchouse 概览中的环境、额度、网络和项目文件夹"` | 改 | 截图替代文本 |
| `README.md:23` | `不打断运行中的账号` / `安全关闭运行中的账号环境` | `不打断运行中的环境` / `安全关闭运行中的环境` | 改 | 自动更新说明 |
| `README.md:29` | `等待运行环境和 Claude Code 准备完成` | `等待系统组件和 Claude Code 准备完成` | 改 | 底座改「系统组件」，Claude Code 单列 |
| `README.md:30` | `点「+ 新建账号」，填写名称。` | `点「+ 新建环境」，填写名称。` | 改 | 与侧栏按钮和表单标签一致 |
| `README.md:32` | `再到已联网账号的「概览 → 扩展」点「安装并打开」，首次确认后装入该账号（内存和 CPU 会按用途在开机时自动分配；若账号正在运行，会提示重启一次以增加内存）。` | `再到已联网环境的「概览 → 扩展」点「安装并打开」，首次确认后装入该环境（内存和 CPU 会按用途在开机时自动分配；若环境正在运行，会提示重启一次以增加内存）。` | 改 | 桌面应用流程 |
| `README.md:42` | `复制实际账号 ID。用 cch use 查看默认账号，用 cch use <账号ID> 设置默认账号（用实际 ID 替换整个占位符）。…设置了 CCH_ACCOUNT 时优先使用该账号。` | `复制实际环境 ID。用 cch use 查看默认环境，用 cch use <环境ID> 设置默认环境（用实际 ID 替换整个占位符）。…设置了 CCH_ACCOUNT 时优先使用该环境。` | 改 | CLI 使用说明，保留 `CCH_ACCOUNT` |
| `README.md:44` | `服务扩展需在已绑定独立网络的账号中开启。` | `服务扩展需在已绑定独立网络的环境中开启。` | 改 | 服务扩展前提 |
| `README.md:51` | `同一 NAT 子网的账号可互访监听服务。离线禁用账号联网` | `同一 NAT 子网的环境可互访监听服务。离线禁用环境联网` | 改 | 网络边界 |
| `README.md:52` | `暂停、更换账号网络、网络组件退出或 Mac 换网后` | `暂停、更换环境网络、网络组件退出或 Mac 换网后` | 改 | 撤流说明 |
| `README.md:53` | `账号配置保存在本机。…不经过任何账号网关…账号内的浏览器、Claude 和其他工具会向所用服务发送请求。` | `环境配置保存在本机。…不经过任何环境网关…环境内的浏览器、Claude 和其他工具会向所用服务发送请求。` | 改 | 数据与联网边界 |
| `README.md:54` | `账号写入的 .git/hooks…` | `环境写入的 .git/hooks…` | 改 | 项目文件夹边界 |
| `README.md:58` | `用密码加密账号配置…或账号内其他文件` | `用密码加密环境配置…或环境内其他文件` | 改 | 导出备份说明 |
| `README.md:60` | `原本机网络账号默认离线恢复` | `原本机网络环境默认离线恢复` | 改 | 恢复说明 |
| `README.md:63` | `账号数据和另行存放的 Mac 项目文件夹都会保留。` | `环境数据和另行存放的 Mac 项目文件夹都会保留。` | 改 | 卸载说明 |
| `README.md:64` | `如需永久清空账号` | `如需永久清空环境` | 改 | 彻底清理说明 |
| `README.md:70–71` | `新建账号` / `从备份恢复账号` | `新建环境` / `从备份恢复环境` | 改 | 快捷键表 |
| `README.md:77–78` | `粘贴到当前账号终端` / `安全关闭运行中的账号并退出` | `粘贴到当前环境终端` / `安全关闭运行中的环境并退出` | 改 | 快捷键表 |
| `README.md:83` | `复制首列账号 ID（而非中文显示名）` | `复制首列环境 ID（而非中文显示名）` | 改 | 排障说明 |
| `README.md:88` | `APFS 写时复制让账号盘初始共享数据块` | `APFS 写时复制让环境磁盘初始共享数据块` | 改 | 技术架构说明 |
| `README.md:90` | `独立网络和离线账号的唯一网卡接入 Rust libcch_gateway.a。` | `独立网络和离线环境的唯一网卡接入 Rust libcch_gateway.a。` | 改 | 网关隔离说明 |
| `README.md:91` | `在账号内的 ~/.ssh/authorized_keys` | `在环境内的 ~/.ssh/authorized_keys` | 改 | SSH 通道说明 |
| `README.md:92` | `活跃的 SQLite 数据库请放在账号盘上。` | `活跃的 SQLite 数据库请放在环境磁盘上。` | 改 | 磁盘使用建议 |

### 5.2 `README.en.md`

英文保留 `Claude account` / `Claude accounts` 与 `No cchouse account`，容器对象统一改用 `environment` / `environments`，关键短语采用 `New environment (+ 新建环境)`、`environment ID`、`running environments`，底座改为 `system components`。

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `README.en.md:5` | `**Run multiple Claude accounts on one Mac. Each account has its own browser, terminal, sign-in state and disk.**` | `**Run multiple Claude accounts on one Mac. Each isolated environment has its own browser, terminal, sign-in state and disk.**` | 改 | 保留 `Claude accounts`，首次引入 `isolated environment` |
| `README.en.md:7` | `No cchouse account or telemetry.` | `No cchouse account or telemetry.` | 保留 | 平台免注册声明 |
| `README.en.md:10` | `alt="Account overview with usage, network and shared project folders"` | `alt="Environment overview with usage, network and shared project folders"` | 改 | 截图替代文本 |
| `README.en.md:23` | `without interrupting running accounts` / `safely shuts down running account environments` | `without interrupting running environments` / `safely shuts down running environments` | 改 | 使用 `running environments` |
| `README.en.md:31` | `wait for runtime and Claude Code setup to finish` | `wait for system components and Claude Code setup to finish` | 改 | `runtime` → `system components` |
| `README.en.md:32` | `Click **New account** (+ 新建账号) and enter a name.` | `Click **New environment** (+ 新建环境) and enter a name.` | 改 | `New environment (+ 新建环境)` |
| `README.en.md:34` | `The account can read and write the folder.` | `The environment can read and write the folder.` | 改 | 文件夹读写主体 |
| `README.en.md:36` | `In an online account… a running account will prompt to restart once to add memory` | `In an online environment… a running environment will prompt to restart once to add memory` | 改 | 桌面应用说明 |
| `README.en.md:48–49` | `copy the actual account ID` / `cch use <account-id>` | `copy the actual environment ID` / `cch use <environment-id>` | 改 | 使用 `environment ID`；保留 `CCH_ACCOUNT` |
| `README.en.md:58` | `routes the account through the bound network` | `routes the environment through the bound network` | 改 | 网络边界 |
| `README.en.md:59` | `Accounts share the Mac’s exit… disables account networking` | `Environments share the Mac’s exit… disables environment networking` | 改 | 网络边界 |
| `README.en.md:61` | `Account settings stay on the Mac… never routed through any account gateway` | `Environment settings stay on the Mac… never routed through any environment gateway` | 改 | 数据边界 |
| `README.en.md:62` | `Files written by the account` | `Files written by the environment` | 改 | 文件边界 |
| `README.en.md:66` | `from the account menu… includes account settings` | `from the environment menu… includes environment settings` | 改 | 导出备份 |
| `README.en.md:68` | `other files inside the account` | `other files inside the environment` | 改 | 备份排除范围 |
| `README.en.md:70` | `Local Network accounts restore offline by default.` | `Local Network environments restore offline by default.` | 改 | 恢复行为 |
| `README.en.md:75–76` | `leaves account data… To erase accounts permanently` | `leaves environment data… To erase environments permanently` | 改 | 卸载说明 |
| `README.en.md:84–85` | `New account` / `Restore account from backup` | `New environment` / `Restore environment from backup` | 改 | 快捷键表 |
| `README.en.md:91–92` | `into the active account terminal` / `Safely shut down running accounts and quit` | `into the active environment terminal` / `Safely shut down running environments and quit` | 改 | 快捷键表 |
| `README.en.md:96–97` | `Dedicated-network accounts pause traffic… copy the account ID` | `Dedicated-network environments pause traffic… copy the environment ID` | 改 | 排障说明 |
| `README.en.md:104–106` | `dedicated-network or offline account’s only network interface` / `inside the account first` / `on the account disk` | `dedicated-network or offline environment’s only network interface` / `inside the environment first` / `on the environment disk` | 改 | 开发与安全说明 |

### 5.3 扩展指南与 Issue 模板

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `docs/plugins-user-guide.md:3,5,6,8` | `账号 ••• 菜单` / `账号环境里` / `对应账号的隔离网络` | `环境 ••• 菜单` / `环境里` / `对应环境的隔离网络` | 改 | 扩展用户指南概览 |
| `docs/plugins-user-guide.md:13–14` | `已联网的账号` / `装入该账号` / `若账号正在运行` / `账号装入应用后` | `已联网的环境` / `装入该环境` / `若环境正在运行` / `环境装入应用后` | 改 | 桌面应用章节 |
| `docs/plugins-user-guide.md:20,23` | `已绑定独立网络的账号` / `如果账号已关机` / `其他账号接入` / `已接入「<账号>」` / `切换到当前账号` / `账号关机后` | `已绑定独立网络的环境` / `如果环境已关机` / `其他环境接入` / `已接入「<环境>」` / `切换到当前环境` / `环境关机后` | 改 | 服务扩展章节 |
| `docs/plugins-user-guide.md:37–42,44` | `各账号的状态` / `-a <账号 ID>` / `指定账号` / `账号关机时` / `所有账号` / `默认账号或唯一账号` | `各环境的状态` / `-a <环境 ID>` / `指定环境` / `环境关机时` / `所有环境` / `默认环境或唯一环境` | 改 | CLI 表格与说明（保留 `-a`、`CCH_ACCOUNT`） |
| `docs/plugins-user-guide.md:48–52` | `该账号已有的扩展连接` / `账号和网络恢复` / `接入账号` / `账号环境里的 Claude` / `所有账号` / `账号备份` / `恢复账号` / `离线或本机网络账号` / `重启账号后可用` / `这个账号建得较早，暂时用不了扩展` | `该环境已有的扩展连接` / `环境和网络恢复` / `目标环境` / `环境里的 Claude` / `所有环境` / `环境备份` / `恢复环境` / `离线或本机网络环境` / `重启环境后可用` / `这个环境建得较早，暂时用不了扩展` | 改 | 常见问题同步（注意与界面文案逐字一致） |
| `docs/plugins-dev-guide.md:35` | `扩展出网经该账号的独立代理` | `扩展出网经该环境的独立网络` | 改 | 隔离说明 |
| `docs/plugins-dev-guide.md:107,112,129` | `独立代理账号` / `<账号 ID>` / `实际账号 ID` | `独立网络环境` / `<环境 ID>` / `实际环境 ID` | 改 | 保留 `-a`，更新示例占位与术语 |
| `.github/ISSUE_TEMPLATE/bug_report.md:20` | `- 运行环境版本：` | `- 系统组件版本：` | 改 | 与 `MaintenanceCenter.swift:83` 保持一致 |

---

## 6. 严格不破契约清单

以下所有接口、存储、协议与代码内部命名在后续文案切换单中**严禁改动**（禁止全仓批量查找替换）：

1. **CLI 参数与环境变量**：
   - 保持 `CCH_ACCOUNT` 与 `-a` 原名不变；**严禁新增 `-e` 或 `CCH_ENV` 别名**，避免双轨心智负担与歧义。
   - 保留所有子命令名（`cch list` / `ls` / `use` / `start` / `stop` / `attach` / `claude` / `ssh-proxy` / `plugin` / `p`）及二进制名 `cch`、`cch-claude`。
2. **磁盘目录布局与备份格式（零数据迁移）**：
   - 保留 `$CCHOUSE_HOME/accounts/` 目录名、`secrets/<id>.json`、`.cchbackup` 扩展名及内部归档格式、`layout-version`（版本 3）、`base/`、`run/control.sock`。
   - 历史配置与数据目录零迁移，既有用户的旧显示名（如「账号 1」）与旧 ID（如 `zhang-hao-1` / `account-1`）原样加载运行。
3. **控制协议与持久化 JSON 字段**：
   - `ControlProtocol`（`account`、`accounts`、`account_count`、`extra.accounts`、`pending_accounts` 等）、`AccountConfig`、`AccountTxn`、`state.json`（`default_account`、`selected_account`）等所有 JSON 字段名及枚举 rawValue 全部保持不变。
   - `AccountConfig.swift:37` 的占位值及诊断导出脱敏编号（`account-1`、`account-2`…）保持不变。
4. **Swift / Rust 内部标识符**：
   - 保留 `AccountID`、`AccountConfig`、`AccountStore`、`AccountRuntime`、`AccountTxn`、`AccountPhase`、`AccountBackupCoordinator`、`AccountStatusSpec`、`AccountMenuSpec`、`RenameAccountSheet` 等内部类型名、方法名与属性名。
   - 保留 `AccountID.make(forDisplayName:taken:)` 的拼音转换与 `account-N` 兜底策略。
5. **诊断归类兼容**：
   - `DiagnosticFields.errorCode`（`CCHCore/Maintenance.swift:157`）的 `node_missing` 规则继续同时兼容旧「账号」词与新「环境」词，确保旧版或过渡期日志归类不失真。

---

## 7. 下一单测试与视觉快照联动清单

执行全量文案切换时，按先红后绿顺序联动更新以下测试、黄金矩阵与视觉素材：

### 7.1 核心门禁与行为测试

- **`UXSnapshotTests`**（`app/Tests/CCHouseKitTests/UXSnapshotTests.swift`）：
  - 先收紧 `testSourceLintGlossary`（先红后绿）：禁止界面与提示源出现旧容器词（「新建账号」「账号环境」「重启账号」「重置账号」「删除账号」「账号已关机」「账号名称」「默认账号」「恢复账号」「个账号在线」「暂无账号」等）和底座词（「运行环境」），白名单显式放行「Claude 账号」「Claude Code 账号」「Claude 订阅账号」「无云端账号」「无需注册 cchouse 账号」及 `AccountConfig` 持久化占位与 `Maintenance.swift` 旧诊断词。
- **`UXMatrixTests`**（`app/Tests/CCHouseKitTests/UXMatrixTests.swift`）：
  - 使用 `CCH_UPDATE_GOLDEN=1 swift test --package-path app --filter UXMatrixTests` 刷新 `docs/ux/matrix/*.{md,json}` 后关闭环境变量复跑比对，逐项审阅 diff，确认只变更术语文本、不改变状态机/按钮层级/禁用原因逻辑。
- **Swift 单元与集成测试同步**：
  - `V012HostTests`（启动、恢复、提示文案断言）
  - `GuestIMETests`（`CCHCoreTests` 与 `CCHouseKitTests`；验证 `GuestChannel` 改为「环境」文案后滚动与 IME 行为零回归）
  - `AccountSafetyTests`（启动恢复弹窗/轻提示、目录冲突、事务错误文案）
  - `NodeWizard` / `NodeSheet` 单元测试（新增旧名 `账号 1` 与新名 `环境 N` 共存的自动编号去重与拼音 ID 测试）
  - `CommandTests`（`cli/Tests/CCHCLITests/CommandTests.swift` 及 `ControlSocketTests`、`CtrlVScannerTests`）
  - 其余含「账号 / 运行环境」文案断言的测试：`V014UITests`、`V014MaintenanceTests`、`AccountRenameTests`、`AccountBackupTests`、`AccountTxnStatusTests`、`AccountUpgradeTests`、`AppUpdateTests`、`BaseBackgroundSetupTests`、`BindingRetryFeedbackTests`、`ControlShareUpgradeTests`、`DesktopDiskMismatchTests`、`DesktopSpaceFailureTests`、`ExtensionsPerAccountTests`、`GuestBootDiagnosisTests`、`GuestExecTests`、`Issue67OverviewGateTests`、`Issue412CoreUXDeadendsTests`、`Issue414CopyErrorBoundaryTests`、`Issue421UIPolishA11yTests`、`LifecycleWatchdogTests`、`PowerEntryTests`、`TerminalSessionTests`、`V011Tests`、`VMFactoryMediaTests`、`VMResourcePlanTests`、`CoreTests`、`GitWorktreeDiagnosticTests`、`V012Tests`
- **客机脚本测试（延后至下次底包更新）**：
  - `guest-image/files/claude` 及 `guest-image/tests/test-first-use-claude.sh`（第 116 行）不在 `v0.1.37` 修改，留待下次底包更新时同步落地，避免与现网 `base/` `disk_id` 漂移。

### 7.2 视觉快照、预览页与展示截图

- **L3 渲染快照（`docs/ux/shots/`，当前基线共 124 张）**：
  - 使用 `CCH_UPDATE_SHOTS=1 swift test --package-path app --filter UXSnapshotTests` 刷新受影响场景，并运行 `python3 scripts/gen-ux-preview.py` 同步 `docs/ux/preview.html`（及脚本内的中文图名与检查项描述）。
  - 同步更新 `docs/ux/README.md` §9 术语表及正文引用。
  - 重点目检：侧栏「环境 / + 新建环境」、状态栏「N 个环境在线 / 暂无环境」、新建/重命名/恢复弹窗表单标签、桌面应用「所有环境关机后，系统组件会自动完成更新」行高与折行、扩展确认弹窗「目标环境：…」是否出现截断或多余折行。
- **README 展示图（`docs/screenshots/{overview,terminal}.png`）**：
  - 界面文案切换后，使用 `scripts/capture-showcase.sh` 在隔离合成数据下重拍 `docs/screenshots/overview.png` 与 `docs/screenshots/terminal.png`。
- **隐私审计与人工 PNG 目检提醒（强制）**：
  - `scripts/privacy-audit.sh`（底层 `scripts/privacy-audit.py`）因 `OPAQUE_BINARY_MAGICS` 会**跳过 PNG 二进制文件**，无法自动扫描图片像素内容。
  - 因此，所有新增或变更的 `docs/ux/shots/*.png` 与 `docs/screenshots/{overview,terminal}.png` **必须在合流前人工逐张目检**，确认画面中不含真实邮箱、真实公网 IP、节点域名、用户名或本机目录路径。
