/*
 * C bridge for shared OpenGNB running inside iOS NEPacketTunnelProvider.
 *
 * Key design choices for iOS:
 *  - Hardcodes Jetsam-safe flags (index-service-worker=off, pf-worker=0,
 *    memory=tiny, worker queues=255, zip-level=-1) to stay well under 50 MB.
 *  - Installs SIGALRM handler without SA_RESTART and ignores SIGPIPE.
 *  - Restarts the core for Wi-Fi / cellular transitions, keeping the TUN socketpair.
 */

#include <errno.h>
#include <getopt.h>
#include <limits.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <netinet/in.h>
#include <unistd.h>

#include "gnb.h"
#include "gnb_core.h"
#include "gnb_node.h"
#include "gnb_ios_packets.h"
#include "gnb_ios_link.h"
extern const gnb_ios_packet_ops mynet_ios_dns_ops;
#include "gnb_conf_file.h"
#include "gnb_log.h"
#include "gnb_address.h"
#include "gnb_udp.h"
#include "gnb_proxy.h"
#include "gnb_utc.h"
#include "gnb_probe_hooks.h"
#include "gnb_ios_bridge.h"
#include "gnb_ios_discovery.h"
#include "ed25519/ed25519.h"

extern gnb_conf_t *gnb_argv(int argc, char *argv[]);
extern void gnb_ios_set_tun_fd(int tun_fd);
extern void gnb_ios_set_smart_dns(int enabled, const char *overseas_dns_ip);
extern void gnb_ios_tune_udp_socket(int fd);

/* Exported by the embedded Go agent archive (libmynet_agent.a). */
extern int MynetDnsShouldProxy(char *qname);
extern int MynetDnsQueryDomestic(unsigned char *req, int reqLen, unsigned char *respBuf, int respCap);

int mynet_dns_should_proxy(const char *qname) {
    if (NULL == qname) {
        return 0;
    }
    return MynetDnsShouldProxy((char *)qname);
}

int mynet_dns_query_domestic(const unsigned char *req, int req_len, unsigned char *resp, int resp_cap) {
    return MynetDnsQueryDomestic((unsigned char *)req, req_len, resp, resp_cap);
}



/* Required by upstream gnb_core.c (originally defined in src/cli/gnb.c) */
void log_out_description(gnb_log_ctx_t *log) {
    GNB_LOG1(log, GNB_LOG_ID_CORE, "%s\n", GNB_VERSION_STRING);
    GNB_LOG1(log, GNB_LOG_ID_CORE, "%s\n", GNB_COPYRIGHT_STRING);
    GNB_LOG1(log, GNB_LOG_ID_CORE, "Site: %s\n", GNB_URL_STRING);
    GNB_LOG1(log, GNB_LOG_ID_CORE, "%s\n", GNB_BUILD_STRING);
}

void show_description(void) {
    fprintf(stderr, "%s\n", GNB_VERSION_STRING);
}

