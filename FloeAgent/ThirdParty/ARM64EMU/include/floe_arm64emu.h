/* SPDX-License-Identifier: MPL-2.0 */
#ifndef FLOE_ARM64EMU_H
#define FLOE_ARM64EMU_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* ABI version 2 adds explicit device configuration (network/NAT, loopback
 * port forwards, contained host 9P shares, extra virtio-consoles with
 * geometry) and per-console channel operations. Version 1 callers keep the
 * exact version-1 contract: create accepts abi_version 1 with the original
 * struct, devices stay disabled, floe_ae_console_* remain the single PL011
 * channel. Nothing about the version-1 layout is reinterpreted.
 *
 * ABI version 3 adds the online memory (virtio-mem, device 24) option:
 * create with abi_version 3 and floe_ae_config_v3 maps a fixed 1 GiB RAM
 * envelope, boots with <= 256 MiB visible boot RAM and lets the guest driver
 * plug the managed region up to the configured target; version 2 callers
 * keep the exact version-2 RAM semantics (single mapping of the requested
 * size, no memory device). Versions 1 and 2 create layouts are never
 * reinterpreted.
 *
 * ABI version 4 appends the opt-in app-owned video service below. The
 * version-3 prefix keeps its exact layout and meaning; a version-4 caller
 * must pass the full v4 size. Video nodes are independent of the virtual
 * display and GPU, and a zero/disabled video tail is exactly a machine
 * without video devices. */
#define FLOE_AE_ABI_VERSION 4u
#define FLOE_AE_MAX_VCPUS 5u /* engine ceiling; caller chooses device limit before boot */
/* Eight workspace roots + eight environment roots + one shared cache. */
#define FLOE_AE_MAX_SHARES 17u
/* Nine consoles: one supervisor control console (hvc0) plus one data console
 * per project (hvc1..hvc8 for FLOE_MAX_PROJECTS == 8). The 32 virtio-mmio
 * slots still fit: net + <=8 disks + 8 shares + 9 consoles <= 32. */
#define FLOE_AE_MAX_CONSOLES 9u
#define FLOE_AE_MAX_NET_FORWARDS 16u
/* ABI4 machine.reserved[0] flag to prefer direct boot with a verified
 * AArch64 Image and initrd. Other formats retain the firmware path. */
#define FLOE_AE_BOOT_LINUX_DIRECT 1U
#define FLOE_AE_API __attribute__((visibility("default")))
typedef uint64_t floe_ae_handle;
enum { FLOE_AE_OK=0, FLOE_AE_INVALID=-1, FLOE_AE_STALE=-2, FLOE_AE_FAULT=-3,
       FLOE_AE_BUSY=-4, FLOE_AE_IO=-5, FLOE_AE_NOMEM=-6, FLOE_AE_VERSION=-7,
       FLOE_AE_UNSUPPORTED=-8 };
enum { FLOE_AE_CREATED=1, FLOE_AE_RUNNING=2, FLOE_AE_STOPPED=3,
       FLOE_AE_POWEROFF=4, FLOE_AE_FAILED=5 };
enum { FLOE_AE_BUDGET=1, FLOE_AE_PARKED=2, FLOE_AE_OUTPUT_FULL=3,
       FLOE_AE_CANCELLED=4, FLOE_AE_GUEST_OFF=5, FLOE_AE_GUEST_FAULT=6 };
