#ifndef GNB_IOS_BRIDGE_H
#define GNB_IOS_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Starts OpenGNB inside NEPacketTunnelProvider using Jetsam-safe parameters
 * (index-service-worker=off, pf-worker=0, memory=tiny, queues=255, zip=0).
 *
 * Returns 0 on success, negative error code on failure.
 */
int gnb_ios_start(const char *conf_dir, const char *run_dir, int tun_fd);

/*
 * Stops OpenGNB cleanly and releases all workers, sockets, and mmap resources.
 * Caller should close the Swift end of the socketpair before or concurrently
 * so primary_worker's select() wakes up immediately.
 */
void gnb_ios_stop(void);

/*
 * Returns 1 if GNB core is currently running, 0 otherwise.
 */
int gnb_ios_is_running(void);

/*
 * Rebuilds UDPv4/UDPv6 sockets in-place (preserving fd numbers via dup2 so
 * primary_worker's select() fd_set remains valid without restarting workers)
 * after Wi-Fi <-> Cellular interface transitions or device wake.
 *
 * Returns 0 on success, negative on error.
 */
int gnb_ios_rebind_sockets(void);

/*
 * Writes a compact JSON status summary into buf (NUL-terminated).
 * Returns number of bytes written (excluding NUL), or negative on error.
 */
int gnb_ios_get_status_json(char *buf, size_t buf_size);

#ifdef __cplusplus
}
#endif

#endif /* GNB_IOS_BRIDGE_H */
