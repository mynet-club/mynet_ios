#pragma once
#include <stddef.h>
#include <stdint.h>

// Installed by the host before starting workers. NULL leaves L3 traffic intact.
typedef struct {
    int (*outbound)(int fd, uint32_t generation, void *packet, size_t len);
    int (*inbound)(int fd, const void *packet, size_t len);
} gnb_ios_packet_ops;
void gnb_ios_install_packet_ops(const gnb_ios_packet_ops *ops);
int gnb_ios_write_packet(int fd, const void *packet, size_t len);
int gnb_ios_write_current(int fd, uint32_t generation, const void *packet, size_t len);