typedef struct {
    uint32_t abi_version, struct_size;
    uint32_t ram_mib, requested_vcpus; /* immutable possible topology: exactly1..5 */
    const char *firmware_path, *kernel_path, *initrd_path, *command_line;
    const char *private_writable_disk_path; /* explicit caller-owned sandbox copy */
    uint32_t input_capacity, output_capacity; /* 0=64KiB/1MiB, fixed upper bounds */
    uint64_t reserved[4]; /* [0]: ABI4 boot flags, [1..3]: zero */
} floe_ae_config;
typedef struct {
    uint32_t struct_size, reason;
    uint64_t instructions, host_elapsed_ns, wake_sequence;
    uint64_t next_deadline_ns; /* relative; UINT64_MAX=no timer. Machine aggregate */
    uint32_t state, reserved;
} floe_ae_slice;
typedef struct {
    uint32_t struct_size, state;
    uint64_t instructions, pc, slice_calls, park_waits, wake_sequence;
    uint64_t input_queued, output_queued, diagnostic_dropped;
    uint64_t ram_bytes, flash_bytes, owned_disk_fds, reset_count; /* mapped capacities, not RSS */
    uint32_t supported_vcpus, active_slice; /* configured possible count; host workers may execute concurrently */
    int32_t last_error;
    uint32_t reserved;
} floe_ae_stats;
/* ---- ABI version 2: explicit device configuration -----------------------
 *
 * Devices are configured at create time (they are built with the platform),
 * through floe_ae_config_v2 below. All strings are deep-copied during
 * create; callers retain ownership of their buffers. Every pointer may be
 * NULL when the corresponding count is 0.
 */
typedef struct {
    uint32_t struct_size;   /* == sizeof(floe_ae_share_config) */
    const char *host_path;  /* existing host directory; resolved and pinned at create/attach */
    const char *mount_tag;  /* 9P2000.L mount tag, 1..127 bytes; must equal the slot tag */
    uint32_t read_only;     /* whole-tree read-only */
    /* Synthetic ownership presented to the guest (9P2000.L getattr/stat).
     * Guest uid/gid are a presentation choice only: they are NEVER forwarded
     * to a host chown/fchown; guest chown attempts are refused with EPERM.
     * Defaults are 0/0 (the mounting root, matching the supervisor model). */
    uint32_t guest_uid;
    uint32_t guest_gid;
    uint32_t reserved;
} floe_ae_share_config;

typedef struct {
    uint32_t struct_size;   /* == sizeof(floe_ae_net_forward) */
    uint32_t is_udp;        /* 0 = TCP listener, otherwise UDP socket */
    uint32_t host_port;     /* 1..65535; listeners always bind host loopback only */
    uint32_t guest_port;    /* 1..65535 on 10.0.2.15 */
} floe_ae_net_forward;

typedef struct {
    uint32_t struct_size;   /* == sizeof(floe_ae_devices_config) */
    uint32_t network_enabled; /* nonzero: virtio-net + built-in NAT */
    uint32_t virtio_consoles; /* extra hvc consoles, 0..FLOE_AE_MAX_CONSOLES */
    uint32_t share_count;   /* 0..FLOE_AE_MAX_SHARES */
    const floe_ae_share_config *shares;
    uint32_t forward_count; /* 0..FLOE_AE_MAX_NET_FORWARDS */
    const floe_ae_net_forward *forwards;
    /* Optional dotted-quad IPv4 of the resolver guest DNS (10.0.2.3) relays
     * to. NULL asks the engine to probe the host resolver (resolv.conf on
     * Linux/macOS, public res_ninit on Apple platforms). When no resolver can be determined
     * the engine reports dns_available == 0 in floe_ae_net_info and refuses
     * guest DNS with an honest unreachable notification; it never fabricates
     * a hardcoded public DNS. An explicit resolver may be supplied when required by the embedding app. */
    const char *dns_server;
    uint64_t reserved[4];
} floe_ae_devices_config;

/* Version 2 create configuration. abi_version must be 2 and struct_size at
 * least sizeof(floe_ae_config_v2); the embedded `machine` fields follow the
 * version-1 rules exactly (its own abi_version field carries the 2). */
typedef struct {
    floe_ae_config machine;
    floe_ae_devices_config devices;
} floe_ae_config_v2;

/* ---- ABI version 3: online memory (virtio-mem) ---------------------------
 *
 * Opt-in: version 2 machines are bit-for-bit the old contract. When enabled,
 * the engine maps a fixed 1 GiB RAM envelope, reports `boot_ram_mib` (at
 * most 256) as the guest boot RAM, and exposes a virtio-mem device managing
 * [0x50000000, 0x50000000+region) — a resizable DIMM the guest driver
 * (virtio_mem.ko) plugs toward `machine.ram_mib - boot_ram_mib`. RAM can
 * then be adjusted while the machine runs via floe_ae_mem_resize below:
 * no restart, projects/files/machine identity untouched.
 */