void setup_log_ctx(gnb_conf_t *conf, gnb_log_ctx_t *log) {
    log->output_type = GNB_LOG_OUTPUT_NONE;
    if ('\0' != conf->log_path[0]) {
        snprintf(log->log_file_path, PATH_MAX, "%s", conf->log_path);
        snprintf(log->log_file_name_std,   PATH_MAX + NAME_MAX, "%s/std.log",   conf->log_path);
        snprintf(log->log_file_name_debug, PATH_MAX + NAME_MAX, "%s/debug.log", conf->log_path);
        snprintf(log->log_file_name_error, PATH_MAX + NAME_MAX, "%s/error.log", conf->log_path);
        log->output_type |= GNB_LOG_OUTPUT_FILE;
    }

    if (GNB_LOG_LEVEL_UNSET == conf->console_log_level) {
        conf->console_log_level = GNB_LOG_LEVEL1;
    }
    if (GNB_LOG_LEVEL_UNSET == conf->file_log_level) {
        conf->file_log_level = GNB_LOG_LEVEL2;
    }
    if (GNB_LOG_LEVEL_UNSET == conf->udp_log_level) {
        conf->udp_log_level = GNB_LOG_LEVEL0;
    }

    const struct {
        int id;
        const char *name;
        uint8_t level;
    } table[] = {
        { GNB_LOG_ID_CORE,                  "CORE",          conf->core_log_level },
        { GNB_LOG_ID_PF,                    "PF",            conf->pf_log_level },
        { GNB_LOG_ID_MAIN_WORKER,           "MAIN",          conf->main_log_level },
        { GNB_LOG_ID_NODE_WORKER,           "NODE",          conf->node_log_level },
        { GNB_LOG_ID_INDEX_WORKER,          "INDEX",         conf->index_log_level },
        { GNB_LOG_ID_INDEX_SERVICE_WORKER,  "INDEX_SERVICE", conf->index_service_log_level },
        { GNB_LOG_ID_DETECT_WORKER,         "FULL_DETECT",   conf->detect_log_level },
    };

    for (size_t i = 0; i < sizeof(table) / sizeof(table[0]); i++) {
        int id = table[i].id;
        uint8_t lv = (GNB_LOG_LEVEL_UNSET != table[i].level) ? table[i].level : GNB_LOG_LEVEL1;
        snprintf(log->config_table[id].log_name, 20, "%s", table[i].name);
        log->config_table[id].console_level = lv;
        log->config_table[id].file_level    = (conf->file_log_level >= lv) ? lv : conf->file_log_level;
        log->config_table[id].udp_level     = GNB_LOG_LEVEL0;
    }

    log->log_udp_type = conf->log_udp_type;
    log->log_payload_type = GNB_PAYLOAD_TYPE_UDPLOG;
}

static pthread_mutex_t g_state_lock = PTHREAD_MUTEX_INITIALIZER;
static gnb_core_t *g_gnb_core = NULL;
static pthread_t g_loop_thread;
static volatile int g_running = 0;
static char g_last_conf_dir[PATH_MAX];
static char g_last_run_dir[PATH_MAX];
// Written before starting any worker and immutable until all have joined.
typedef struct {
    uint64_t ids[GNB_PROXY_MAX_EXITS];
    size_t count;
} ios_exit_list;
static ios_exit_list g_exits;
static int  g_last_tun_fd = -1;

static void signal_alrm_handler(int signum) {
    (void)signum;
}

static void install_signals(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = signal_alrm_handler;
    sigemptyset(&sa.sa_mask);
    /* No SA_RESTART so SIGALRM cleanly wakes select() in workers */
    sa.sa_flags = 0;
    sigaction(SIGALRM, &sa, NULL);
    signal(SIGPIPE, SIG_IGN);
}

// Protected by the same path lock as the measurement scheduler. Never
// carry an address or a signed request across a socket restart.
static ios_exit_probe exit_probes[GNB_PROXY_MAX_EXITS];
static int accepting_probes;
enum { EXIT_STARTUP_SECONDS = 30 };

// Retain the native ordinary query only for the active default exits.
// A bearer change can lose the first PUSH and otherwise cost 39 seconds.
static void remember_exit_query(gnb_core_t *core, const gnb_address_t *addresses,
                                size_t count, const gnb_payload16_t *payload) {
    if (!core->utc_policy || !core->local_node || !count || !core->conf->direct_forwarding ||
        core->conf->lite_mode || (core->local_node->type & GNB_NODE_TYPE_SLIENCE)) return;
    uint64_t id = ios_query_target(payload, core->local_node->uuid64);
    if (!id) return;
    for (size_t j = 0; j < g_exits.count; ++j) {
        if (g_exits.ids[j] != id) continue;
        gnb_path_lock(core->utc_policy);
        ios_exit_probe *slot = &exit_probes[j];
        if (accepting_probes && !slot->pending && !slot->attempts) {
            memcpy(slot->query, payload, sizeof(slot->query));
            slot->index_count = count > 2 ? 2 : count;
            memcpy(slot->indexes, addresses, slot->index_count * sizeof(*addresses));
        }
        gnb_path_unlock(core->utc_policy);
        break;
    }
}

