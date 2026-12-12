/* SPDX-License-Identifier: MPL-2.0 */
#include "floe_arm64emu.h"
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* The host script supplies the protocol packets and a disposable disk. */
typedef struct {
    char text[32768];
    size_t length;
    FILE *log;
} Console;

static double now(void) {
    struct timespec time;
    clock_gettime(CLOCK_MONOTONIC, &time);
    return (double)time.tv_sec + (double)time.tv_nsec / 1e9;
}

static bool read_console(floe_ae_handle guest, uint32_t channel, Console *console) {
    char bytes[4096];
    size_t count;
    if (floe_ae_channel_read(guest, channel, bytes, sizeof bytes, &count) != FLOE_AE_OK) return false;
    if (count == 0) return true;
    if (fwrite(bytes, 1, count, console->log) != count) return false;
    if (console->length + count >= sizeof console->text) {
        size_t kept = sizeof console->text - count - 1;
        memmove(console->text, console->text + console->length - kept, kept);
        console->length = kept;
    }
    memcpy(console->text + console->length, bytes, count);
    console->length += count;
    console->text[console->length] = '\0';
    return true;
}

static bool send_frame(floe_ae_handle guest, uint32_t channel, const char *frame, size_t length) {
    size_t accepted;
    return floe_ae_channel_write(guest, channel, frame, length, &accepted) == FLOE_AE_OK && accepted == length;
}

static bool send_packet(floe_ae_handle guest, uint32_t channel, const char *path) {
    char packet[4096];
    FILE *file = fopen(path, "rb");
    if (!file) return false;
    size_t size = fread(packet, 1, sizeof packet, file);
    bool complete = size && size < sizeof packet && !ferror(file);
    fclose(file);
    return complete && send_frame(guest, channel, packet, size);
}

static bool success(const Console *console, const char *token) {
    char marker[96];
    snprintf(marker, sizeof marker, "\036FLOE-END %s 0\036", token);
    return strstr(console->text, marker) != NULL;
}

static bool failed(const Console *console, const char *token) {
    char marker[96];
    int length = snprintf(marker, sizeof marker, "\036FLOE-END %s ", token);
    const char *result = strstr(console->text, marker);
    return result && strchr(result + length, '\036') && !success(console, token);
}

static bool attach_workspace(floe_ae_handle guest, const char *path) {
    const floe_ae_share_config share = {
        .struct_size = sizeof share, .host_path = path, .mount_tag = "floe-ws-0", .read_only = 1
    };
    return floe_ae_share_attach(guest, 0, &share) == FLOE_AE_OK;
}

