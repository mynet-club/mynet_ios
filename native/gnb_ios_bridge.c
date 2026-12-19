/*
 * C bridge for OpenGNB 1.6.9 running inside iOS NEPacketTunnelProvider.
 *
 * Key design choices for iOS:
 *  - Hardcodes Jetsam-safe flags (index-service-worker=off, pf-worker=0,
 *    memory=tiny, worker queues=255, zip-level=-1) to stay well under 50 MB.
 *  - Installs SIGALRM handler without SA_RESTART and ignores SIGPIPE.
 *  - Implements dup2()-based UDP socket rebinding on Wi-Fi <-> 5G transitions
 *    so gnb_primary_worker's select() fd_set stays valid with zero restart.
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
#include "gnb_conf_file.h"
#include "gnb_log.h"
#include "gnb_address.h"
#include "gnb_udp.h"
#include "gnb_proxy.h"
#include "gnb_ios_bridge.h"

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

static void *ios_primary_loop(void *arg) {
    gnb_core_t *core = (gnb_core_t *)arg;
    while (g_running && NULL != core &&
           NULL != core->ctl_block &&
           GNB_CORE_FLAG_START == core->ctl_block->core_zone->gnb_core_flag) {
        if (0 == gettimeofday(&core->now_timeval, NULL)) {
            core->now_time_sec  = (uint64_t)core->now_timeval.tv_sec;
            core->now_time_usec = (uint64_t)core->now_timeval.tv_sec * 1000000ULL +
                                  (uint64_t)core->now_timeval.tv_usec;
            core->ctl_block->status_zone->keep_alive_ts_sec = core->now_time_sec;
        }
        gnb_log_file_open_rotate(core->log, 0);
        sleep(1);
    }
    return NULL;
}

int gnb_ios_start(const char *conf_dir, const char *run_dir, int tun_fd) {
    if (NULL == conf_dir || NULL == run_dir || tun_fd < 0) {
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

    gnb_core_start(core);

    g_gnb_core = core;
    g_running = 1;

    if (0 != pthread_create(&g_loop_thread, NULL, ios_primary_loop, core)) {
        g_running = 0;
        gnb_core_stop(core);
        gnb_core_release(core);
        g_gnb_core = NULL;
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
    gnb_ios_set_tun_fd(-1);
    pthread_mutex_unlock(&g_state_lock);
}

int gnb_ios_is_running(void) {
    return (g_running && NULL != g_gnb_core) ? 1 : 0;
}

int gnb_ios_rebind_sockets(void) {
    pthread_mutex_lock(&g_state_lock);
    if (!g_running || NULL == g_gnb_core || NULL == g_gnb_core->conf) {
        pthread_mutex_unlock(&g_state_lock);
        return -1;
    }

    gnb_core_t *core = g_gnb_core;
    int rebind_count = 0;

    if (core->conf->udp_socket_type & GNB_ADDR_TYPE_IPV6) {
        for (int i = 0; i < core->conf->udp6_socket_num; i++) {
            int old_fd = core->udp_ipv6_sockets[i];
            if (old_fd < 0) continue;
            int new_fd = socket(AF_INET6, SOCK_DGRAM, 0);
            if (new_fd < 0) continue;
            gnb_ios_tune_udp_socket(new_fd);
            /* Bind to ephemeral port 0 while old_fd is still open (Darwin rejects
             * duplicate bind on the same port without SO_REUSEPORT -> EADDRINUSE)
             * and to establish a fresh CGNAT mapping on the new interface. */
            if (0 == gnb_bind_udp_socket_ipv6(new_fd, core->conf->listen_address6_string, 0)) {
                if (dup2(new_fd, old_fd) >= 0) {
                    struct sockaddr_in6 bound;
                    socklen_t blen = sizeof(bound);
                    if (getsockname(old_fd, (struct sockaddr *)&bound, &blen) == 0) {
                        core->conf->udp6_ports[i] = ntohs(bound.sin6_port);
                    }
                    rebind_count++;
                }
            }
            close(new_fd);
        }
    }

    if (core->conf->udp_socket_type & GNB_ADDR_TYPE_IPV4) {
        for (int i = 0; i < core->conf->udp4_socket_num; i++) {
            int old_fd = core->udp_ipv4_sockets[i];
            if (old_fd < 0) continue;
            int new_fd = socket(AF_INET, SOCK_DGRAM, 0);
            if (new_fd < 0) continue;
            gnb_ios_tune_udp_socket(new_fd);
            if (0 == gnb_bind_udp_socket_ipv4(new_fd, core->conf->listen_address4_string, 0)) {
                if (dup2(new_fd, old_fd) >= 0) {
                    struct sockaddr_in bound;
                    socklen_t blen = sizeof(bound);
                    if (getsockname(old_fd, (struct sockaddr *)&bound, &blen) == 0) {
                        core->conf->udp4_ports[i] = ntohs(bound.sin_port);
                    }
                    rebind_count++;
                }
            }
            close(new_fd);
        }
    }

    /* Reset peer probe timestamps & stale non-static PONG state so index_worker
     * and node_worker immediately re-discover peers over the new interface
     * instead of sending to stale Wi-Fi/LAN mappings until timeout. */
    if (rebind_count > 0 && NULL != core->ctl_block && NULL != core->ctl_block->node_zone && NULL != core->local_node) {
        uint64_t node_num = core->ctl_block->node_zone->node_num;
        uint64_t local_uuid = core->local_node->uuid64;
        for (uint64_t i = 0; i < node_num; i++) {
            gnb_node_t *node = &core->ctl_block->node_zone->node[i];
            if (node->uuid64 == local_uuid) {
                continue;
            }
            if (!(node->type & GNB_NODE_TYPE_STATIC_ADDR)) {
                node->udp_addr_status = GNB_NODE_STATUS_UNREACHABL;
            }
            node->ping_ts_sec = 0;
            node->ping_ts_usec = 0;
            node->last_request_addr_sec = 0;
            node->last_detect_sec = 0;
            node->detect_count = 0;
        }
    }

    if (NULL != core->primary_worker && NULL != core->primary_worker->notify) {
        core->primary_worker->notify(core->primary_worker);
    }
    if (NULL != core->index_worker && NULL != core->index_worker->notify) {
        core->index_worker->notify(core->index_worker);
    }
    if (NULL != core->node_worker && NULL != core->node_worker->notify) {
        core->node_worker->notify(core->node_worker);
    }

    GNB_LOG1(core->log, GNB_LOG_ID_CORE, "iOS network change: rebound %d UDP sockets\n", rebind_count);
    pthread_mutex_unlock(&g_state_lock);
    return rebind_count;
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
            if ((GNB_NODE_STATUS_IPV4_PONG | GNB_NODE_STATUS_IPV6_PONG) & node->udp_addr_status) {
                online++;
            }
            in_bytes  += node->in_bytes;
            out_bytes += node->out_bytes;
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
    for (uint64_t i = 0; i < node_num && off + 320 < buf_size; i++) {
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
        int direct = (GNB_NODE_STATUS_IPV4_PONG & n->udp_addr_status) ? 1 : 0;
        long long latency_ms = (long long)(n->addr4_ping_latency_usec / 1000);
        if (latency_ms < 0) {
            latency_ms = 0;
        }
        off += (size_t)snprintf(buf + off, buf_size - off,
                 "%s{\"id\":\"%llu\",\"ip\":\"%s\",\"wan_ip\":\"%s\",\"direct\":%s,\"latency_ms\":%lld,"
                 "\"rx\":%llu,\"tx\":%llu,\"last_seen\":%llu}",
                 first ? "" : ",",
                 (unsigned long long)n->uuid64,
                 ip4,
                 wan_ip4,
                 direct ? "true" : "false",
                 latency_ms,
                 (unsigned long long)n->in_bytes,
                 (unsigned long long)n->out_bytes,
                 (unsigned long long)n->addr4_update_ts_sec);
        first = 0;
    }
    size_t tail = (size_t)snprintf(buf + off, buf_size - off, "]");
    off += tail;
    pthread_mutex_unlock(&g_state_lock);
    return (int)off;
}