void gnb_ios_index_list_send(gnb_core_t *core, gnb_address_list_t *list,
                             gnb_payload16_t *payload, uint32_t interval_usec) {
    if (core->ctl_block->core_zone->gnb_core_flag != GNB_CORE_FLAG_START) return;
    gnb_send_address_list_through_all_sockets(core, list, payload, interval_usec);
    remember_exit_query(core, list->array, list->num, payload);
}

// Index workers check their stop flag only between batches. Skip pending
// paced sends once the extension requests stop, including a socket rebind.
// The core remains alive until every worker has actually exited.
void gnb_ios_index_send(gnb_core_t *core, gnb_address_t *address,
                        gnb_payload16_t *payload, uint32_t interval_usec) {
    if (core->ctl_block->core_zone->gnb_core_flag != GNB_CORE_FLAG_START) {
        return;
    }
    gnb_send_to_address_through_all_sockets(core, address, payload, interval_usec);
    if (payload->type == GNB_PAYLOAD_TYPE_INDEX)
        remember_exit_query(core, address, 1, payload);
}

static void remember_exit_probe(gnb_core_t *core, uint64_t peer, const gnb_address_t *address,
                                const gnb_payload16_t *payload) {
    if (!core->utc_policy || !core->local_node || !peer || address->type != AF_INET ||
        !address->port || !core->conf->direct_forwarding || core->conf->lite_mode ||
        (core->local_node->type & GNB_NODE_TYPE_SLIENCE) ||
        !ios_ordinary_request(payload, core->local_node->uuid64, peer)) return;
    for (size_t j = 0; j < g_exits.count; ++j) {
        if (g_exits.ids[j] != peer) continue;
        gnb_path_lock(core->utc_policy);
        ios_exit_probe *slot = &exit_probes[j];
        if (accepting_probes && slot->attempts < 2) {
            memcpy(slot->bytes, payload, sizeof(slot->bytes));
            slot->address = *address;
            slot->index_count = 0;
            slot->pending = 1;
        }
        gnb_path_unlock(core->utc_policy);
        break;
    }
}

// Preserve the peer ID so managed discovery still enforces its per-peer budget.
void gnb_ios_detect_send(gnb_core_t *core, uint64_t peer, gnb_address_t *address,
                         gnb_payload16_t *payload, uint32_t interval_usec) {
    if (core->ctl_block->core_zone->gnb_core_flag == GNB_CORE_FLAG_START) {
        // Managed sends already consume the shared 20/s budget per socket.
        // Sleeping here also stalls ordinary replies and signed PUSH processing
        // on the same index worker until the grant has expired.
        const uint32_t delay = (core->probe && peer) ? 0 : interval_usec;
        gnb_send_detect_probe(core, peer, address, payload, delay);
        remember_exit_probe(core, peer, address, payload);
    }
}

