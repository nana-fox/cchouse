# 恢复备份

由 UXMatrixTests 生成。

| 阶段 | 主动作 | 次动作 | 取消 | 处理中 | 节点行 | 同 IP 提示 | 失效处理 | 浏览器提示 | 待绑定提示 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| pick-file | 继续 | — | 1 | 0 | — | — | — | — | — |
| verifying-link | — | — | 1 | 1 | — | — | — | — | — |
| downloading | — | — | 1 | 1 | — | — | — | — | — |
| download-interrupted | 继续下载 | — | 1 | 0 | — | — | — | — | — |
| inspecting | — | — | 1 | 1 | — | — | — | — | — |
| preview-no-secret | 恢复 | 返回 | 1 | 0 | — | — | — | — | — |
| preview-checking | 恢复 | 返回 | 1 | 0 | SOCKS5 · 192.0.2.10:1080 · 检测中… | — | — | — | — |
| preview-ok | 恢复 | 返回 | 1 | 0 | SOCKS5 · 192.0.2.10:1080 · Boston · 148ms | — | — | — | — |
| preview-failed | 恢复 | 返回 | 1 | 0 | SOCKS5 · 192.0.2.10:1080 · 检测失败：网络用户名或密码错误 | — | 备份中的网络不可用，恢复后需重新绑定。 | — | — |
| preview-duplicate | 恢复 | 返回 | 1 | 0 | SOCKS5 · 192.0.2.10:1080 · Boston · 148ms | 与「已有环境」IP 相同 | — | — | — |
| restoring | — | — | 1 | 1 | — | — | — | — | — |
| failed-inspect | — | 返回 | 1 | 0 | — | — | — | — | — |
| failed-before-create | — | 返回 | 1 | 0 | — | — | — | — | — |
| failed-after-create | 前往环境 | — | 0 | 0 | — | — | — | — | — |
| done-pending | 绑定网络 | — | 0 | 0 | — | — | — | — | 绑定独立网络后即可启动。 |
| done-browser | 打开 | 完成 | 0 | 0 | — | — | — | Google 等站点可能需要重新登录。 | — |
| done-claude-only | 打开 | 完成 | 0 | 0 | — | — | — | — | — |
