// Link against the host build of libgnb_ios.a and its matching GNB headers.
// Uses the real proxy selector with a temporary local fixture and no sockets.
#include "gnb.h"
#include "gnb_core.h"
#include "gnb_proxy.h"
#include "gnb_log.h"
#include "gnb_node.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

int main(void) {
    char dir[] = "/tmp/mynet-exits.XXXXXX";
    assert(mkdtemp(dir));
    char path[128];
    snprintf(path, sizeof(path), "%s/proxy.conf", dir);
    FILE *conf = fopen(path, "w");
    assert(conf);
    fputs("proxy on\nrole client\n[default]\nexit 22 w=7 order=2\nexit 11 w=3 order=1\n"
          "[group separate]\ntarget 192.0.2.0/24\nexit 33 w=1 order=1\n", conf);
    assert(fclose(conf) == 0);

    static gnb_core_t core;
    static gnb_log_ctx_t log;
    static gnb_node_t nodes[3];
    core.log = &log;
    core.uuid_node_map = gnb_hash32_create(gnb_heap_create(1024), 64);
    for (int i = 0; i < 3; ++i) {
        nodes[i].uuid64 = 11 * (i + 1);
        nodes[i].tun_addr4.s_addr = htonl(0x0a000001 + i);
        nodes[i].addr4_update_ts_sec = time(NULL);
        nodes[i].udp_addr_status = GNB_NODE_STATUS_IPV4_PONG;
        GNB_HASH32_UINT64_SET(core.uuid_node_map, nodes[i].uuid64, &nodes[i]);
    }
    assert(gnb_proxy_cfg_load(&core, dir) == 0);
    unlink(path);
    rmdir(dir);
    assert(gnb_proxy_is_client());

    const uint32_t separate = 0xc0000201, ordinary = 0xc6336401;
    assert(gnb_proxy_pick_exit(&core, separate) == &nodes[2]);
#ifdef GNB_PROXY_EXIT_READY_API
    assert(gnb_proxy_exit_ready(&core, nodes[2].uuid64));
    nodes[2].udp_addr_status |= GNB_NODE_INGRESS_CLOSED;
    assert(!gnb_proxy_exit_ready(&core, nodes[2].uuid64));
    nodes[2].udp_addr_status = GNB_NODE_STATUS_IPV4_PONG | GNB_NODE_MISS_MASK;
    assert(!gnb_proxy_exit_ready(&core, nodes[2].uuid64));
#endif
    nodes[2].udp_addr_status = 0;
    assert(!gnb_proxy_pick_exit(&core, separate));
    assert(gnb_proxy_pick_exit(&core, ordinary) == &nodes[0]);
    nodes[0].addr4_update_ts_sec -= GNB_PROXY_PONG_TTL_SEC + 1;
    assert(gnb_proxy_pick_exit(&core, ordinary) == &nodes[1]);
    nodes[1].udp_addr_status = 0;
    assert(!gnb_proxy_pick_exit(&core, ordinary));
    nodes[0].addr4_update_ts_sec = time(NULL);
    assert(gnb_proxy_pick_exit(&core, ordinary) == &nodes[0]);
    puts("PASS native default and destination groups, expiry, failover and restoration");
}
