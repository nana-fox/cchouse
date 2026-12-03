# 节点向导矩阵

由 UXMatrixTests 生成。默认网络模式为 `fixed_node`。选项顺序为 固定节点 → 本机网络 → 离线。

| 用途 | 网络模式 | 阶段 | 会重启 | 标题 | 显示模式选择 | 提示 | 确认按钮 | 完成页主按钮 | 完成页次按钮 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| new | fixed_node | edit | 0 | 新建账号 | 1 | — | — | — | — |
| new | fixed_node | checking | 0 | 新建账号 | 0 | — | — | — | — |
| new | fixed_node | failed | 0 | 新建账号 | 0 | — | — | — | — |
| new | fixed_node | passed | 0 | 新建账号 | 0 | — | 创建 | — | — |
| new | fixed_node | building | 0 | 新建账号 | 0 | — | — | — | — |
| new | fixed_node | ready | 0 | 新建账号 | 0 | — | — | 登录 Claude | 添加文件夹… |
| new | host_direct | edit | 0 | 新建账号 | 1 | — | — | — | — |
| new | host_direct | checking | 0 | 新建账号 | 0 | — | — | — | — |
| new | host_direct | failed | 0 | 新建账号 | 0 | — | — | — | — |
| new | host_direct | passed | 0 | 新建账号 | 0 | — | 创建 | — | — |
| new | host_direct | building | 0 | 新建账号 | 0 | — | — | — | — |
| new | host_direct | ready | 0 | 新建账号 | 0 | — | — | 登录 Claude | 添加文件夹… |
| new | offline | edit | 0 | 新建账号 | 1 | — | — | — | — |
| new | offline | checking | 0 | 新建账号 | 0 | — | — | — | — |
| new | offline | failed | 0 | 新建账号 | 0 | — | — | — | — |
| new | offline | passed | 0 | 新建账号 | 0 | — | 创建 | — | — |
| new | offline | building | 0 | 新建账号 | 0 | — | — | — | — |
| new | offline | ready | 0 | 新建账号 | 0 | — | — | 完成 | 添加文件夹… |
| replace | fixed_node | edit | 0 | 更换节点 | 0 | 更换地区可能触发风控 | — | — | — |
| replace | fixed_node | checking | 0 | 更换节点 | 0 | — | — | — | — |
| replace | fixed_node | failed | 0 | 更换节点 | 0 | — | — | — | — |
| replace | fixed_node | passed | 0 | 更换节点 | 0 | — | 应用 | — | — |
| replace | fixed_node | building | 0 | 更换节点 | 0 | — | — | — | — |
| replace | fixed_node | ready | 0 | 更换节点 | 0 | — | — | 登录 Claude | 添加文件夹… |
| replace | host_direct | edit | 0 | 更换节点 | 0 | 更换地区可能触发风控 | — | — | — |
| replace | host_direct | checking | 0 | 更换节点 | 0 | — | — | — | — |
| replace | host_direct | failed | 0 | 更换节点 | 0 | — | — | — | — |
| replace | host_direct | passed | 0 | 更换节点 | 0 | — | 应用 | — | — |
| replace | host_direct | building | 0 | 更换节点 | 0 | — | — | — | — |
| replace | host_direct | ready | 0 | 更换节点 | 0 | — | — | 登录 Claude | 添加文件夹… |
| replace | offline | edit | 0 | 更换节点 | 0 | 更换地区可能触发风控 | — | — | — |
| replace | offline | checking | 0 | 更换节点 | 0 | — | — | — | — |
| replace | offline | failed | 0 | 更换节点 | 0 | — | — | — | — |
| replace | offline | passed | 0 | 更换节点 | 0 | — | 应用 | — | — |
| replace | offline | building | 0 | 更换节点 | 0 | — | — | — | — |
| replace | offline | ready | 0 | 更换节点 | 0 | — | — | 完成 | 添加文件夹… |
| upgrade | fixed_node | edit | 0 | 绑定固定节点 | 0 | 绑定后单向锁定，无法切回本机网络。 | — | — | — |
| upgrade | fixed_node | checking | 0 | 绑定固定节点 | 0 | — | — | — | — |
| upgrade | fixed_node | failed | 0 | 绑定固定节点 | 0 | — | — | — | — |
| upgrade | fixed_node | passed | 0 | 绑定固定节点 | 0 | 绑定后单向锁定，无法切回本机网络。 | 绑定 | — | — |
| upgrade | fixed_node | passed | 1 | 绑定固定节点 | 0 | 绑定后单向锁定，无法切回本机网络。 | 重启并绑定 | — | — |
| upgrade | fixed_node | building | 0 | 绑定固定节点 | 0 | — | — | — | — |
| upgrade | fixed_node | ready | 0 | 绑定固定节点 | 0 | — | — | 登录 Claude | 添加文件夹… |
| upgrade | host_direct | edit | 0 | 绑定固定节点 | 0 | 绑定后单向锁定，无法切回本机网络。 | — | — | — |
| upgrade | host_direct | checking | 0 | 绑定固定节点 | 0 | — | — | — | — |
| upgrade | host_direct | failed | 0 | 绑定固定节点 | 0 | — | — | — | — |
| upgrade | host_direct | passed | 0 | 绑定固定节点 | 0 | 绑定后单向锁定，无法切回本机网络。 | 绑定 | — | — |
| upgrade | host_direct | passed | 1 | 绑定固定节点 | 0 | 绑定后单向锁定，无法切回本机网络。 | 重启并绑定 | — | — |
| upgrade | host_direct | building | 0 | 绑定固定节点 | 0 | — | — | — | — |
| upgrade | host_direct | ready | 0 | 绑定固定节点 | 0 | — | — | 登录 Claude | 添加文件夹… |
| upgrade | offline | edit | 0 | 绑定固定节点 | 0 | 绑定后单向锁定，无法切回本机网络。 | — | — | — |
| upgrade | offline | checking | 0 | 绑定固定节点 | 0 | — | — | — | — |
| upgrade | offline | failed | 0 | 绑定固定节点 | 0 | — | — | — | — |
| upgrade | offline | passed | 0 | 绑定固定节点 | 0 | 绑定后单向锁定，无法切回本机网络。 | 绑定 | — | — |
| upgrade | offline | passed | 1 | 绑定固定节点 | 0 | 绑定后单向锁定，无法切回本机网络。 | 重启并绑定 | — | — |
| upgrade | offline | building | 0 | 绑定固定节点 | 0 | — | — | — | — |
| upgrade | offline | ready | 0 | 绑定固定节点 | 0 | — | — | 完成 | 添加文件夹… |
| configure | fixed_node | edit | 0 | 绑定固定节点 | 0 | 绑定后单向锁定，无法切回离线或本机网络。 | — | — | — |
| configure | fixed_node | checking | 0 | 绑定固定节点 | 0 | — | — | — | — |
| configure | fixed_node | failed | 0 | 绑定固定节点 | 0 | — | — | — | — |
| configure | fixed_node | passed | 0 | 绑定固定节点 | 0 | 绑定后单向锁定，无法切回离线或本机网络。 | 绑定 | — | — |
| configure | fixed_node | building | 0 | 绑定固定节点 | 0 | — | — | — | — |
| configure | fixed_node | ready | 0 | 绑定固定节点 | 0 | — | — | 登录 Claude | 添加文件夹… |
| configure | host_direct | edit | 0 | 绑定固定节点 | 0 | 绑定后单向锁定，无法切回离线或本机网络。 | — | — | — |
| configure | host_direct | checking | 0 | 绑定固定节点 | 0 | — | — | — | — |
| configure | host_direct | failed | 0 | 绑定固定节点 | 0 | — | — | — | — |
| configure | host_direct | passed | 0 | 绑定固定节点 | 0 | 绑定后单向锁定，无法切回离线或本机网络。 | 绑定 | — | — |
| configure | host_direct | building | 0 | 绑定固定节点 | 0 | — | — | — | — |
| configure | host_direct | ready | 0 | 绑定固定节点 | 0 | — | — | 登录 Claude | 添加文件夹… |
| configure | offline | edit | 0 | 绑定固定节点 | 0 | 绑定后单向锁定，无法切回离线或本机网络。 | — | — | — |
| configure | offline | checking | 0 | 绑定固定节点 | 0 | — | — | — | — |
| configure | offline | failed | 0 | 绑定固定节点 | 0 | — | — | — | — |
| configure | offline | passed | 0 | 绑定固定节点 | 0 | 绑定后单向锁定，无法切回离线或本机网络。 | 绑定 | — | — |
| configure | offline | building | 0 | 绑定固定节点 | 0 | — | — | — | — |
| configure | offline | ready | 0 | 绑定固定节点 | 0 | — | — | 完成 | 添加文件夹… |