typedef struct {
    uint32_t struct_size;   /* == sizeof(floe_ae_memory_config) */
    uint32_t enabled;       /* nonzero: build the virtio-mem device */
    /* Guest boot RAM is fixed at 256 MiB. 0 selects the default
     * (min(ram_mib, 256)); 256 states the fixed size explicitly. Any other
     * value is rejected (FLOE_AE_INVALID) rather than silently ignored. */
    uint32_t boot_ram_mib;
    uint32_t reserved[5];
} floe_ae_memory_config;

/* Optional version-3 tail. Short, historical v2+memory version-3 callers keep
 * GPU disabled. A zeroed tail is also disabled. Only this native host config
 * may select the app's existing entitled shared-memory namespace. */
#define FLOE_AE_GPU_DEFAULT_BUDGET_BYTES UINT64_C(1073741824)
#define FLOE_AE_GPU_MAX_BUDGET_BYTES UINT64_C(2147483648)
/* ABI-compatible opt-in in reserved[0]. Zero keeps the historical strict
 * contract: a requested GPU that cannot start fails machine creation. */
#define FLOE_AE_GPU_ALLOW_CPU_FALLBACK 1U
typedef struct {
    uint32_t struct_size, enabled;
    uint64_t budget_bytes; /* 0 selects 1 GiB; lazy budget, not eager VRAM */
    const char *app_group_identifier; /* copied during create; NULL for host fixtures */
    uint64_t reserved[4]; /* [0]: FLOE_AE_GPU_ALLOW_CPU_FALLBACK; [1..3]: zero */
} floe_ae_gpu_config;

typedef struct {
    floe_ae_config_v2 v2;
    floe_ae_memory_config memory;
    floe_ae_gpu_config gpu;
} floe_ae_config_v3;
#define FLOE_AE_CONFIG_V3_MEMORY_SIZE offsetof(floe_ae_config_v3, gpu)

/* ABI4 app-owned video service: standard Linux virtio-media/V4L2 encoder and
 * decoder nodes. The complete compiled host code ships with the app. CPU
 * execution stays interpreted; no host function/pointer is guest-visible.
 * Historical v1/v2/v3 callers retain their exact layouts and no video node. */
typedef struct {
    uint32_t struct_size,enabled; /* enabled 0/1; a zero tail is disabled */
    uint32_t max_sessions_per_node; /* 0=4, maximum4 */
    uint32_t reserved;
    uint64_t max_host_owned_bytes_per_node; /* 0=128 MiB, 16..512 MiB */
    uint64_t reserved_tail[4];
} floe_ae_video_config;
typedef struct {
    floe_ae_config_v3 v3;
    floe_ae_video_config video;
} floe_ae_config_v4;
typedef struct {
    uint32_t struct_size,nodes,native_sessions,inflight;
    uint32_t queued_outputs,reserved;
    uint64_t owned_mmap_bytes,host_owned_bytes,host_peak_bytes;
    uint64_t submitted,hardware_outputs,errors;
    uint64_t reserved_tail[4];
} floe_ae_video_info;
FLOE_AE_API int floe_ae_video_get_info(floe_ae_handle,floe_ae_video_info *);

/* Additive backend policy and metrics; all historical create/get_info layouts
 * above retain their exact meaning. Zero/default remains hardware-required.
 * Software policy changes apply between file sessions and may return BUSY;
 * they never relax an existing stream's hardware requirement. */
typedef struct {
    uint32_t struct_size,nodes,native_software_enabled,native_software_formats;
    uint64_t hardware_outputs,native_software_outputs;
    uint64_t reserved[4];
} floe_ae_video_backend_info;
FLOE_AE_API int floe_ae_video_get_backend_info(floe_ae_handle,floe_ae_video_backend_info *);
FLOE_AE_API int floe_ae_video_set_native_software(floe_ae_handle,uint32_t enabled);

