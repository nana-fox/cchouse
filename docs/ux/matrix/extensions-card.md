# 概览 · 扩展卡片

由 UXMatrixTests 生成。

| 状态 | 卡片 | 契约行 | 中间区 | 标红 | 悬停 | 运行开关 | 宿主接入复选框 | 更多操作 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| no-extensions | hidden | — | （不显示） | — | — | — | — | — |
| library-unreadable | unreadable | — | 扩展库无法读取 | — | — | — | — | — |
| 1-removing | rows | 1 | 正在移除… | 0 | — | 开、禁用 | — | — |
| 2-settings-unreadable | rows | 2 | 扩展设置无法读取 | 1 | — | 关、禁用 | — | — |
| 3-offline-or-pending | rows | 3 | 绑定代理后可用 | 0 | — | 关、禁用 | — | — |
| 4-host-direct | rows | 4 | 此服务需要独立代理 | 0 | — | 关、禁用 | — | — |
| 5-exporting | rows | 5 | 正在导出备份 | 0 | — | 开、禁用 | — | — |
| 6-operation | rows | 6 | 正在重启账号环境… | 0 | — | 开、禁用 | — | — |
| 7-stopped | rows | 7 | 未启动 | 0 | — | 关 | — | — |
| 8-vm-stopped | rows | 8 | 开机后启动 | 0 | — | 开 | — | — |
| 9-vm-starting | rows | 9 | 正在启动… | 0 | — | 开 | — | — |
| 10-restart-required | rows | 10 | 重启此账号后可用 | 0 | — | 开 | — | — |
| 11-store-unavailable | rows | 11 | 扩展存储异常 | 1 | — | 开 | — | — |
| 12-guest-not-ready | rows | 12 | 正在启动… | 0 | — | 开 | — | — |
| 13-unsupported | rows | 13 | 请更新运行环境后新建账号 | 0 | 在「偏好设置」中检查运行环境更新。 | 开、禁用 | — | — |
| 14-network-paused | rows | 14 | 已暂停联网 | 0 | — | 开 | — | — |
| 15-connecting | rows | 15 | 正在连接… | 0 | — | 开 | — | — |
| 16-port-in-use | rows | 16 | 端口被占用 | 1 | — | 开 | — | — |
| 17-failed | rows | 17 | 启动失败 | 1 | 扩展文件校验失败 | 开 | — | — |
| 18-unavailable | rows | 18 | 暂不可用 | 0 | — | 开 | — | — |
| 19-running | rows | 19 | 运行中 | 0 | — | 开 | — | 复制地址、复制令牌 |
| 20-other | rows | 20 | 正在启动… | 0 | — | 开 | — | — |
| host-switch-off | rows | 7 | 未启动 | 0 | — | 关 | 未勾选、禁用（先启动 Hello HTTP） | — |
| host-use-vm-stopped | rows | 8 | 开机后启动 | 0 | — | 开 | 未勾选 | — |
| host-active-vm-stopped | rows | 8 | 开机后启动 | 0 | — | 开 | 已勾选 · 本机已配置 · 账号已关机，服务不可用 | — |
| host-active-manifest-unavailable | rows | 8 | 开机后启动 | 0 | — | 开 | 已勾选 · 本机已配置 · 账号已关机，服务不可用 | — |
| host-use-running | rows | 19 | 运行中 | 0 | — | 开 | 未勾选 | 复制地址、复制令牌 |
| host-active-running | rows | 19 | 运行中 | 0 | — | 开 | 已勾选 · 本机已配置 · 服务可用 | 复制地址、复制令牌 |
| host-active-elsewhere | rows | 19 | 运行中 | 0 | — | 开 | 未勾选 · 当前：cc02 | 复制地址、复制令牌 |
| host-gated | rows | 6 | 正在重启账号环境… | 0 | — | 开、禁用 | 未勾选、禁用（正在重启账号环境…） | — |
| host-configured-starting | rows | 6 | 账号操作进行中 | 0 | — | 开、禁用 | 已勾选 · 本机已配置 · 正在启动，服务不可用 | — |
| host-configured-stopping | rows | 6 | 账号操作进行中 | 0 | — | 开、禁用 | 已勾选 · 本机已配置 · 正在停止，服务不可用 | — |
| host-configured-paused | rows | 6 | 账号操作进行中 | 0 | — | 开、禁用 | 已勾选 · 本机已配置 · 已暂停，服务不可用 | — |
| host-configured-port_in_use | rows | 6 | 账号操作进行中 | 0 | — | 开、禁用 | 已勾选 · 本机已配置 · 端口被占用，服务不可用 | — |
| host-configured-failed | rows | 6 | 账号操作进行中 | 0 | — | 开、禁用 | 已勾选 · 本机已配置 · 启动失败，服务不可用 | — |
| host-reading | rows | 20 | 正在启动… | 0 | — | 开 | 未勾选、禁用 · 正在核对本机接入… | — |
| host-unknown-recorded | rows | 8 | 开机后启动 | 0 | — | 开 | 未勾选、禁用 · 接入待核对 · 重试 | — |
| host-interrupted-first-use | rows | 8 | 开机后启动 | 0 | — | 开 | 未勾选、禁用 · 原设置待恢复 · 恢复指引 | — |
| host-partial | rows | 8 | 开机后启动 | 0 | — | 开 | 未勾选、禁用 · 本机设置部分变更，请核对 · 核对 | — |
| host-drifted | rows | 8 | 开机后启动 | 0 | — | 开 | 未勾选、禁用 · 本机设置已更改 · 有还原记录 · 断开接入 | — |
| host-missing | rows | 8 | 开机后启动 | 0 | — | 开 | 未勾选、禁用 · 本机设置已更改 · 有还原记录 · 断开接入 | — |
| host-restore_pending | rows | 8 | 开机后启动 | 0 | — | 开 | 未勾选、禁用 · 原设置待恢复 · 断开接入 | — |
| host-unknown | rows | 8 | 开机后启动 | 0 | — | 开 | 未勾选、禁用 · 接入待核对 · 重试 | — |
| live-fixed-stopped | rows | 7 | 未启动 | 0 | — | 关 | 未勾选、禁用（先启动 Hello HTTP） | — |
| live-fixed-exporting | rows | 5 | 正在导出备份 | 0 | — | 关、禁用 | 未勾选、禁用（正在导出备份） | — |
| live-fixed-restarting | rows | 6 | 正在重启账号环境… | 0 | — | 关、禁用 | 未勾选、禁用（正在重启账号环境…） | — |
| live-offline | rows | 3 | 绑定代理后可用 | 0 | — | 关、禁用 | 未勾选、禁用（绑定代理后可用） | — |
| live-pending | rows | 3 | 绑定代理后可用 | 0 | — | 关、禁用 | 未勾选、禁用（绑定代理后可用） | — |
| live-host-direct | rows | 4 | 此服务需要独立代理 | 0 | — | 关、禁用 | 未勾选、禁用（此服务需要独立代理） | — |
