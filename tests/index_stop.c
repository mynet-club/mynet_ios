// Host harness for the iOS bridge. Avoid actual UDP traffic.
#include <assert.h>
#include <stdio.h>
#include "gnb.h"
#include "gnb_node.h"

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
    assert(dst == &address && packet == &payload && interval == 50000);
    detects++;
}

int main(void) {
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
    puts("PASS index stop: 1 live, 1024 suppressed, 1 restarted");
    return 0;
}
