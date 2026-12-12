import Foundation
#if canImport(Compression)
import Compression
#endif

/// Derives a faster initrd for the published November 22 resident boot pair.
/// The download, disk identity and original boot files remain the source of truth.
enum ARM64ResidentInitrd {
    private static let kernelSHA256 = "9c37ace54ef7e1919411fd912e9f34d6982ddd7f4c8ef3c8aee56f4c4d70db67"
    private static let compressedSHA256 = "ad0f154325ff9cdf4593396a9006ebc61c1e026f12f539b30c7b90a5d2b79117"
    private static let rawSHA256 = "566ad59fc9bd3a95a1a80956c7292537765bc248459a387961d269fa646babb9"
    private static let rawSize = 9_978_368

    struct BootPair: Equatable, Sendable {
        let kernel: ARM64VerifiedBootAsset
        let initrd: ARM64VerifiedBootAsset
    }

    private struct BootManifest: Decodable {
        struct Asset: Decodable {
            let bytes: Int
            let sha256: String
        }

        let schemaVersion: Int
        let imageID: String
        let stockKernelSHA256: String
        let stockInitrdSHA256: String
        let kernel: Asset
        let initrd: Asset
    }

    /// A replacement pair can be used only with the verified factory image
    /// and its exact original boot assets. The disk remains independently
    /// resolved and owned by the existing resident image preparer.
    static func builtInBootPair(
        imageID: String, kernel: ARM64VerifiedBootAsset?, initrd: ARM64VerifiedBootAsset?,
        in directory: URL? = Bundle.main.resourceURL?.appendingPathComponent("ResidentFastBoot", isDirectory: true)
    ) -> BootPair? {
        guard kernel?.sha256 == kernelSHA256, initrd?.sha256 == compressedSHA256,
              let directory, !Task.isCancelled else { return nil }
        let manifestURL = directory.appendingPathComponent("manifest.json")
        guard let manifestFile = try? FileHandle(forReadingFrom: manifestURL) else { return nil }
        defer { try? manifestFile.close() }
        guard let manifestData = try? manifestFile.read(upToCount: 16 * 1024 + 1),
              manifestData.count <= 16 * 1024,
              let manifest = try? JSONDecoder().decode(BootManifest.self, from: manifestData),
              manifest.schemaVersion == 1, manifest.imageID == imageID,
              manifest.stockKernelSHA256 == kernelSHA256, manifest.stockInitrdSHA256 == compressedSHA256 else { return nil }

        func asset(_ name: String, expected: BootManifest.Asset, maxBytes: Int) -> ARM64VerifiedBootAsset? {
            let url = directory.appendingPathComponent(name)
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            guard !Task.isCancelled, expected.bytes > 0, expected.bytes <= maxBytes,
                  let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  values.isSymbolicLink == false, values.fileSize == expected.bytes,
                  let bytes = try? Data(contentsOf: url, options: .mappedIfSafe),
                  bytes.count == expected.bytes, SHA256Hex.ofData(bytes) == expected.sha256 else { return nil }
            return ARM64VerifiedBootAsset(path: url.path, sha256: expected.sha256)
        }
        guard let fastKernel = asset("Image", expected: manifest.kernel, maxBytes: 96 * 1_048_576),
              let fastInitrd = asset("initrd.cpio", expected: manifest.initrd, maxBytes: 24 * 1_048_576) else { return nil }
        return BootPair(kernel: fastKernel, initrd: fastInitrd)
    }

    static func stage(
        verifiedArchive: Data, archive: ARM64VerifiedBootAsset,
        kernel: ARM64VerifiedBootAsset?, loadDriversInParallel: Bool, in directory: URL
    ) -> ARM64VerifiedBootAsset? {
        #if canImport(Compression)
        guard kernel?.sha256 == kernelSHA256,
              archive.sha256 == compressedSHA256, verifiedArchive.count == 3_361_825,
              !Task.isCancelled else { return nil }

        // This exact gzip member includes the original filename in its header.
        // The decompressed bytes must match the pin too.
        let headerBytes = 28
        let footerBytes = 8
        var raw = Data(count: rawSize + 1)
        let written = raw.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
            verifiedArchive.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                guard let targetStart = target.bindMemory(to: UInt8.self).baseAddress,
                      let sourceStart = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    targetStart, target.count, sourceStart.advanced(by: headerBytes),
                    source.count - headerBytes - footerBytes,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written == rawSize else { return nil }
        raw.removeLast()
        guard SHA256Hex.ofData(raw) == rawSHA256, !Task.isCancelled else { return nil }

        if loadDriversInParallel {
            // Linux accepts another newc archive after the first trailer.
            // This replaces just the regular /init file.
            appendEntry(named: "init", mode: 0o100755, inode: 1, contents: Data(initScript.utf8), to: &raw)
            appendEntry(named: "TRAILER!!!", mode: 0, inode: 2, contents: Data(), to: &raw)
        }
        let staged = directory.appendingPathComponent(".resident-fast-initrd.cpio")
        do {
            try raw.write(to: staged, options: .atomic)
            return ARM64VerifiedBootAsset(path: staged.path, sha256: SHA256Hex.ofData(raw))
        } catch {
            return nil
        }
        #else
        return nil
        #endif
    }

