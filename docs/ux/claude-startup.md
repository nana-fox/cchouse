# 已有账号的 Claude Code 首窗准备

对应启动决策〔L1〕。在公共入口图中，宿主缓存缺失且未暂缓时按是否有账号分支。有账号显示工作区及准备弹窗，无账号沿用准备主页面。

| 前置状态 | 首个可见页面 | 自动动作 | 欢迎页 / 侧栏 `+ 新建账号` / `⌘N` | 允许下载 Claude Code？ |
| --- | --- | --- | --- | --- |
| 底包已就绪、缺 Claude Code 缓存、有账号 | 账号工作区上的「正在准备 cchouse」弹窗。恢复提示和已打开的弹窗先处理 | 首次显示主窗口时，通过本机网络自动准备一次，含 CLI 后台启动后第一次从 Dock 或菜单打开 | 下载期间禁用 | 是 |

CLI 后台阶段没有主窗口，也不发准备请求。附着弹窗负责当前的取消、重试和「稍后」。概览横幅在背景显示缓存状态，弹窗关闭后仍可使用概览和偏好设置手动准备。

[L2 首窗矩阵](matrix/claude-startup.md) · [L3 下载进度](shots/workspace-claude-startup-progress.png) · [L3 失败重试](shots/workspace-claude-startup-retry.png) · [L3 稍后](shots/workspace-claude-startup-later.png)

快照使用真实工作区和 AppKit 附着弹窗，以各自的视图位图按窗口位置合成。底包与账号使用隔离夹具，Claude Code 请求使用 URL 替身。用 `CCH_UPDATE_GOLDEN=1 CCH_UPDATE_SHOTS=1 swift test --package-path app --filter testCLIBackgroundFirstWindow` 生成矩阵和快照。