// Index PUSH bursts share two packets of credit. Retry after refill on
// the existing keepalive loop. First use the original request, then the
// signed 1.6.9.2 layout already supported by the native receive path.
static void retry_exit_probe(gnb_core_t *core, size_t j, unsigned tick) {
    uint64_t id = g_exits.ids[j];
    if (!core->utc_policy || !core->local_node || !gnb_proxy_is_client()) return;
    gnb_path_lock(core->utc_policy);
    ios_exit_probe *slot = &exit_probes[j];
    int query = slot->index_count && (tick == 3 || tick == 7);
    if ((!slot->pending && !query) || !g_running ||
        core->ctl_block->core_zone->gnb_core_flag != GNB_CORE_FLAG_START) goto done;
    gnb_node_t *peer = GNB_HASH32_UINT64_GET_PTR(core->uuid_node_map, id);
    if (!peer || ((peer->type | core->local_node->type) & GNB_NODE_TYPE_SLIENCE) ||
        (peer->node_relay_mode & GNB_NODE_RELAY_FORCE) || id == core->local_node->uuid64 ||
        gnb_ios_measured_family(peer, core->now_time_sec) || gnb_ios_relay_active(peer, core->now_time_sec) ||
        gnb_utc_action(core, id) != GNB_UTC_NATIVE || !gnb_ext_probe_discovery(core, id) ||
        gnb_ext_probe_ticket(core, core->local_node->uuid64, id)) {
        slot->pending = 0;
        goto done;
    }
    if (query) {
        // A single socket per index. Do not fan out across all UDP sockets.
        for (size_t i = 0; i < slot->index_count; ++i) {
            if (!gnb_ext_probe_consume_budget(core, id)) break;
            gnb_send_to_address(core, &slot->indexes[i], (gnb_payload16_t *)slot->query);
        }
        goto done;
    }
    if (!ios_probe_fresh(slot, core->now_time_sec)) {
        slot->pending = 0;
        goto done;
    }
    unsigned char bytes[GNB_PAYLOAD16_HEAD_SIZE + GNB_DETECT_169_SIZE] = {0};
    gnb_payload16_t *request = (gnb_payload16_t *)slot->bytes;
    if (++slot->attempts == 2) {
        slot->pending = 0;
        memcpy(bytes, request, GNB_PAYLOAD16_HEAD_SIZE + sizeof(struct detect_addr_frame_data));
        request = (gnb_payload16_t *)bytes;
        gnb_payload16_set_data_len(request, GNB_DETECT_169_SIZE);
        size_t len = gnb_detect_signed_size(GNB_DETECT_169_SIZE);
        ed25519_sign(request->data + len, request->data, len,
                     core->ed25519_public_key, core->ed25519_private_key);
    }
    // This performs the native budget and UTC checks for every socket.
    gnb_send_detect_probe(core, id, &slot->address, request, 0);
done:
    gnb_path_unlock(core->utc_policy);
}

// Ask the native worker to measure an already discovered exit. Only move
// the heartbeat deadline. The signed challenge, path and RTT belong to GNB.
static int request_exit_measurement(gnb_core_t *core, uint64_t id, uint64_t now) {
    if (!core->utc_policy || !core->local_node || !core->node_worker ||
        core->conf->lite_mode || !core->conf->direct_forwarding ||
        id == core->local_node->uuid64 || !gnb_proxy_is_client()) return 0;

    int requested = 0;
    gnb_path_lock(core->utc_policy);
    gnb_node_t *peer = GNB_HASH32_UINT64_GET_PTR(core->uuid_node_map, id);
    if (peer && !(core->local_node->type & GNB_NODE_TYPE_SLIENCE) &&
        gnb_ios_exit_due(peer, now) &&
        gnb_utc_action(core, id) == GNB_UTC_NATIVE && gnb_ext_probe_discovery(core, id)) {
        peer->ping_ts_sec = 0;
        core->utc_policy->sync_requested = 1;
        requested = 1;
    }
    gnb_path_unlock(core->utc_policy);
    return requested;
}

static void *ios_primary_loop(void *arg) {
    gnb_core_t *core = (gnb_core_t *)arg;
    unsigned attempts[GNB_PROXY_MAX_EXITS] = {0};
    unsigned next[GNB_PROXY_MAX_EXITS] = {0};
    for (unsigned tick = 0; g_running && NULL != core &&
           NULL != core->ctl_block &&
           GNB_CORE_FLAG_START == core->ctl_block->core_zone->gnb_core_flag; ++tick) {
        if (0 == gettimeofday(&core->now_timeval, NULL)) {
            core->now_time_sec  = (uint64_t)core->now_timeval.tv_sec;
            core->now_time_usec = (uint64_t)core->now_timeval.tv_sec * 1000000ULL +
                                  (uint64_t)core->now_timeval.tv_usec;
            core->ctl_block->status_zone->keep_alive_ts_sec = core->now_time_sec;
        }
        // Reuse the one-second keepalive loop. No recurring probes after startup.
        if (tick > 0 && tick < EXIT_STARTUP_SECONDS) {
            for (size_t j = 0; j < g_exits.count; ++j) {
                if (tick >= next[j] && attempts[j] < 2 &&
                    request_exit_measurement(core, g_exits.ids[j], core->now_time_sec)) {
                    ++attempts[j];
                    next[j] = tick + 6;
                }
            }
        }
        if (tick == EXIT_STARTUP_SECONDS && core->utc_policy) {
            gnb_path_lock(core->utc_policy);
            accepting_probes = 0;
            memset(exit_probes, 0, sizeof(exit_probes));
            gnb_path_unlock(core->utc_policy);
        }
        gnb_log_file_open_rotate(core->log, 0);
        for (unsigned i = 0; i < 10 && g_running; i++) {
            if (tick > 0 && tick < EXIT_STARTUP_SECONDS && i < g_exits.count) retry_exit_probe(core, i, tick);
            usleep(100000);
        }
    }
    return NULL;
}

