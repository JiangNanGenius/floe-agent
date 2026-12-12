#!/usr/bin/env python3
"""Stage a matched ARM64 boot pair without repacking or editing the resident disk."""
import argparse
from dataclasses import dataclass
import gzip
import hashlib
import json
from pathlib import Path
import re
import stat
import subprocess


IMAGE_ID = 'floe-debian13-arm64-metal-resident-20261122-v1'
STOCK_KERNEL = '9c37ace54ef7e1919411fd912e9f34d6982ddd7f4c8ef3c8aee56f4c4d70db67'
STOCK_INITRD = 'ad0f154325ff9cdf4593396a9006ebc61c1e026f12f539b30c7b90a5d2b79117'
MODULES = {
    '25-virtio_mem.ko': 'virtio_mem.ko',
    '80-drm.ko': 'drm.ko',
    '81-drm_kms_helper.ko': 'drm_kms_helper.ko',
    '82-drm_shmem_helper.ko': 'drm_shmem_helper.ko',
    '83-virtio_dma_buf.ko': 'virtio_dma_buf.ko',
    '84-virtio-gpu.ko': 'virtio-gpu.ko',
    '85-mc.ko': 'mc.ko',
    '86-videobuf2-common.ko': 'videobuf2-common.ko',
    '87-videobuf2-memops.ko': 'videobuf2-memops.ko',
    '88-videodev.ko': 'videodev.ko',
    '89-virtio-media.ko': 'virtio-media.ko',
}
BUILT_INS = ('VIRTIO_MMIO', 'VIRTIO_BLK', 'VIRTIO_NET', 'EXT4_FS', 'NET_9P_VIRTIO', '9P_FS', 'OVERLAY_FS')
SIGNATURE_MARKER = b'~Module signature appended~\n'


@dataclass
class Entry:
    header: list[int]
    data: bytes


def aligned(value):
    return (value + 3) & ~3


def read_cpio(raw):
    files = {}
    offset = 0
    while offset + 110 <= len(raw):
        header = raw[offset:offset + 110]
        if header[:6] != b'070701':
            raise ValueError('Expected a newc boot archive')
        values = [int(header[index:index + 8], 16) for index in range(6, 110, 8)]
        tail = offset + 110 + values[11]
        name = raw[offset + 110:tail - 1].decode('ascii')
        begin = aligned(tail)
        end = begin + values[6]
        if not values[11] or tail > len(raw) or raw[tail - 1] != 0 or end > len(raw) or name in files:
            raise ValueError('Malformed boot archive member')
        if name == 'TRAILER!!!':
            return files
        files[name] = Entry(values, raw[begin:end])
        offset = aligned(end)
    raise ValueError('Missing boot archive trailer')


def write_cpio(files):
    out = bytearray()
    files = dict(files, **{'TRAILER!!!': Entry([0] * 13, b'')})
    for name, item in files.items():
        encoded = name.encode('ascii') + b'\0'
        header = item.header.copy()
        header[6], header[11] = len(item.data), len(encoded)
        out.extend(b'070701' + b''.join(f'{value:08x}'.encode('ascii') for value in header))
        out.extend(encoded)
        out.extend(b'\0' * (aligned(len(out)) - len(out)))
        out.extend(item.data)
        out.extend(b'\0' * (aligned(len(out)) - len(out)))
    return bytes(out)


def stamp(data):
    return {'bytes': len(data), 'sha256': hashlib.sha256(data).hexdigest()}


def signed_module(module, build, modules, kernel_release, strip):
    unsigned = module.read_bytes()
    if unsigned[:4] != b'\x7fELF' or int.from_bytes(unsigned[18:20], 'little') != 183:
        raise ValueError(f'{module.name} is not an ARM64 module')
    if not re.search(rb'\x00vermagic=' + re.escape(kernel_release.encode('ascii')) + rb' ', unsigned):
        raise ValueError(f'{module.name} does not match {kernel_release}')
    if unsigned.endswith(SIGNATURE_MARKER):
        raise ValueError(f'Expected the unsigned object from this build for {module.name}')
    path = modules / module.name
    path.write_bytes(unsigned)
    subprocess.run([strip, '--strip-debug', str(path)], check=True)
    stripped = path.read_bytes()
    subprocess.run([str(build / 'scripts/sign-file'), 'sha256', str(build / 'certs/signing_key.pem'),
                    str(build / 'certs/signing_key.x509'), str(path)], check=True)
    signed = path.read_bytes()
    if not signed.endswith(SIGNATURE_MARKER) or not signed.startswith(stripped):
        raise ValueError(f'Unable to verify signature attachment for {module.name}')
    return signed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('stock-initrd', 'build-dir', 'media-module', 'scratch', 'output'):
        parser.add_argument(f'--{name}', required=True, type=lambda value: Path(value).resolve())
    parser.add_argument('--strip', default='aarch64-linux-gnu-strip')
    args = parser.parse_args()
    archive = args.stock_initrd.read_bytes()
    if stamp(archive)['sha256'] != STOCK_INITRD:
        raise ValueError('Input initrd does not match the pinned resident image')
    config = (args.build_dir / '.config').read_bytes()
    for symbol in (*BUILT_INS, 'MODULE_SIG'):
        if f'CONFIG_{symbol}=y'.encode('ascii') not in config.splitlines():
            raise ValueError(f'Missing built-in configuration {symbol}')
    release = (args.build_dir / 'include/config/kernel.release').read_text().strip()
    if not re.fullmatch(r'6\.12\.107-floe-boot[1-9][0-9]*', release):
        raise ValueError('Unexpected kernel release')
    kernel = (args.build_dir / 'arch/arm64/boot/Image').read_bytes()
    if len(kernel) < 64 or kernel[56:60] != b'ARM\x64':
        raise ValueError('Expected an uncompressed ARM64 Linux Image')
    files = read_cpio(gzip.decompress(archive))
    original_entries = {name: files.pop(name) for name in list(files) if name.endswith('.ko')}
    args.scratch.mkdir()
    for name, original in MODULES.items():
        source = args.media_module if original == 'virtio-media.ko' else tuple(args.build_dir.glob(f'drivers/**/{original}'))
        if not isinstance(source, Path):
            source, = source
        key = 'lib/modules/' + name
        files[key] = Entry(original_entries[key].header, signed_module(source, args.build_dir, args.scratch, release, args.strip))
    init = Path(__file__).with_name('fast-resident-init').read_bytes()
    if not stat.S_ISREG(files['init'].header[1]):
        raise ValueError('Expected a regular init program')
    files['init'].data = init
    initrd = write_cpio(files)
    if len(initrd) > 24 * 1024 * 1024 or len(kernel) > 96 * 1024 * 1024:
        raise ValueError('Built-in boot assets exceed the application size bounds')
    args.output.mkdir()
    (args.output / 'Image').write_bytes(kernel)
    (args.output / 'initrd.cpio').write_bytes(initrd)
    (args.output / 'kernel.config').write_bytes(config)
    manifest = {'schemaVersion': 1, 'imageID': IMAGE_ID, 'kernelRelease': release,
                'stockKernelSHA256': STOCK_KERNEL, 'stockInitrdSHA256': STOCK_INITRD,
                'kernel': stamp(kernel), 'initrd': stamp(initrd), 'config': stamp(config)}
    (args.output / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
    print(json.dumps(manifest))


if __name__ == '__main__':
    main()
