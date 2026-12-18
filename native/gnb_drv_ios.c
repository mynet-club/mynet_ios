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
#include <pthread.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <netinet/in.h>

#include "gnb.h"
#include "gnb_tun_drv.h"
#include "gnb_udp.h"

struct gnb_ios_iphdr {
#if __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    unsigned int ihl:4, version:4;
#else
    unsigned int version:4, ihl:4;
#endif
    uint8_t tos;
    uint16_t tot_len;
    uint16_t id;
    uint16_t frag_off;
    uint8_t ttl;
    uint8_t protocol;
    uint16_t check;
    uint32_t saddr;
    uint32_t daddr;
} __attribute__((packed));

struct gnb_ios_udphdr {
    uint16_t source;
    uint16_t dest;
    uint16_t len;
    uint16_t check;
} __attribute__((packed));

static volatile int g_ios_tun_fd = -1;

extern int mynet_dns_should_proxy(const char *qname);
extern int mynet_dns_query_domestic(const unsigned char *req, int req_len, unsigned char *resp, int resp_cap);

static volatile int g_smart_dns_enabled = 0;
static volatile uint32_t g_virtual_dns_nbo = 0;
static volatile uint32_t g_overseas_dns_nbo = 0;
static volatile int g_dom_dns_inflight = 0;

void gnb_ios_set_tun_fd(int tun_fd) {
    g_ios_tun_fd = tun_fd;
}

void gnb_ios_set_smart_dns(int enabled, const char *overseas_dns_ip) {
    struct in_addr vaddr, oaddr;
    inet_aton("198.18.0.53", &vaddr);
    g_virtual_dns_nbo = vaddr.s_addr;
    if (overseas_dns_ip && inet_aton(overseas_dns_ip, &oaddr)) {
        g_overseas_dns_nbo = oaddr.s_addr;
    } else {
        inet_aton("1.1.1.1", &oaddr);
        g_overseas_dns_nbo = oaddr.s_addr;
    }
    g_smart_dns_enabled = enabled ? 1 : 0;
    fprintf(stderr, "[gnb_drv_ios] smart_dns=%d virtual=198.18.0.53 overseas=%s\n",
            g_smart_dns_enabled,
            (overseas_dns_ip && *overseas_dns_ip) ? overseas_dns_ip : "1.1.1.1");
}