int gnb_ios_start(const char *conf_dir, const char *run_dir, int tun_fd, const uint64_t *exit_ids, size_t exit_count) {
    if (NULL == conf_dir || NULL == run_dir || tun_fd < 0 ||
        exit_count > GNB_PROXY_MAX_EXITS || (exit_count && !exit_ids)) {
        return -1;
    }

    pthread_mutex_lock(&g_state_lock);
    if (g_running || NULL != g_gnb_core) {
        pthread_mutex_unlock(&g_state_lock);
        return -2;
    }

    char map_file[PATH_MAX];
    char pid_file[PATH_MAX];
    char log_dir[PATH_MAX];
    char cache_file[PATH_MAX];
    snprintf(map_file,   sizeof(map_file),   "%s/gnb.map",        run_dir);
    snprintf(pid_file,   sizeof(pid_file),   "%s/gnb.pid",        run_dir);
    snprintf(log_dir,    sizeof(log_dir),    "%s/logs",           run_dir);
    snprintf(cache_file, sizeof(cache_file), "%s/node_cache.dump", run_dir);

    mkdir(run_dir, 0700);
    mkdir(log_dir, 0700);

    install_signals();
    gnb_ios_install_packet_ops(&mynet_ios_dns_ops);
    gnb_ios_set_tun_fd(tun_fd);

    /* Reset Darwin BSD getopt_long global state across repeated start/stop */
    optind = 1;
    opterr = 0;
#if defined(__APPLE__)
    optreset = 1;
#endif

    char *argv_buf[] = {
        "gnb",
        "-c", (char *)conf_dir,
        "-b", map_file,
        "--pid-file", pid_file,
        "--log-file-path", log_dir,
        "--node-cache-file", cache_file,
        "--memory=tiny",
        "--index-service-worker=off",
        "--pf-worker=0",
        "--node-worker-queue=255",
        "--index-worker-queue=255",
        "--zip-level=-1",
        "--file-log-level=2",
        NULL
    };
    int argc_cnt = (int)(sizeof(argv_buf) / sizeof(argv_buf[0])) - 1;

    gnb_conf_t *conf = gnb_argv(argc_cnt, argv_buf);
    if (NULL == conf) {
        gnb_ios_set_tun_fd(-1);
        pthread_mutex_unlock(&g_state_lock);
        return -3;
    }

    /* Hard-enforce iOS Jetsam & sandbox invariants even if node.conf overrides */
    conf->daemon = 0;
    conf->restore = GNB_CORE_NEW;
    if (0 == conf->lite_mode) {
        local_node_file_config(conf);
    }
    conf->daemon = 0;
    conf->activate_index_service_worker = 0;
    conf->pf_worker_num = 0;
    // Level zero also removes the inbound decompressor. Peers using zip auto
    // can compress DNS replies even when small control packets stay plain.
    if (conf->zip_level == 0) conf->zip_level = -1;
    if (conf->node_woker_queue_length > 0xFF) {
        conf->node_woker_queue_length = 0xFF;
    }
    if (conf->index_woker_queue_length > 0xFF) {
        conf->index_woker_queue_length = 0xFF;
    }

    // Limit full address detection to 20 probes per second on mobile.
    if (conf->address_detect_interval_usec < 50000) {
        conf->address_detect_interval_usec = 50000;
    }
    gnb_core_t *core = gnb_core_create(conf);
    free(conf);

    if (NULL == core) {
        gnb_ios_set_tun_fd(-1);
        pthread_mutex_unlock(&g_state_lock);
        return -4;
    }

    gettimeofday(&core->now_timeval, NULL);
    core->now_time_sec  = (uint64_t)core->now_timeval.tv_sec;
    core->now_time_usec = (uint64_t)core->now_timeval.tv_sec * 1000000ULL +
                          (uint64_t)core->now_timeval.tv_usec;
    core->ctl_block->core_zone->gnb_core_flag = GNB_CORE_FLAG_START;

    memset(exit_probes, 0, sizeof(exit_probes));
    accepting_probes = exit_count > 0;
    g_exits.count = exit_count;
    if (exit_count) memcpy(g_exits.ids, exit_ids, exit_count * sizeof(*exit_ids));
    gnb_core_start(core);

    g_gnb_core = core;
    g_running = 1;
    snprintf(g_last_conf_dir, sizeof(g_last_conf_dir), "%s", conf_dir);
    snprintf(g_last_run_dir, sizeof(g_last_run_dir), "%s", run_dir);
    g_last_tun_fd = tun_fd;

    if (0 != pthread_create(&g_loop_thread, NULL, ios_primary_loop, core)) {
        g_running = 0;
        gnb_core_stop(core);
        gnb_core_release(core);
        g_gnb_core = NULL;
        g_last_tun_fd = -1;
        gnb_ios_set_tun_fd(-1);
        pthread_mutex_unlock(&g_state_lock);
        return -5;
    }

    pthread_mutex_unlock(&g_state_lock);
    return 0;
}