    private static func appendEntry(
        named name: String, mode: UInt32, inode: UInt32, contents: Data, to archive: inout Data
    ) {
        let fields: [UInt32] = [inode, mode, 0, 0, 1, 0, UInt32(contents.count),
                                0, 0, 0, 0, UInt32(name.utf8.count + 1), 0]
        archive.append(contentsOf: "070701".utf8)
        for value in fields {
            archive.append(contentsOf: String(format: "%08x", value).utf8)
        }
        archive.append(contentsOf: name.utf8)
        archive.append(0)
        archive.append(contentsOf: repeatElement(0, count: (4 - archive.count % 4) % 4))
        archive.append(contents)
        archive.append(contentsOf: repeatElement(0, count: (4 - archive.count % 4) % 4))
    }

    // Load the filesystem helpers and ext4 while the virtio devices initialize.
    // Preserve the dependency order within each driver group.
    private static let initScript = #"""
    #!/bin/busybox sh
    fail() {
        echo "FLOE_PROJECT_BOOT_FAILED $*" >/dev/console
        /bin/busybox --install -s /bin
        exec /bin/sh
    }
    /bin/busybox mount -t proc proc /proc || fail proc
    /bin/busybox mount -t sysfs sysfs /sys || fail sys
    /bin/busybox mount -t devtmpfs devtmpfs /dev || fail dev
    /bin/busybox mkdir -p /dev/pts
    /bin/busybox mount -t devpts devpts /dev/pts || fail devpts
    if [ -w /sys/devices/system/memory/auto_online_blocks ]; then
        echo online_kernel > /sys/devices/system/memory/auto_online_blocks || fail memory-online-policy
    fi
    load_modules() {
        for module do
            echo "FLOE_INSMOD $module"
            /bin/busybox insmod "$module" || return 1
        done
    }
    load_modules /lib/modules/0[2-6]-*.ko &
    filesystem_modules=$!
    load_modules /lib/modules/00-virtio_mmio.ko || fail /lib/modules/00-virtio_mmio.ko
    load_modules /lib/modules/8[0-4]-*.ko &
    gpu_modules=$!
    load_modules /lib/modules/8[5-9]-*.ko &
    media_modules=$!
    load_modules /lib/modules/07-*.ko /lib/modules/1[0-2]-*.ko &
    network_modules=$!
    load_modules /lib/modules/2[0-4]-*.ko &
    workspace_modules=$!
    load_modules /lib/modules/25-virtio_mem.ko /lib/modules/01-virtio_blk.ko || fail /lib/modules/disk-or-memory
    wait "$filesystem_modules" || fail /lib/modules/filesystem
    /bin/busybox mount -t ext4 /dev/vda /mnt || fail disk
    /bin/busybox mkdir -p /mnt/state
    /bin/busybox mount --bind /mnt/base /mnt/base || fail bind-base
    /bin/busybox mount -o remount,bind,ro /mnt/base || fail readonly-base
    printf 'nameserver 10.0.2.3\n' > /etc/resolv.conf
    export VN_PERF=no_async_mem_alloc
    export VK_DRIVER_FILES=/usr/share/vulkan/icd.d/virtio_icd.json
    export PATH=/usr/local/bin:/bin:/usr/bin:/sbin HOME=/root TERM=dumb
    /bin/busybox stty -F /dev/hvc0 raw -echo || fail control-tty
    wait "$gpu_modules" || fail /lib/modules/graphics
    wait "$media_modules" || fail /lib/modules/media
    wait "$network_modules" || fail /lib/modules/network
    wait "$workspace_modules" || fail /lib/modules/workspace
    echo FLOE_PROJECT_READY
    exec /usr/local/bin/floe-supervisord </dev/hvc0 >/dev/hvc0 2>/dev/console

    """#
}
