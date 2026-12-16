#ifndef CCH_GATEWAY_H
#define CCH_GATEWAY_H
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct CchGateway CchGateway;
enum { CCH_GATEWAY_PAUSED_DISCONNECTED = 0, CCH_GATEWAY_CONNECTED = 1 };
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
    uint32_t network;
    uint8_t prefix;
} CchReservedIpv4Range;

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

/* Immutable process-lifetime array. No gateway handle or free is needed.
 * Network is a numeric IPv4 value, e.g. 10.0.0.0 is 0x0A000000. */
size_t cch_gateway_reserved_ipv4_count(void);
const CchReservedIpv4Range *cch_gateway_reserved_ipv4_ranges(void);

/* Both returned AF_UNIX SOCK_DGRAM descriptors are caller-owned.
 * out[0] goes to start, out[1] to VZFileHandleNetworkDeviceAttachment. */
int cch_gateway_socketpair(int out[2]);

/* Duplicates frame_fd. Close the caller's copy after start. The descriptor's
 * nonblocking flag is shared with the duplicate. Only one guest NIC is used.
 * Guest 10.98.0.2/24, gateway/DNS 10.98.0.1, MTU 1500.
 * Start is paused. The callback runs on the gateway thread, possibly before
 * start returns. Keep it short, hand off UI work, and do not call gateway
 * functions from it. Keep context alive until stop returns. */
int cch_gateway_start(int frame_fd, CchGatewayStateCallback callback,
                      void *context, CchGateway **out);

/* Serialize calls for a handle. Use a numeric IPv4 SOCKS5 endpoint, including
 * loopback for local Xray. Pass both credentials or two NULLs. A successful
 * return means old flows were revoked. Await CONNECTED before expecting traffic.
 * After a failed health probe call this again to reconnect. */
int cch_gateway_set_proxy(CchGateway *gateway, const char *ipv4, uint16_t port,
                          const char *username, const char *password);

/* Cancels upstream connections before returning. FLUSH_FAILED means the guest
 * link did not accept the reset batch within its deadline and remains paused. */
int cch_gateway_pause(CchGateway *gateway);

/* Returns the reason for the most recent automatic pause
 * (CCH_GATEWAY_PAUSE_REASON_*), or CCH_GATEWAY_PAUSE_REASON_NONE after start,
 * explicit pause, set_proxy, or once connected. Returns CCH_GATEWAY_INVALID if
 * gateway is NULL. Follow the same serialized handle contract as other calls. */
int cch_gateway_last_pause_reason(const CchGateway *gateway);

/* Copies a read-only snapshot of raw per-generation confirmation statistics
 * into *out (zero policy or slow-network thresholds in Rust).
 * Callers MUST set out->struct_size = sizeof(CchGatewayHealthStats) before
 * calling. Returns:
 *   CCH_GATEWAY_OK (0): snapshot written; out->struct_size is set to
 *       sizeof(CchGatewayHealthStats), samples[0..sample_count) are ordered
 *       oldest-to-newest, and all reserved/unused fields are zeroed.
 *   CCH_GATEWAY_INVALID (-1): gateway or out is NULL, or out->struct_size is
 *       smaller than sizeof(CchGatewayHealthStats) (writes 0 bytes to *out).
 *   CCH_GATEWAY_IO (-2): gateway worker has already exited / stopped.
 * Must be called on the same serialized queue as cch_gateway_stop, pause, and
 * set_proxy. Never call re-entrantly from CchGatewayStateCallback. */
int32_t cch_gateway_health_stats(CchGateway *gateway,
                                 CchGatewayHealthStats *out);

/* Revokes, joins the worker, consumes the handle, even on failure. */
int cch_gateway_stop(CchGateway *gateway);

#ifdef __cplusplus
}
#endif
#endif
