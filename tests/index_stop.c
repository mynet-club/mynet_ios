// Host harness for the iOS bridge. Avoid actual UDP traffic.
#include <assert.h>
#include <stdio.h>
#include "gnb.h"
#include "gnb_node.h"
#include "gnb_ios_link.h"
#include "gnb_ios_discovery.h"

extern void mynet_mobile_index_send(gnb_core_t *, gnb_address_t *, gnb_payload16_t *, uint32_t);

extern void mynet_mobile_detect_send(gnb_core_t *, uint64_t, gnb_address_t *, gnb_payload16_t *, uint32_t);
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
    mobile_exit_probe probe = {0};
    gnb_payload16_t *request = (gnb_payload16_t *)probe.bytes;
    request->type = GNB_PAYLOAD_TYPE_INDEX;
    request->sub_type = PAYLOAD_SUB_TYPE_DETECT_ADDR;
    request->size = htons(sizeof(probe.bytes));
    detect_addr_frame_t *frame = (detect_addr_frame_t *)request->data;
    frame->data.src_uuid64 = htonll(12);
    frame->data.dst_uuid64 = htonll(34);
    frame->data.src_ts_usec = htonll(5000000);
    frame->data.arg0 = 'd';
    assert(mobile_ordinary_request(request, 12, 34));
    assert(mobile_probe_fresh(&probe, 7));
    assert(!mobile_probe_fresh(&probe, 4));
    assert(!mobile_probe_fresh(&probe, 11));
    assert(!mobile_ordinary_request(request, 12, 35));
    assert(!mobile_ordinary_request(request, 34, 12));
    frame->data.arg0 = 'e';
    assert(!mobile_ordinary_request(request, 12, 34));
    frame->data.arg0 = 'd';
    request->size = htons(GNB_PAYLOAD16_HEAD_SIZE + GNB_DETECT_169_SIZE);
    assert(!mobile_ordinary_request(request, 12, 34));
    request = (gnb_payload16_t *)probe.query;
    request->type = GNB_PAYLOAD_TYPE_INDEX;
    request->sub_type = PAYLOAD_SUB_TYPE_REQUEST_ADDR;
    request->size = htons(GNB_PAYLOAD16_HEAD_SIZE + sizeof(request_addr_frame_t));
    request_addr_frame_t *query = (request_addr_frame_t *)request->data;
    query->data.arg0 = 'g';
    query->data.src_uuid64 = htonll(12);
    query->data.dst_uuid64 = htonll(34);
    assert(mobile_query_target(request, 12) == 34);
    assert(!mobile_query_target(request, 20));
    request->sub_type = PAYLOAD_SUB_TYPE_PUSH_ADDR;
    assert(!mobile_query_target(request, 12));
    probe.index_count = 1;
    assert(!mobile_query_due(&probe, 2));
    probe.pending = 1;
    assert(!mobile_query_due(&probe, 3));
    probe.pending = 0;
    assert(mobile_query_due(&probe, 4));
    assert(mobile_query_due(&probe, 5)); // no credit at t=4
    mobile_query_sent(&probe, 5);
    assert(!mobile_query_due(&probe, 8));
    assert(mobile_query_due(&probe, 9));
    mobile_query_sent(&probe, 9);
    assert(!mobile_query_due(&probe, 12));
    probe.queries = 0;
    assert(!mobile_query_due(&probe, 13));
    puts("PASS outgoing discovery scope, freshness, direction and layout");
    static gnb_node_t peer;
    peer.udp_addr_status = GNB_NODE_STATUS_IPV4_STATIC;
    peer.addr4_update_ts_sec = 100;
    assert(mynet_mobile_measured_family(&peer, 101) == 0);
    assert(!mynet_mobile_exit_due(&peer, 101));
    peer.udp_sockaddr4.sin_port = htons(9016);
    peer.udp_sockaddr4.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    assert(mynet_mobile_exit_due(&peer, 101));
    assert(!mynet_mobile_exit_due(&peer, 176));
    peer.udp_addr_status = GNB_NODE_STATUS_IPV4_PING;
    peer.addr4_update_ts_sec = 0;
    assert(mynet_mobile_exit_due(&peer, 101));
    assert(!mynet_mobile_measured_family(&peer, 101));
    peer.udp_addr_status = GNB_NODE_STATUS_IPV4_STATIC;
    peer.addr4_update_ts_sec = 100;
    peer.type = GNB_NODE_TYPE_SLIENCE;
    assert(!mynet_mobile_exit_due(&peer, 101));
    peer.type = 0;
    peer.node_relay_mode = GNB_NODE_RELAY_FORCE;
    assert(!mynet_mobile_exit_due(&peer, 101));
    peer.node_relay_mode = 0;
    peer.ping_ts_sec = 100;
    peer.ping_ts_usec = 100000000;
    assert(!mynet_mobile_exit_due(&peer, 102));
    assert(mynet_mobile_exit_due(&peer, 103));
    peer.relay_receive_ts_sec = 102;
    assert(!mynet_mobile_exit_due(&peer, 103));
    peer.relay_receive_ts_sec = 0;
    peer.addr4_ping_latency_usec = 300;
    assert(!mynet_mobile_exit_due(&peer, 103));
    assert(mynet_mobile_measured_family(&peer, 99) == 0);
    assert(mynet_mobile_measured_family(&peer, 175) == 4);
    assert(mynet_mobile_measured_family(&peer, 176) == 0);
    peer.udp_addr_status |= GNB_NODE_STATUS_IPV6_PONG;
    peer.addr6_update_ts_sec = 170;
    peer.addr6_ping_latency_usec = 900;
    assert(mynet_mobile_measured_family(&peer, 176) == 6);
    peer.relay_receive_ts_sec = 171;
    assert(mynet_mobile_relay_active(&peer, 176));
    peer.relay_receive_ts_sec = 170;
    assert(!mynet_mobile_relay_active(&peer, 176));
    peer.last_relay_nodeid = 7;
    peer.last_relay_node_ts_sec = 175;
    assert(mynet_mobile_relay_active(&peer, 176));
    assert(!mynet_mobile_relay_active(&peer, 251));
    peer.udp_addr_status = 0;
    assert(mynet_mobile_measured_family(&peer, 176) == 0);
    puts("PASS measured link: static, clock, expiry, IPv6, missing PONG");
    static gnb_core_t core;
    static gnb_ctl_block_t block;
    static gnb_ctl_core_zone_t zone;
    core.ctl_block = &block;
    block.core_zone = &zone;
    zone.gnb_core_flag = GNB_CORE_FLAG_START;
    mynet_mobile_detect_send(&core, UINT64_C(0x100000002), &address, &payload, 50000);
    mynet_mobile_index_send(&core, &address, &payload, 50000);
    assert(sends == 1 && detects == 1);
    zone.gnb_core_flag = GNB_CORE_FLAG_STOP;
    for (int i = 0; i < 1024; i++) {
        mynet_mobile_detect_send(&core, UINT64_C(0x100000002), &address, &payload, 50000);
        mynet_mobile_index_send(&core, &address, &payload, 50000);
    }
    assert(sends == 1 && detects == 1);
    zone.gnb_core_flag = GNB_CORE_FLAG_START;
    mynet_mobile_detect_send(&core, UINT64_C(0x100000002), &address, &payload, 50000);
    mynet_mobile_index_send(&core, &address, &payload, 50000);
    assert(sends == 2 && detects == 2);
    core.probe = (void *)&core; // non-null marker only
    mynet_mobile_detect_send(&core, UINT64_C(0x100000002), &address, &payload, 50000);
    assert(detects == 3);
    core.probe = NULL;
    puts("PASS managed DETECT without blocking the shared index worker");
    puts("PASS index stop: 1 live, 1024 suppressed, 1 restarted");
    return 0;
}
