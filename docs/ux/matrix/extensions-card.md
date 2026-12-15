# 概览 · 扩展卡片

由 UXMatrixTests 生成。

| 状态 | 卡片 | 契约行 | 中间区 | 标红 | 悬停 | 运行开关 | 宿主接入复选框 | 更多操作 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| no-extensions | hidden | — | （不显示） | — | — | — | — | — |
| cached-no-key | hidden | — | （不显示） | — | — | — | — | — |
| cached-other-key | hidden | — | （不显示） | — | — | — | — | — |
| settings-unreadable-with-library | rows | 2 | 扩展设置无法读取 | 1 | — | 关、禁用 | — | — |
| library-unreadable | unreadable | — | 无法读取已安装的扩展 | — | — | — | — | — |
| 1-removing | rows | 1 | 正在移除… | 0 | — | 开、禁用 | — | — |
| 2-settings-unreadable | rows | 2 | 扩展设置无法读取 | 1 | — | 关、禁用 | — | — |
| 3-offline-or-pending | rows | 3 | 需绑定独立网络 | 0 | — | 关、禁用 | — | — |
| 4-host-direct | rows | 4 | 需要独立网络 | 0 | — | 关、禁用 | — | — |
| 5-exporting | rows | 5 | 正在导出备份 | 0 | — | 开、禁用 | — | — |
| 6-operation | rows | 6 | 正在重启环境… | 0 | — | 开、禁用 | — | — |
| 7-stopped | rows | 7 | 未启动 | 0 | — | 关 | — | — |
| 8-vm-stopped | rows | 8 | 开机后启动 | 0 | — | 开 | — | — |
| 9-vm-starting | rows | 9 | 正在启动… | 0 | — | 开 | — | — |
| 10-restart-required | rows | 10 | 重启环境后可用 | 0 | — | 开 | — | — |
| 11-store-unavailable | rows | 11 | 扩展存储异常 | 1 | — | 开 | — | — |
| 12-guest-not-ready | rows | 12 | 正在启动… | 0 | — | 开 | — | — |
| 13-unsupported | rows | 13 | 这个环境建得较早，暂时用不了扩展 | 0 | — | 开、禁用 | — | — |
| 14-network-paused | rows | 14 | 已暂停联网 | 0 | — | 开 | — | — |
| 15-connecting | rows | 15 | 正在连接… | 0 | — | 开 | — | — |
| 16-port-in-use | rows | 16 | 端口被占用 | 1 | — | 开 | — | — |
| 17-failed | rows | 17 | 扩展文件校验失败 | 1 | — | 开 | — | — |
| 18-unavailable | rows | 18 | 暂不可用 | 0 | — | 开 | — | — |
| 19-running | rows | 19 | 运行中 | 0 | — | 开 | — | 复制地址、复制令牌 |
| 20-other | rows | 20 | 正在启动… | 0 | — | 开 | — | — |
| unsupported-upgradeable | rows | 13 | 重启更新后可用 | 0 | — | 开、禁用 | — | — |
| failed-retry | rows | 17 | 启动失败 | 1 | — | 开 | — | — |
| host-switch-off | rows | 7 | 未启动 | 0 | — | 关 | — | — |
| host-use-vm-stopped | rows | 8 | 开机后启动 | 0 | — | 开 | 未勾选 | — |
| host-active-vm-stopped | rows | 8 | 开机后启动 | 0 | — | 开 | 已勾选 · 暂不可用 | — |
| host-active-manifest-unavailable | rows | 8 | 开机后启动 | 0 | — | 开 | 已勾选 · 暂不可用 | — |
| host-use-running | rows | 19 | 运行中 | 0 | — | 开 | 未勾选 | 复制地址、复制令牌 |
| host-active-running | rows | 19 | 运行中 | 0 | — | 开 | 已勾选 · 已接入 | 复制地址、复制令牌 |
| host-active-elsewhere | rows | 19 | 运行中 | 0 | — | 开 | 未勾选 · 已接入「工作环境」 | 复制地址、复制令牌 |
| host-gated | rows | 6 | 正在重启环境… | 0 | — | 开、禁用 | 未勾选、禁用（正在重启环境…） · 暂不可用 | — |
| host-configured-starting | rows | 6 | 环境操作进行中 | 0 | — | 开、禁用 | 已勾选 · 暂不可用 | — |
| host-configured-stopping | rows | 6 | 环境操作进行中 | 0 | — | 开、禁用 | 已勾选 · 暂不可用 | — |
| host-configured-paused | rows | 6 | 环境操作进行中 | 0 | — | 开、禁用 | 已勾选 · 暂不可用 | — |
| host-configured-port_in_use | rows | 6 | 环境操作进行中 | 0 | — | 开、禁用 | 已勾选 · 暂不可用 | — |
| host-configured-failed | rows | 6 | 环境操作进行中 | 0 | — | 开、禁用 | 已勾选 · 暂不可用 | — |
| host-reading | rows | 20 | 正在启动… | 0 | — | 开 | 未勾选、禁用 · 暂不可用 | — |
| host-unknown-recorded | rows | 8 | 开机后启动 | 0 | — | 开 | 未勾选、禁用 · 需要处理 · 重试 | — |
| host-interrupted-first-use | rows | 8 | 开机后启动 | 0 | — | 开 | 未勾选、禁用 · 需要处理 · 恢复指引 | — |
| host-partial | rows | 8 | 开机后启动 | 0 | — | 开 | 未勾选、禁用 · 需要处理 · 查看原因 | — |
| host-drifted | rows | 8 | 开机后启动 | 0 | — | 开 | 未勾选、禁用 · 需要处理 · 断开接入 | — |
| host-missing | rows | 8 | 开机后启动 | 0 | — | 开 | 未勾选、禁用 · 需要处理 · 断开接入 | — |
| host-restore_pending | rows | 8 | 开机后启动 | 0 | — | 开 | 未勾选、禁用 · 需要处理 · 恢复原设置 | — |
| host-unknown | rows | 8 | 开机后启动 | 0 | — | 开 | 未勾选、禁用 · 需要处理 · 重试 | — |
| live-fixed-stopped | rows | 7 | 未启动 | 0 | — | 关 | — | — |
| live-fixed-exporting | rows | 5 | 正在导出备份 | 0 | — | 关、禁用 | — | — |
| live-fixed-restarting | rows | 6 | 正在重启环境… | 0 | — | 关、禁用 | — | — |
| live-offline | rows | 3 | 需绑定独立网络 | 0 | — | 关、禁用 | — | — |
| live-pending | rows | 3 | 需绑定独立网络 | 0 | — | 关、禁用 | — | — |
| live-host-direct | rows | 4 | 需要独立网络 | 0 | — | 关、禁用 | — | — |