/* Console channel indices for the channel operations below: channel 0 is the
 * PL011 UART (the legacy floe_ae_console_* target); channels 1..N are the
 * virtio-consoles in creation order (hvc0 -> channel 1, hvc1 -> channel 2,
 * ...). channel_count reports 1 + the configured virtio console count. */
typedef struct {
    uint32_t struct_size;        /* == sizeof(floe_ae_net_info) */
    uint32_t network_enabled;
    uint32_t dns_available;      /* nonzero when a resolver relay target exists */
    uint32_t dns_server;         /* host-order IPv4 actually in use, else 0 */
    uint32_t forward_count;
    uint32_t active_tcp;         /* live TCP proxy connections */
    uint32_t active_udp;         /* live UDP NAT flows */
    uint32_t share_count;
    uint32_t console_count;      /* virtio consoles (excludes the PL011) */
    uint64_t rx_frames, tx_frames;   /* guest frames in / out of the device */
    uint64_t rx_refused;             /* frames the guest RX ring could not take */
    uint64_t reserved[4];
} floe_ae_net_info;
/* No callbacks or implicit host terminal. create reads paths synchronously;
 * strings need live only for create. firmware-only fixtures may omit kernel and
 * initrd; create/CREATED never claims Linux readiness. Disk must be an explicit
 * private writable regular-file copy, never a bundle or shared/base image.
 * Current implementation allows ONE live Machine; additional create is BUSY.
 * Handles are monotonically generated and never reused, including after failure.
 */
FLOE_AE_API int floe_ae_create(const floe_ae_config *, floe_ae_handle *);
/* Exactly one caller coordinates slices per handle. Both budgets are nonzero;
 * accepted ns<=100ms, instructions<=100M. The instruction budget aggregates
 * retirement across native per-hart workers, with tickets bounded by4096 and
 * per-instruction control/IRQ/TLB safe points. Return requires all granted
 * workers quiescent. Host time is a cooperative bound; pread/pwrite/fsync are
 * not preemptible. Caller must inspect slice reason, never assume readiness.
 * Concurrent workers provide no guarantee of a workload's measured speedup.
 */
FLOE_AE_API int floe_ae_run_slice(floe_ae_handle, uint64_t max_host_ns,
                                uint64_t max_instructions, floe_ae_slice *);
FLOE_AE_API int floe_ae_console_read(floe_ae_handle, void *, size_t capacity, size_t *read_count);
FLOE_AE_API int floe_ae_console_write(floe_ae_handle, const void *, size_t length, size_t *accepted);
FLOE_AE_API int floe_ae_diagnostic_read(floe_ae_handle, void *, size_t capacity, size_t *read_count);
/* stop is sticky and thread-safe; it never writes another worker's raw CPU
 * fields. After run_slice returns with workers quiescent, resume clears stop;
 * active resume/destroy is BUSY. Destroy joins owned workers before freeing.
 */
/* Wake the owner loop after host-side queued work or output demand changes.
 * Thread-safe, no stop flag or device mutation, harmless for a stale handle. */
FLOE_AE_API int floe_ae_notify(floe_ae_handle handle);
FLOE_AE_API int floe_ae_request_stop(floe_ae_handle);
FLOE_AE_API int floe_ae_resume(floe_ae_handle);
FLOE_AE_API int floe_ae_destroy(floe_ae_handle);
FLOE_AE_API int floe_ae_get_stats(floe_ae_handle, floe_ae_stats *);
/* Optional caller parking between slices. expected_sequence comes from last slice;
 * an input/stop/output-drain race returns immediately rather than losing a wake.
 * Combines CPU timer+RTC deadlines with control/input events. No fixed50ms poll.
 * max_wait_ns<=60s; a parked waiter pins the instance, so destroy returns BUSY.
 * No hart ID is baked into this aggregate Machine event API. It parks only
 * after all powered PEs sleep; OFF PEs require guest PSCI CPU_ON to start.
 */
