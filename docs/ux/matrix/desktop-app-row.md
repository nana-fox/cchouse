# 概览 · 桌面应用

由 UXMatrixTests 生成。

| 条件 | 状态 | 操作 | 打开 | 退出 | 红字 |
| --- | --- | --- | --- | --- | --- |
| removing | 正在移除… | — | disabled | available | 0 |
| exiting | 正在退出… | — | disabled | progress | 0 |
| exit-failed | 退出失败 | — | disabled | available | 1 |
| stop-unknown | 无法确认已退出 | — | disabled | disabled | 1 |
| installing | 正在安装… | — | progress | hidden | 0 |
| installing-system-upgrade | 正在更新系统组件… | — | progress | hidden | 0 |
| installing-downloading | 正在下载 45% | — | progress | hidden | 0 |
| upgrading | 正在更新… | — | progress | hidden | 0 |
| install-failed | 安装失败 | — | firstInstall | hidden | 1 |
| upgrade-failed | 更新失败 | — | chooseUpdate | hidden | 1 |
| disk-mismatch-running | 账号磁盘与桌面应用登记不一致，请关机后导出备份，再恢复到新账号。 | 关机 | disabled | hidden | 1 |
| disk-mismatch-stopped | 账号磁盘与桌面应用登记不一致，请关机后导出备份，再恢复到新账号。 | 导出备份… | disabled | hidden | 1 |
| disk-mismatch-exporting | 正在导出备份 | — | disabled | hidden | 0 |
| library-unreadable | 无法读取已安装的应用 | 重试 | disabled | available | 1 |
| record-unreadable | 应用状态无法读取 | — | disabled | disabled | 1 |
| revoked | 此版本已停用 | — | disabled | available | 0 |
| revoked-replacement | 此版本已停用 | — | chooseUpdate | hidden | 0 |
| export | 正在导出备份 | — | disabled | available | 0 |
| shutdown | 正在关机… | — | disabled | hidden | 0 |
| reset | 正在重置… | — | disabled | hidden | 0 |
| restart | 重启账号后可用 | 重启 | disabled | available | 0 |
| memory | 账号内存不足 | — | disabled | available | 0 |
| offline | 需绑定独立网络 | 绑定网络 | disabled | available | 0 |
| not-bound | 需绑定独立网络 | 绑定网络 | disabled | hidden | 0 |
| connecting | 正在连接… | — | disabled | hidden | 0 |
| network-paused | 已暂停联网 | — | disabled | available | 0 |
| base-updating | 运行环境更新中，关闭所有账号后自动完成 | 关机 | disabled | hidden | 0 |
| legacy-upgrade-stopped | 启动账号后自动更新，之后可安装 | 启动 | disabled | hidden | 0 |
| legacy-upgrade-running | 重启账号后可安装 | 重启 | disabled | hidden | 0 |
| legacy-upgrade-modified | 账号内系统文件被改过，已跳过自动更新 | 使用浏览器 / 重试 | disabled | hidden | 0 |
| legacy-upgrade-modified-paths | 账号内系统文件被改过，已跳过自动更新 | 使用浏览器 / 重试 | disabled | hidden | 0 |
| legacy-upgrade-failed | 自动更新未完成，暂无法安装 | 查看日志 / 重试 | disabled | hidden | 1 |
| legacy | 这个账号建得较早，暂时装不了 | 导出备份… | disabled | hidden | 0 |
| keyring | 登录钥匙环不可用 | 重启 | disabled | hidden | 0 |
| resource-unverified | 应用暂不可用 | 重启 | disabled | hidden | 0 |
| reconnect | 无法连接到应用 | — | reconnect | hidden | 1 |
| reconnect-unknown | 无法连接到应用 | — | reconnect | disabled | 1 |
| reconnect-busy | 正在导出备份 | — | disabled | hidden | 0 |
| control-disconnected | 正在连接… | — | disabled | disabled | 0 |
| checking-capability | 正在准备… | — | disabled | hidden | 0 |
| space-mac-install | Mac 空间不足（需 2.1 GB） | — | disabled | hidden | 1 |
| space-account-bytes-upgrade | 账号内空间不足（需 3.2 GB） | — | current | available | 1 |
| space-account-inodes-install | 账号内可用文件数不足（需 5120 个） | — | disabled | hidden | 1 |
| space-check-failed-mac | 空间检测失败 | — | disabled | hidden | 1 |
| space-check-failed-account | 空间检测失败 | — | current | hidden | 1 |
| opening | 正在打开… | — | progress | hidden | 0 |
| opening-instance | 正在打开… | — | progress | available | 0 |
| open-failed | 打开失败 | — | current | hidden | 1 |
| delisted-installed | 已下架 | — | current | hidden | 0 |
| expired-cache | 应用列表已过期 | 重新检查 | disabled | hidden | 0 |
| unknown-authorization | 暂时无法验证应用列表 | 重新检查 | disabled | hidden | 0 |
| unsupported-recheck | 暂无兼容版本 | 重新检查 | disabled | hidden | 0 |
| rechecking-catalog | 正在检查版本… | — | progress | hidden | 0 |
| one-click-upgrade-stopped | 更新系统后安装 | — | firstInstall | hidden | 0 |
| one-click-upgrade-running | 重启更新后安装 | — | firstInstall | hidden | 0 |
| window | 运行中 | — | current | available | 0 |
| window-update | 退出后可更新 | — | current | available | 0 |
| windowless-update | 退出后可更新 | — | current | available | 0 |
| update | 有可用更新 | — | chooseUpdate | hidden | 0 |
| shutdown-open | 账号已关机 | — | current | hidden | 0 |
| cached | 打开时安装 | — | firstInstall | hidden | 0 |
| reinstall | 打开时重新安装 | — | firstInstall | hidden | 0 |
| not-running | 未运行 | — | current | hidden | 0 |
