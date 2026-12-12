# 备份密码与账号网络用语（#334）

**已确认** · 基线 `origin/main` @ `11e53cc2fe68a4e16cc7304b9e095061522a3d16` · [需求](https://github.com/nana-fox/cchouse/issues/334)

用户为备份设置「密码」，英文用 password。为账号选择、更换、检测或重新绑定的出口称「网络」。例如用户点击「绑定网络」，在「独立代理」模式下粘贴「代理链接」，第一步检测仍是「连接代理」。发生断开时横幅显示「网络已断开，已暂停联网」。

只有账号出口设置用「网络」。保留模式名「本机网络」，描述 Mac 自身的联网情况时用「这台 Mac 尚未联网」「下载中断」等。保留协议名、地址、凭据、具体代理的诊断和中转设置。本文只拟改文字及其验收材料。布局、交互、账号与备份格式、密码处理、CLI 命令和参数均保持原样。

## 1. 恢复预览与概览卡片

以下表内 Swift 文件相对 `app/Sources/`，其余文件相对仓库根目录。行号均取上述基线。每个命中的字符串单列，同一行两种按钮状态分别列出。原文保留 Swift 插值，组合横幅列出显示结果。

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `CCHouseKit/UI/BackupSheets.swift:467` | `备份代理` | `备份中的网络` | 改 | 缺少端点标签时与恢复提示一致 |
| `CCHouseKit/UI/Tabs.swift:303` | `网络出口` | `网络出口` | 保留 | 显示出口 IP 的卡片名 |
| `CCHouseKit/UI/Tabs.swift:340` | `网络出口` | `网络出口` | 保留 | 显示出口 IP 的卡片名 |
| `CCHouseKit/UI/Tabs.swift:359` | `网络出口` | `网络出口` | 保留 | 显示出口 IP 的卡片名 |

「网络出口」同时标记 IP 和线路信息。保留现有卡片名及 README 中的导航名，只统一操作和状态。「备份代理」只在缺少可显示的端点名时出现，正常端点标签不改。

## 2. 备份与恢复

`app/Sources` 共 15 行、17 个含「口令」的展示字符串，含两组同一行的按钮状态。界面和 CLI 都没有英文 passphrase 提示。备份导出提示中的「代理连接信息」具体说明归档包含什么，仍需保留。

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `CCHCore/BackupContainer.swift:303` | `备份口令至少需要 \(min) 个字符` | `备份密码至少需要 \(min) 个字符` | 改 | 密码长度校验 |
| `CCHCore/BackupContainer.swift:306` | `口令错误或备份文件已损坏` | `密码错误或备份文件已损坏` | 改 | 解密失败提示 |
| `CCHCore/BackupContainer.swift:335` | `无法从系统安全随机源生成口令（\(status)）` | `无法从系统安全随机源生成密码（\(status)）` | 改 | 随机密码生成失败 |
| `CCHouseKit/AccountBackupCoordinator.swift:185` | `备份口令至少需要 \(BackupContainer.minPassphraseLength) 个字符` | `备份密码至少需要 \(BackupContainer.minPassphraseLength) 个字符` | 改 | 密码长度校验 |
| `CCHouseKit/UI/BackupSheets.swift:56` | `口令至少需要 \(BackupContainer.minPassphraseLength) 个字符` | `密码至少需要 \(BackupContainer.minPassphraseLength) 个字符` | 改 | 密码长度校验 |
| `CCHouseKit/UI/BackupSheets.swift:59` | `两次输入的口令不一致` | `两次输入的密码不一致` | 改 | 两次密码校验 |
| `CCHouseKit/UI/BackupSheets.swift:114` | `加密口令` | `加密密码` | 改 | 表单及占位文字 |
| `CCHouseKit/UI/BackupSheets.swift:118` | `生成随机口令` | `生成随机密码` | 改 | 按钮及复制反馈 |
| `CCHouseKit/UI/BackupSheets.swift:126` | `生成口令失败：\(error)` | `生成密码失败：\(error)` | 改 | 随机密码生成失败 |
| `CCHouseKit/UI/BackupSheets.swift:132` | `确认口令` | `确认密码` | 改 | 表单及占位文字 |
| `CCHouseKit/UI/BackupSheets.swift:138` | `复制口令` | `复制密码` | 改 | 按钮及复制反馈 |
| `CCHouseKit/UI/BackupSheets.swift:138` | `已复制口令` | `已复制密码` | 改 | 按钮及复制反馈 |
| `CCHouseKit/UI/BackupSheets.swift:273` | `备份口令` | `备份密码` | 改 | 表单及占位文字 |
| `CCHouseKit/UI/BackupSheets.swift:274` | `输入导出时设置的口令` | `输入导出时设置的密码` | 改 | 表单及占位文字 |
| `CCHouseKit/UI/SheetChrome.swift:446` | `隐藏口令` | `隐藏密码` | 改 | VoiceOver 操作名 |
| `CCHouseKit/UI/SheetChrome.swift:446` | `显示口令` | `显示密码` | 改 | VoiceOver 操作名 |
| `CCHouseKit/UI/Specs/BackupSheetSpec.swift:47` | `备份包含代理连接信息，并使用此口令加密。` | `备份包含代理连接信息，并使用此密码加密。` | 改 | 保留具体连接信息，只改加密用语 |

## 3. 界面中的账号网络与具体代理

`CCHouseKit/UI/` 中有 56 行、58 个含「代理」的展示字符串。上面已列恢复兜底标签和导出加密说明。下表同时列出相邻的 Mac 联网文案。

### 3.1 修改

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `CCHouseKit/UI/BackupSheets.swift:325` | `需重绑代理` | `需重绑网络` | 改 | 缺失出口时的恢复徽标 |
| `CCHouseKit/UI/BackupSheets.swift:594` | `无法检测代理` | `无法检测网络` | 改 | 恢复预览统一指向备份中的设置 |
| `CCHouseKit/UI/BackupSheets.swift:600` | `代理配置无法检测` | `网络配置无法检测` | 改 | 恢复预览统一指向备份中的设置 |
| `CCHouseKit/UI/Dialogs.swift:10` | `账号「\(id)」已锁定为独立代理，当前网络配置不一致。请恢复原有的代理配置。` | `账号「\(id)」已锁定为独立代理，当前网络配置不一致。请恢复原有的网络配置。` | 改 | 模式名保留，需恢复的是账号配置 |
| `CCHouseKit/UI/Dialogs.swift:15` | `请先绑定代理，再切换网络模式。` | `请先绑定网络，再切换模式。` | 改 | 绑定动作 |
| `CCHouseKit/UI/Dialogs.swift:78` | `将清空账号内文件和登录状态，保留代理和项目文件夹授权。` | `将清空账号内文件和登录状态，保留网络设置和项目文件夹授权。` | 改 | 重置保留账号设置，后缀不变 |
| `CCHouseKit/UI/NodeSheet.swift:317` | `已更换代理` | `已更换网络` | 改 | 完成反馈 |
| `CCHouseKit/UI/NodeSheet.swift:317` | `已绑定代理` | `已绑定网络` | 改 | 完成反馈 |
| `CCHouseKit/UI/NodeSheet.swift:359` | `更换代理` | `更换网络` | 改 | 组合出成功提示和失败前缀 |
| `CCHouseKit/UI/NodeSheet.swift:359` | `绑定代理` | `绑定网络` | 改 | 组合出成功提示和失败前缀 |
| `CCHouseKit/UI/RootView.swift:480` | `代理已断开，已暂停联网` | `网络已断开，已暂停联网` | 改 | 改横幅前缀，后半继续取共享状态 |
| `CCHouseKit/UI/Specs/AccountMenuSpec.swift:148` | `需先绑定代理` | `需先绑定网络` | 改 | 未绑定状态或禁用原因 |
| `CCHouseKit/UI/Specs/AccountMenuSpec.swift:169` | `需先绑定代理` | `需先绑定网络` | 改 | 未绑定状态或禁用原因 |
| `CCHouseKit/UI/Specs/AccountStatusSpec.swift:69` | `待绑定代理` | `待绑定网络` | 改 | 未绑定状态或禁用原因 |
| `CCHouseKit/UI/Specs/AccountTxnStatus.swift:6` | `正在切换到代理…` | `正在切换网络…` | 改 | 统一运行时与界面过渡状态 |
| `CCHouseKit/UI/Specs/BackupSheetSpec.swift:23` | `备份中的代理不可用，恢复后需重新绑定。` | `备份中的网络不可用，恢复后需重新绑定。` | 改 | 恢复后重绑账号出口 |
| `CCHouseKit/UI/Specs/BackupSheetSpec.swift:39` | `绑定代理` | `绑定网络` | 改 | 进入同一绑定向导 |
| `CCHouseKit/UI/Specs/ClaudeCardSpec.swift:17` | `绑定代理后可登录` | `绑定网络后可登录` | 改 | 登录或启用条件 |
| `CCHouseKit/UI/Specs/DesktopAppSpec.swift:120` | `网络传输失败，请检查网络后重试` | `无法联网，请确认这台 Mac 已联网后重试` | 改 | 安装与移除共用的联网错误 |
| `CCHouseKit/UI/Specs/ExtensionsSpec.swift:17` | `下载经本机网络，运行时经账号代理。` | `由 Mac 下载，运行时使用账号网络。` | 改 | 区分由 Mac 下载和按账号设置运行 |
| `CCHouseKit/UI/Specs/ExtensionsSpec.swift:355` | `绑定代理后可用` | `绑定网络后可用` | 改 | 登录或启用条件 |
| `CCHouseKit/UI/Specs/NodeSheetSpec.swift:31` | `只通过你的代理上网，代理断开就暂停联网。` | `只通过你的代理上网，断开就暂停联网。` | 改 | 保留实际代理，省略重复的断开主语 |
| `CCHouseKit/UI/Specs/NodeSheetSpec.swift:32` | `直接用这台 Mac 的网络，多个账号共用同一 IP。` | `直接通过这台 Mac 上网，多个账号共用同一 IP。` | 改 | Mac 联网说明，模式名仍为本机网络 |
| `CCHouseKit/UI/Specs/NodeSheetSpec.swift:33` | `不联网，之后可随时绑定代理。` | `不联网，之后可随时绑定网络。` | 改 | 离线后的操作 |
| `CCHouseKit/UI/Specs/NodeSheetSpec.swift:62` | `更换代理` | `更换网络` | 改 | 向导标题 |
| `CCHouseKit/UI/Specs/NodeSheetSpec.swift:65` | `绑定代理` | `绑定网络` | 改 | 向导标题 |
| `CCHouseKit/UI/Specs/NodeSheetSpec.swift:66` | `绑定后只通过代理上网：代理断开就暂停联网，也不能再改回本机网络。` | `绑定后只通过代理上网，断开就暂停联网，也不能再改回本机网络。` | 改 | 保留只经代理及不可回退的警告 |
| `CCHouseKit/UI/Specs/NodeSheetSpec.swift:68` | `绑定代理` | `绑定网络` | 改 | 向导标题 |
| `CCHouseKit/UI/Specs/NodeSheetSpec.swift:69` | `绑定后只通过代理上网：代理断开就暂停联网，也不能再改回离线或本机网络。` | `绑定后只通过代理上网，断开就暂停联网，也不能再改回离线或本机网络。` | 改 | 保留只经代理及不可回退的警告 |
| `CCHouseKit/UI/Specs/OnboardingSpec.swift:88` | `可为各账号选择不同代理出口。代理断开时暂停联网，不转直连。` | `可为各账号选择不同网络出口。断开时暂停联网，不转直连。` | 改 | 账号出口及断开状态 |
| `CCHouseKit/UI/Specs/OnboardingSpec.swift:107` | `请为不同账号选择不同出口并核对 IP。代理断开时暂停联网，不会改用本机网络。` | `请为不同账号选择不同出口并核对 IP。网络断开时暂停联网，不会改用本机网络。` | 改 | 账号网络断开，保留模式名 |
| `CCHouseKit/UI/Specs/OnboardingSpec.swift:110` | `不用任何代理设置，直接用这台 Mac 的网络。多个账号会共用同一个 IP。` | `无需设置代理，直接通过这台 Mac 上网。多个账号会共用同一个 IP。` | 改 | 说明无须填写代理，明确 Mac 联网方式 |
| `CCHouseKit/UI/Specs/OnboardingSpec.swift:113` | `也可以先选「离线」，以后再随时绑定代理。` | `也可以先选「离线」，以后再随时绑定网络。` | 改 | 离线后的操作 |
| `CCHouseKit/UI/Specs/OverviewSpec.swift:30` | `正在检测代理` | `正在检测网络` | 改 | 概览检测的是账号当前出口 |
| `CCHouseKit/UI/Specs/OverviewSpec.swift:44` | `绑定代理` | `绑定网络` | 改 | 进入同一绑定向导 |
| `CCHouseKit/UI/Specs/OverviewSpec.swift:45` | `绑定代理` | `绑定网络` | 改 | 进入同一绑定向导 |
| `CCHouseKit/UI/Tabs.swift:375` | `待绑定代理` | `待绑定网络` | 改 | 未绑定状态或禁用原因 |
| `CCHouseKit/UI/Tabs.swift:408` | `待绑定代理` | `待绑定网络` | 改 | 未绑定状态或禁用原因 |
| `CCHouseKit/UI/Tabs.swift:478` | `请先启动账号，再检测代理。` | `请先启动账号，再检测网络。` | 改 | 概览检测的是账号当前出口 |
| `CCHouseKit/UI/Tabs.swift:482` | `代理尚未连接，请恢复联网后再检测。` | `网络尚未连接，请恢复联网后再检测。` | 改 | 概览检测的是账号当前出口 |
| `CCHouseKit/UI/Tabs.swift:632` | `待绑定代理` | `待绑定网络` | 改 | 未绑定状态或禁用原因 |
| `CCHouseKit/UI/Tabs.swift:633` | `绑定代理` | `绑定网络` | 改 | 进入同一绑定向导 |

### 3.2 保留

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `CCHouseKit/UI/Dialogs.swift:17` | `请为独立代理账号填写代理链接。` | `请为独立代理账号填写代理链接。` | 保留 | 模式名与实际链接 |
| `CCHouseKit/UI/NodeSheet.swift:188` | `中转代理：\(e)` | `中转代理：\(e)` | 保留 | 具体输入项、中转链路或校验原因 |
| `CCHouseKit/UI/NodeSheet.swift:444` | `代理链接` | `代理链接` | 保留 | 具体输入项、中转链路或校验原因 |
| `CCHouseKit/UI/NodeSheet.swift:445` | `粘贴代理链接，或 IP:端口:用户名:密码` | `粘贴代理链接，或 IP:端口:用户名:密码` | 保留 | 具体输入项、中转链路或校验原因 |
| `CCHouseKit/UI/NodeSheet.swift:486` | `中转代理` | `中转代理` | 保留 | 具体输入项、中转链路或校验原因 |
| `CCHouseKit/UI/NodeSheet.swift:488` | `粘贴中转代理链接（如 vless://、trojan://）` | `粘贴中转代理链接（如 vless://、trojan://）` | 保留 | 具体输入项、中转链路或校验原因 |
| `CCHouseKit/UI/NodeSheet.swift:508` | `连接顺序：本机 → 中转代理 → 代理链接（最终 IP）` | `连接顺序：本机 → 中转代理 → 代理链接（最终 IP）` | 保留 | 具体输入项、中转链路或校验原因 |
| `CCHouseKit/UI/NodeSheet.swift:530` | `中转代理：\(msg)` | `中转代理：\(msg)` | 保留 | 具体输入项、中转链路或校验原因 |
| `CCHouseKit/UI/NodeSheet.swift:531` | `中转代理：\(msg)` | `中转代理：\(msg)` | 保留 | 具体输入项、中转链路或校验原因 |
| `CCHouseKit/UI/NodeSheet.swift:543` | `中转代理：\(msg)` | `中转代理：\(msg)` | 保留 | 具体输入项、中转链路或校验原因 |
| `CCHouseKit/UI/NodeSheet.swift:544` | `中转代理：\(msg)` | `中转代理：\(msg)` | 保留 | 具体输入项、中转链路或校验原因 |
| `CCHouseKit/UI/Specs/ExtensionsSpec.swift:354` | `此服务需要独立代理` | `此服务需要独立代理` | 保留 | 模式名称 |
| `CCHouseKit/UI/Specs/NodeSheetSpec.swift:23` | `独立代理` | `独立代理` | 保留 | 模式名称 |
| `CCHouseKit/UI/Specs/NodeSheetSpec.swift:82` | `了解独享代理` | `了解独享代理` | 保留 | 外链名 |
| `CCHouseKit/UI/Specs/NodeSheetSpec.swift:97` | `延迟较高（\(ms)ms），运行中易触发断线保护；经中转连接时建议换用更近的中转代理。` | `延迟较高（\(ms)ms），运行中易触发断线保护；经中转连接时建议换用更近的中转代理。` | 保留 | 具体输入项、中转链路或校验原因 |
| `CCHouseKit/UI/Specs/OnboardingSpec.swift:106` | `独立代理` | `独立代理` | 保留 | 模式名称 |

## 4. 界面之外的提示来源与 CLI

`cli/Sources/` 内「代理」「口令」和 passphrase 均为零处。`cli/Sources/cch/main.swift:210–217` 的 list、start 等命令会输出服务端返回值或错误，因此仍需核对下表所列共享提示。以 `AccountSafetyTests.swift:672` 为例，启动待绑定账号的失败原因随菜单统一为「需先绑定网络」。`cli/Sources/CCHCLI/Command.swift:35,46` 中的 `ssh-proxy`、`ProxyCommand` 是命令和选项，保持原样。

### 4.1 账号操作、启动与 Mac 联网

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `CCHouseKit/AccountRuntime.swift:147` | `已绑定代理，账号环境未响应` | `已绑定网络，账号环境未响应` | 改 | 区分绑定成功与启动失败 |
| `CCHouseKit/AccountRuntime.swift:157` | `已绑定代理，启动失败：\(cause)` | `已绑定网络，启动失败：\(cause)` | 改 | 区分绑定成功与启动失败 |
| `CCHouseKit/AccountRuntime.swift:612` | `该账号尚未绑定代理，请先点击「绑定代理」` | `该账号尚未绑定网络，请先点击「绑定网络」` | 改 | 与按钮同名 |
| `CCHouseKit/AccountRuntime.swift:614` | `没有找到该账号的代理信息（\(store.secrets.kind.label)），请重新「更换」代理` | `没有找到该账号的代理信息（\(store.secrets.kind.label)），请点击「更换」重新设置网络` | 改 | 缺的是具体连接信息，操作指向网络卡片的「更换」 |
| `CCHouseKit/AccountRuntime.swift:905` | `代理绑定尚未恢复，请重启 cchouse` | `网络绑定尚未恢复，请重启 cchouse` | 改 | 账号绑定事务 |
| `CCHouseKit/AccountRuntime.swift:1351` | `本机网络未恢复，请稍后重试。` | `这台 Mac 尚未联网，请稍后重试。` | 改 | 等待 Mac 重新联网 |
| `CCHouseKit/AccountRuntime.swift:1413` | `正在切换到代理…` | `正在切换网络…` | 改 | 统一运行时与界面过渡状态 |
| `CCHouseKit/AccountRuntime.swift:1442` | `当前处于临时离线维护状态，请等待完成后再绑定代理` | `当前处于临时离线维护状态，请等待完成后再绑定网络` | 改 | 账号操作准入或重试 |
| `CCHouseKit/AccountRuntime.swift:1444` | `请等账号环境启动或关机后再绑定代理` | `请等账号环境启动或关机后再绑定网络` | 改 | 账号操作准入或重试 |
| `CCHouseKit/AccountRuntime.swift:1505` | `代理已保存，等待本机网络恢复。` | `网络设置已保存，等待这台 Mac 重新联网。` | 改 | 区分账号设置与 Mac 联网 |
| `CCHouseKit/AccountStore.swift:43` | `账号 \(id) 有未完成的代理绑定，暂不可用` | `账号 \(id) 有未完成的网络绑定，暂不可用` | 改 | 账号绑定事务 |
| `CCHouseKit/AccountStore.swift:45` | `请通过绑定代理完成这次网络切换` | `请先绑定网络以完成切换` | 改 | 账号网络切换 |
| `CCHouseKit/AccountStore.swift:51` | `使用独立代理前须绑定代理` | `使用独立代理前须绑定网络` | 改 | 保留模式名，统一绑定动作 |
| `CCHouseKit/AppModel.swift:237` | `已处理上次中断的代理绑定：` | `已处理上次中断的网络绑定：` | 改 | 账号绑定事务 |
| `CCHouseKit/AppModel.swift:241` | `以下账号的代理绑定恢复失败，暂不加载：\n` | `以下账号的网络绑定恢复失败，暂不加载：\n` | 改 | 账号绑定事务 |
| `CCHouseKit/AppModel.swift:458` | `账号设置已变化，请重新绑定代理，或将此账号关机后再启动。` | `账号设置已变化，请重新绑定网络，或将此账号关机后再启动。` | 改 | 账号操作准入或重试 |
| `CCHouseKit/AppModel.swift:883` | `绑定代理后可用` | `绑定网络后可用` | 改 | 账号操作准入或重试 |
| `CCHouseKit/ComponentDownloader.swift:809` | `网络连接失败（\(code)）` | `下载中断（\(code)）` | 改 | 仅用于组件下载，保留错误码 |

### 4.2 具体代理、凭据和诊断

一并列出易误改的持久化值和诊断匹配词。待绑定时 `CCHouseKit/UI/Tabs.swift:369` 不展示端点工具提示，状态另取界面文案。

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `CCHCore/AccountConfig.swift:37` | `待绑定代理` | `待绑定代理` | 保留 | 写入配置的占位值，界面另取状态，不改持久化数据 |
| `CCHCore/AttachCwd.swift:169` | `「\(path)」与 cchouse 数据目录（内有代理密钥）重叠，任何情况下都不能共享；\(tail)` | `「\(path)」与 cchouse 数据目录（内有代理密钥）重叠，任何情况下都不能共享；\(tail)` | 保留 | 指实际密钥或链接 |
| `CCHCore/BackupContainer.swift:152` | `独立代理锁定与网络模式冲突` | `独立代理锁定与网络模式冲突` | 保留 | 模式名称 |
| `CCHCore/BackupContainer.swift:155` | `只有使用独立代理的账号才能携带代理凭据` | `只有使用独立代理的账号才能携带代理凭据` | 保留 | 归档中的具体凭据 |
| `CCHCore/BackupContainer.swift:158` | `代理凭据声明与归档内容不一致` | `代理凭据声明与归档内容不一致` | 保留 | 归档中的具体凭据 |
| `CCHCore/BackupContainer.swift:1066` | `无法解析代理凭据` | `无法解析代理凭据` | 保留 | 归档中的具体凭据 |
| `CCHCore/FolderPolicy.swift:111` | `这是 cchouse 的数据目录、其中的子目录或包含它的上级目录（内有代理密钥），任何情况下都不能共享给账号环境。` | `这是 cchouse 的数据目录、其中的子目录或包含它的上级目录（内有代理密钥），任何情况下都不能共享给账号环境。` | 保留 | 指实际密钥或链接 |
| `CCHCore/Maintenance.swift:138` | `没有找到该账号的代理` | `没有找到该账号的代理` | 保留 | 旧诊断词匹配，非展示文本 |
| `CCHCore/Maintenance.swift:138` | `代理信息` | `代理信息` | 保留 | 旧诊断词匹配，非展示文本 |
| `CCHCore/NetHelperFailure.swift:105` | `连接代理失败` | `连接代理失败` | 保留 | 探测特定代理的连接或解析能力 |
| `CCHCore/NetHelperFailure.swift:107` | `代理用户名或密码错误` | `代理用户名或密码错误` | 保留 | 代理地址、参数或认证诊断 |
| `CCHCore/NetHelperFailure.swift:108` | `无法经代理解析域名` | `无法经代理解析域名` | 保留 | 探测特定代理的连接或解析能力 |
| `CCHCore/NetHelperFailure.swift:111` | `代理参数不受支持` | `代理参数不受支持` | 保留 | 代理地址、参数或认证诊断 |
| `CCHCore/NetHelperFailure.swift:119` | `请确认代理地址和端口可连接；经中转连接时，中转代理也要可用。` | `请确认代理地址和端口可连接；经中转连接时，中转代理也要可用。` | 保留 | 代理地址、参数或认证诊断 |
| `CCHCore/NetHelperFailure.swift:120` | `请核对 VLESS REALITY 的 pbk / sni / sid / flow 是否与服务端一致，或代理是否被拦截。` | `请核对 VLESS REALITY 的 pbk / sni / sid / flow 是否与服务端一致，或代理是否被拦截。` | 保留 | 代理地址、参数或认证诊断 |
| `CCHCore/NetHelperFailure.swift:121` | `请核对代理的用户名、密码或 UUID。` | `请核对代理的用户名、密码或 UUID。` | 保留 | 代理地址、参数或认证诊断 |
| `CCHCore/NetHelperFailure.swift:122` | `经代理的 TCP 域名解析（53 / 443 端口）未通过，请确认代理支持 TCP 转发并能返回有效解析结果。` | `经代理的 TCP 域名解析（53 / 443 端口）未通过，请确认代理支持 TCP 转发并能返回有效解析结果。` | 保留 | 探测特定代理的连接或解析能力 |
| `CCHCore/NetHelperFailure.swift:123` | `若连接的是本机 Clash / Surge 等代理软件端口，请关闭其 fake-ip，或换用远程代理。` | `若连接的是本机 Clash / Surge 等代理软件端口，请关闭其 fake-ip，或换用远程代理。` | 保留 | 区分代理软件与远程代理 |
| `CCHCore/NodeURI.swift:26` | `当前不支持 Hysteria2，请换用支持的代理链接。` | `当前不支持 Hysteria2，请换用支持的代理链接。` | 保留 | 粘贴的链接、软件或协议 |
| `CCHCore/NodeURI.swift:64` | `请粘贴代理链接` | `请粘贴代理链接` | 保留 | 粘贴的链接、软件或协议 |
| `CCHCore/NodeURI.swift:70` | `这是订阅或网页地址，不能直接使用。请在代理软件里复制单条代理链接（vless://、trojan://、ss://、socks5://）。` | `这是订阅或网页地址，不能直接使用。请在代理软件里复制单条代理链接（vless://、trojan://、ss://、socks5://）。` | 保留 | 粘贴的链接、软件或协议 |
| `CCHCore/NodeURI.swift:72` | `一次只能粘贴一条代理链接` | `一次只能粘贴一条代理链接` | 保留 | 粘贴的链接、软件或协议 |
| `CCHCore/NodeURI.swift:130` | `请粘贴有效的代理链接` | `请粘贴有效的代理链接` | 保留 | 粘贴的链接、软件或协议 |
| `CCHCore/NodeURI.swift:371` | `这是代理软件的订阅导入链接。请在代理软件里复制单条代理链接。` | `这是代理软件的订阅导入链接。请在代理软件里复制单条代理链接。` | 保留 | 粘贴的链接、软件或协议 |
| `CCHCore/NodeURI.swift:374` | `暂不支持 \(label) 代理，请换用 vless://、trojan://、ss:// 或 socks5://。` | `暂不支持 \(label) 代理，请换用 vless://、trojan://、ss:// 或 socks5://。` | 保留 | 粘贴的链接、软件或协议 |
| `CCHCore/NodeURI.swift:389` | `这是订阅内容，请只复制其中一条代理链接。` | `这是订阅内容，请只复制其中一条代理链接。` | 保留 | 粘贴的链接、软件或协议 |
| `CCHCore/ProxyProbe.swift:38` | `代理地址必须是 IPv4` | `代理地址必须是 IPv4` | 保留 | 代理地址、参数或认证诊断 |
| `CCHCore/ProxyProbe.swift:39` | `超时：代理在限定时间内没有应答` | `超时：代理在限定时间内没有应答` | 保留 | 探测特定代理的连接或解析能力 |
| `CCHCore/ProxyProbe.swift:150` | `连接代理` | `连接代理` | 保留 | 探测特定代理的连接或解析能力 |
| `CCHCore/ProxyProbe.swift:234` | `每次测出的 IP 都不同（\(ips.joined(separator: " / "))），这是轮换 IP 的代理。请换用固定 IP 的代理。` | `每次测出的 IP 都不同（\(ips.joined(separator: " / "))），这是轮换 IP 的代理。请换用固定 IP 的代理。` | 保留 | 实际代理的 IP 类型 |
| `CCHCore/ProxyProbe.swift:236` | `测出的 IP \(ip) 不是公网地址，通常是本机代理软件开了 fake-ip。请关闭 fake-ip，或换用远程代理。` | `测出的 IP \(ip) 不是公网地址，通常是本机代理软件开了 fake-ip。请关闭 fake-ip，或换用远程代理。` | 保留 | 区分代理软件与远程代理 |
| `CCHCore/SecretStore.swift:179` | `无法确认替换凭据属于本次代理变更，已保留账号原件` | `无法确认替换凭据属于本次代理变更，已保留账号原件` | 保留 | 替换凭据的归属校验 |
| `CCHCore/XrayConfig.swift:28` | `代理参数无效：\(s)` | `代理参数无效：\(s)` | 保留 | 代理地址、参数或认证诊断 |
| `CCHouseKit/AccountBackupCoordinator.swift:209` | `读取或解析代理凭据失败：\(reason)` | `读取或解析代理凭据失败：\(reason)` | 保留 | 归档中的具体凭据 |
| `CCHouseKit/AccountBackupCoordinator.swift:323` | `未找到当前账号的代理凭据，无法连同代理导出` | `未找到当前账号的代理凭据，无法连同代理导出` | 保留 | 归档中的具体凭据 |
| `CCHouseKit/AccountBackupCoordinator.swift:564` | `代理链接格式无效` | `代理链接格式无效` | 保留 | 粘贴的链接、软件或协议 |
| `CCHouseKit/AccountRuntime.swift:1154` | `经代理的连接检查未通过（超时或无响应，可能是代理延迟过高或已断开），已暂停联网并自动重试。` | `经代理的连接检查未通过（超时或无响应，可能是代理延迟过高或已断开），已暂停联网并自动重试。` | 保留 | 具体转发链路的探测原因 |
| `CCHouseKit/AccountRuntime.swift:1365` | `没有找到该账号的代理信息（\(store.secrets.kind.label)）` | `没有找到该账号的代理信息（\(store.secrets.kind.label)）` | 保留 | 缺的是具体代理信息，保留诊断归类 |
| `CCHouseKit/AccountStore.swift:41` | `账号 \(id) 已锁定使用独立代理。当前网络设置与锁定状态不一致，请恢复为独立代理` | `账号 \(id) 已锁定使用独立代理。当前网络设置与锁定状态不一致，请恢复为独立代理` | 保留 | 模式名称 |
| `CCHouseKit/AccountStore.swift:50` | `当前网络模式只允许切换到独立代理` | `当前网络模式只允许切换到独立代理` | 保留 | 模式名称 |
| `CCHouseKit/MaintenanceCenter.swift:106` | `零凭据、已脱敏：不含代理链接与密钥、真实公网 IP、邮箱和个人路径。可附到 GitHub Issue。` | `零凭据、已脱敏：不含代理链接与密钥、真实公网 IP、邮箱和个人路径。可附到 GitHub Issue。` | 保留 | 指实际密钥或链接 |

底层工具的三条错误同样保留，均指具体连接或认证。位置相对仓库根目录。

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `rust/cch-nethelper/src/lib.rs:28` | `无法经代理连接远端，请检查节点地址、端口、前置节点和宿主路由。` | `无法经代理连接远端，请检查节点地址、端口、前置节点和宿主路由。` | 保留 | 代理连接、认证或软件诊断 |
| `rust/cch-nethelper/src/lib.rs:36` | `代理拒绝认证，请检查节点的认证信息。` | `代理拒绝认证，请检查节点的认证信息。` | 保留 | 代理连接、认证或软件诊断 |
| `rust/cch-nethelper/src/lib.rs:42` | `出口或 DNS 返回了保留地址 {0}，请检查本机代理的 Fake-IP、DNS 劫持或内网解析设置。` | `出口或 DNS 返回了保留地址 {0}，请检查本机代理的 Fake-IP、DNS 劫持或内网解析设置。` | 保留 | 代理连接、认证或软件诊断 |

## 5. 中英文 README

按短语列出可见用语，其余内容沿用原文。英文仅将 passphrase 改为 password，保留现有 proxy 表达。

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `README.md:29` | `默认「独立代理」需粘贴单条代理链接` | `默认「独立代理」需粘贴单条代理链接` | 保留 | 模式与输入内容 |
| `README.md:43` | `已绑定独立代理` | `已绑定独立代理` | 保留 | 指定模式的前提 |
| `README.md:49` | `独立代理` | `独立代理` | 保留 | 模式名 |
| `README.md:49` | `只走绑定的代理` | `只走绑定的代理` | 保留 | 实际转发路径 |
| `README.md:49` | `不同代理可能共用出口` | `不同代理可能共用出口` | 保留 | 不同实体可共享 IP |
| `README.md:49` | `绑定后不能改回本机网络。` | `绑定网络后不能改回本机网络。` | 改 | 明确绑定对象 |
| `README.md:50` | `之后可绑定代理。` | `之后可绑定网络。` | 改 | 指向概览操作 |
| `README.md:51` | `暂停、换代理、代理进程退出或 Mac 换网后，独立代理在 1 秒内停止转发。` | `暂停、更换账号网络、代理进程退出或 Mac 换网后，独立代理在 1 秒内停止转发。` | 改 | 区分账号设置、进程和 Mac 换网，时限不变 |
| `README.md:57` | `「导出备份…」用口令加密账号配置` | `「导出备份…」用密码加密账号配置` | 改 | 导出 |
| `README.md:57` | `已绑定的代理连接信息` | `已绑定的代理连接信息` | 保留 | 归档的具体内容 |
| `README.md:57` | `妥善保管口令。` | `妥善保管密码。` | 改 | 保管 |
| `README.md:59` | `原代理不可用时需重新绑定。` | `备份中的网络不可用时需重新绑定。` | 改 | 与恢复预览一致 |
| `README.md:69` | `独立代理和离线账号` | `独立代理和离线账号` | 保留 | 模式名 |
| `README.md:69` | `代理由 Xray-core 提供` | `代理由 Xray-core 提供` | 保留 | 具体实现 |
| `README.md:69` | `代理凭据` | `代理凭据` | 保留 | 实际凭据 |
| `README.md:70` | `cch ssh-proxy` | `cch ssh-proxy` | 保留 | 命令名 |
| `README.en.md:31` | `Dedicated proxy` | `Dedicated proxy` | 保留 | 模式名 |
| `README.en.md:31` | `独立代理` | `独立代理` | 保留 | 中文对照 |
| `README.en.md:31` | `paste one proxy link` | `paste one proxy link` | 保留 | 实际输入 |
| `README.en.md:51` | `a bound dedicated proxy` | `a bound dedicated proxy` | 保留 | 服务要求具体模式 |
| `README.en.md:57` | `Dedicated proxy` | `Dedicated proxy` | 保留 | 模式名 |
| `README.en.md:57` | `the bound proxy` | `the bound proxy` | 保留 | 实际转发路径 |
| `README.en.md:57` | `Different proxies can share an exit.` | `Different proxies can share an exit.` | 保留 | 具体代理 |
| `README.en.md:57` | `Binding a proxy prevents switching back to Local Network.` | `Binding a proxy prevents switching back to Local Network.` | 保留 | 沿用英文 proxy 表达 |
| `README.en.md:58` | `until you bind a proxy.` | `until you bind a proxy.` | 保留 | 沿用英文 proxy 表达 |
| `README.en.md:59` | `For dedicated proxies, forwarding stops within one second of a pause, proxy switch, proxy process exit or a change in the Mac’s network.` | `For dedicated proxies, forwarding stops within one second of a pause, proxy switch, proxy process exit or a change in the Mac’s network.` | 保留 | 沿用英文 proxy 表达 |
| `README.en.md:65` | `Keep the passphrase safe.` | `Keep the password safe.` | 改 | 保管 |
| `README.en.md:65` | `bound proxy connection details` | `bound proxy connection details` | 保留 | 实际连接信息 |
| `README.en.md:69` | `enter the passphrase.` | `enter the password.` | 改 | 恢复 |
| `README.en.md:69` | `Rebind an unavailable proxy.` | `Rebind an unavailable proxy.` | 保留 | 沿用英文 proxy 表达 |
| `README.en.md:83` | `A dedicated-proxy or offline account` | `A dedicated-proxy or offline account` | 保留 | 模式名 |
| `README.en.md:83` | `Proxy credentials` | `Proxy credentials` | 保留 | 实际凭据 |
| `README.en.md:84` | `cch ssh-proxy` | `cch ssh-proxy` | 保留 | 命令名 |

## 6. UX 规格与其他命中

### 6.1 `docs/ux/README.md` §9

| 基线行 | 原场景与用语 | 新场景 | 统一用语 |
|---|---|---|---|
| 新增 | — | 备份加密用的字串 | 密码 |
| 新增 | — | 账号的出口设置 | 网络 |
| 231 | 独立代理失联后的网络状态 → 已暂停联网 | 账号网络断开后的状态 | 已暂停联网 |
| 232 | 代理断开横幅 → 代理已断开，已暂停联网 | 网络断开横幅 | 网络已断开，已暂停联网 |
| 240 | 给本机网络 / 离线 / 待绑定账号加代理 → 按钮、向导均为「绑定代理」 | 给本机网络 / 离线 / 待绑定账号绑定网络 | 按钮「绑定网络」，向导标题「绑定网络」 |
| 新增 | — | 更换已绑定的网络 | 按钮「更换」，向导标题「更换网络」 |

236–237 行模式名维持「离线」「独立代理」。255 行补充门禁范围、具体代理与 Mac 联网的区分规则，保留共享暂停状态的单一来源。

### 6.2 同步引用

- §6 第 201 行改为「等宽，密码」。§7 第 208、212、214、215 行更新绑定与更换向导、恢复预览及完成页，保留「代理链接」「中转代理」「连接代理」和不可回退说明。§8 第 220、221、223 行更新重置保留项、导出提示、密码字段及操作。
- 同文第 19、63、71、73、94、107、121、170、180、306、348、355、360、395、396 行同步涉及的安全警告、启动/断开状态、操作、链接示例和扩展说明。第 272 行的卡片名不变。冻结的模式顺序、按钮层级和状态投影不动。
- `scripts/gen-ux-preview.py:75,78,90,137,139,148,150,151,153,198,204,207,208,211,213,214,216` 同步图名说明和检查项，含两处「口令框」与「所选文件与口令」。`app/Tests/CCHouseKitTests/UXMatrixTests.swift:466` 的失败样例改为「密码错误或备份文件已损坏」。`docs/ux/matrix/export.md:7–9`、`export.json:9,20,32` 和 `docs/ux/preview.html:54` 的旧词由生成器消除。
- `CCHouseKit/UI/Specs/OverviewSpec.swift:35` 为描述按钮的注释，可随按钮同步。Swift 内部 passphrase 标识符、技术注释及 `CCHouseKit/BackupPassphraseClipboard.swift:4` 私有标记均保留。禁止全仓批量替换。

### 6.3 其余「口令」命中

非展示文本按原范围保留。这里只列命中短语，备份容器规范中的技术用语不随界面改写。

| 文件:行 | 原文 | 新文 | 类别 | 理由 |
|---|---|---|---|---|
| `docs/contracts/backup-container.md:9` | 口令、导出口令、恢复口令 | 同左 | 保留 | 备份容器技术契约 |
| `docs/contracts/backup-container.md:64` | 备份口令不持久化 | 同左 | 保留 | 存储及剪贴板技术契约 |
| `docs/contracts/desktop-app.md:78` | 空口令集合、别名和口令、已有口令 | 同左 | 保留 | 客机钥匙环 |
| `docs/contracts/desktop-app.md:79` | 空口令钥匙环 | 同左 | 保留 | 客机钥匙环 |
| `app/REPORT.md:131` | 含引号、反斜杠、% 的口令 | 同左 | 保留 | 历史日志测试 |
| `app/REPORT.md:161` | 入站一次性口令 | 同左 | 保留 | 历史测试记录 |
| `app/REPORT.md:166` | 口令不进 argv | 同左 | 保留 | 历史探测测试 |

## 7. 验收计划

所有命令在独立 worktree、临时隔离的 `CCHOUSE_HOME`、`CCH_BACKGROUND=1` 下执行。仅使用合成账号与独立开发 App。执行结果附在 PR 中。

### 7.1 先红后绿

1. 先只改 `UXSnapshotTests.swift:1269` 的 `testSourceLintGlossary`。沿用已有界面字面量检查并禁止「口令」。新规则额外覆盖 `AccountBackupCoordinator`、`CCHCore/BackupContainer`、`AccountRuntime`、`AccountStore` 与 CLI 提示源，避免只改表单而遗漏底层错误。额外范围只套用新规则，避免旧规则误判内部字段。
2. 禁止旧出口短语，如「绑定代理」「重绑代理」「更换代理」「代理绑定」「正在切换到代理」「代理已断开」「备份中的代理不可用」「检测代理」「账号代理」。保留「独立代理」「代理链接」「中转代理」「了解独享代理」「连接代理」「代理用户名或密码错误」。避免匹配变量名、剪贴板类型或诊断字段。正向断言取实际规格，核对绑定和更换向导、概览动作、恢复提示、待绑定状态、横幅及备份密码提示。横幅继续拼接 `AccountPhase.pausedDisconnected.label`。
3. 在未改文案时运行 `swift test --package-path app --filter UXSnapshotTests.testSourceLintGlossary`，记录失败的文件和词，必须有「口令」命中。编译或依赖错误不算红灯。再改获批文案，原命令转绿。更新同文案的行为断言，包括控制接口启动失败、VoiceOver、待绑定菜单、重试、下载错误和重置确认，保留状态码、可用性与交互断言。
4. 用 `CCH_UPDATE_GOLDEN=1 swift test --package-path app --filter UXMatrixTests` 生成 L2，随后取消更新变量复跑比对。`terminology.md` 和 `terminology.json` 同步新增密码与账号网络示例，绑定动作由实际规格派生。预计还影响 `account-operation`、`claude-card`、`confirmations`、`desktop-app-row`、`export`、`extensions-card`、`node-binding`、`node-sheet`、`overview-actions`、`overview`、`power-control`、`restore`、`status-surfaces` 的 Markdown 和 JSON，以及 `onboarding.json`、`workspace-startup.md`。只保留有对应文字变化的差异。

### 7.2 快照范围

核对现有渲染图和测试夹具后预计影响 **37 个场景**。下表省略 `docs/ux/shots/` 及 `.png`。逐一检查浅色图和已有的 `-dark` 深色图。

| 变化 | 快照名 |
|---|---|
| 导出、恢复 | `export-form`、`restore-pick`、`account-entry-restore`、`restore-preview-failed`、`restore-done-pending` |
| 引导首页 | `setup-page-fresh`、`setup-page-paused`、`setup-page-installing`、`welcome-ready`、`welcome-disabled`、`guide-sheet` |
| 新建模式说明 | `node-fixed-default`、`node-fixed-convert`、`node-fixed-advanced`、`node-hostdirect`、`node-offline` |
| 绑定、更换、切换 | `node-bind-hostdirect`、`node-bind-hostdirect-confirm`、`node-bind-offline`、`node-bind-offline-confirm`、`node-replace-confirm`、`node-binding-transition` |
| 断开和待绑定 | `banner-disconnect`、`overview-pending`、`terminal-pending` |
| 复用概览卡片 | `desktop-overview-none`、`desktop-overview`、`workspace-reset-locked`、`workspace-startup-unconfirmed` |
| 扩展下载与运行提示 | `extensions-sheet`、`extensions-sheet-updating`、`extensions-sheet-failed`、`extensions-sheet-unreadable`、`extensions-sheet-loading`、`desktop-extension-groups`、`desktop-resume-stopped`、`desktop-resume-removal` |

已有深色图的 6 个场景为 `desktop-overview`、`extensions-sheet`、`extensions-sheet-updating`、`desktop-extension-groups`、`desktop-resume-stopped`、`desktop-resume-removal`。其余 31 个只刷新现有浅色图。共 43 张，不新增快照。复用现有渲染函数和外观参数，不改产品布局。绑定警告原本即为两行，不能新增第三行。

- 概览卡片标题不变，两张 README 展示图没有本次替换目标。
- `restore-preview-ok` 使用真实格式的合成端点，不走兜底标签。`node-checking`、`node-passed` 和 `node-passed-high-latency` 展示具体代理探测步骤，预计不变。未出现在现有静态图中的复制成功、缺少端点、无凭据徽标、引导第二页及动态报错另用规格和状态断言核对。
- 运行 `CCH_UPDATE_SHOTS=1 swift test --package-path app --filter UXSnapshotTests`、`python3 scripts/gen-ux-preview.py`。逐张对照相同外观的前后图，核对文字、尺寸、行数、截断、按钮位置、图标和颜色。若多折行，缩短文案后复查。无关的系统渲染差异不随 PR 提交。
- 运行 `CCH_BACKGROUND=1 bash scripts/ux-live-audit.sh` 并指定独立临时输出目录，仅后台按窗口抓取。记录可覆盖的真机画面及离屏验证范围，不用前台菜单或接管键鼠。

### 7.3 全量验证

在关闭更新变量后运行 `bash scripts/ci-native.sh test`（Rust、App、CLI，警告按错误处理）、`CCH_HOSTILE=1 python3 -I scripts/run-shell-tests.py scripts/tests/test-*.sh guest-image/tests/test-*.sh`、`scripts/privacy-audit.sh` 和 `git diff --check`。复查两份 README 与所有展示源，逐条解释剩余「代理」，确认没有旧备份提示。PR 记录命令、红绿证据、快照对照与未覆盖项，核对当前提交的 CI，交独立审查后再合流。
