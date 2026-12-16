# Gateway FFI 与 Xray 契约（M1 冻结版）

本契约定义宿主 Swift 主程序（`app/`）与进程内 Rust 零直连网关（`rust/cch-gateway/`）之间的 C ABI、网络拓扑与 Xray 托管边界。

## 1. 客机唯一网卡与网络拓扑（不可变更）
- 客机仅挂 **一张** 网卡：`VZFileHandleNetworkDeviceAttachment`，绑定 `cch_gateway_socketpair` 返回的 `out[1]`。
- 禁止挂载 NAT、桥接或任何第二网卡。
- 客机静态网络参数（MTU `1500`）：
  - 客机 IPv4：`10.98.0.2/24`
  - 网关 / DNS：`10.98.0.1`
  - 禁 DHCPv6 / IPv6、禁非 DNS UDP、禁内网与保留地址、禁 LAN 旁路。
- 网关启动后默认处于 **已暂停联网（`CCH_GATEWAY_PAUSED_DISCONNECTED`）**，必须显式调用 `cch_gateway_set_proxy` 并等待状态回调变为 `CCH_GATEWAY_CONNECTED` 才放行流量。

## 2. C ABI（`rust/cch-gateway/include/cch_gateway.h`）
以 M0 验证通过的 `spikes/s1-gateway/include/cch_gateway.h` 为冻结基线，保持向后兼容：

```c
#ifndef CCH_GATEWAY_H
#define CCH_GATEWAY_H
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct CchGateway CchGateway;

enum {
    CCH_GATEWAY_PAUSED_DISCONNECTED = 0,
    CCH_GATEWAY_CONNECTED = 1
};

enum {
    CCH_GATEWAY_OK = 0,
    CCH_GATEWAY_INVALID = -1,
    CCH_GATEWAY_IO = -2,
    CCH_GATEWAY_FLUSH_FAILED = -3
};

enum {
    CCH_GATEWAY_PAUSE_REASON_NONE = 0,
    CCH_GATEWAY_PAUSE_REASON_PROBE_FAILED = 1,
    CCH_GATEWAY_PAUSE_REASON_DNS_HIJACK = 2,
    CCH_GATEWAY_PAUSE_REASON_PROXY_AUTH = 3
};

typedef void (*CchGatewayStateCallback)(int state, void *context);

/* 返回一对 AF_UNIX SOCK_DGRAM fd（调用方拥有关闭权）：
 * out[0] 传给 cch_gateway_start，out[1] 传给 VZFileHandleNetworkDeviceAttachment。 */
int cch_gateway_socketpair(int out[2]);

/* 内部 dup(frame_fd)，调用方在返回后可关闭自己持有的副本。
 * 启动即处于 PAUSED_DISCONNECTED。回调在网关线程触发，必须短小且不得重入调用网关函数。 */
int cch_gateway_start(int frame_fd, CchGatewayStateCallback callback,
                      void *context, CchGateway **out);

/* 必须串行调用。ipv4 为数字 IPv4（本地 Xray 传 "127.0.0.1"）。
 * username/password 要么同为非空字符串，要么同为 NULL。
 * 返回 OK 表示旧连接已撤流；需等待回调变为 CONNECTED 后才有新流量。 */
int cch_gateway_set_proxy(CchGateway *gateway, const char *ipv4, uint16_t port,
                          const char *username, const char *password);

/* ≤1 秒内取消所有上游连接并向客机发送 reset 批次。
 * 返回 FLUSH_FAILED 表示客机链路未在时限内收完 reset，但网关仍保持 PAUSED_DISCONNECTED。 */
int cch_gateway_pause(CchGateway *gateway);

/* 只读查询最近一次自动暂停原因（CCH_GATEWAY_PAUSE_REASON_*）；遵循句柄串行契约。
 * 启动、显式 pause、set_proxy 或进入 CONNECTED 后归零（NONE）；DNS 劫持撤流置为 DNS_HIJACK，代理认证拒绝置为 PROXY_AUTH。 */
int cch_gateway_last_pause_reason(const CchGateway *gateway);

/* 撤流、join 后台线程并释放句柄（即使返回错误也会消费句柄）。 */
int cch_gateway_stop(CchGateway *gateway);

#ifdef __cplusplus
}
#endif
#endif
```

### 扩展：Xray 配置生成与出口探测（可选同库或独立 CLI `cch-nethelper`）
Codex 在 `rust/cch-gateway/`（同 workspace 的辅助 crate 或 C ABI）提供确定性的两项能力供 `app/` 调用：
1. **Xray 配置生成与校验**：输入结构化节点 JSON（支持直连 SOCKS5/HTTP，以及单跳/两跳 `VLESS` / `VMess` / `Trojan` / `Shadowsocks` / `Hysteria2` + `dialerProxy`），输出本地仅监听 `127.0.0.1:<ephemeral_port>`（带随机一次性账密）的 `xray` JSON 配置，并硬性校验 **零 `freedom` / `direct` outbound**、**零监听非 loopback 地址**。
2. **经代理出口探测**：通过指定 `127.0.0.1:<port>`（或直连 SOCKS5）探测真实出口 IP、国家/城市、ISP 与延迟（毫秒），绝不直连宿主机网络；结果以 JSON 返回给宿主 UI 刷新「固定节点」卡片。

## 3. 安全红线
- 节点探测失败、Xray 子进程意外退出、用户手动暂停或更换节点时，宿主立即调用 `cch_gateway_pause`（或直接 `cch_gateway_set_proxy` 触发原子撤流），绝不允许任何降级直连。
- 每个账号使用独立的本地 Xray 端口与随机账密（仅存内存，不写明文日志）。
- `rust/cch-gateway/` 必须保留上游 `cm-netstack` 的 `LICENSE`、`NOTICE`、`MODIFICATIONS.md`。
