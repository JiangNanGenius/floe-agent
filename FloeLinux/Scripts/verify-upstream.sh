#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# Read-only identity check for the exact upstream sources in this package.
set -eu
cd "$(dirname "$0")/.."
exec /usr/bin/python3 - <<'PY'
import hashlib
import json
from pathlib import Path

package = Path.cwd()
repository = package.parent
manifest = json.loads((package / 'Sources/UPSTREAM.json').read_text())
declared = set()
failed = False
for group in manifest['slices']:
    for entry in group['files']:
        link = package / entry['path']
        upstream = repository / entry['upstream']
        declared.add(link)
        try:
            if not link.is_symlink() or link.resolve(strict=True) != upstream.resolve(strict=True):
                raise ValueError('link target does not match upstream')
            if hashlib.sha256(link.read_bytes()).hexdigest() != entry['sha256']:
                raise ValueError('content hash differs from manifest')
        except (OSError, ValueError) as error:
            print(f"FAIL [{group['target']}] {entry['path']}: {error}")
            failed = True
        else:
            print(f"OK [{group['target']}] {entry['path']}")
    for link in (package / 'Sources' / group['target']).glob('*.swift'):
        if link not in declared:
            print(f'UNDECLARED {link.relative_to(package)}')
            failed = True
print(f'checked={len(declared)}')
raise SystemExit(1 if failed else 0)
PY
