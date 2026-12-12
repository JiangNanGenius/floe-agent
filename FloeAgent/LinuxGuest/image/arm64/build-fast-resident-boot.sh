#!/usr/bin/env bash
# Build a candidate boot pair from the exact Debian source and stock config.
set -euo pipefail

if [[ $# != 5 ]]; then
    printf 'Usage: %s SOURCE_DEB STOCK_IMAGE_DEB STOCK_INITRD SCRATCH OUTPUT\n' "$0" >&2
    exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
source_deb=$(realpath "$1")
image_deb=$(realpath "$2")
stock_initrd=$(realpath "$3")
scratch=$(realpath -m "$4")
output=$(realpath -m "$5")
if [[ -e "$scratch" || -e "$output" ]]; then
    printf 'Choose new scratch and output directories.\n' >&2
    exit 2
fi
mkdir -p "$scratch/build" "$scratch/media"
printf '%s  %s\n' '775b9ef84d7fa7927ccebfec33fbbe9aeb2482ebf9a92c771aafd33fb6e2ee27' "$source_deb" \
    '20c92f3f97dd466e0400a6fcb792bde85af842fbb5e8b471370065e3de9d9fc9' "$image_deb" | sha256sum --check
dpkg-deb --fsys-tarfile "$image_deb" | tar -xOf - ./boot/config-6.12.107+deb13-arm64 > "$scratch/build/.config"
dpkg-deb --fsys-tarfile "$source_deb" | tar -xOf - ./usr/src/linux-source-6.12.tar.xz | tar -xJf - -C "$scratch"
source_path="$scratch/linux-source-6.12"
build="$scratch/build"

# localmodconfig drops modular hardware unrelated to this image. The list
# includes each stock dependency before the boot-critical subset becomes built-in.
printf 'Module Size Used by\n' > "$scratch/guest-modules"
modules=(virtio_mmio virtio_blk crc32c_generic crc16 mbcache jbd2 ext4 virtio_rng failover net_failover virtio_net
         netfs 9pnet 9p 9pnet_virtio overlay virtio_mem drm drm_kms_helper drm_shmem_helper virtio_dma_buf
         virtio_gpu mc videobuf2_common videobuf2_memops videodev)
printf '%s 0 0\n' "${modules[@]}" >> "$scratch/guest-modules"
kernel_make=(make -C "$source_path" "O=$build" ARCH=arm64 "CROSS_COMPILE=${FLOE_KERNEL_CROSS_COMPILE:-aarch64-linux-gnu-}"
             "CC=${FLOE_KERNEL_CC:-aarch64-linux-gnu-gcc}")
"${kernel_make[@]}" "LSMOD=$scratch/guest-modules" localmodconfig
configuration=("$source_path/scripts/config" --file "$build/.config")
builtins=(VIRTIO_MMIO VIRTIO_BLK VIRTIO_MEM CRYPTO_CRC32C CRC16 FS_MBCACHE JBD2 EXT4_FS HW_RANDOM_VIRTIO
          FAILOVER NET_FAILOVER VIRTIO_NET NETFS_SUPPORT NET_9P NET_9P_VIRTIO 9P_FS OVERLAY_FS)
for symbol in "${builtins[@]}"; do
    "${configuration[@]}" --enable "$symbol"
done
"${configuration[@]}" --set-str LOCALVERSION '-floe-boot2' --disable LOCALVERSION_AUTO \
    --enable DEBUG_INFO_NONE --disable DEBUG_INFO_BTF --disable DEBUG_INFO_BTF_MODULES \
    --set-str MODULE_SIG_KEY certs/signing_key.pem --enable MODULE_SIG_ALL
"${kernel_make[@]}" olddefconfig
for symbol in "${builtins[@]}"; do
    grep -xq "CONFIG_${symbol}=y" "$build/.config"
done

export KBUILD_BUILD_USER=floe KBUILD_BUILD_HOST=floe KBUILD_BUILD_TIMESTAMP='Sat Aug 29 20:35:43 UTC 2026'
"${kernel_make[@]}" "-j${FLOE_KERNEL_BUILD_JOBS:-6}" Image modules
cp -R "$here/../../virtio-media/driver/." "$scratch/media/"
"${kernel_make[@]}" "-j${FLOE_KERNEL_BUILD_JOBS:-6}" "M=$scratch/media" modules
python3 -B "$here/package-fast-resident-boot.py" --stock-initrd "$stock_initrd" --build-dir "$build" \
    --media-module "$scratch/media/virtio-media.ko" --scratch "$scratch/signed-modules" --output "$output" \
    --strip "${FLOE_KERNEL_CROSS_COMPILE:-aarch64-linux-gnu-}strip"
