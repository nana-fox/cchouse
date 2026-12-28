# 概览 · 扩展卡片

由 UXMatrixTests 生成。

| 状态 | 卡片 | 契约行 | 阶段 | 中间区 | 标红 | 悬停 | 补救 | 运行开关 | 宿主接入复选框 | 恢复记录 | 地址 | 更多操作 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| no-extensions | hidden | — | — | （不显示） | — | — | — | — | — | — | — | — |
| cached-no-key | hidden | — | — | （不显示） | — | — | — | — | — | — | — | — |
| cached-other-key | hidden | — | — | （不显示） | — | — | — | — | — | — | — | — |
| settings-unreadable-with-library | rows | 2 | settings_unreadable | 扩展设置无法读取 | 1 | — | — | 关、禁用 | — | 0 | — | — |
| library-unreadable | unreadable | — | — | 无法读取已安装的扩展 | — | — | — | — | — | — | — | — |
| 1-removing | rows | 1 | removing | 正在移除… | 0 | — | — | 开、禁用 | — | 0 | — | — |
| 2-settings-unreadable | rows | 2 | settings_unreadable | 扩展设置无法读取 | 1 | — | — | 关、禁用 | — | 0 | — | — |
| 3-offline-or-pending | rows | 3 | not_allowed | 需绑定独立网络 | 0 | — | bind | 关、禁用 | — | 0 | — | — |
| 4-host-direct | rows | 4 | not_allowed | 需要独立网络 | 0 | — | bind | 关、禁用 | — | 0 | — | — |
| 5-exporting | rows | 5 | paused | 正在导出备份 | 0 | — | — | 开、禁用 | — | 0 | — | — |
| 6-operation | rows | 6 | running | 正在重启环境… | 0 | — | — | 开、禁用 | — | 0 | — | — |
| 7-stopped | rows | 7 | stopped | 未启动 | 0 | — | — | 关 | — | 0 | — | — |
| 8-vm-stopped | rows | 8 | waiting_vm | 开机后启动 | 0 | — | — | 开 | — | 0 | — | — |
| 9-vm-starting | rows | 9 | starting | 正在启动… | 0 | — | — | 开 | — | 0 | — | — |
| 10-restart-required | rows | 10 | restart_required | 重启环境后可用 | 0 | — | restart | 开 | — | 0 | — | — |
| 11-store-unavailable | rows | 11 | store_unavailable | 扩展存储异常 | 1 | — | — | 开 | — | 0 | — | — |
| 12-guest-not-ready | rows | 12 | starting | 正在启动… | 0 | — | — | 开 | — | 0 | — | — |
| 13-unsupported | rows | 13 | unsupported | 这个环境建得较早，暂时用不了扩展 | 0 | — | — | 开、禁用 | — | 0 | — | — |
| 14-network-paused | rows | 14 | paused | 已暂停联网 | 0 | — | — | 开 | — | 0 | — | — |
| 15-connecting | rows | 15 | starting | 正在连接… | 0 | — | — | 开 | — | 0 | — | — |
| 16-port-in-use | rows | 16 | port_in_use | 端口被占用 | 1 | — | — | 开 | — | 0 | — | — |
| 17-failed | rows | 17 | failed | 扩展文件校验失败 | 1 | — | — | 开 | — | 0 | — | — |
| 18-unavailable | rows | 18 | unavailable | 暂不可用 | 0 | — | — | 开 | — | 0 | — | — |
| 19-running | rows | 19 | running | 运行中 | 0 | — | — | 开 | — | 0 | 127.0.0.1:43125 | 复制地址、复制令牌 |
| 20-other | rows | 20 | starting | 正在启动… | 0 | — | — | 开 | — | 0 | — | — |
| unsupported-upgradeable | rows | 13 | unsupported | 重启更新后可用 | 0 | — | upgrade | 开、禁用 | — | 0 | — | — |
| failed-retry | rows | 17 | failed | 启动失败 | 1 | — | retry | 开 | — | 0 | — | — |
| host-switch-off | rows | 7 | stopped | 未启动 | 0 | — | — | 关 | — | 0 | — | — |
| host-use-vm-stopped | rows | 8 | waiting_vm | 开机后启动 | 0 | — | — | 开 | 未勾选、禁用 · 请先打开环境 | 0 | — | — |
| host-active-vm-stopped | rows | 8 | waiting_vm | 开机后启动 | 0 | — | — | 开 | 已勾选 · 暂不可用 | 1 | — | — |
| host-active-manifest-unavailable | rows | 8 | waiting_vm | 开机后启动 | 0 | — | — | 开 | 已勾选 · 暂不可用 | 1 | — | — |
| host-use-running | rows | 19 | running | 运行中 | 0 | — | — | 开 | 未勾选 · 测试并接入本机 Claude Code · 会发一条短消息，可能计费。 | 0 | 127.0.0.1:43125 | 复制地址、复制令牌 |
| host-active-running | rows | 19 | running | 运行中 | 0 | — | — | 开 | 已勾选 · 已接入 | 1 | 127.0.0.1:43125 | 复制地址、复制令牌 |
| host-active-elsewhere | rows | 19 | running | 运行中 | 0 | — | — | 开 | 未勾选 · 测试并接入本机 Claude Code · 会发一条短消息，可能计费。 · 已接入「工作环境」 | 0 | 127.0.0.1:43125 | 复制地址、复制令牌 |
| host-gated | rows | 6 | waiting_vm | 正在重启环境… | 0 | — | — | 开、禁用 | 未勾选、禁用（正在重启环境…） · 暂不可用 | 0 | — | — |
| host-configured-starting | rows | 6 | running | 环境操作进行中 | 0 | — | — | 开、禁用 | 已勾选 · 暂不可用 | 1 | — | — |
| host-configured-stopping | rows | 6 | running | 环境操作进行中 | 0 | — | — | 开、禁用 | 已勾选 · 暂不可用 | 1 | — | — |
| host-configured-paused | rows | 6 | running | 环境操作进行中 | 0 | — | — | 开、禁用 | 已勾选 · 暂不可用 | 1 | — | — |
| host-configured-port_in_use | rows | 6 | running | 环境操作进行中 | 0 | — | — | 开、禁用 | 已勾选 · 暂不可用 | 1 | — | — |
| host-configured-failed | rows | 6 | running | 环境操作进行中 | 0 | — | — | 开、禁用 | 已勾选 · 暂不可用 | 1 | — | — |
| host-reading | rows | 20 | running | 正在启动… | 0 | — | — | 开 | 未勾选、禁用 · 暂不可用 | 0 | — | — |
| host-unknown-recorded | rows | 8 | waiting_vm | 开机后启动 | 0 | — | — | 开 | 未勾选、禁用 · 需要处理 · 重试 | 1 | — | — |
| host-interrupted-first-use | rows | 8 | waiting_vm | 开机后启动 | 0 | — | — | 开 | 未勾选、禁用 · 需要处理 · 恢复指引 · 上次接入中断，无法确定环境。请先核对本机 Claude Code 设置。确认无需保留后，在终端运行 cch plugin unuse。〔复制命令〕 | 0 | — | — |
| host-partial | rows | 8 | waiting_vm | 开机后启动 | 0 | — | — | 开 | 未勾选、禁用 · 需要处理 · 查看原因 · 请在本机 Claude Code 设置中核对并修正连接地址和令牌。〔打开设置文件〕 | 1 | — | — |
| host-drifted | rows | 8 | waiting_vm | 开机后启动 | 0 | — | — | 开 | 未勾选、禁用 · 需要处理 · 断开接入 | 1 | — | — |
| host-missing | rows | 8 | waiting_vm | 开机后启动 | 0 | — | — | 开 | 未勾选、禁用 · 需要处理 · 断开接入 | 1 | — | — |
| host-restore_pending | rows | 8 | waiting_vm | 开机后启动 | 0 | — | — | 开 | 未勾选、禁用 · 需要处理 · 恢复原设置 | 1 | — | — |
| host-unknown | rows | 8 | waiting_vm | 开机后启动 | 0 | — | — | 开 | 未勾选、禁用 · 需要处理 · 重试 | 0 | — | — |
| live-fixed-stopped | rows | 7 | stopped | 未启动 | 0 | — | — | 关 | — | 0 | — | — |
| live-fixed-exporting | rows | 5 | paused | 正在导出备份 | 0 | — | — | 关、禁用 | — | 0 | — | — |
| live-fixed-restarting | rows | 6 | paused | 正在重启环境… | 0 | — | — | 关、禁用 | — | 0 | — | — |
| live-offline | rows | 3 | not_allowed | 需绑定独立网络 | 0 | — | bind | 关、禁用 | — | 0 | — | — |
| live-pending | rows | 3 | not_allowed | 需绑定独立网络 | 0 | — | bind | 关、禁用 | — | 0 | — | — |
| live-host-direct | rows | 4 | not_allowed | 需要独立网络 | 0 | — | bind | 关、禁用 | — | 0 | — | — |
