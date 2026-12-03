# 已有账号的 Claude Code 首窗矩阵

由 ClaudeCacheTests 通过真实 AppDelegate 入口生成。各行使用合格底包和空宿主缓存，替身返回 HTTP 503 以便观察弹窗和请求次数。请求数按同一实例累计。

| 状态 | 入口 | 主窗口可见 | 弹窗 | 请求数 | 已暂缓 |
| --- | --- | --- | --- | --- | --- |
| cli-background | CLI 后台启动 | 否 | — | 0 | 否 |
| first-window-dock | Dock 首次打开 | 是 | claude-setup | 1 | 否 |
| reopen-after-dock | 关闭弹窗后再次打开 | 是 | — | 1 | 否 |
| first-window-menu | 菜单首次打开 | 是 | claude-setup | 1 | 否 |
| later-after-menu | 选择「稍后」后再次打开 | 是 | — | 1 | 是 |
