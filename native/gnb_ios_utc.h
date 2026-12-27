#ifndef MYNET_IOS_UTC_H
#define MYNET_IOS_UTC_H
// The host serializes start, poll and stop. After core_start only the GNB
// primary worker polls policy. No worker starts before the initial ACK.
#include <errno.h>
#include <stdint.h>
#include <time.h>
#include <unistd.h>
#include "gnb_extensions.h"

extern int MynetUTCPrepareV2(char *, char *, int, int, char *, int, unsigned long long *, int *);
extern int MynetUTCTickV2(unsigned long long, int, int *);
extern void MynetUTCStopV2(unsigned long long);
static unsigned long long ios_utc_generation;

#ifdef MYNET_EMBED_UTCD
#include "mynet/utcd_embedded.h"
// The extension's own sockets are outside its packetFlow. Only the .appex
// process may obtain a managed generation from the Go bridge.
static int ios_provider_socket(int fd) { return fd >= 0; }
#endif

static void ios_utc_stop(void) {
    if (!ios_utc_generation) return;
#ifdef MYNET_EMBED_UTCD
    mn_utcd_stop();
#endif
    MynetUTCStopV2(ios_utc_generation);
    ios_utc_generation = 0;
}

static int ios_utc_healthy(void) {
    if (!ios_utc_generation) return 1;
#ifdef MYNET_EMBED_UTCD
    int stage = 0;
    int running = mn_utcd_running();
    int result = MynetUTCTickV2(ios_utc_generation, running, &stage);
    return running && (result == 0 || result == 1);
#else
    return 0;
#endif
}

static int ios_utc_start(gnb_core_t *core) {
    gnb_utc_startup_t startup = {0};
    if (ios_utc_generation || gnb_extensions_utc_startup(core, 0, &startup) ||
        !startup.directory || !startup.boot_id) return EACCES;
    int capable = 0, history = -1;
#ifdef MYNET_EMBED_UTCD
    capable = 1;
#endif
    char path[4096] = {0};
    int launch = MynetUTCPrepareV2((char *)startup.directory, (char *)startup.boot_id,
        startup.managed, capable, path, sizeof(path), &ios_utc_generation, &history);
    if (!launch && !history && !startup.managed && !ios_utc_generation && !path[0]) return 0;
    int error = EACCES;
#ifdef MYNET_EMBED_UTCD
    if (launch == 1 && ios_utc_generation && path[0] &&
        !gnb_extensions_utc_startup(core, 1, &startup) &&
        !mn_utcd_start(path, ios_provider_socket)) {
        struct timespec now;
        if (clock_gettime(CLOCK_MONOTONIC, &now)) goto fail;
        time_t deadline = now.tv_sec + 20;
        while (mn_utcd_running()) {
            if (clock_gettime(CLOCK_MONOTONIC, &now)) break;
            if (now.tv_sec >= deadline) { error = ETIMEDOUT; break; }
            gnb_extensions_tick(core);
            if (gnb_extensions_utc_startup(core, 0, &startup)) break;
            int stage = 0;
            int state = MynetUTCTickV2(ios_utc_generation, mn_utcd_running(), &stage);
            if (state != 0 && state != 1) break;
            if (state == 1 && startup.applied && mn_utcd_running()) return 0;
            usleep(200000);
        }
    }
fail:
#endif
    ios_utc_stop();
    return error;
}
#endif