FLOE_AE_API int floe_ae_wait_event(floe_ae_handle, uint64_t expected_sequence,
                                 uint64_t max_wait_ns, uint64_t *new_sequence);
/* ---- ABI version 2 operations -------------------------------------------
 *
 * Channel operations are ring-buffered and bounded; partial reads/writes
 * return the actual counts. Geometry pushes mark the channel resized: the
 * next guest-visible poll raises the virtio config-change interrupt, so the
 * guest tty follows the host window without SIGWINCH or a host terminal.
 */
FLOE_AE_API int floe_ae_channel_count(floe_ae_handle, uint32_t *count);
/* After the previous runner has joined, discard only this console's host
 * rings at a quiescent point. Other consoles and geometry are untouched. */
FLOE_AE_API int floe_ae_channel_reset(floe_ae_handle, uint32_t channel);
FLOE_AE_API int floe_ae_channel_read(floe_ae_handle, uint32_t channel, void *, size_t capacity, size_t *read_count);
FLOE_AE_API int floe_ae_channel_write(floe_ae_handle, uint32_t channel, const void *, size_t length, size_t *accepted);
FLOE_AE_API int floe_ae_channel_get_winsize(floe_ae_handle, uint32_t channel, uint16_t *cols, uint16_t *rows);
FLOE_AE_API int floe_ae_channel_set_winsize(floe_ae_handle, uint32_t channel, uint16_t cols, uint16_t rows);
/* Live port-forward management (network must be enabled at create). Both
 * return FLOE_AE_OK or an honest error: FLOE_AE_INVALID (bad rule),
 * FLOE_AE_UNSUPPORTED (network disabled), FLOE_AE_IO (bind/listen failure,
 * e.g. EADDRINUSE from the host), FLOE_AE_NOT_PRESENT-style miss encoded as
 * FLOE_AE_INVALID for remove of a rule that does not exist. Listeners bind
 * host loopback only and are closed synchronously on remove/destroy. */
FLOE_AE_API int floe_ae_net_forward_add(floe_ae_handle, const floe_ae_net_forward *);
FLOE_AE_API int floe_ae_net_forward_remove(floe_ae_handle, uint32_t is_udp, uint32_t host_port);
FLOE_AE_API int floe_ae_net_get_info(floe_ae_handle, floe_ae_net_info *);
/* ---- live project-share lifecycle (ABI version 2 machines) ----------------
 *
 * All FLOE_AE_MAX_SHARES 9P devices exist from platform build so a guest that
 * already booted has probed every slot; a slot either carries a create-time
 * share (attached since create) or starts detached with the default tag
 * "floe-ws-<slot>". attach pins a NEW root descriptor for the slot; detach
 * unpins it. Both require machine quiescence: while a run_slice or
 * wait_event is active/active-parked they return FLOE_AE_BUSY and the caller
 * retries between slices (the host registry serializes with the slice
 * driver). Capacity is explicit: slot >= FLOE_AE_MAX_SHARES is
 * FLOE_AE_UNSUPPORTED.
 *
 * Generation fences: every attach/detach bumps the slot generation; guest
 * fids created under an older generation fail with ESTALE on their next
 * operation, so a replaced root can never be reached through an old fid.
 * detach without FLOE_AE_SHARE_FORCE refuses with FLOE_AE_BUSY while the
 * guest holds open host handles; FORCE drains them immediately (handles
 * close, fids invalidate) and the guest sees ESTALE/ENODEV afterwards.
 */