void gnb_ios_stop(void) {
    pthread_mutex_lock(&g_state_lock);
    if (!g_running && NULL == g_gnb_core) {
        pthread_mutex_unlock(&g_state_lock);
        return;
    }
    g_running = 0;
    if (NULL != g_gnb_core &&
        NULL != g_gnb_core->ctl_block &&
        NULL != g_gnb_core->ctl_block->core_zone) {
        g_gnb_core->ctl_block->core_zone->gnb_core_flag = GNB_CORE_FLAG_STOP;
    }
    gnb_core_t *core = g_gnb_core;
    pthread_mutex_unlock(&g_state_lock);

    pthread_join(g_loop_thread, NULL);

    pthread_mutex_lock(&g_state_lock);
    if (NULL != core) {
        gnb_core_stop(core);
        gnb_core_release(core);
    }
    g_gnb_core = NULL;
    g_last_tun_fd = -1;
    gnb_ios_set_tun_fd(-1);
    pthread_mutex_unlock(&g_state_lock);
}

int gnb_ios_is_running(void) {
    return (g_running && NULL != g_gnb_core) ? 1 : 0;
}

/*
 * On Darwin, calling dup2() on a socket watched by another thread's select()
 * wakes select() with EBADF, which causes gnb_primary_worker's loop to exit
 * permanently. Instead, perform a clean in-process gnb_core restart while
 * keeping NEPacketTunnelFlow and PacketFlowBridge's socketpair open: fresh
 * UDP sockets bind on the new interface and index/node workers immediately
 * POST_ADDR and PING peers.
 */
int gnb_ios_rebind_sockets(void) {
    char conf_dir[PATH_MAX];
    char run_dir[PATH_MAX];
    int tun_fd = -1;

    pthread_mutex_lock(&g_state_lock);
    if (!g_running || NULL == g_gnb_core || g_last_tun_fd < 0 || g_last_conf_dir[0] == '\0') {
        pthread_mutex_unlock(&g_state_lock);
        return -1;
    }
    snprintf(conf_dir, sizeof(conf_dir), "%s", g_last_conf_dir);
    snprintf(run_dir, sizeof(run_dir), "%s", g_last_run_dir);
    ios_exit_list exits = g_exits;
    tun_fd = g_last_tun_fd;
    pthread_mutex_unlock(&g_state_lock);

    gnb_ios_stop();
    int rc = gnb_ios_start(conf_dir, run_dir, tun_fd, exits.ids, exits.count);
    return (rc == 0) ? 1 : rc;
}

