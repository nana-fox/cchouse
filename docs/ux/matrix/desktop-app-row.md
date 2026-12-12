# 概览 · 桌面应用

由 UXMatrixTests 生成。

| 条件 | 状态 | 打开 | 退出 | 红字 |
| --- | --- | --- | --- | --- |
| removing | 正在移除… | disabled | available | 0 |
| exiting | 正在退出… | disabled | progress | 0 |
| exit-failed | 退出失败 | disabled | available | 1 |
| stop-unknown | 无法确认已退出 · 退出暂不可用 | disabled | disabled | 1 |
| installing | 正在装入… | progress | hidden | 0 |
| upgrading | 正在更新… | progress | hidden | 0 |
| install-failed | 装入失败 | firstInstall | hidden | 1 |
| upgrade-failed | 更新失败 | chooseUpdate | hidden | 1 |
| library-unreadable | 应用库无法读取 | disabled | available | 1 |
| record-unreadable | 应用状态无法读取 · 退出暂不可用 | disabled | disabled | 1 |
| revoked | 此版本已停用 | disabled | available | 0 |
| revoked-replacement | 此版本已停用 | chooseUpdate | hidden | 0 |
| export | 正在导出备份 | disabled | available | 0 |
| shutdown | 正在关机… | disabled | hidden | 0 |
| reset | 正在重置… | disabled | hidden | 0 |
| restart | 重启此账号后可用 | disabled | available | 0 |
| memory | 需标准账号（6 GB） | disabled | available | 0 |
| offline | 联网后可用 | disabled | available | 0 |
| not-bound | 绑定网络后可用 | disabled | hidden | 0 |
| connecting | 正在连接… | disabled | hidden | 0 |
| network-paused | 已暂停联网 | disabled | available | 0 |
| legacy | 请更新运行环境后新建账号 | disabled | hidden | 0 |
| keyring | 登录钥匙环不可用 | disabled | hidden | 0 |
| resource-unverified | 应用暂不可用 | disabled | hidden | 0 |
| reconnect | 桌面连接失败 | reconnect | hidden | 1 |
| reconnect-unknown | 桌面连接失败 · 退出暂不可用 | reconnect | disabled | 1 |
| reconnect-busy | 正在导出备份 | disabled | hidden | 0 |
| control-disconnected | 正在连接… · 退出暂不可用 | disabled | disabled | 0 |
| checking-capability | 正在准备… | disabled | hidden | 0 |
| space-first-install | 空间不足（需 2.1 GB） | disabled | hidden | 1 |
| space-upgrade-running | 空间不足（需 3.2 GB） | current | available | 1 |
| opening | 正在打开… | progress | hidden | 0 |
| opening-instance | 正在打开… | progress | available | 0 |
| open-failed | 打开失败 | current | hidden | 1 |
| delisted-installed | 已下架 | current | hidden | 0 |
| expired-cache | 应用列表已过期 | disabled | hidden | 0 |
| unknown-authorization | 暂时无法验证应用列表 | disabled | hidden | 0 |
| window | 运行中 | current | available | 0 |
| window-update | 运行中 · 有可用更新 | current | available | 0 |
| windowless-update | 窗口已关闭 · 有可用更新 | current | available | 0 |
| update | 有可用更新 | chooseUpdate | hidden | 0 |
| shutdown-open | 账号已关机 | current | hidden | 0 |
| cached | 首次打开时装入账号 | firstInstall | hidden | 0 |
| reinstall | 首次打开时重新装入 | firstInstall | hidden | 0 |
| not-running | 未运行 | current | hidden | 0 |
