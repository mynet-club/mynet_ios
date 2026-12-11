/*
 * iOS NEPacketTunnelProvider TUN driver for OpenGNB 1.6.9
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
#include <sys/socket.h>
#include <netinet/in.h>

#include "gnb.h"
#include "gnb_tun_drv.h"
#include "gnb_udp.h"

static volatile int g_ios_tun_fd = -1;

void gnb_ios_set_tun_fd(int tun_fd) {
    g_ios_tun_fd = tun_fd;
}

/*
 * On iOS NEPacketTunnelProvider, UDP sockets created inside the extension
 * process bypass the tunnel automatically when includedRoutes only cover
 * overlay subnets (or when excludedRoutes exclude relay/index endpoints).
 */
void bind_socket_if(gnb_core_t *gnb_core) {
    (void)gnb_core;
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
    return (int)rlen;
}

static int write_tun_ios(gnb_core_t *gnb_core, void *buf, size_t buf_size) {
    ssize_t wlen;
    if (gnb_core->tun_fd < 0) {
        return -1;
    }
    wlen = write(gnb_core->tun_fd, buf, buf_size);
    return (int)wlen;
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