static uint16_t inet_csum16(const void *data, size_t len, uint32_t init) {
    const uint16_t *p = (const uint16_t *)data;
    uint32_t sum = init;
    while (len > 1) {
        sum += *p++;
        len -= 2;
    }
    if (len == 1) {
        sum += *(const uint8_t *)p;
    }
    while (sum >> 16) {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    return (uint16_t)(~sum);
}

static void fix_ipv4_udp_checksums(uint8_t *pkt, size_t pkt_len) {
    struct gnb_ios_iphdr *ip = (struct gnb_ios_iphdr *)pkt;
    size_t ihl = (size_t)ip->ihl * 4;
    if (ihl < sizeof(struct gnb_ios_iphdr) || pkt_len < ihl + sizeof(struct gnb_ios_udphdr)) return;
    ip->check = 0;
    ip->check = inet_csum16(ip, ihl, 0);

    struct gnb_ios_udphdr *udp = (struct gnb_ios_udphdr *)(pkt + ihl);
    udp->check = 0;
}

static int parse_dns_qname(const uint8_t *dns, size_t dns_len, char *out, size_t out_cap) {
    if (dns_len <= 12 || out_cap < 4) return 0;
    size_t pos = 12;
    size_t w = 0;
    while (pos < dns_len) {
        uint8_t lbl = dns[pos++];
        if (lbl == 0) break;
        if (lbl >= 64 || pos + lbl > dns_len) return 0;
        if (w > 0) {
            if (w + 1 >= out_cap) return 0;
            out[w++] = '.';
        }
        if (w + lbl >= out_cap) return 0;
        memcpy(out + w, dns + pos, lbl);
        w += lbl;
        pos += lbl;
    }
    out[w] = '\0';
    return w > 0 ? 1 : 0;
}

typedef struct {
    int tun_fd;
    uint32_t client_ip_nbo;
    uint16_t client_port_nbo;
    uint32_t virtual_dns_nbo;
    int req_len;
    uint8_t req[1500];
} dom_dns_task_t;

static void *domestic_dns_worker(void *arg) {
    dom_dns_task_t *t = (dom_dns_task_t *)arg;
    uint8_t pkt[2048];
    uint8_t *dns_out = pkt + sizeof(struct gnb_ios_iphdr) + sizeof(struct gnb_ios_udphdr);
    int cap = (int)(sizeof(pkt) - sizeof(struct gnb_ios_iphdr) - sizeof(struct gnb_ios_udphdr));
    int rlen = mynet_dns_query_domestic(t->req, t->req_len, dns_out, cap);
    if (rlen > 0 && t->tun_fd >= 0 && t->tun_fd == g_ios_tun_fd) {
        size_t total = sizeof(struct gnb_ios_iphdr) + sizeof(struct gnb_ios_udphdr) + (size_t)rlen;
        struct gnb_ios_iphdr *ip = (struct gnb_ios_iphdr *)pkt;
        memset(ip, 0, sizeof(struct gnb_ios_iphdr));
        ip->version = 4;
        ip->ihl = 5;
        ip->ttl = 64;
        ip->protocol = IPPROTO_UDP;
        ip->tot_len = htons((uint16_t)total);
        ip->saddr = t->virtual_dns_nbo;
        ip->daddr = t->client_ip_nbo;

        struct gnb_ios_udphdr *udp = (struct gnb_ios_udphdr *)(pkt + sizeof(struct gnb_ios_iphdr));
        udp->source = htons(53);
        udp->dest = t->client_port_nbo;
        udp->len = htons((uint16_t)(sizeof(struct gnb_ios_udphdr) + (size_t)rlen));
        udp->check = 0;

        fix_ipv4_udp_checksums(pkt, total);
        (void)write(t->tun_fd, pkt, total);
    }
    __sync_fetch_and_sub(&g_dom_dns_inflight, 1);
    free(t);
    return NULL;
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
    for (;;) {
        rlen = read(gnb_core->tun_fd, buf, buf_size);
        if (rlen <= 0 || !g_smart_dns_enabled ||
            (size_t)rlen < sizeof(struct gnb_ios_iphdr) + sizeof(struct gnb_ios_udphdr) + 12) {
            return (int)rlen;
        }
        uint8_t *pkt = (uint8_t *)buf;
        struct gnb_ios_iphdr *ip = (struct gnb_ios_iphdr *)pkt;
        if (ip->version != 4 || ip->protocol != IPPROTO_UDP) {
            return (int)rlen;
        }
        size_t ihl = (size_t)ip->ihl * 4;
        if (ihl < sizeof(struct gnb_ios_iphdr) || (size_t)rlen < ihl + sizeof(struct gnb_ios_udphdr) + 12) {
            return (int)rlen;
        }
        if (ip->daddr != g_virtual_dns_nbo) {
            return (int)rlen;
        }
        struct gnb_ios_udphdr *udp = (struct gnb_ios_udphdr *)(pkt + ihl);
        if (udp->dest != htons(53)) {
            return (int)rlen;
        }
        uint8_t *dns = pkt + ihl + sizeof(struct gnb_ios_udphdr);
        size_t dns_len = (size_t)rlen - ihl - sizeof(struct gnb_ios_udphdr);
        char qname[256];
        if (!parse_dns_qname(dns, dns_len, qname, sizeof(qname))) {
            ip->daddr = g_overseas_dns_nbo;
            fix_ipv4_udp_checksums(pkt, (size_t)rlen);
            return (int)rlen;
        }
        if (mynet_dns_should_proxy(qname)) {
            ip->daddr = g_overseas_dns_nbo;
            fix_ipv4_udp_checksums(pkt, (size_t)rlen);
            return (int)rlen;
        }
        if (dns_len <= 1500 && __sync_fetch_and_add(&g_dom_dns_inflight, 1) < 16) {
            dom_dns_task_t *task = (dom_dns_task_t *)malloc(sizeof(dom_dns_task_t));
            if (task) {
                task->tun_fd = gnb_core->tun_fd;
                task->client_ip_nbo = ip->saddr;
                task->client_port_nbo = udp->source;
                task->virtual_dns_nbo = g_virtual_dns_nbo;
                task->req_len = (int)dns_len;
                memcpy(task->req, dns, dns_len);
                pthread_t tid;
                if (pthread_create(&tid, NULL, domestic_dns_worker, task) == 0) {
                    pthread_detach(tid);
                    continue;
                }
                free(task);
            }
        }
        __sync_fetch_and_sub(&g_dom_dns_inflight, 1);
        ip->daddr = g_overseas_dns_nbo;
        fix_ipv4_udp_checksums(pkt, (size_t)rlen);
        return (int)rlen;
    }
}

static int write_tun_ios(gnb_core_t *gnb_core, void *buf, size_t buf_size) {
    ssize_t wlen;
    if (gnb_core->tun_fd < 0) {
        return -1;
    }
    if (g_smart_dns_enabled && buf_size >= sizeof(struct gnb_ios_iphdr) + sizeof(struct gnb_ios_udphdr) && buf_size <= 2048) {
        const struct gnb_ios_iphdr *ip = (const struct gnb_ios_iphdr *)buf;
        if (ip->version == 4 && ip->protocol == IPPROTO_UDP && ip->saddr == g_overseas_dns_nbo) {
            size_t ihl = (size_t)ip->ihl * 4;
            if (ihl >= sizeof(struct gnb_ios_iphdr) && buf_size >= ihl + sizeof(struct gnb_ios_udphdr)) {
                const struct gnb_ios_udphdr *udp = (const struct gnb_ios_udphdr *)((const uint8_t *)buf + ihl);
                if (udp->source == htons(53)) {
                    uint8_t tmp[2048];
                    memcpy(tmp, buf, buf_size);
                    ((struct gnb_ios_iphdr *)tmp)->saddr = g_virtual_dns_nbo;
                    fix_ipv4_udp_checksums(tmp, buf_size);
                    wlen = write(gnb_core->tun_fd, tmp, buf_size);
                    return (int)wlen;
                }
            }
        }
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