enum { FLOE_AE_SHARE_DETACHED = 0, FLOE_AE_SHARE_ATTACHED = 1, FLOE_AE_SHARE_DRAINING = 2 };
#define FLOE_AE_SHARE_FORCE 1u
typedef struct {
    uint32_t struct_size;        /* == sizeof(floe_ae_share_info) */
    uint32_t state;              /* FLOE_AE_SHARE_* */
    uint32_t read_only;
    uint32_t slot;
    uint32_t generation;         /* current slot generation */
    uint32_t open_fids;          /* live host-side fid handles */
    uint32_t guest_uid;          /* synthetic owner presented to the guest */
    uint32_t guest_gid;
    char     mount_tag[128];     /* the slot's fixed tag */
    uint64_t reserved[4];
} floe_ae_share_info;
FLOE_AE_API int floe_ae_share_attach(floe_ae_handle, uint32_t slot, const floe_ae_share_config *);
FLOE_AE_API int floe_ae_share_detach(floe_ae_handle, uint32_t slot, uint32_t flags);
FLOE_AE_API int floe_ae_share_get_info(floe_ae_handle, uint32_t slot, floe_ae_share_info *);
/* ---- ABI version 3 operations: online memory budget -----------------------
 *
 * These operate on the virtio-mem device built by an abi_version 3 create.
 * They are safe WHILE the machine runs (no stop/restart required): the
 * engine only updates the device's requested_size and raises the
 * config-change interrupt; the guest driver performs the actual plug/unplug
 * asynchronously and reports the true plugged size back. Like the live
 * forward/share operations, both return FLOE_AE_BUSY while a slice or a
 * readiness wait owns the machine — the caller runs them between slices
 * (the Swift owner queue does this structurally) and retries.
 *
 * Three quantities are deliberately distinct and never conflated:
 *   - target:    the caller's configured budget (what floe_ae_mem_resize set)
 *   - plugged:   what the guest driver has actually plugged so far; Linux
 *                onlining and MemTotal must be observed separately
 *   - envelope:  the fixed host mapping (floe_ae_stats.ram_bytes)
 * Decreases with busy pages stay pending: plugged_size remains above target
 * until the guest can migrate/unuse them — the engine never reboots and
 * never reports target as plugged. On machines without the device, resize
 * returns FLOE_AE_UNSUPPORTED and get_info reports present == 0.
 */
enum { FLOE_AE_MEM_OK = 0 };
typedef struct {
    uint32_t struct_size;        /* == sizeof(floe_ae_mem_info) */
    uint32_t present;            /* nonzero: the machine carries virtio-mem */
    uint32_t boot_mib;           /* guest-visible boot RAM */
    uint32_t target_mib;         /* configured total budget (boot + requested) */
    uint32_t plugged_mib;        /* actually plugged by the guest so far */
    uint32_t max_mib;            /* hard ceiling (boot + managed region) */
    uint64_t requested_bytes;    /* raw device values for diagnostics */
    uint64_t plugged_bytes;
    uint64_t region_bytes;
    uint64_t reserved[3];
} floe_ae_mem_info;
/* Set the total memory budget in MiB (256...1024 on the standard ladder).
 * Raises the config-change interrupt and wakes a parked machine. The guest
 * applies the change asynchronously; read the real state back with
 * floe_ae_mem_get_info. */
FLOE_AE_API int floe_ae_mem_resize(floe_ae_handle, uint32_t target_mib);
/* Read-only snapshot between slices; returns BUSY during a slice or waiter. */
FLOE_AE_API int floe_ae_mem_get_info(floe_ae_handle, floe_ae_mem_info *);

/* GPU remains the same device while its budget changes. Active resources are
 * retained while a lower target waits for release. Physical ledger bytes and
 * logical resources/aliases are separate; never add them together. */
typedef struct {
    uint32_t struct_size, present;
    uint64_t requested_bytes, effective_bytes, target_bytes;
    uint64_t host_blob_bytes, host_internal_bytes, logical_resource_bytes;
    uint64_t mapped_alias_bytes;
    uint32_t pending, clamped, needs_reset, reserved;
} floe_ae_gpu_info;
FLOE_AE_API int floe_ae_gpu_set_budget(floe_ae_handle, uint64_t bytes);
FLOE_AE_API int floe_ae_gpu_get_info(floe_ae_handle, floe_ae_gpu_info *);
#ifdef __cplusplus
}
#endif
#endif
