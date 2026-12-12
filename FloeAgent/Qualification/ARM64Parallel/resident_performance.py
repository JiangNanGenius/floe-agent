#!/usr/bin/env python3
"""Compare two ARM64 resident configurations on disposable copies of one guest disk."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
from statistics import median
import struct
import subprocess
import tempfile


FIRST = '''set -eu
test "$(cat /workspace/proof.txt)" = floe-performance-fixture
awk '/^MemTotal:/ { print "FLOE_BENCH_MEMTOTAL", $2 }' /proc/meminfo
printf 'FLOE_BENCH_WORKSPACE_OK\\n'
'''

WORKLOAD = '''set -eu
phase() { printf 'FLOE_BENCH_PHASE %s ' "$1"; cat /proc/uptime; }
phase begin
test "$(head -c 16777216 /dev/zero | sha256sum | cut -d ' ' -f 1)" = 080acf35a507ac9849cfcba47dc2ad83e01b75663a516279c8b9d243b719643e
phase checksum-stream
# The project root is an ext4-backed writable overlay, unlike its tmpfs /tmp.
dd if=/dev/zero of=/root/.floe-perf-fixture bs=1048576 count=8 conv=fsync status=none
phase disk-sync
test "$(sha256sum /root/.floe-perf-fixture | cut -d ' ' -f 1)" = 2daeb1f36095b44b318410b3f4e8b5d989dcc7bb023d1426c492dab0a3053e74
phase checksum-file
python3 - <<'PYTHON'
import pathlib, zlib
assert sum((i ^ (i >> 3)) % 97 for i in range(250000)) == 11998969
payload = pathlib.Path('/root/.floe-perf-fixture').read_bytes()
assert zlib.decompress(zlib.compress(payload)) == payload
PYTHON
phase python
printf 'FLOE_BENCH_WORKLOAD_OK\\n'
'''


def fields(*values):
    payload = [struct.pack('>I', len(values))]
    for value in values:
        raw = value.encode('utf-8')
        payload.append(struct.pack('>I', len(raw)))
        payload.append(raw)
    return b''.join(payload)


def frame(payload):
    return b'\x1e' + payload.encode('ascii') + b'\x1e\n'


def command(token, script):
    data = fields('/workspace', '', '/bin/sh', '-c', script)
    return b'\x1eFLOE-EXEC ' + token.encode('ascii') + b' ' + base64.b64encode(data) + b'\n'


def write_packets(directory):
    data = fields('/mnt/base', '/workspace', '0')
    chunk = base64.b64encode(data).decode('ascii')
    packets = {
        'open': frame(f'FLOE-PROJOPEN open performance 1 {len(data)} 1')
                + frame(f'FLOE-CHUNK open 0 {chunk}') + frame('FLOE-RUN open'),
        'first': command('first', FIRST),
        'load': command('load', WORKLOAD),
        'warm': command('warm', WORKLOAD.replace('FLOE_BENCH_WORKLOAD_OK', 'FLOE_BENCH_WARM_WORKLOAD_OK')),
        'close': frame('FLOE-PROJCLOSE close performance 1'),
    }
    for name, packet in packets.items():
        (directory / f'{name}.packet').write_bytes(packet)


def run(engine, kernel, initrd, cores, memory, directory, args):
    directory.mkdir()
    write_packets(directory)
    # The benchmark never opens its input disk writable. Each trial owns the
    # copy from creation through teardown, even if the engine fails to boot.
    with tempfile.TemporaryDirectory(prefix='disk-', dir=directory) as scratch:
        disk = Path(scratch) / 'fixture.ext4'
        copy = ['cp', '-c'] if os.uname().sysname == 'Darwin' else ['cp', '--sparse=always', '--reflink=auto']
        subprocess.run([*copy, str(args.disk), str(disk)], check=True)
        with (directory / 'engine.log').open('w') as diagnostics:
            result = subprocess.run([str(engine), str(args.firmware), str(kernel), str(initrd),
                                     str(disk), str(args.workspace), str(cores), str(memory), str(args.timeout)],
                                    cwd=directory, encoding='utf-8', stdout=subprocess.PIPE,
                                    stderr=diagnostics, timeout=args.timeout + 20, check=True)
    metrics = json.loads(result.stdout)
    if not 0 < metrics['engine'] < metrics['kernelInit'] < metrics['diskMount'] < metrics['supervisor'] < metrics['firstShell']:
        raise ValueError(f'Missing or out-of-order boot phase in {directory}')
    if min(metrics['ramPlugged'], metrics['workload'], metrics['warmWorkload']) <= 0:
        raise ValueError(f'Missing memory or workload measurement in {directory}')
    return metrics


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('baseline', 'candidate', 'kernel', 'initrd', 'firmware', 'disk', 'workspace', 'output'):
        parser.add_argument(f'--{name}', required=True, type=lambda value: Path(value).resolve())
    for name in ('candidate-kernel', 'candidate-initrd'):
        parser.add_argument(f'--{name}', type=lambda value: Path(value).resolve())
    parser.add_argument('--pairs', type=int, default=5)
    parser.add_argument('--timeout', type=int, default=240)
    parser.add_argument('--cores', type=int, choices=(2, 4), nargs='+', default=[4, 2])
    args = parser.parse_args()
    if args.pairs < 1 or not 0 < args.timeout <= 900:
        parser.error('Expected at least one pair and a timeout between 1 and 900 seconds')
    if bool(args.candidate_kernel) != bool(args.candidate_initrd):
        parser.error('Provide both candidate boot files together')
    if (args.workspace / 'proof.txt').read_text().strip() != 'floe-performance-fixture':
        parser.error('Expected the named synthetic proof file in the workspace')

    inputs = {'baseline': (args.baseline, args.kernel, args.initrd),
              'candidate': (args.candidate, args.candidate_kernel or args.kernel, args.candidate_initrd or args.initrd)}
    args.output.mkdir(parents=True)
    cases = {str(path): digest(path) for path in {args.firmware, args.disk, *inputs['baseline'], *inputs['candidate']}}
    (args.output / 'inputs.json').write_text(json.dumps({'sha256': cases, 'host': list(os.uname())}, indent=2) + '\n')
    samples = []
    for cores in args.cores:
        for pair in range(args.pairs):
            order = list(inputs) if pair % 2 == 0 else list(reversed(inputs))
            for case in order:
                directory = args.output / f'cores{cores}-pair{pair + 1}-{case}'
                metrics = run(*inputs[case], cores, 1024 if cores == 4 else 512, directory, args)
                sample = {'case': case, 'cores': cores, 'pair': pair + 1, **metrics}
                samples.append(sample)
                with (args.output / 'samples.jsonl').open('a') as evidence:
                    evidence.write(json.dumps(sample) + '\n')
                print(json.dumps(sample), flush=True)
        summary = {case: {metric: median(s[metric] for s in samples if s['cores'] == cores and s['case'] == case)
                          for metric in ('supervisor', 'firstShell', 'ramPlugged', 'workload', 'warmWorkload')}
                   for case in inputs}
        print(json.dumps({'cores': cores, 'medianSeconds': summary}), flush=True)


if __name__ == '__main__':
    main()
