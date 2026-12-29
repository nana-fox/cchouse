# 概览 · 桌面应用

由 UXMatrixTests 生成。

| 条件 | 概览显示 | 状态 | 补充说明 | 操作 | 悬停 | 打开 | 退出 | 红字 | 无窗时侧栏自动打开 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| removing | 1 | 正在移除… | — | — | — | disabled | available | 0 | 0 |
| exiting | 1 | 正在退出… | — | — | — | disabled | progress | 0 | 0 |
| exit-failed | 1 | 退出失败 | — | — | 可重试退出，或关机。 | disabled | available | 1 | 0 |
| stop-unknown | 1 | 无法确认已退出 | — | — | 确认连接后重试，或关机。 | disabled | disabled | 1 | 0 |
| installing | 1 | 正在安装… | — | — | — | progress | hidden | 0 | 0 |
| installing-system-upgrade | 1 | 正在更新系统组件… | — | — | — | progress | hidden | 0 | 0 |
| installing-downloading | 1 | 正在下载 45% | — | — | — | progress | hidden | 0 | 0 |
| upgrading | 1 | 正在更新… | — | — | — | progress | hidden | 0 | 0 |
| install-failed | 1 | 安装失败 | — | — | — | firstInstall | hidden | 1 | 0 |
| upgrade-failed | 1 | 更新失败 | — | — | — | chooseUpdate | hidden | 1 | 0 |
| desktop-grant-stopped | 1 | 尚未授权 | — | 打开 | — | disabled | hidden | 0 | 0 |
| desktop-grant-running | 1 | 尚未授权 | — | 打开 | — | disabled | hidden | 0 | 0 |
| desktop-grant-scheduled | 1 | 已安排，下次关机后启用 | — | — | — | disabled | hidden | 0 | 0 |
| desktop-install-incomplete | 1 | 应用安装未完成，暂不可用 | 请稍后再试。 | — | — | disabled | hidden | 0 | 0 |
| desktop-install-conflict | 1 | 无法核对已安装的版本 | 请保留当前环境并联系支持。 | — | — | disabled | hidden | 1 | 0 |
| disk-mismatch-running | 1 | 环境磁盘与桌面应用登记不一致，请关机后导出备份，再恢复到新环境。 | 备份保留环境配置、已有的 Claude Code 和浏览器资料，不包含桌面应用资料。 | 关机 | — | disabled | hidden | 1 | 0 |
| disk-mismatch-stopped | 1 | 环境磁盘与桌面应用登记不一致，请关机后导出备份，再恢复到新环境。 | 备份保留环境配置、已有的 Claude Code 和浏览器资料，不包含桌面应用资料。 | 导出备份… | — | disabled | hidden | 1 | 0 |
| disk-mismatch-exporting | 1 | 正在导出备份 | — | — | — | disabled | hidden | 0 | 0 |
| library-unreadable | 1 | 无法读取已安装的应用，请检查数据目录和上级目录的权限 | — | 重试 | — | disabled | available | 1 | 0 |
| record-unreadable | 1 | 应用状态无法读取 | — | — | — | disabled | disabled | 1 | 0 |
| revoked | 1 | 此版本已停用 | — | — | — | disabled | available | 0 | 0 |
| revoked-replacement | 1 | 此版本已停用 | — | — | — | chooseUpdate | hidden | 0 | 0 |
| export | 1 | 正在导出备份 | — | — | — | disabled | available | 0 | 0 |
| shutdown | 0 | 正在关机… | — | — | — | disabled | hidden | 0 | 0 |
| reset | 0 | 正在重置… | — | — | — | disabled | hidden | 0 | 0 |
| restart | 1 | 重启环境后可用 | — | 重启 | — | disabled | available | 0 | 0 |
| memory | 1 | 环境内存不足 | — | — | — | disabled | available | 0 | 0 |
| offline | 1 | 需绑定独立网络 | — | 绑定网络 | — | disabled | available | 0 | 0 |
| not-bound | 0 | 需绑定独立网络 | — | 绑定网络 | — | disabled | hidden | 0 | 0 |
| connecting | 0 | 正在连接… | — | — | — | disabled | hidden | 0 | 0 |
| network-paused | 1 | 已暂停联网 | — | — | — | disabled | available | 0 | 0 |
| base-updating | 0 | 所有环境关机后，系统组件会自动完成更新 | — | 关机 | — | disabled | hidden | 0 | 0 |
| legacy-upgrade-stopped | 0 | 启动环境后自动更新，之后可安装 | — | 启动 | — | disabled | hidden | 0 | 0 |
| legacy-upgrade-running | 0 | 重启环境后可安装 | — | 重启 | — | disabled | hidden | 0 | 0 |
| legacy-upgrade-modified | 0 | 环境内系统文件被改过，已跳过自动更新 | 可在终端恢复被修改的系统文件后重试，或继续使用浏览器。 | 使用浏览器 / 重试 | — | disabled | hidden | 0 | 0 |
| legacy-upgrade-modified-paths | 0 | 环境内系统文件被改过，已跳过自动更新 | 检测到变更：/home/claude/.bash_profile。恢复默认文件后可重试，或继续使用浏览器。 | 使用浏览器 / 重试 | — | disabled | hidden | 0 | 0 |
| legacy-upgrade-failed | 0 | 自动更新未完成，暂无法安装 | — | 查看日志 / 重试 | — | disabled | hidden | 1 | 0 |
| legacy | 0 | 这个环境建得较早，暂时装不了 | 可先导出备份，再恢复到新环境以使用桌面应用。 | 导出备份… | — | disabled | hidden | 0 | 0 |
| keyring | 0 | 登录钥匙环不可用 | — | 重启 | — | disabled | hidden | 0 | 0 |
| keyring-wait | 1 | 正在打开… | — | — | — | progress | hidden | 0 | 0 |
| keyring-guest-start | 1 | 登录钥匙环不可用 | — | 重启 | — | disabled | hidden | 0 | 0 |
| keyring-timeout | 1 | 登录钥匙环不可用，请重启环境后重试 | — | 重启 | — | disabled | hidden | 1 | 0 |
| keyring-late-ready | 1 | 等待登录钥匙环超时，请重新打开 | — | — | — | current | hidden | 1 | 1 |
| opening-unverified | 1 | 应用暂不可用 | — | 重启 | — | disabled | hidden | 0 | 0 |
| resource-unverified | 0 | 应用暂不可用 | — | 重启 | — | disabled | hidden | 0 | 0 |
| reconnect | 1 | 无法连接到应用 | — | — | — | reconnect | hidden | 1 | 0 |
| reconnect-unknown | 1 | 无法连接到应用 | — | — | — | reconnect | disabled | 1 | 0 |
| reconnect-busy | 0 | 正在导出备份 | — | — | — | disabled | hidden | 0 | 0 |
| control-disconnected | 1 | 正在连接… | — | — | — | disabled | disabled | 0 | 0 |
| checking-capability | 0 | 正在准备… | — | — | — | disabled | hidden | 0 | 0 |
| space-mac-install | 1 | Mac 空间不足（需 2.1 GB） | 请在 Mac 上清理磁盘空间，释放后会自动复查并可重试。 | — | — | disabled | hidden | 1 | 0 |
| space-account-bytes-upgrade | 1 | 环境内空间不足（需 3.2 GB） | 请在此环境的终端或浏览器中清理不需要的文件，释放后会自动复查并可重试。 | — | — | current | available | 1 | 1 |
| space-account-inodes-install | 1 | 环境内可用文件数不足（需 5120 个） | 请在此环境的终端中删除大量小文件或临时目录，释放后会自动复查并可重试。 | — | — | disabled | hidden | 1 | 0 |
| space-check-failed-mac | 1 | 空间检测失败 | 未能读取 Mac 磁盘可用空间，请确认数据目录所在磁盘可访问，恢复后会自动复查并可重试。 | — | — | disabled | hidden | 1 | 0 |
| space-check-failed-account | 1 | 空间检测失败 | 未能读取环境内可用空间，请确认环境运行正常或重启环境，恢复后会自动复查并可重试。 | — | — | current | hidden | 1 | 1 |
| opening | 1 | 正在打开… | — | — | — | progress | hidden | 0 | 0 |
| opening-instance | 1 | 正在打开… | — | — | — | progress | available | 0 | 0 |
| open-failed | 1 | 打开失败 | — | — | — | current | hidden | 1 | 1 |
| delisted-installed | 1 | 已下架 | — | — | — | current | hidden | 0 | 1 |
| expired-cache | 0 | 应用列表已过期 | — | 重新检查 | — | disabled | hidden | 0 | 0 |
| unknown-authorization | 0 | 暂时无法验证应用列表 | — | 重新检查 | — | disabled | hidden | 0 | 0 |
| unsupported-recheck | 0 | 暂无兼容版本 | — | 重新检查 | — | disabled | hidden | 0 | 0 |
| rechecking-catalog | 0 | 正在检查版本… | — | — | — | progress | hidden | 0 | 0 |
| one-click-upgrade-stopped | 0 | 更新系统后安装 | — | — | — | firstInstall | hidden | 0 | 0 |
| one-click-upgrade-running | 0 | 重启更新后安装 | — | — | — | firstInstall | hidden | 0 | 0 |
| window | 1 | 运行中 | — | — | — | current | available | 0 | 1 |
| window-update | 1 | 退出后可更新 | — | — | — | current | available | 0 | 1 |
| windowless-update | 1 | 退出后可更新 | — | — | — | current | available | 0 | 1 |
| update | 1 | 有可用更新 | — | 更新… | — | current | hidden | 0 | 0 |
| shutdown-update | 1 | 有可用更新 | — | 更新… | — | current | hidden | 0 | 0 |
| shutdown-open | 1 | 环境已关机 | — | — | — | current | hidden | 0 | 1 |
| cached | 0 | 打开时安装 | — | — | — | firstInstall | hidden | 0 | 0 |
| reinstall | 1 | 打开时重新安装 | — | — | — | firstInstall | hidden | 0 | 0 |
| not-running | 1 | 未运行 | — | — | — | current | hidden | 0 | 1 |
