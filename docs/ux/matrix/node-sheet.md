# 代理与账号向导矩阵

由 UXMatrixTests 生成。默认网络模式为 `fixed_node`。选项顺序为 独立代理 → 本机网络 → 离线。

| 用途 | 向导网络模式 | 已有账号网络 | 阶段 | 会重启 | 已填代理 | 标题 | 显示模式选择 | 模式说明 | 提示 | 同 IP 提示 | 延迟（ms） | 高延迟提示 | 获取代理 | 检测 | 确认 | 次按钮 | 完成页主按钮 | 完成页次按钮 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| new | fixed_node | — | edit | 0 | 0 | 新建账号 | 1 | 只通过你的代理上网，代理断开就暂停联网。 | — | — | — | — | 了解独享代理 | 检测 | — | — | — | — |
| new | fixed_node | — | edit | 0 | 1 | 新建账号 | 1 | 只通过你的代理上网，代理断开就暂停联网。 | — | — | — | — | — | 检测 | — | — | — | — |
| new | fixed_node | — | edit | 0 | 1 | 新建账号 | 1 | 只通过你的代理上网，代理断开就暂停联网。 | — | 与「已有账号」IP 相同 | — | — | — | 仍然检测 | — | — | — | — |
| new | fixed_node | — | checking | 0 | 0 | 新建账号 | 0 | — | — | — | — | — | — | — | — | 取消 | — | — |
| new | fixed_node | — | failed | 0 | 0 | 新建账号 | 0 | — | — | — | — | — | — | — | — | — | — | — |
| new | fixed_node | — | passed | 0 | 0 | 新建账号 | 0 | — | — | — | 2499 | — | — | — | 创建 | 返回 | — | — |
| new | fixed_node | — | passed | 0 | 0 | 新建账号 | 0 | — | — | — | 2500 | 延迟较高（2500ms），运行中易触发断线保护；经中转连接时建议换用更近的中转代理。 | — | — | 创建 | 返回 | — | — |
| new | fixed_node | — | passed | 0 | 0 | 新建账号 | 0 | — | — | 与「已有账号」IP 相同 | — | — | — | — | 创建 | 返回 | — | — |
| new | fixed_node | — | building | 0 | 0 | 新建账号 | 0 | — | — | — | — | — | — | — | — | — | — | — |
| new | fixed_node | — | ready | 0 | 0 | 新建账号 | 0 | — | — | — | — | — | — | — | — | — | 登录 Claude | 添加文件夹… |
| new | host_direct | — | edit | 0 | 0 | 新建账号 | 1 | 直接用这台 Mac 的网络，多个账号共用同一 IP。 | — | — | — | — | — | — | — | — | — | — |
| new | host_direct | — | failed | 0 | 0 | 新建账号 | 0 | — | — | — | — | — | — | — | — | — | — | — |
| new | host_direct | — | building | 0 | 0 | 新建账号 | 0 | — | — | — | — | — | — | — | — | — | — | — |
| new | host_direct | — | ready | 0 | 0 | 新建账号 | 0 | — | — | — | — | — | — | — | — | — | 登录 Claude | 添加文件夹… |
| new | offline | — | edit | 0 | 0 | 新建账号 | 1 | 不联网，之后可随时绑定代理。 | — | — | — | — | — | — | — | — | — | — |
| new | offline | — | failed | 0 | 0 | 新建账号 | 0 | — | — | — | — | — | — | — | — | — | — | — |
| new | offline | — | building | 0 | 0 | 新建账号 | 0 | — | — | — | — | — | — | — | — | — | — | — |
| new | offline | — | ready | 0 | 0 | 新建账号 | 0 | — | — | — | — | — | — | — | — | — | 完成 | 添加文件夹… |
| replace | fixed_node | fixed_node | edit | 0 | 0 | 更换代理 | 0 | — | 切换地区后，可能需要重新验证登录 | — | — | — | 了解独享代理 | 检测 | — | — | — | — |
| replace | fixed_node | fixed_node | edit | 0 | 1 | 更换代理 | 0 | — | 切换地区后，可能需要重新验证登录 | — | — | — | — | 检测 | — | — | — | — |
| replace | fixed_node | fixed_node | edit | 0 | 1 | 更换代理 | 0 | — | 切换地区后，可能需要重新验证登录 | 与「已有账号」IP 相同 | — | — | — | 仍然检测 | — | — | — | — |
| replace | fixed_node | fixed_node | checking | 0 | 0 | 更换代理 | 0 | — | — | — | — | — | — | — | — | 取消 | — | — |
| replace | fixed_node | fixed_node | failed | 0 | 0 | 更换代理 | 0 | — | — | — | — | — | — | — | — | — | — | — |
| replace | fixed_node | fixed_node | passed | 0 | 0 | 更换代理 | 0 | — | — | — | — | — | — | — | 更换 | 返回 | — | — |
| replace | fixed_node | fixed_node | passed | 0 | 0 | 更换代理 | 0 | — | — | 与「已有账号」IP 相同 | — | — | — | — | 更换 | 返回 | — | — |
| upgrade | fixed_node | host_direct | edit | 0 | 0 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回本机网络。 | — | — | — | 了解独享代理 | 检测 | — | — | — | — |
| upgrade | fixed_node | host_direct | edit | 0 | 1 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回本机网络。 | — | — | — | — | 检测 | — | — | — | — |
| upgrade | fixed_node | host_direct | edit | 0 | 1 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回本机网络。 | 与「已有账号」IP 相同 | — | — | — | 仍然检测 | — | — | — | — |
| upgrade | fixed_node | host_direct | checking | 0 | 0 | 绑定代理 | 0 | — | — | — | — | — | — | — | — | 取消 | — | — |
| upgrade | fixed_node | host_direct | failed | 0 | 0 | 绑定代理 | 0 | — | — | — | — | — | — | — | — | — | — | — |
| upgrade | fixed_node | host_direct | passed | 0 | 0 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回本机网络。 | — | — | — | — | — | 绑定 | 返回 | — | — |
| upgrade | fixed_node | host_direct | passed | 0 | 0 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回本机网络。 | 与「已有账号」IP 相同 | — | — | — | — | 绑定 | 返回 | — | — |
| upgrade | fixed_node | host_direct | passed | 1 | 0 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回本机网络。 | — | — | — | — | — | 重启并绑定 | 返回 | — | — |
| upgrade | fixed_node | host_direct | passed | 1 | 0 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回本机网络。 | 与「已有账号」IP 相同 | — | — | — | — | 重启并绑定 | 返回 | — | — |
| configure | fixed_node | offline | edit | 0 | 0 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回离线或本机网络。 | — | — | — | 了解独享代理 | 检测 | — | — | — | — |
| configure | fixed_node | offline | edit | 0 | 1 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回离线或本机网络。 | — | — | — | — | 检测 | — | — | — | — |
| configure | fixed_node | offline | edit | 0 | 1 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回离线或本机网络。 | 与「已有账号」IP 相同 | — | — | — | 仍然检测 | — | — | — | — |
| configure | fixed_node | offline | checking | 0 | 0 | 绑定代理 | 0 | — | — | — | — | — | — | — | — | 取消 | — | — |
| configure | fixed_node | offline | failed | 0 | 0 | 绑定代理 | 0 | — | — | — | — | — | — | — | — | — | — | — |
| configure | fixed_node | offline | passed | 0 | 0 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回离线或本机网络。 | — | — | — | — | — | 绑定 | 返回 | — | — |
| configure | fixed_node | offline | passed | 0 | 0 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回离线或本机网络。 | 与「已有账号」IP 相同 | — | — | — | — | 绑定 | 返回 | — | — |
| pending-fixed-node | fixed_node | fixed_node | edit | 0 | 0 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回离线或本机网络。 | — | — | — | 了解独享代理 | 检测 | — | — | — | — |
| pending-fixed-node | fixed_node | fixed_node | edit | 0 | 1 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回离线或本机网络。 | — | — | — | — | 检测 | — | — | — | — |
| pending-fixed-node | fixed_node | fixed_node | edit | 0 | 1 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回离线或本机网络。 | 与「已有账号」IP 相同 | — | — | — | 仍然检测 | — | — | — | — |
| pending-fixed-node | fixed_node | fixed_node | checking | 0 | 0 | 绑定代理 | 0 | — | — | — | — | — | — | — | — | 取消 | — | — |
| pending-fixed-node | fixed_node | fixed_node | failed | 0 | 0 | 绑定代理 | 0 | — | — | — | — | — | — | — | — | — | — | — |
| pending-fixed-node | fixed_node | fixed_node | passed | 0 | 0 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回离线或本机网络。 | — | — | — | — | — | 绑定 | 返回 | — | — |
| pending-fixed-node | fixed_node | fixed_node | passed | 0 | 0 | 绑定代理 | 0 | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回离线或本机网络。 | 与「已有账号」IP 相同 | — | — | — | — | 绑定 | 返回 | — | — |
