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

enum { CCH_GATEWAY_HEALTH_STATS_CAPACITY = 128 };

enum {
    CCH_GATEWAY_CONFIRM_TRIGGER_STALL = 0,
    CCH_GATEWAY_CONFIRM_TRIGGER_FAST_FAIL = 1
};

enum {
    CCH_GATEWAY_CONFIRM_WINNER_WARM = 0,
    CCH_GATEWAY_CONFIRM_WINNER_COLD = 1,
    CCH_GATEWAY_CONFIRM_WINNER_BUSINESS = 2
};

typedef void (*CchGatewayStateCallback)(int state, void *context);

typedef struct {
    uint64_t seq;
    uint64_t monotonic_ms;
    uint8_t trigger;
    uint8_t had_warm;
    uint8_t started_cold;
    uint8_t winner;
    uint32_t queue_wait_ms;
    uint32_t first_proof_ms;
    uint32_t _reserved;
} CchGatewayConfirmSample;

typedef struct {
    uint32_t struct_size;
    uint32_t _reserved0;
    uint64_t generation;
    uint64_t now_monotonic_ms;
    uint32_t last_admit_ms;
    uint32_t sample_count;
    uint64_t total_rounds;
    CchGatewayConfirmSample samples[CCH_GATEWAY_HEALTH_STATS_CAPACITY];
} CchGatewayHealthStats;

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

/* 只读拉取当前代次的原始分桶确认统计快照（Rust 侧零阈值/零慢判定）。
 * 调用前必须将 out->struct_size 设为 sizeof(CchGatewayHealthStats) 作为容量输入。
 * 返回码：
 *   CCH_GATEWAY_OK (0)：写入成功；samples[0..sample_count) 按时间从旧到新排列，保留位与未用槽位均置 0。
 *   CCH_GATEWAY_INVALID (-1)：gateway 或 out 为 NULL，或 out->struct_size < sizeof(CchGatewayHealthStats)（短缓冲零写入、绝不越界）。
 *   CCH_GATEWAY_IO (-2)：网关工作线程已停止/退出。
 * 约束：必须与 cch_gateway_stop / pause / set_proxy 在同一串行队列调用；严禁在 CchGatewayStateCallback 内重入调用。 */
int32_t cch_gateway_health_stats(CchGateway *gateway,
                                 CchGatewayHealthStats *out);

/* 撤流、join 后台线程并释放句柄（即使返回错误也会消费句柄）。 */
int cch_gateway_stop(CchGateway *gateway);

