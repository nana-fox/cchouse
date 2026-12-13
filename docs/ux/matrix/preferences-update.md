# 偏好设置 · 检查 App 更新（Sparkle 2）

应用更新仅在正式生产环境下启用 Sparkle 2（`https://cchouse.app/appcast.xml`，EdDSA 验签与签名 feed）；满足任一非生产/隔离条件（开发版、`CCH_BACKGROUND=1`、非默认 `CCHOUSE_HOME`、`CCH_UI_PREVIEW=1`、只读卷或 App Translocation）时不启动更新器、不联网、不写 `com.cchouse.app` defaults。

| 状态 | 副标题 | 主按钮 | 开关可用性 |
|---|---|---|---|
| 正式版 · 自动检查开启 | 当前版本 0.1.30 · 每天自动检查 | 检查更新 | 自动检查可用；自动下载可用 |
| 正式版 · 自动检查关闭 | 当前版本 0.1.30 · 手动检查 | 检查更新 | 自动检查可用；自动下载禁用 |
| 正式版 · 有温和提醒（`0.1.32`） | 有新版本 0.1.32 | 查看更新 | 同上；菜单栏菜单底部临时显示「有新版本 0.1.32…」 |
| 正式版 · 等待活跃任务完成 | 正在 \<任务\>，完成后自动更新 | 检查更新 | 任务完成后自动放行或弹出关机确认 |
| 开发版 | 当前版本 0.1.30-dev · 开发版不检查更新 | 检查更新（禁用） | 均禁用 |
| 只读卷 / App Translocation | 当前版本 0.1.30 · 请将 cchouse 移到「应用程序」后再更新 | 检查更新（禁用） | 均禁用 |

`AppUpdateTests` 与 `V014MaintenanceTests` 验证 5 重禁启门禁、三态重启门禁、温和提醒策略、Sheet 收起与 `Info.plist` 断言，`V014UITests` 验证副标题和按钮/开关接线，`UXSnapshotTests.testRenderPreferencesUpdateReminder` 生成温和提醒快照（[浅色](../shots/preferences-update-reminder.png)、[深色](../shots/preferences-update-reminder-dark.png)）。
