# 偏好设置 · 检查 App 更新

检查只对 `https://github.com/nana-fox/cchouse/releases/latest` 发一次 `HEAD`，跟随官方重定向，从最终地址 `/releases/tag/vX.Y.Z` 读出版本号，不调用 GitHub REST API。

| GitHub 响应 | 副标题 | 按钮 |
|---|---|---|
| 跳转到 `/releases/tag/vX.Y.Z`，版本更高 | 新版本 X.Y.Z | 下载（打开该版本官方页面） |
| 跳转到 `/releases/tag/vX.Y.Z`，版本相同或更低 | 0.1.29 · 已是最新 | 检查更新 |
| 404，或停留在 `/releases` 未跳到具体版本 | 检查失败：还没有正式发布的版本 | 重试 |
| 跳转或最终地址不在本仓库官方发布页 | 检查失败：GitHub 返回了非官方地址 | 重试 |
| 429 或明确限流的 403，有等待时长 | 请求过于频繁，请约 42 秒后再试 / 请求过于频繁，请约 1 分钟后再试 | 前往下载页、重试 |
| 429 或明确限流的 403，无等待时长 | 暂时无法检查更新，请稍后重试 | 前往下载页、重试 |
| 普通 403、其他 HTTP 状态或网络错误 | 检查失败：GitHub 返回 HTTP 403 / 检查失败：（系统错误说明） | 重试 |

`UpdateCheckTests` 与 `V014MaintenanceTests` 验证分类，`V014UITests` 验证副标题和按钮接线，`UXSnapshotTests.testRenderPreferencesUpdateRateLimited` 生成限流等待快照（[浅色](../shots/preferences-update-rate-limited.png)、[深色](../shots/preferences-update-rate-limited-dark.png)）。
