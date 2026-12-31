// Build on macOS against Darwin's independent routing header.
#include <assert.h>
#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <net/route.h>
#define GNB_IOS_BUILD 1
#include "gnb_lan_platform.h"

int main(void) {
    lan_net net={.index=4};
    const unsigned char mac[]={2,1,2,3,4,5};
    struct record { struct rt_msghdr h; struct sockaddr_in ip; struct sockaddr_dl dl; } r[2]={0};
    struct record *p=r;
    p->h.rtm_msglen=sizeof(*p);
    p->h.rtm_version=RTM_VERSION;
    p->h.rtm_index=4;
    p->h.rtm_flags=RTF_UP|RTF_HOST|RTF_LLINFO;
    p->h.rtm_addrs=RTA_DST|RTA_GATEWAY;
    p->ip.sin_len=sizeof(p->ip);
    p->ip.sin_family=AF_INET;
    p->ip.sin_addr.s_addr=htonl(0xc0a80102);
    p->dl.sdl_len=sizeof(p->dl);
    p->dl.sdl_family=AF_LINK;
    p->dl.sdl_index=4;
    p->dl.sdl_alen=6;
    memcpy(LLADDR(&p->dl),mac,6);
#define MATCH(len) lan_ios_route((unsigned char*)r,len,&net,0xc0a80102,mac)
    assert(MATCH(sizeof(*p)));
    r[1]=r[0];
    assert(!MATCH(sizeof(r)));
    for(size_t n=0;n<sizeof(*p);n++) assert(!MATCH(n));
#define BAD(change) do { change; assert(!MATCH(sizeof(*p))); r[0]=r[1]; } while(0)
    BAD(p->ip.sin_addr.s_addr++);
    BAD(p->h.rtm_index++);
    BAD(p->dl.sdl_index++);
    BAD(p->dl.sdl_nlen=255);
    BAD(p->dl.sdl_data[1]++);
    BAD(p->h.rtm_flags|=RTF_GATEWAY);
    BAD(p->h.rtm_flags|=RTF_STATIC);
    BAD(p->h.rtm_msglen=0);
    assert(!lan_mac_ok((unsigned char[6]){2}));
    assert(!lan_mac_ok((unsigned char[6]){0}));
    assert(!lan_physical("en0",net.mac));
    // Fresh signed broadcasts are candidate hints only. Replays, stale
    // packets and changing identities must not start ordinary GNB probes.
    lan_ios_hint hint={0};
    const uint32_t ip=0xc0a80102;
    const unsigned char other[]={2,6,7,8,9,10};
    assert(!lan_ios_observe(&hint,ip,9016,mac,1,9000000));
    assert(!lan_ios_observe(&hint,ip,9016,mac,9000000,1));
    assert(!lan_ios_observe(&hint,ip,9016,mac,10000000,10000000));
    assert(!lan_ios_observe(&hint,ip,9016,mac,10000000,11000000));
    assert(!lan_ios_observe(&hint,ip,9016,other,16000000,16000000));
    assert(!lan_ios_observe(&hint,ip+1,9016,other,22000000,22000000));
    assert(!lan_ios_observe(&hint,ip+1,9017,other,28000000,28000000));
    assert(lan_ios_observe(&hint,ip+1,9017,other,34000000,34000000));
    assert(!lan_ios_observe(&hint,ip+1,9017,other,40000000,40000000));
    assert(!lan_ios_observe(&hint,ip+1,9017,other,56000000,56000000));
    puts("iOS LAN evidence and candidate checks passed");
}