int main(int argc, char **argv) {
    if (argc != 9) return 2;
    unsigned cores = (unsigned)atoi(argv[6]), memory = (unsigned)atoi(argv[7]);
    unsigned timeout = (unsigned)atoi(argv[8]);
    if (cores == 0 || cores > 4 || memory < 256 || memory > 1024 || timeout == 0 || timeout > 900) return 2;

    char cmdline[384];
    snprintf(cmdline, sizeof cmdline, "earlycon=pl011,0x9000000 console=ttyAMA0 rdinit=/init maxcpus=%u "
            "memhp_default_state=online_kernel floe.base=/mnt/base floe.state=/mnt/state "
            "floe.runner=/usr/local/bin/floe-exec floe.workspace=/workspace", cores);
    floe_ae_config_v4 config = {0};
    config.v3.v2.machine = (floe_ae_config){
        .abi_version = FLOE_AE_ABI_VERSION, .struct_size = sizeof config,
        .requested_vcpus = 4, .ram_mib = memory,
        .firmware_path = argv[1], .kernel_path = argv[2], .initrd_path = argv[3],
        .private_writable_disk_path = argv[4], .command_line = cmdline
    };
    config.v3.v2.machine.reserved[0] = FLOE_AE_BOOT_LINUX_DIRECT;
    config.v3.v2.devices = (floe_ae_devices_config){
        .struct_size = sizeof config.v3.v2.devices, .network_enabled = 1, .virtio_consoles = 9
    };
    config.v3.memory = (floe_ae_memory_config){.struct_size = sizeof config.v3.memory, .enabled = 1};

    Console serial = {.log = fopen("serial.log", "w")};
    Console control = {.log = fopen("control.log", "w")};
    Console project = {.log = fopen("project.log", "w")};
    if (!serial.log || !control.log || !project.log) return 2;
    setvbuf(serial.log, NULL, _IOLBF, 0);
    setvbuf(control.log, NULL, _IOLBF, 0);
    setvbuf(project.log, NULL, _IOLBF, 0);

    const double start = now();
    floe_ae_handle guest;
    int create = floe_ae_create(&config.v3.v2.machine, &guest);
    if (create != FLOE_AE_OK) {
        fprintf(stderr, "Could not create the guest: %d\n", create);
        return 3;
    }
    const double engine = now() - start;
    double kernel_to_init = 0, mount = 0, supervisor = 0, first = 0, workload = 0, warm_workload = 0;
    double probe = start, began_workload = 0, plugged_memory = 0, next_memory_sample = start;
    unsigned probes = 0;
    bool saw_ready = false, done = false;
    enum { HELLO, OPEN, FIRST, WORKLOAD, WAIT_FOR_MEMORY, WARM_WORKLOAD, CLOSE } stage = HELLO;
    while (now() - start < timeout) {
        floe_ae_slice slice = {.struct_size = sizeof slice};
        if (floe_ae_run_slice(guest, 100000000, 20000000, &slice) != FLOE_AE_OK ||
            slice.reason == FLOE_AE_GUEST_FAULT || slice.reason == FLOE_AE_GUEST_OFF) break;
        if (!read_console(guest, 0, &serial) || !read_console(guest, 1, &control) ||
            !read_console(guest, 2, &project)) break;
        const double sample_time = now();
        if (plugged_memory == 0 && sample_time >= next_memory_sample) {
            floe_ae_mem_info budget = {.struct_size = sizeof budget};
            if (floe_ae_mem_get_info(guest, &budget) != FLOE_AE_OK) break;
            if (budget.plugged_mib == memory) plugged_memory = sample_time - start;
            next_memory_sample = sample_time + 0.25;
        }
        if (!kernel_to_init && strstr(serial.text, "Run /init as init process")) kernel_to_init = now() - start;
        if (!mount && strstr(serial.text, "EXT4-fs (vda): mounted")) mount = now() - start;
        if (!saw_ready && strstr(serial.text, "FLOE_PROJECT_READY")) {
            saw_ready = true;
            probe = now();
        }
        switch (stage) {
        case HELLO:
            if (strstr(control.text, "\036FLOE-CAPS bench") && strstr(control.text, "protocol=4 ") &&
                strstr(control.text, "net=up") && strstr(control.text, "\036FLOE-END bench")) {
                supervisor = now() - start;
                if (!attach_workspace(guest, argv[5]) || !send_packet(guest, 1, "open.packet")) goto stopped;
                stage = OPEN;
            } else if (now() >= probe) {
                char request[96];
                int bytes = snprintf(request, sizeof request, "\036FLOE-HELLO bench%04u\036\n", probes++);
                if (!send_frame(guest, 1, request, (size_t)bytes)) goto stopped;
                probe = now() + 5;
            }
            break;
        case OPEN:
            if (failed(&control, "open")) goto stopped;
            if (success(&control, "open")) {
                if (!send_packet(guest, 2, "first.packet")) goto stopped;
                stage = FIRST;
            }
            break;
        case FIRST:
            if (failed(&project, "first")) goto stopped;
            if (success(&project, "first") && strstr(project.text, "FLOE_BENCH_WORKSPACE_OK")) {
                first = now() - start;
                if (!send_packet(guest, 2, "load.packet")) goto stopped;
                began_workload = now();
                stage = WORKLOAD;
            }
            break;
        case WORKLOAD:
            if (failed(&project, "load")) goto stopped;
            if (success(&project, "load") && strstr(project.text, "FLOE_BENCH_WORKLOAD_OK")) {
                workload = now() - began_workload;
                stage = WAIT_FOR_MEMORY;
            }
            break;
        case WAIT_FOR_MEMORY:
            if (plugged_memory > 0) {
                if (!send_packet(guest, 2, "warm.packet")) goto stopped;
                began_workload = now();
                stage = WARM_WORKLOAD;
            }
            break;
        case WARM_WORKLOAD:
            if (failed(&project, "warm")) goto stopped;
            if (success(&project, "warm") && strstr(project.text, "FLOE_BENCH_WARM_WORKLOAD_OK")) {
                warm_workload = now() - began_workload;
                if (!send_packet(guest, 1, "close.packet")) goto stopped;
                stage = CLOSE;
            }
            break;
        case CLOSE:
            if (failed(&control, "close")) goto stopped;
            if (success(&control, "close")) {
                floe_ae_mem_info budget = {.struct_size = sizeof budget};
                done = floe_ae_mem_get_info(guest, &budget) == FLOE_AE_OK && budget.plugged_mib == memory;
                goto stopped;
            }
            break;
        }
        if (slice.reason == FLOE_AE_PARKED) {
            uint64_t sequence;
            uint64_t wait = slice.next_deadline_ns < 20000000 ? slice.next_deadline_ns : 20000000;
            floe_ae_wait_event(guest, slice.wake_sequence, wait, &sequence);
        }
    }

stopped:
    if (floe_ae_request_stop(guest) != FLOE_AE_OK || floe_ae_destroy(guest) != FLOE_AE_OK) done = false;
    fclose(serial.log);
    fclose(control.log);
    fclose(project.log);
    if (!done) {
        fprintf(stderr, "Guest performance fixture stopped at stage %u after %.3f seconds\n", stage, now() - start);
        return 4;
    }
    printf("{\"engine\":%.6f,\"kernelInit\":%.6f,\"diskMount\":%.6f,\"supervisor\":%.6f,"
           "\"firstShell\":%.6f,\"ramPlugged\":%.6f,\"workload\":%.6f,\"warmWorkload\":%.6f}\n",
           engine, kernel_to_init, mount, supervisor, first, plugged_memory, workload, warm_workload);
    return 0;
}
