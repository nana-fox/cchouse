# cm-netstack 来源与修改说明

本 Spike 改编自 Claude Manager `crates/cm-netstack`，上游提交 `4e289320a5253d4514d3c65e2b959f4eb2060316`。上游原始 [LICENSE](LICENSE) 和 [NOTICE](NOTICE) 随代码保留。Copyright 2026 Claude Manager contributors。 [上游源码](https://github.com/zoefix/claude-manager/tree/4e289320a5253d4514d3c65e2b959f4eb2060316/crates/cm-netstack)

| 本目录 | 沿用与修改 |
|---|---|
| `src/link/` | 保留 UNIX datagram 和 `ENOBUFS` 指数退避。移除其他链路类型，在建链时核验双方实际 socket buffer 比例。 |
| `src/addressing.rs`、`src/classify/`、`src/packet.rs`、`src/policy.rs` | 保留 Ethernet 解析、校验和、分片丢弃、ARP 和特殊网段策略。固定客机 IPv4，取消 NTP、LAN 支持和私网 DNS 拦截。 |
| `src/core.rs`、`src/device.rs`、`src/stream.rs` | 按上游 `runner/link_core*`、`runner/device` 和 `flow/stream` 裁剪。保留 smoltcp TCP 与延迟 SYN-ACK，取消多链路和统计。补充有序发出 TCP RST 与待连接流取消。 |
| `src/socks5/` | 保留上游 RFC 1928/1929 编解码与握手。拨号只接受配置中的 IPv4 字面量，套接字随撤流任务取消关闭。 |
| `src/dns.rs`、`src/gateway.rs`、`src/output.rs` | 保留通过代理连接递归解析器及 DNS TCP framing 的设计，按单链路重写。探测、TCP、UDP DNS 共享撤流逻辑。UDP 与 TCP DNS 共享每代代理最多两条转发连接，连接失效后经同一代理重建，撤流时关闭空闲和在途连接。健康探测独立新建代理连接，探测完成后关闭。 |
| `src/config.rs`、`src/testing.rs`、`src/ffi.rs` | 配置和 frame 测试辅助代码按单网卡收缩。新增进程内 C ABI、Swift 链接验证和故障注入。 |

M1 将这个实现移入 `rust/cch-gateway`，沿用 M0 的公开头文件和撤流路径。Xray 生成、校验和出口探测由同一工作区的 `cch-nethelper` 提供。生产 crate 继续运行网关的本地 SOCKS5 防漏及撤流测试。
