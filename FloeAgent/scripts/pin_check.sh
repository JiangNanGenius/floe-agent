#!/bin/bash
# pin_check.sh — Verify Package.resolved matches the exact pins declared in
# Package.swift and has not drifted. Dependency pinning is a supply-chain
# control; silent drift fails CI.
set -euo pipefail

cd "$(dirname "$0")/.."

python3 ThirdParty/Citadel/floe_vendor_check.py

if [ ! -f Package.resolved ]; then
    echo "error: Package.resolved missing; run 'swift package resolve' and commit it" >&2
    exit 1
fi

# Every pin must be immutable: either an exact semantic version or a commit
# revision. Branch pins are intentionally rejected.
python3 - <<'PY'
import json, subprocess, sys
sys.path.insert(0, "scripts")
from resolved_pins import (
    application_local_pins, application_pins, resolved_pins, verify_resolution,
)

with open("Package.resolved") as f:
    resolved = json.load(f)

pins = resolved_pins(resolved)
committed = json.loads(subprocess.check_output(
    ["git", "show", "HEAD:FloeAgent/Package.resolved"], text=True))
with open("project.yml") as f:
    project = f.read()
app_pins = application_pins(project)
local_pins = application_local_pins(project, ".")
pins = verify_resolution(pins, resolved_pins(committed), app_pins, local_pins)
errors = []
for pin in pins:
    state = pin.get("state", {})
    if "version" not in state and "revision" not in state:
        errors.append(f"{pin.get('identity')}: not pinned to a version or revision ({state})")
    if "branch" in state and "revision" not in state:
        errors.append(f"{pin.get('identity')}: branch pins are mutable ({state})")

if errors:
    print("error: unpinned dependencies found:", file=sys.stderr)
    for e in errors:
        print(f"  - {e}", file=sys.stderr)
    sys.exit(1)

print(f"pin_check OK: {len(pins)} dependencies pinned to versions or revisions")
PY
