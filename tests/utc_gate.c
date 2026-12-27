// No sockets, filesystem, device state or real credentials.
#include <assert.h>
#include <string.h>
#include <stdio.h>
typedef struct _gnb_core_t { int managed; } gnb_core_t;
#include "gnb_ios_utc.h"

static int launch, history, ready, polls, applied, live, stops, export_requested;
int gnb_extensions_utc_startup(gnb_core_t *core, int required, gnb_utc_startup_t *out) {
    out->directory = "/fixture";
    out->boot_id = "boot";
    out->managed = core->managed;
    out->applied = applied;
    if (required) export_requested++;
    return 0;
}
int MynetUTCPrepareV2(char *dir, char *boot, int managed, int capable, char *path,
                     int size, unsigned long long *gen, int *past) {
    assert(!strcmp(dir, "/fixture") && !strcmp(boot, "boot"));
    *past = history;
    if (launch == 1) {
        if (!capable) return -1;
        assert(managed && size > 8);
        strcpy(path, "config");
        *gen = 42;
    }
    return launch;
}
void MynetUTCStopV2(unsigned long long gen) { assert(gen == 42); stops++; }
#ifdef MYNET_EMBED_UTCD
void gnb_extensions_tick(gnb_core_t *core) { assert(core->managed); polls++; }
int mn_utcd_start(const char *path, mn_utcd_protect_fn protect) {
    assert(!strcmp(path, "config") && protect(4) && export_requested);
    live = 1;
    return 0;
}
void mn_utcd_stop(void) { live = 0; }
int mn_utcd_running(void) { return live; }
int MynetUTCTickV2(unsigned long long gen, int running, int *stage) {
    assert(gen == 42 && stage);
    if (polls > 2) return -1;
    return running ? ready : -1;
}
#endif
int main(void) {
    gnb_core_t core = {0};
    assert(!ios_utc_start(&core) && ios_utc_healthy());
    history = 1;
    assert(ios_utc_start(&core) == EACCES);
    core.managed = 1;
    history = 0;
    assert(ios_utc_start(&core) == EACCES);
    launch = 2;
    assert(ios_utc_start(&core) == EACCES);
    launch = 1;
#ifdef MYNET_EMBED_UTCD
    ready = 1;
    assert(ios_utc_start(&core) == EACCES && stops == 1 && !live);
    polls = 0;
    applied = 1;
    assert(!ios_utc_start(&core) && live && ios_utc_healthy());
    assert(ios_utc_start(&core) == EACCES);
    ready = -1;
    assert(!ios_utc_healthy());
    ios_utc_stop();
    ios_utc_stop();
    assert(stops == 2 && !live);
#else
    assert(ios_utc_start(&core) == EACCES && !stops);
#endif
    puts("PASS iOS UTC startup, managed refusal and lifecycle");
}
