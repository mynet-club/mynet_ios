#pragma once
#include "gnb.h"

// GNB 1.7 aliases STATIC and PONG bits. Match the native measured-path lifetime.
static inline int gnb_ios_measured_family(const gnb_node_t *node, uint64_t now) {
    if ((node->udp_addr_status & GNB_NODE_STATUS_IPV4_PONG) &&
        node->addr4_ping_latency_usec > 0 && node->addr4_update_ts_sec &&
        now >= node->addr4_update_ts_sec && now - node->addr4_update_ts_sec <= 75) return 4;
    if ((node->udp_addr_status & GNB_NODE_STATUS_IPV6_PONG) &&
        node->addr6_ping_latency_usec > 0 && node->addr6_update_ts_sec &&
        now >= node->addr6_update_ts_sec && now - node->addr6_update_ts_sec <= 75) return 6;
    return 0;
}