#ifdef __cplusplus
}
#endif
#endif
```

### 2.1 健康统计快照字段语义（`cch_gateway_health_stats`）
- **零策略耦合**：Rust 侧仅记录原始测量事实，不包含任何「慢/弱网/降级」阈值或布尔判定，不增加空闲心跳，也不新增 `CchGatewayStateCallback` 状态值。
- **`struct_size` 容量输入**：位于结构体首字节。调用前调用方必须写入 `sizeof(CchGatewayHealthStats)`；若小于实际大小，Rust 立即返回 `CCH_GATEWAY_INVALID` 且绝不向 `out` 写入任何字节。成功时所有 `_reserved` / `_reserved0` 及未使用的 `samples[sample_count..128]` 槽位均显式清零。
- **`generation` 与撤销清零**：对应 Rust 网关内部代次。每次实际 `revoke`（含 `pause`、`set_proxy`、`stop`、链路失败、DNS 劫持、代理认证拒绝）都会递增 `generation` 并立即清零 `last_admit_ms`、`total_rounds` 与环形缓冲。注：一旦进入 `CCH_GATEWAY_FLUSH_FAILED` 终态，本代统计已在进入终态当次 `revoke` 中清零，后续再次 `revoke` 会直接提前返回而不再递增 `generation`（此时宿主侧已因 `flushFailed` 停止轮询直至环境重启）。
- **`now_monotonic_ms` 与 `monotonic_ms`**：共享同一网关单调时钟起点（毫秒），保证 `now_monotonic_ms >= samples[i].monotonic_ms`，作为宿主侧滑窗与恢复截止点的统一时间基准。
- **`last_admit_ms`**：仅在首路（或同 poll 批次）入场通过等价校验进入 `CONNECTED` 时记录首路耗时基线；同代后台补路完成绝不改写 `last_admit_ms`。
- **环形缓冲与 `total_rounds` / `seq`**：每代每轮确认在 `gateway.rs` 最终接纳结果时写入 1 条记录，容量固定为 128；满环后覆盖最旧记录，`samples[0..sample_count)` 按时间从旧到新排列，`seq` 在本代内从 `1` 开始单调递增，`total_rounds` 为本代累计提交轮次（可用于宿主侧识别环形覆盖）。
- **`queue_wait_ms` 与 `first_proof_ms`**：
  - `queue_wait_ms`：当 `winner == COLD` 时为胜出冷拨在每进程 2/s 限流器上的排队耗时（未排队为 `0`）；`winner == WARM` 或 `winner == BUSINESS` 时为 `0`。
  - `first_proof_ms`：从本轮确认开始（`began`）到首个有效证明的耗时：
    - `winner == WARM (0)`：首个暖探针成功时刻减去 `began`，**严格不含**兄弟暖探针宽限等待；
    - `winner == COLD (1)`：胜出冷拨成功时刻减去 `began`（含排队耗时 `queue_wait_ms` 及可能经历的暖探针先发窗口，宿主侧判定时先扣除 `queue_wait_ms`）；
    - `winner == BUSINESS (2)`：本轮确认开始后**首次**合法业务收包进展时刻减去 `began`（既用于确认循环内业务进展胜出，也用于 `gateway.rs` 在确认返回失败后凭业务进展补判成功的情形，**不含**后续收包或补判时的额外等待延迟；该值表示业务活性而非网关探针耗时，宿主侧纯函数必须显式区分 `winner == BUSINESS`）。
- **线程与重入约束**：`cch_gateway_health_stats` 必须与 `cch_gateway_stop` / `cch_gateway_pause` / `cch_gateway_set_proxy` 在同一串行队列调用，严禁在 `CchGatewayStateCallback` 回调内重入调用。

### 扩展：Xray 配置生成与出口探测（可选同库或独立 CLI `cch-nethelper`）
Codex 在 `rust/cch-gateway/`（同 workspace 的辅助 crate 或 C ABI）提供确定性的两项能力供 `app/` 调用：
1. **Xray 配置生成与校验**：输入结构化节点 JSON（支持直连 SOCKS5/HTTP，以及单跳/两跳 `VLESS` / `VMess` / `Trojan` / `Shadowsocks` / `Hysteria2` + `dialerProxy`），输出本地仅监听 `127.0.0.1:<ephemeral_port>`（带随机一次性账密）的 `xray` JSON 配置，并硬性校验 **零 `freedom` / `direct` outbound**、**零监听非 loopback 地址**。
2. **经代理出口探测**：通过指定 `127.0.0.1:<port>`（或直连 SOCKS5）探测真实出口 IP、国家/城市、ISP 与延迟（毫秒），绝不直连宿主机网络；结果以 JSON 返回给宿主 UI 刷新「固定节点」卡片。

## 3. 安全红线
- 节点探测失败、Xray 子进程意外退出、用户手动暂停或更换节点时，宿主立即调用 `cch_gateway_pause`（或直接 `cch_gateway_set_proxy` 触发原子撤流），绝不允许任何降级直连。
- 每个账号使用独立的本地 Xray 端口与随机账密（仅存内存，不写明文日志）。
- `rust/cch-gateway/` 必须保留上游 `cm-netstack` 的 `LICENSE`、`NOTICE`、`MODIFICATIONS.md`。
