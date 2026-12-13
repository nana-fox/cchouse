# 恢复备份

由 UXMatrixTests 生成。

| 阶段 | 主动作 | 次动作 | 取消 | 节点行 | 同 IP 提示 | 失效处理 | 浏览器提示 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| pick-file | 继续 | — | 1 | — | — | — | — |
| verifying-link | — | — | 1 | — | — | — | — |
| downloading | — | — | 1 | — | — | — | — |
| download-interrupted | 继续下载 | — | 1 | — | — | — | — |
| inspecting | — | — | 1 | — | — | — | — |
| preview-no-secret | 恢复 | 返回 | 1 | — | — | — | — |
| preview-checking | 恢复 | 返回 | 1 | SOCKS5 · 192.0.2.10:1080 · 检测中… | — | — | — |
| preview-ok | 恢复 | 返回 | 1 | SOCKS5 · 192.0.2.10:1080 · Boston · 148ms | — | — | — |
| preview-failed | 恢复 | 返回 | 1 | SOCKS5 · 192.0.2.10:1080 · 检测失败：代理用户名或密码错误 | — | 恢复后重绑 | — |
| preview-duplicate | 恢复 | 返回 | 1 | SOCKS5 · 192.0.2.10:1080 · Boston · 148ms | 与「已有账号」IP 相同 | — | — |
| restoring | — | — | 1 | — | — | — | — |
| failed-inspect | — | 返回 | 1 | — | — | — | — |
| failed-before-create | — | 返回 | 1 | — | — | — | — |
| failed-after-create | 前往账号 | — | 0 | — | — | — | — |
| done-pending | 绑定网络 | — | 0 | — | — | — | Google 等站点可能需要重新确认一次登录。 |
| done-browser | 打开 | 完成 | 0 | — | — | — | Google 等站点可能需要重新确认一次登录。 |
| done-claude-only | 打开 | 完成 | 0 | — | — | — | — |
