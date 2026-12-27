// Host harness for the iOS bridge. Avoid actual UDP traffic.
#include <assert.h>
#include <stdio.h>
#include "gnb.h"
#include "gnb_node.h"
#include "gnb_ios_link.h"

extern void gnb_ios_index_send(gnb_core_t *, gnb_address_t *, gnb_payload16_t *, uint32_t);

extern void gnb_ios_detect_send(gnb_core_t *, uint64_t, gnb_address_t *, gnb_payload16_t *, uint32_t);
static int detects;
static int sends;
static gnb_address_t address;
static gnb_payload16_t payload;

void gnb_send_to_address_through_all_sockets(gnb_core_t *core, gnb_address_t *dst,
                                             gnb_payload16_t *packet, uint32_t interval) {
    assert(core->ctl_block->core_zone->gnb_core_flag == GNB_CORE_FLAG_START);
    assert(dst == &address && packet == &payload && interval == 50000);
    sends++;
}

void gnb_send_detect_probe(gnb_core_t *core, uint64_t peer, gnb_address_t *dst,
                           gnb_payload16_t *packet, uint32_t interval) {
    assert(core->ctl_block->core_zone->gnb_core_flag == GNB_CORE_FLAG_START);
    assert(peer == UINT64_C(0x100000002));
    assert(dst == &address && packet == &payload);
    assert(interval == (core->probe ? 0 : 50000));
    detects++;
}

int main(void) {
    static gnb_node_t peer;
    peer.udp_addr_status = GNB_NODE_STATUS_IPV4_STATIC;
    peer.addr4_update_ts_sec = 100;
    assert(gnb_ios_measured_family(&peer, 101) == 0);
    assert(!gnb_ios_exit_due(&peer, 101));
    peer.udp_sockaddr4.sin_port = htons(9016);
    peer.udp_sockaddr4.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    assert(gnb_ios_exit_due(&peer, 101));
    assert(!gnb_ios_exit_due(&peer, 176));
    peer.udp_addr_status = GNB_NODE_STATUS_IPV4_PING;
    peer.addr4_update_ts_sec = 0;
    assert(gnb_ios_exit_due(&peer, 101));
    assert(!gnb_ios_measured_family(&peer, 101));
    peer.udp_addr_status = GNB_NODE_STATUS_IPV4_STATIC;
    peer.addr4_update_ts_sec = 100;
    peer.type = GNB_NODE_TYPE_SLIENCE;
    assert(!gnb_ios_exit_due(&peer, 101));
    peer.type = 0;
    peer.node_relay_mode = GNB_NODE_RELAY_FORCE;
    assert(!gnb_ios_exit_due(&peer, 101));
    peer.node_relay_mode = 0;
    peer.ping_ts_sec = 100;
    peer.ping_ts_usec = 100000000;
    assert(!gnb_ios_exit_due(&peer, 102));
    assert(gnb_ios_exit_due(&peer, 103));
    peer.relay_receive_ts_sec = 102;
    assert(!gnb_ios_exit_due(&peer, 103));
    peer.relay_receive_ts_sec = 0;
    peer.addr4_ping_latency_usec = 300;
    assert(!gnb_ios_exit_due(&peer, 103));
    assert(gnb_ios_measured_family(&peer, 99) == 0);
    assert(gnb_ios_measured_family(&peer, 175) == 4);
    assert(gnb_ios_measured_family(&peer, 176) == 0);
    peer.udp_addr_status |= GNB_NODE_STATUS_IPV6_PONG;
    peer.addr6_update_ts_sec = 170;
    peer.addr6_ping_latency_usec = 900;
    assert(gnb_ios_measured_family(&peer, 176) == 6);
    peer.relay_receive_ts_sec = 171;
    assert(gnb_ios_relay_active(&peer, 176));
    peer.relay_receive_ts_sec = 170;
    assert(!gnb_ios_relay_active(&peer, 176));
    peer.last_relay_nodeid = 7;
    peer.last_relay_node_ts_sec = 175;
    assert(gnb_ios_relay_active(&peer, 176));
    assert(!gnb_ios_relay_active(&peer, 251));
    peer.udp_addr_status = 0;
    assert(gnb_ios_measured_family(&peer, 176) == 0);
    puts("PASS measured link: static, clock, expiry, IPv6, missing PONG");
    static gnb_core_t core;
    static gnb_ctl_block_t block;
    static gnb_ctl_core_zone_t zone;
    core.ctl_block = &block;
    block.core_zone = &zone;
    zone.gnb_core_flag = GNB_CORE_FLAG_START;
    gnb_ios_detect_send(&core, UINT64_C(0x100000002), &address, &payload, 50000);
    gnb_ios_index_send(&core, &address, &payload, 50000);
    assert(sends == 1 && detects == 1);
    zone.gnb_core_flag = GNB_CORE_FLAG_STOP;
    for (int i = 0; i < 1024; i++) {
        gnb_ios_detect_send(&core, UINT64_C(0x100000002), &address, &payload, 50000);
        gnb_ios_index_send(&core, &address, &payload, 50000);
    }
    assert(sends == 1 && detects == 1);
    zone.gnb_core_flag = GNB_CORE_FLAG_START;
    gnb_ios_detect_send(&core, UINT64_C(0x100000002), &address, &payload, 50000);
    gnb_ios_index_send(&core, &address, &payload, 50000);
    assert(sends == 2 && detects == 2);
    core.probe = (void *)&core; // non-null marker only
    gnb_ios_detect_send(&core, UINT64_C(0x100000002), &address, &payload, 50000);
    assert(detects == 3);
    core.probe = NULL;
    puts("PASS managed DETECT without blocking the shared index worker");
    puts("PASS index stop: 1 live, 1024 suppressed, 1 restarted");
    return 0;
}
