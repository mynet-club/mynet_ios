// Host DNS policy. The platform driver has no dependency on Go or DNS.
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

#include "gnb_ios_packets.h"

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

extern int mynet_dns_should_proxy(const char *qname);
extern int mynet_dns_query_domestic(const unsigned char *req, int req_len, unsigned char *resp, int resp_cap);

static volatile int g_smart_dns_enabled = 0;
static volatile uint32_t g_virtual_dns_nbo = 0;
static volatile uint32_t g_overseas_dns_nbo = 0;
static volatile int g_dom_dns_inflight = 0;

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

#define DOM_DNS_WORKERS   4
#define DOM_DNS_QUEUE_CAP 32

typedef struct {
    int tun_fd;
    uint32_t generation;
    uint32_t client_ip_nbo;
    uint16_t client_port_nbo;
    uint32_t virtual_dns_nbo;
    int req_len;
    uint8_t req[1500];
} dom_dns_task_t;

static pthread_mutex_t g_dom_dns_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  g_dom_dns_cv = PTHREAD_COND_INITIALIZER;
static pthread_once_t  g_dom_dns_once = PTHREAD_ONCE_INIT;
static dom_dns_task_t  g_dom_dns_queue[DOM_DNS_QUEUE_CAP];
static int             g_dom_dns_head = 0;
static int             g_dom_dns_tail = 0;
static int             g_dom_dns_count = 0;
static int             g_dom_dns_pool_ready = 0;

static void *domestic_dns_worker(void *arg) {
    (void)arg;
    uint8_t pkt[2048];
    for (;;) {
        dom_dns_task_t task;
        pthread_mutex_lock(&g_dom_dns_mu);
        while (g_dom_dns_count == 0) {
            pthread_cond_wait(&g_dom_dns_cv, &g_dom_dns_mu);
        }
        task = g_dom_dns_queue[g_dom_dns_head];
        g_dom_dns_head = (g_dom_dns_head + 1) % DOM_DNS_QUEUE_CAP;
        g_dom_dns_count--;
        pthread_mutex_unlock(&g_dom_dns_mu);

        uint8_t *dns_out = pkt + sizeof(struct gnb_ios_iphdr) + sizeof(struct gnb_ios_udphdr);
        int cap = (int)(sizeof(pkt) - sizeof(struct gnb_ios_iphdr) - sizeof(struct gnb_ios_udphdr));
        int rlen = mynet_dns_query_domestic(task.req, task.req_len, dns_out, cap);
        if (rlen > 0 && task.tun_fd >= 0) {
            size_t total = sizeof(struct gnb_ios_iphdr) + sizeof(struct gnb_ios_udphdr) + (size_t)rlen;
            struct gnb_ios_iphdr *ip = (struct gnb_ios_iphdr *)pkt;
            memset(ip, 0, sizeof(struct gnb_ios_iphdr));
            ip->version = 4;
            ip->ihl = 5;
            ip->ttl = 64;
            ip->protocol = IPPROTO_UDP;
            ip->tot_len = htons((uint16_t)total);
            ip->saddr = task.virtual_dns_nbo;
            ip->daddr = task.client_ip_nbo;

            struct gnb_ios_udphdr *udp = (struct gnb_ios_udphdr *)(pkt + sizeof(struct gnb_ios_iphdr));
            udp->source = htons(53);
            udp->dest = task.client_port_nbo;
            udp->len = htons((uint16_t)(sizeof(struct gnb_ios_udphdr) + (size_t)rlen));
            udp->check = 0;

            fix_ipv4_udp_checksums(pkt, total);
            (void)gnb_ios_write_current(task.tun_fd, task.generation, pkt, total);
        }
        __atomic_sub_fetch(&g_dom_dns_inflight, 1, __ATOMIC_SEQ_CST);
    }
    return NULL;
}

static void dom_dns_pool_init(void) {
    int started = 0;
    for (int i = 0; i < DOM_DNS_WORKERS; i++) {
        pthread_t tid;
        if (pthread_create(&tid, NULL, domestic_dns_worker, NULL) == 0) {
            pthread_detach(tid);
            started++;
        }
    }
    g_dom_dns_pool_ready = (started > 0) ? 1 : 0;
}

static int dom_dns_enqueue(const dom_dns_task_t *task) {
    pthread_once(&g_dom_dns_once, dom_dns_pool_init);
    if (!g_dom_dns_pool_ready) {
        return 0;
    }
    pthread_mutex_lock(&g_dom_dns_mu);
    if (g_dom_dns_count >= DOM_DNS_QUEUE_CAP) {
        pthread_mutex_unlock(&g_dom_dns_mu);
        return 0;
    }
    g_dom_dns_queue[g_dom_dns_tail] = *task;
    g_dom_dns_tail = (g_dom_dns_tail + 1) % DOM_DNS_QUEUE_CAP;
    g_dom_dns_count++;
    __atomic_add_fetch(&g_dom_dns_inflight, 1, __ATOMIC_SEQ_CST);
    pthread_cond_signal(&g_dom_dns_cv);
    pthread_mutex_unlock(&g_dom_dns_mu);
    return 1;
}

static int dns_outbound(int fd, uint32_t generation, void *buf, size_t rlen) {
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
    if (dns_len <= 1500) {
        dom_dns_task_t task;
        task.tun_fd = fd;
        task.generation = generation;
        task.client_ip_nbo = ip->saddr;
        task.client_port_nbo = udp->source;
        task.virtual_dns_nbo = g_virtual_dns_nbo;
        task.req_len = (int)dns_len;
        memcpy(task.req, dns, dns_len);
        if (dom_dns_enqueue(&task)) {
            // TUN and UDP share one select loop. A second read would
            // block incoming UDP until another TUN packet arrives.
            return 0;
        }
    }
    ip->daddr = g_overseas_dns_nbo;
    fix_ipv4_udp_checksums(pkt, (size_t)rlen);
    return (int)rlen;
}

static int dns_inbound(int fd, const void *buf, size_t buf_size) {
    int wlen;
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
                    wlen = gnb_ios_write_packet(fd, tmp, buf_size);
                    return (int)wlen;
                }
            }
        }
    }
    wlen = gnb_ios_write_packet(fd, buf, buf_size);
    return (int)wlen;
}

const gnb_ios_packet_ops mynet_ios_dns_ops = { dns_outbound, dns_inbound };
