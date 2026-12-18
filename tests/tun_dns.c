// Run from repo root with clang -DGNB_IOS_BUILD=1 -Ithird_party/opengnb/{src,libs,libs/zlib} tests/tun_dns.c -o /tmp/mynet-ios-dns-test && /tmp/mynet-ios-dns-test
#include <assert.h>
#include "../native/gnb_drv_ios.c"

int mynet_dns_should_proxy(const char *name) { return 0; }
int mynet_dns_query_domestic(const unsigned char *req, int len, unsigned char *resp, int cap) {
    return 0;
}

int main(void) {
    static gnb_core_t core;
    int fd[2];
    assert(socketpair(AF_UNIX, SOCK_DGRAM, 0, fd) == 0);
    core.tun_fd = fd[1];
    struct timeval timeout = {1, 0};
    assert(setsockopt(fd[1], SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) == 0);
    gnb_ios_set_smart_dns(1, NULL);
    uint8_t query[47] = {[0]=0x45, [9]=17, [23]=53, [33]=1, [40]=1, [41]='a', [44]=1, [46]=1};
    memcpy(query + 16, &(uint32_t){g_virtual_dns_nbo}, 4);
    assert(write(fd[0], query, sizeof(query)) == sizeof(query));
    uint8_t buf[2048];
    // A consumed query must yield to select even if no further packets arrive.
    int n = read_tun_ios(&core, buf, sizeof(buf));
    fprintf(stderr, "consumed query: %d (expected 0)\n", n);
    if (n != 0) return 1;
    for (int i = 0; i < 1000 && __atomic_load_n(&g_dom_dns_inflight, __ATOMIC_SEQ_CST); ++i) usleep(1000);
    uint8_t large[1600] = {0};
    memcpy(large, query, sizeof(query));
    assert(write(fd[0], large, sizeof(large)) == sizeof(large));
    assert(read_tun_ios(&core, buf, sizeof(buf)) == sizeof(large));
    assert(__atomic_load_n(&g_dom_dns_inflight, __ATOMIC_SEQ_CST) == 0);
    return 0;
}
