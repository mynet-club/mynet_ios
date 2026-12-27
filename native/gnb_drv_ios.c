/*
 * iOS NEPacketTunnelProvider TUN driver for shared OpenGNB
 *
 * Bridges NEPacketTunnelFlow <-> gnb_primary_worker via a SOCK_DGRAM
 * AF_UNIX socketpair (raw L3 IP packets, no 4-byte Darwin utun PI header).
 * Also provides UDP socket rebind support for Wi-Fi <-> Cellular transitions.
 */

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <pthread.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <netinet/in.h>

#include "gnb.h"
#include "gnb_tun_drv.h"
#include "gnb_udp.h"

#include "gnb_ios_packets.h"

static const gnb_ios_packet_ops *packet_ops;
static pthread_mutex_t generation_lock = PTHREAD_MUTEX_INITIALIZER;

void gnb_ios_install_packet_ops(const gnb_ios_packet_ops *ops) {
    packet_ops = ops;
}

static volatile int g_ios_tun_fd = -1;
static volatile uint32_t g_tunnel_generation = 0;

void gnb_ios_set_tun_fd(int tun_fd) {
    pthread_mutex_lock(&generation_lock);
    __atomic_add_fetch(&g_tunnel_generation, 1, __ATOMIC_SEQ_CST);
    g_ios_tun_fd = tun_fd;
    pthread_mutex_unlock(&generation_lock);
}

void gnb_ios_tune_udp_socket(int fd) {
    if (fd < 0) {
        return;
    }
    // A disappearing interface must not pin a worker inside UDP I/O
    // while the extension waits for the old core to stop.
    const struct timeval timeout = { .tv_sec = 0, .tv_usec = 100000 };
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    const int desired = 512 * 1024;
    const int fallback = 256 * 1024;
    int sz = desired;
    if (setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sz, sizeof(sz)) != 0) {
        sz = fallback;
        (void)setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sz, sizeof(sz));
    }
    sz = desired;
    if (setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &sz, sizeof(sz)) != 0) {
        sz = fallback;
        (void)setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &sz, sizeof(sz));
    }
}

int gnb_ios_write_packet(int fd, const void *buf, size_t len) {
    int eintr_retries = 0;
    int nobufs_retries = 0;
    for (;;) {
        ssize_t wlen = send(fd, buf, len, MSG_DONTWAIT);
        if (wlen >= 0) {
            return wlen;
        }
        int err = errno;
        if (err == EINTR && eintr_retries < 4) {
            eintr_retries++;
            continue;
        }
        if ((err == ENOBUFS || err == EAGAIN || err == EWOULDBLOCK) && nobufs_retries < 6) {
            nobufs_retries++;
            usleep(200);
            continue;
        }
        return -1;
    }
}

// Serialize delayed responses with stop and descriptor reuse.
int gnb_ios_write_current(int fd, uint32_t generation, const void *packet, size_t len) {
    pthread_mutex_lock(&generation_lock);
    int written = -1;
    if (fd == g_ios_tun_fd && generation == __atomic_load_n(&g_tunnel_generation, __ATOMIC_SEQ_CST)) {
        written = (int)send(fd, packet, len, MSG_DONTWAIT);
    }
    pthread_mutex_unlock(&generation_lock);
    return written;
}

/*
 * On iOS NEPacketTunnelProvider, UDP sockets created inside the extension
 * process bypass the tunnel automatically when includedRoutes only cover
 * overlay subnets (or when excludedRoutes exclude relay/index endpoints).
 * Raise SO_SNDBUF/SO_RCVBUF above Darwin's 9 KiB UDP send-buffer default so
 * bursty TCP-over-UDP traffic does not drop on local socket enqueue.
 */
void bind_socket_if(gnb_core_t *gnb_core) {
    if (NULL == gnb_core || NULL == gnb_core->conf) {
        return;
    }
    for (int i = 0; i < (int)gnb_core->conf->udp4_socket_num; i++) {
        if (gnb_core->udp_ipv4_sockets[i] >= 0) {
            gnb_ios_tune_udp_socket(gnb_core->udp_ipv4_sockets[i]);
        }
    }
    for (int i = 0; i < (int)gnb_core->conf->udp6_socket_num; i++) {
        if (gnb_core->udp_ipv6_sockets[i] >= 0) {
            gnb_ios_tune_udp_socket(gnb_core->udp_ipv6_sockets[i]);
        }
    }
}

/*
 * Provided here so iOS does not need to link src/unix/unix_platform.c
 * (which contains fork()/exec() for spawning gnb_es).
 */
void gnb_set_env(const char *name, const char *value) {
    if (NULL != name && NULL != value) {
        setenv(name, value, 1);
    }
}

static int init_tun_ios(gnb_core_t *gnb_core) {
    gnb_core->tun_fd = -1;
    return 0;
}

static int open_tun_ios(gnb_core_t *gnb_core) {
    int fd = g_ios_tun_fd;
    if (fd < 0) {
        return -2;
    }
    if (-1 != gnb_core->tun_fd) {
        return -1;
    }
    gnb_core->tun_fd = fd;
    return 0;
}

static int read_tun_ios(gnb_core_t *gnb_core, void *buf, size_t buf_size) {
    ssize_t rlen;
    if (gnb_core->tun_fd < 0) {
        return -1;
    }
    rlen = read(gnb_core->tun_fd, buf, buf_size);
    if (rlen <= 0 || !packet_ops || !packet_ops->outbound) return (int)rlen;
    return packet_ops->outbound(gnb_core->tun_fd,
        __atomic_load_n(&g_tunnel_generation, __ATOMIC_SEQ_CST), buf, (size_t)rlen);
}

static int write_tun_ios(gnb_core_t *gnb_core, void *buf, size_t buf_size) {
    if (gnb_core->tun_fd < 0) return -1;
    if (packet_ops && packet_ops->inbound)
        return packet_ops->inbound(gnb_core->tun_fd, buf, buf_size);
    return gnb_ios_write_packet(gnb_core->tun_fd, buf, buf_size);
}

/*
 * Do NOT close tun_fd here: Swift PacketFlowBridge owns the socketpair
 * lifecycle and closes both ends cleanly during stopTunnel.
 */
static int close_tun_ios(gnb_core_t *gnb_core) {
    gnb_core->tun_fd = -1;
    return 0;
}

static int release_tun_ios(gnb_core_t *gnb_core) {
    (void)gnb_core;
    return 0;
}

gnb_tun_drv_t gnb_tun_drv_ios = {
    init_tun_ios,
    open_tun_ios,
    read_tun_ios,
    write_tun_ios,
    close_tun_ios,
    release_tun_ios
};
