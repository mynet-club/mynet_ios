#ifndef GNB_IOS_BRIDGE_H
#define GNB_IOS_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Starts OpenGNB inside NEPacketTunnelProvider using Jetsam-safe parameters
 * (index-service-worker=off, pf-worker=0, memory=tiny, queues capped at 255, decompression retained).
 *
 * Returns 0 on success, negative error code on failure.
 */
int gnb_ios_start(const char *conf_dir, const char *run_dir, int tun_fd, const uint64_t *exit_ids, size_t exit_count);

/*
 * Stops OpenGNB cleanly and releases all workers, sockets, and mmap resources.
 * Caller should close the Swift end of the socketpair before or concurrently
 * so primary_worker's select() wakes up immediately.
 */
void gnb_ios_stop(void);
void gnb_ios_stop_for_rebind(void);
int gnb_ios_utc_healthy(void);

/*
 * Returns 1 if GNB core is currently running, 0 otherwise.
 */
int gnb_ios_is_running(void);

/*
 * Restarts the core in process, retaining the Swift socketpair across
 * Wi-Fi / cellular interface transitions or device wake.
 *
 * Returns 1 on successful rebind, negative on error.
 */
int gnb_ios_rebind_sockets(void);

/*
 * Writes a compact JSON status summary into buf (NUL-terminated).
 * Returns number of bytes written (excluding NUL), or negative on error.
 */
int gnb_ios_get_status_json(char *buf, size_t buf_size);

/*
 * Writes a compact JSON array of GNB peer status into buf (NUL-terminated).
 * Each element: {"id","ip","wan_ip","direct","latency_ms","rx","tx","last_seen"}.
 * Returns number of bytes written (excluding NUL), or negative on error.
 */
int gnb_ios_get_peers_json(char *buf, size_t buf_size);

/*
 * Enables/disables Smart DNS interception on the TUN socketpair.
 * Virtual DNS IP is fixed at 198.18.0.53; overseas_dns_ip defaults to 1.1.1.1.
 * `mynet_dns_should_proxy` / `mynet_dns_query_domestic` are provided by the
 * embedded Go agent archive linked alongside libgnb_ios.a.
 */
void gnb_ios_set_smart_dns(int enabled, const char *overseas_dns_ip);

#ifdef __cplusplus
}
#endif

#endif /* GNB_IOS_BRIDGE_H */
