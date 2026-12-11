/* SPDX-License-Identifier: MPL-2.0 */
#include "../../ThirdParty/ARM64EMU/Bridge/runtime.c"
#include <assert.h>

static void create_file(const char *path, const void *bytes, size_t count) {
    int fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0600);
    assert(fd >= 0);
    assert(write(fd, bytes, count) == (ssize_t)count && close(fd) == 0);
}

int main(int argc, char **argv) {
    assert(argc == 5);
    const u8 branch[] = {0, 0, 0, 0x14}; /* b . */
    const u8 initrd[] = {0xA5, 0x5A, 0x11, 0x29};
    u8 image[64] = {0};
    memcpy(image, branch, sizeof branch);
    image[10] = 8; /* text_offset = 0x80000 */
    image[17] = 1; /* image_size = 256 */
    memcpy(image + 56, "ARM\x64", 4);
    create_file(argv[1], branch, sizeof branch);
    create_file(argv[2], image, sizeof image);
    create_file(argv[3], initrd, sizeof initrd);
    image[56] = 0;
    create_file(argv[4], image, sizeof image);

    floe_ae_config_v4 config = {0};
    floe_ae_config *machine = &config.v3.v2.machine;
    *machine = (floe_ae_config){
        .abi_version = FLOE_AE_ABI_VERSION, .struct_size = sizeof config,
        .ram_mib = 16, .requested_vcpus = 4, .firmware_path = argv[1],
        .kernel_path = argv[2], .initrd_path = argv[3], .command_line = "rdinit=/init",
    };
    config.v3.v2.devices.struct_size = sizeof(floe_ae_devices_config);
    config.v3.memory.struct_size = sizeof(floe_ae_memory_config);
    machine->reserved[0] = FLOE_AE_BOOT_LINUX_DIRECT;

    floe_ae_handle handle;
    assert(floe_ae_create(machine, &handle) == FLOE_AE_OK);
    Machine *guest = &live->machine;
    const u64 entry = RAM_BASE + 0x280000;
    const u64 initrd_start = RAM_BASE + 0x400000;
    assert(guest->boot_linux_direct && guest->cpu.pc == entry && guest->cpu.x[0] == RAM_BASE);
    assert(guest->cpu.x[1] == 0 && guest->cpu.x[2] == 0 && guest->cpu.x[3] == 0);
    assert(machine_cpu(guest, 3)->power == CPU_POWER_OFF);
    u8 recovered[sizeof initrd] = {0};
    phys_read_blk(guest, initrd_start, recovered, sizeof recovered);
    assert(!memcmp(recovered, initrd, sizeof recovered));

    /* Model a guest overwriting the previous boot RAM before a warm reset. */
    phys_write(guest, initrd_start, 1, 0);
    machine_reset(guest, FLASH_BASE, 1);
    assert(!guest->host_error && guest->cpu.pc == entry && guest->cpu.x[0] == RAM_BASE);
    phys_read_blk(guest, initrd_start, recovered, sizeof recovered);
    assert(!memcmp(recovered, initrd, sizeof recovered));
    assert(floe_ae_destroy(handle) == FLOE_AE_OK);

    machine->kernel_path = argv[4];
    assert(floe_ae_create(machine, &handle) == FLOE_AE_OK);
    assert(!live->machine.boot_linux_direct && live->machine.cpu.pc == FLASH_BASE);
    assert(floe_ae_destroy(handle) == FLOE_AE_OK);
    puts("ARM64_DIRECT_LINUX_BOOT_OK");
}