int gnb_ios_get_status_json(char *buf, size_t buf_size) {
    if (NULL == buf || buf_size < 32) {
        return -1;
    }

    pthread_mutex_lock(&g_state_lock);
    int n = 0;
    if (!g_running || NULL == g_gnb_core || NULL == g_gnb_core->ctl_block || NULL == g_gnb_core->local_node) {
        n = snprintf(buf, buf_size, "{\"running\":false}");
    } else {
        gnb_ctl_block_t *ctl = g_gnb_core->ctl_block;
        uint64_t node_num = ctl->node_zone ? ctl->node_zone->node_num : 0;
        uint64_t online = 0;
        uint64_t in_bytes = 0;
        uint64_t out_bytes = 0;

        for (uint64_t i = 0; i < node_num; i++) {
            gnb_node_t *node = &ctl->node_zone->node[i];
            if (node->uuid64 == g_gnb_core->local_node->uuid64) {
                continue;
            }
            if (gnb_ios_measured_family(node, g_gnb_core->now_time_sec) ||
                gnb_ios_relay_active(node, g_gnb_core->now_time_sec)) {
                online++;
            }
            in_bytes  += node->out_bytes;
            out_bytes += node->in_bytes;
        }

        char ip4[GNB_IP6_PORT_STRING_SIZE];
        gnb_in4_addr_str(&g_gnb_core->local_node->tun_addr4, ip4, 0);

        n = snprintf(
            buf,
            buf_size,
            "{\"running\":true,\"uuid\":%llu,\"ip4\":\"%s\",\"peersOnline\":%llu,\"peersTotal\":%llu,\"rxBytes\":%llu,\"txBytes\":%llu,\"proxyEnabled\":%s,\"proxyClient\":%s}",
            (unsigned long long)g_gnb_core->local_node->uuid64,
            ip4,
            (unsigned long long)online,
            (unsigned long long)(node_num > 0 ? node_num - 1 : 0),
            (unsigned long long)in_bytes,
            (unsigned long long)out_bytes,
            gnb_proxy_enabled() ? "true" : "false",
            gnb_proxy_is_client() ? "true" : "false"
        );
    }
    pthread_mutex_unlock(&g_state_lock);
    return n;
}


static int ios_is_public_ipv4(uint32_t addr_nbo) {
    uint32_t h = ntohl(addr_nbo);
    uint8_t a = (uint8_t)(h >> 24);
    uint8_t b = (uint8_t)((h >> 16) & 0xFF);
    if (a == 0 || a == 10 || a == 127) return 0;
    if (a == 100 && (b >= 64 && b <= 127)) return 0;
    if (a == 169 && b == 254) return 0;
    if (a == 172 && (b >= 16 && b <= 31)) return 0;
    if (a == 192 && b == 168) return 0;
    if (a >= 224) return 0;
    return 1;
}

