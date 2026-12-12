# 偏好设置 · 检查 App 更新

| GitHub 响应 | 副标题 | 按钮 |
|---|---|---|
| 429 或明确限流的 403，有等待时长 | 请求过于频繁，请约 42 秒后再试 / 请求过于频繁，请约 1 分钟后再试 | 前往下载页 |
| 429 或明确限流的 403，无等待时长 | 暂时无法检查更新，请稍后重试 | 前往下载页 |
| 普通 403 | 检查失败：GitHub 返回 HTTP 403 | 重试 |

`V014UITests` 验证副标题和按钮接线，`UXSnapshotTests.testRenderPreferencesUpdateRateLimited` 生成[限流等待快照](../shots/preferences-update-rate-limited.png)。
