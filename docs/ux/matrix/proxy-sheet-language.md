# 代理弹窗语言（仅侧栏底部切换）

由 UXMatrixTests 生成。

| 语言 | 入口 | 中转展开 | 标题 | 网络选项 | 说明 | 安全警示 | 字段与提示 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| zh | new-proxy | 否 | 新建账号 | 独立代理 / 本机网络 / 离线 | 只通过你的代理上网，代理断开就暂停联网。 | — | 名称 / 代理链接 / 粘贴代理链接，或 IP:端口:用户名:密码 / 高级：经中转连接 |
| zh | new-proxy | 是 | 新建账号 | 独立代理 / 本机网络 / 离线 | 只通过你的代理上网，代理断开就暂停联网。 | — | 名称 / 代理链接 / 粘贴代理链接，或 IP:端口:用户名:密码 / 高级：经中转连接 / 中转代理 / 粘贴中转代理链接（如 vless://、trojan://） / 连接顺序：本机 → 中转代理 → 代理链接（最终 IP） |
| zh | new-mac | 否 | 新建账号 | 独立代理 / 本机网络 / 离线 | 直接用这台 Mac 的网络，多个账号共用同一 IP。 | — | 名称 |
| zh | new-offline | 否 | 新建账号 | 独立代理 / 本机网络 / 离线 | 不联网，之后可随时绑定代理。 | — | 名称 |
| zh | bind-mac | 否 | 绑定代理 |  | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回本机网络。 | 代理链接 / 粘贴代理链接，或 IP:端口:用户名:密码 / 高级：经中转连接 |
| zh | bind-mac | 是 | 绑定代理 |  | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回本机网络。 | 代理链接 / 粘贴代理链接，或 IP:端口:用户名:密码 / 高级：经中转连接 / 中转代理 / 粘贴中转代理链接（如 vless://、trojan://） / 连接顺序：本机 → 中转代理 → 代理链接（最终 IP） |
| zh | bind-offline | 否 | 绑定代理 |  | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回离线或本机网络。 | 代理链接 / 粘贴代理链接，或 IP:端口:用户名:密码 / 高级：经中转连接 |
| zh | bind-offline | 是 | 绑定代理 |  | — | 绑定后只通过代理上网：代理断开就暂停联网，也不能再改回离线或本机网络。 | 代理链接 / 粘贴代理链接，或 IP:端口:用户名:密码 / 高级：经中转连接 / 中转代理 / 粘贴中转代理链接（如 vless://、trojan://） / 连接顺序：本机 → 中转代理 → 代理链接（最终 IP） |
| zh | change-proxy | 否 | 更换代理 |  | — | 更换地区可能触发风控 | 代理链接 / 粘贴代理链接，或 IP:端口:用户名:密码 / 高级：经中转连接 |
| zh | change-proxy | 是 | 更换代理 |  | — | 更换地区可能触发风控 | 代理链接 / 粘贴代理链接，或 IP:端口:用户名:密码 / 高级：经中转连接 / 中转代理 / 粘贴中转代理链接（如 vless://、trojan://） / 连接顺序：本机 → 中转代理 → 代理链接（最终 IP） |
| en | new-proxy | 否 | New account | Dedicated proxy / Mac network / Offline | Use only your proxy. Networking pauses if it disconnects. | — | Name / Proxy link / Paste a proxy link or IP:port:username:password / Advanced: Connect via relay |
| en | new-proxy | 是 | New account | Dedicated proxy / Mac network / Offline | Use only your proxy. Networking pauses if it disconnects. | — | Name / Proxy link / Paste a proxy link or IP:port:username:password / Advanced: Connect via relay / Relay proxy / Paste a relay proxy link (vless://, trojan://) / Connection order: Mac → relay → exit proxy (public IP) |
| en | new-mac | 否 | New account | Dedicated proxy / Mac network / Offline | Use this Mac’s network. Accounts share the same public IP. | — | Name |
| en | new-offline | 否 | New account | Dedicated proxy / Mac network / Offline | No network access. You can bind a proxy later. | — | Name |
| en | bind-mac | 否 | Bind proxy |  | — | After binding, this account uses only the proxy. If it disconnects, networking pauses. You cannot switch back to the Mac network. | Proxy link / Paste a proxy link or IP:port:username:password / Advanced: Connect via relay |
| en | bind-mac | 是 | Bind proxy |  | — | After binding, this account uses only the proxy. If it disconnects, networking pauses. You cannot switch back to the Mac network. | Proxy link / Paste a proxy link or IP:port:username:password / Advanced: Connect via relay / Relay proxy / Paste a relay proxy link (vless://, trojan://) / Connection order: Mac → relay → exit proxy (public IP) |
| en | bind-offline | 否 | Bind proxy |  | — | After binding, this account uses only the proxy. If it disconnects, networking pauses. You cannot switch back to offline mode or the Mac network. | Proxy link / Paste a proxy link or IP:port:username:password / Advanced: Connect via relay |
| en | bind-offline | 是 | Bind proxy |  | — | After binding, this account uses only the proxy. If it disconnects, networking pauses. You cannot switch back to offline mode or the Mac network. | Proxy link / Paste a proxy link or IP:port:username:password / Advanced: Connect via relay / Relay proxy / Paste a relay proxy link (vless://, trojan://) / Connection order: Mac → relay → exit proxy (public IP) |
| en | change-proxy | 否 | Change proxy |  | — | Changing regions may prompt a sign-in check. | Proxy link / Paste a proxy link or IP:port:username:password / Advanced: Connect via relay |
| en | change-proxy | 是 | Change proxy |  | — | Changing regions may prompt a sign-in check. | Proxy link / Paste a proxy link or IP:port:username:password / Advanced: Connect via relay / Relay proxy / Paste a relay proxy link (vless://, trojan://) / Connection order: Mac → relay → exit proxy (public IP) |
