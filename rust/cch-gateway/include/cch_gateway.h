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
typedef void (*CchGatewayStateCallback)(int state, void *context);

typedef struct {
    uint32_t network;
    uint8_t prefix;
} CchReservedIpv4Range;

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

/* Revokes, joins the worker, consumes the handle, even on failure. */
int cch_gateway_stop(CchGateway *gateway);

#ifdef __cplusplus
}
#endif
#endif
