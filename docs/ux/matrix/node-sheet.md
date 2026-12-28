# 代理与环境向导矩阵

由 UXMatrixTests 生成。默认网络模式为 `fixed_node`。选项顺序为 独立网络 → 本机网络 → 离线。

| 用途 | 向导网络模式 | 已有环境网络 | 阶段 | 会重启 | 已填代理 | 标题 | 显示模式选择 | 显示更换方式选择 | 模式说明 | 提示 | 同 IP 提示 | 延迟（ms） | 高延迟提示 | 出口风险提示 | 出口 IP 核对 | 获取代理 | 检测 | 确认 | 次按钮 | 完成页主按钮 | 完成页次按钮 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| new | fixed_node | — | edit | 0 | 0 | 新建环境 | 1 | 0 | 仅通过此网络上网，断开时暂停联网。 | — | — | — | — | — | — | 了解独立网络 | 检测 | — | — | — | — |
| new | fixed_node | — | edit | 0 | 1 | 新建环境 | 1 | 0 | 仅通过此网络上网，断开时暂停联网。 | — | — | — | — | — | — | — | 检测 | — | — | — | — |
| new | fixed_node | — | edit | 0 | 1 | 新建环境 | 1 | 0 | 仅通过此网络上网，断开时暂停联网。 | — | 与「已有环境」IP 相同 | — | — | — | — | — | 仍然检测 | — | — | — | — |
| new | fixed_node | — | checking | 0 | 0 | 新建环境 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | 取消 | — | — |
| new | fixed_node | — | failed | 0 | 0 | 新建环境 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | — | — | — |
| new | fixed_node | — | passed | 0 | 0 | 新建环境 | 0 | 0 | — | — | — | 2499 | — | — | — | — | — | 创建 | 返回 | — | — |
| new | fixed_node | — | passed | 0 | 0 | 新建环境 | 0 | 0 | — | — | — | 2500 | 延迟较高（2500ms），使用中可能容易断线。 | — | — | — | — | 创建 | 返回 | — | — |
| new | fixed_node | — | passed | 0 | 0 | 新建环境 | 0 | 0 | — | — | — | — | — | 〔medium〕当前出口识别为常见机房网络（DigitalOcean, LLC），直连风险较高，建议仅用作前置中转。 | — | — | — | 创建 | 返回 | — | — |
| new | fixed_node | — | passed | 0 | 0 | 新建环境 | 0 | 0 | — | — | — | — | — | 〔high〕该出口 IP 曾被标记为「已封禁」（2026-12-01），继续复用可能触发关联风控。；〔high〕当前出口地区（HK）不在常见 AI 服务支持范围内，直连可能受限或触发验证。；〔medium〕当前出口识别为常见机房网络（DigitalOcean, LLC），直连风险较高，建议仅用作前置中转。 | — | — | — | 创建 | 返回 | — | — |
| new | fixed_node | — | passed | 0 | 0 | 新建环境 | 0 | 0 | — | — | 与「已有环境」IP 相同 | — | — | — | — | — | — | 创建 | 返回 | — | — |
| new | fixed_node | — | building | 0 | 0 | 新建环境 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | — | — | — |
| new | fixed_node | — | ready | 0 | 0 | 新建环境 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | — | 登录 Claude | 添加文件夹… |
| new | host_direct | — | edit | 0 | 0 | 新建环境 | 1 | 0 | 仅隔离文件与环境，无断网保护，直接共用 Mac 出口 IP。 | — | — | — | — | — | — | — | — | — | — | — | — |
| new | host_direct | — | failed | 0 | 0 | 新建环境 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | — | — | — |
| new | host_direct | — | building | 0 | 0 | 新建环境 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | — | — | — |
| new | host_direct | — | ready | 0 | 0 | 新建环境 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | — | 登录 Claude | 添加文件夹… |
| new | offline | — | edit | 0 | 0 | 新建环境 | 1 | 0 | 不联网，稍后可随时绑定网络。 | — | — | — | — | — | — | — | — | — | — | — | — |
| new | offline | — | failed | 0 | 0 | 新建环境 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | — | — | — |
| new | offline | — | building | 0 | 0 | 新建环境 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | — | — | — |
| new | offline | — | ready | 0 | 0 | 新建环境 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | — | 完成 | 添加文件夹… |
| replace | fixed_node | fixed_node | edit | 0 | 0 | 更换网络 | 0 | 1 | — | 切换地区后，可能需要重新验证登录 | — | — | — | — | — | 了解独立网络 | 检测 | — | — | — | — |
| replace | fixed_node | fixed_node | edit | 0 | 1 | 更换网络 | 0 | 1 | — | 切换地区后，可能需要重新验证登录 | — | — | — | — | — | — | 检测 | — | — | — | — |
| replace | fixed_node | fixed_node | edit | 0 | 1 | 更换网络 | 0 | 1 | — | 切换地区后，可能需要重新验证登录 | 与「已有环境」IP 相同 | — | — | — | — | — | 仍然检测 | — | — | — | — |
| replace | fixed_node | fixed_node | checking | 0 | 0 | 更换网络 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | 取消 | — | — |
| replace | fixed_node | fixed_node | failed | 0 | 0 | 更换网络 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | — | — | — |
| replace | fixed_node | fixed_node | passed | 0 | 0 | 更换网络 | 0 | 0 | — | — | — | — | — | — | — | — | — | 更换 | 返回 | — | — |
| replace | fixed_node | fixed_node | passed | 0 | 0 | 更换网络 | 0 | 0 | — | — | 与「已有环境」IP 相同 | — | — | — | — | — | — | 更换 | 返回 | — | — |
| replace-swap-relay | fixed_node | fixed_node | edit | 0 | 0 | 更换网络 | 0 | 1 | — | — | — | — | — | — | — | — | 检测 | — | — | — | — |
| replace-swap-relay | fixed_node | fixed_node | checking | 0 | 0 | 更换网络 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | 取消 | — | — |
| replace-swap-relay | fixed_node | fixed_node | failed | 0 | 0 | 更换网络 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | — | — | — |
| replace-swap-relay | fixed_node | fixed_node | passed | 0 | 0 | 更换网络 | 0 | 0 | — | — | — | — | — | — | 出口 IP 未变化（203.0.113.42），切换中转不会改变出口地区。 | — | — | 更换 | 返回 | — | — |
| replace-swap-relay | fixed_node | fixed_node | passed | 0 | 0 | 更换网络 | 0 | 0 | — | — | — | — | — | — | 注意：新链路探测到的出口 IP（198.51.100.250）与原出口（203.0.113.42）不一致，可能触发风控或重新验证。 | — | — | 更换 | 返回 | — | — |
| replace-swap-relay | fixed_node | fixed_node | passed | 0 | 0 | 更换网络 | 0 | 0 | — | — | — | — | — | — | 未记录原出口 IP，本次探测出口为 203.0.113.42，无法比对是否变化。 | — | — | 更换 | 返回 | — | — |
| upgrade | fixed_node | host_direct | edit | 0 | 0 | 绑定独立网络 | 0 | 0 | — | — | — | — | — | — | — | 了解独立网络 | 检测 | — | — | — | — |
| upgrade | fixed_node | host_direct | edit | 0 | 1 | 绑定独立网络 | 0 | 0 | — | — | — | — | — | — | — | — | 检测 | — | — | — | — |
| upgrade | fixed_node | host_direct | edit | 0 | 1 | 绑定独立网络 | 0 | 0 | — | — | 与「已有环境」IP 相同 | — | — | — | — | — | 仍然检测 | — | — | — | — |
| upgrade | fixed_node | host_direct | checking | 0 | 0 | 绑定独立网络 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | 取消 | — | — |
| upgrade | fixed_node | host_direct | failed | 0 | 0 | 绑定独立网络 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | — | — | — |
| upgrade | fixed_node | host_direct | passed | 0 | 0 | 绑定独立网络 | 0 | 0 | — | 以后仅经此网络上网，无法改回本机网络。 | — | — | — | — | — | — | — | 绑定 | 返回 | — | — |
| upgrade | fixed_node | host_direct | passed | 0 | 0 | 绑定独立网络 | 0 | 0 | — | 以后仅经此网络上网，无法改回本机网络。 | 与「已有环境」IP 相同 | — | — | — | — | — | — | 绑定 | 返回 | — | — |
| upgrade | fixed_node | host_direct | passed | 1 | 0 | 绑定独立网络 | 0 | 0 | — | 以后仅经此网络上网，无法改回本机网络。 | — | — | — | — | — | — | — | 重启并绑定 | 返回 | — | — |
| upgrade | fixed_node | host_direct | passed | 1 | 0 | 绑定独立网络 | 0 | 0 | — | 以后仅经此网络上网，无法改回本机网络。 | 与「已有环境」IP 相同 | — | — | — | — | — | — | 重启并绑定 | 返回 | — | — |
| configure | fixed_node | offline | edit | 0 | 0 | 绑定独立网络 | 0 | 0 | — | — | — | — | — | — | — | 了解独立网络 | 检测 | — | — | — | — |
| configure | fixed_node | offline | edit | 0 | 1 | 绑定独立网络 | 0 | 0 | — | — | — | — | — | — | — | — | 检测 | — | — | — | — |
| configure | fixed_node | offline | edit | 0 | 1 | 绑定独立网络 | 0 | 0 | — | — | 与「已有环境」IP 相同 | — | — | — | — | — | 仍然检测 | — | — | — | — |
| configure | fixed_node | offline | checking | 0 | 0 | 绑定独立网络 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | 取消 | — | — |
| configure | fixed_node | offline | failed | 0 | 0 | 绑定独立网络 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | — | — | — |
| configure | fixed_node | offline | passed | 0 | 0 | 绑定独立网络 | 0 | 0 | — | 以后仅经此网络上网，无法改回离线或本机网络。 | — | — | — | — | — | — | — | 绑定 | 返回 | — | — |
| configure | fixed_node | offline | passed | 0 | 0 | 绑定独立网络 | 0 | 0 | — | 以后仅经此网络上网，无法改回离线或本机网络。 | 与「已有环境」IP 相同 | — | — | — | — | — | — | 绑定 | 返回 | — | — |
| pending-fixed-node | fixed_node | fixed_node | edit | 0 | 0 | 绑定独立网络 | 0 | 0 | — | — | — | — | — | — | — | 了解独立网络 | 检测 | — | — | — | — |
| pending-fixed-node | fixed_node | fixed_node | edit | 0 | 1 | 绑定独立网络 | 0 | 0 | — | — | — | — | — | — | — | — | 检测 | — | — | — | — |
| pending-fixed-node | fixed_node | fixed_node | edit | 0 | 1 | 绑定独立网络 | 0 | 0 | — | — | 与「已有环境」IP 相同 | — | — | — | — | — | 仍然检测 | — | — | — | — |
| pending-fixed-node | fixed_node | fixed_node | checking | 0 | 0 | 绑定独立网络 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | 取消 | — | — |
| pending-fixed-node | fixed_node | fixed_node | failed | 0 | 0 | 绑定独立网络 | 0 | 0 | — | — | — | — | — | — | — | — | — | — | — | — | — |
| pending-fixed-node | fixed_node | fixed_node | passed | 0 | 0 | 绑定独立网络 | 0 | 0 | — | 以后仅经此网络上网，无法改回离线或本机网络。 | — | — | — | — | — | — | — | 绑定 | 返回 | — | — |
| pending-fixed-node | fixed_node | fixed_node | passed | 0 | 0 | 绑定独立网络 | 0 | 0 | — | 以后仅经此网络上网，无法改回离线或本机网络。 | 与「已有环境」IP 相同 | — | — | — | — | — | — | 绑定 | 返回 | — | — |