int gnb_ios_get_peers_json(char *buf, size_t buf_size) {
    if (NULL == buf || buf_size < 4) {
        return -1;
    }
    size_t off = 0;
    if (pthread_mutex_trylock(&g_state_lock) != 0) {
        snprintf(buf, buf_size, "[]");
        return 2;
    }
    if (!g_running || NULL == g_gnb_core || NULL == g_gnb_core->ctl_block ||
        NULL == g_gnb_core->ctl_block->node_zone || NULL == g_gnb_core->local_node) {
        pthread_mutex_unlock(&g_state_lock);
        snprintf(buf, buf_size, "[]");
        return 2;
    }

    gnb_ctl_block_t *ctl = g_gnb_core->ctl_block;
    uint64_t node_num = ctl->node_zone->node_num;
    uint64_t local_uuid = g_gnb_core->local_node->uuid64;

    off += (size_t)snprintf(buf + off, buf_size - off, "[");
    int first = 1;
    for (uint64_t i = 0; i < node_num && off + 400 < buf_size; i++) {
        gnb_node_t *n = &ctl->node_zone->node[i];
        if (n->uuid64 == local_uuid) {
            continue;
        }
        char ip4[GNB_IP6_PORT_STRING_SIZE];
        gnb_in4_addr_str(&n->tun_addr4, ip4, 0);
        char wan_ip4[GNB_IP6_PORT_STRING_SIZE];
        wan_ip4[0] = '\0';
        if (n->udp_sockaddr4.sin_addr.s_addr != 0 && ios_is_public_ipv4(n->udp_sockaddr4.sin_addr.s_addr)) {
            gnb_in4_addr_str(&n->udp_sockaddr4.sin_addr, wan_ip4, 0);
        } else if (n->detect_addr4.s_addr != 0 && ios_is_public_ipv4(n->detect_addr4.s_addr)) {
            gnb_in4_addr_str(&n->detect_addr4, wan_ip4, 0);
        } else {
            const gnb_address_list_t *lists[3] = {
                (const gnb_address_list_t *)n->dynamic_address_block,
                (const gnb_address_list_t *)n->static_address_block,
                (const gnb_address_list_t *)n->resolv_address_block
            };
            for (int li = 0; li < 3 && wan_ip4[0] == '\0'; li++) {
                const gnb_address_list_t *al = lists[li];
                if (al != NULL && al->num > 0) {
                    for (size_t ai = 0; ai < al->num; ai++) {
                        if (al->array[ai].type == AF_INET) {
                            struct in_addr a4;
                            memcpy(&a4, al->array[ai].m_address4, sizeof(a4));
                            if (a4.s_addr != 0 && ios_is_public_ipv4(a4.s_addr)) {
                                gnb_in4_addr_str(&a4, wan_ip4, 0);
                                break;
                            }
                        }
                    }
                }
            }
        }
        // Match proxy_node_available for native iOS. Eligibility does not
        // imply a measured RTT or that every flow uses this exit.
        int ready = n->tun_addr4.s_addr &&
            (n->udp_addr_status & (GNB_NODE_STATUS_IPV4_PONG | GNB_NODE_STATUS_IPV6_PONG)) &&
            (!n->addr4_update_ts_sec ||
             g_gnb_core->now_time_sec - n->addr4_update_ts_sec <= GNB_PROXY_PONG_TTL_SEC);
        int relay = gnb_ios_relay_active(n, g_gnb_core->now_time_sec);
        int direct = relay ? 0 : gnb_ios_measured_family(n, g_gnb_core->now_time_sec);
        int64_t latency = direct == 6 ? n->addr6_ping_latency_usec : n->addr4_ping_latency_usec;
        long long latency_ms = direct ? (long long)(latency / 1000) : 0;
        off += (size_t)snprintf(buf + off, buf_size - off,
                 "%s{\"id\":\"%llu\",\"ip\":\"%s\",\"wan_ip\":\"%s\",\"connection_status\":\"%s\",\"direct\":%s,\"latency_ms\":%lld,"
                 "\"proxy_ready\":%s,\"rx\":%llu,\"tx\":%llu,\"last_seen\":%llu}",
                 first ? "" : ",",
                 (unsigned long long)n->uuid64,
                 ip4,
                 wan_ip4,
                 relay ? "relay" : direct ? "direct" : "disconnected",
                 direct ? "true" : "false",
                 latency_ms,
                 ready ? "true" : "false",
                 (unsigned long long)n->out_bytes,
                 (unsigned long long)n->in_bytes,
                 (unsigned long long)(direct == 6 ? n->addr6_update_ts_sec : n->addr4_update_ts_sec));
        first = 0;
    }
    size_t tail = (size_t)snprintf(buf + off, buf_size - off, "]");
    off += tail;
    pthread_mutex_unlock(&g_state_lock);
    return (int)off;
}
