#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Build the read-only text CLI index from the same catalog and eligibility rules as GTK."""

import hashlib
import json
from pathlib import Path
import sys

BASE = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(BASE / "Desktop"), str(BASE / "Device")]
import provider_catalog


def stage(source, dest):
    raw = source.read_bytes()
    desktop = dest / "Desktop/ProviderCatalog.json"
    if desktop.exists() and desktop.read_bytes() != raw:
        raise ValueError("Desktop and CLI catalogs differ")
    entries = provider_catalog.load(source)
    if not entries or source.read_bytes() != raw:
        raise ValueError("Invalid or changed provider catalog")
    providers = json.loads(raw)["providers"]
    if len(providers) != len(entries):
        raise ValueError("Catalog entry count mismatch")
    rows = []
    for row, entry in zip(providers, entries):
        if not entry.candidates:
            continue
        # FloeLinuxChatWorkload uses a complete endpoint, not a device base URL.
        if entry.protocol == "chat":
            api, path = "openai", "/chat/completions"
        elif entry.protocol == "anthropic":
            api, path = "anthropic", "/v1/messages"
        else:
            continue
        rows.append(dict(id=row["presetID"], name=entry.name, aliases=row["aliases"], api=api,
                         endpoint=entry.url.rstrip("/") + path, models=entry.candidates))
    payload = dict(version=1, sourceSHA256=hashlib.sha256(raw).hexdigest(), providers=rows)
    data = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode() + b"\n"
    if not rows or len(data) > 1024 * 1024:
        raise ValueError("Empty or oversized CLI catalog")
    target = dest / "cli-providers.json"
    with target.open("xb") as out:
        out.write(data)
    target.chmod(0o644)


if __name__ == "__main__":
    stage(BASE.parent / "FloeAgent/FloeApp/Resources/ProviderCatalog.json", Path(sys.argv[1]))
