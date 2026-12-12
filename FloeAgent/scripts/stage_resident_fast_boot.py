#!/usr/bin/env python3
"""Stage the pinned, qualified resident boot assets in the device bundle."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import zipfile


REPO = 'JiangNanGenius/floe-agent'
LIMITS = {'Image': 96 * 1024**2, 'initrd.cpio': 24 * 1024**2, 'kernel.config': 1024**2,
          'manifest.json': 16 * 1024}
IMAGE = 'floe-debian13-arm64-metal-resident-20261122-v1'


def sha256(path):
    with path.open('rb') as file:
        return hashlib.file_digest(file, 'sha256').hexdigest()


def gh(*arguments, **options):
    return subprocess.run(['gh', *arguments], check=True, **options)


def obtain_archive(pin, scratch):
    artifact = pin['artifact']
    endpoint = f'repos/{REPO}/actions/artifacts/{artifact["id"]}'
    query = subprocess.run(['gh', 'api', endpoint], capture_output=True, text=True)
    use_release = '(HTTP 404)' in query.stderr
    if not use_release:
        query.check_returncode()
        current = json.loads(query.stdout)
        if (current['id'], current['name'], current['digest'], current['size_in_bytes'],
                current['workflow_run']['id'], current['workflow_run']['head_sha']) != (
                artifact['id'], artifact['name'], 'sha256:' + artifact['sha256'], artifact['bytes'],
                artifact['run'], artifact['source']):
            raise ValueError('Current boot artifact does not match its pinned Actions receipt')
        use_release = current['expired']

    if use_release:
        # The immutable public IPA retains the same qualified pair after
        # Actions retention expires. All four entries are checked below.
        release = pin['retainedRelease']
        archive = scratch / 'retained.ipa'
        gh('release', 'download', release['tag'], '--repo', REPO, '--pattern', release['asset'],
           '--output', str(archive))
        return archive, 'Payload/Floe Agent.app/ResidentFastBoot/'

    archive = scratch / 'actions.zip'
    with archive.open('xb') as output:
        gh('api', endpoint + '/zip', stdout=output)
    if archive.stat().st_size != artifact['bytes'] or sha256(archive) != artifact['sha256']:
        raise ValueError('Downloaded boot artifact does not match the pinned transport')
    return archive, ''


def unpack(archive, prefix, scratch):
    with zipfile.ZipFile(archive) as zipped:
        for name, limit in LIMITS.items():
            entries = [entry for entry in zipped.infolist() if entry.filename == prefix + name]
            if len(entries) != 1 or not 0 < entries[0].file_size <= limit:
                raise ValueError(f'Missing, duplicate or oversized boot asset {name}')
            (scratch / name).write_bytes(zipped.read(entries[0]))


def verify(scratch, manifest_hash):
    for name, limit in LIMITS.items():
        path = scratch / name
        if path.is_symlink() or not path.is_file() or not 0 < path.stat().st_size <= limit:
            raise ValueError(f'Missing, invalid or oversized boot asset {name}')
    manifest_path = scratch / 'manifest.json'
    if sha256(manifest_path) != manifest_hash:
        raise ValueError('Boot asset manifest hash differs')
    manifest = json.loads(manifest_path.read_text())
    if (manifest['schemaVersion'], manifest['imageID']) != (1, IMAGE):
        raise ValueError('Boot pair does not match the supported resident image')
    for key, name in (('kernel', 'Image'), ('initrd', 'initrd.cpio'), ('config', 'kernel.config')):
        path = scratch / name
        if (path.stat().st_size, sha256(path)) != (manifest[key]['bytes'], manifest[key]['sha256']):
            raise ValueError(f'Boot asset integrity check failed for {name}')
    return manifest['kernelRelease']


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--destination', required=True, type=Path)
    args = parser.parse_args()
    destination = args.destination.resolve(strict=True)
    pin = json.loads((destination / 'artifact-pin.json').read_text())
    if pin['schemaVersion'] != 1 or not re.fullmatch(r'[a-f0-9]{64}', pin['manifestSHA256']):
        raise ValueError('Invalid resident boot artifact pin')
    try:
        release = verify(destination, pin['manifestSHA256'])
    except ValueError:
        pass
    else:
        print(f'Verified the already staged resident boot pair {release}.')
        return
    with tempfile.TemporaryDirectory(prefix='resident-fast-boot-', dir=destination) as folder:
        scratch = Path(folder)
        archive, prefix = obtain_archive(pin, scratch)
        unpack(archive, prefix, scratch)
        release = verify(scratch, pin['manifestSHA256'])
        for name in ('Image', 'initrd.cpio', 'kernel.config', 'manifest.json'):
            os.replace(scratch / name, destination / name)
        print(f'Staged verified resident boot pair {release}.')


if __name__ == '__main__':
    main()
