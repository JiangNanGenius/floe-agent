Floe's optional resident boot pair matches the November 22, 2026 ARM64 image.
The kernel includes its normal early storage, network, and workspace drivers.
The packaged kernel config and manifest identify the exact shipped bytes.

Linux kernel and virtio-media corresponding source and build instructions
https://github.com/JiangNanGenius/floe-agent/tree/v1.8.99/FloeAgent/LinuxGuest/image/arm64
https://snapshot.debian.org/package/linux/6.12.107-1/

The stock guest source offer also covers the reused BusyBox, runner, and
supervisor files in the initial RAM filesystem.
https://github.com/JiangNanGenius/floe-agent/releases/tag/floe-linux-arm64-metal-20261122.1
