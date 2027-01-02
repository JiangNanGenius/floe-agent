#!/usr/bin/env python3
"""Build manifest/sources.json for FloeWindows/Core.

The manifest lists, per SwiftPM target, the exact upstream source files that
prepare.py copies into Generated/. Selection policy (Main directive
2026-12-23, "minimum buildable Windows core"):

  1. Start from entry authorities (the provider wire adapters + shared
     models + runtime loop + persistence authority).
  2. Grow by cross-module reachability over distinctive declared symbols
     (>=5 chars, non-generic names), with extension-attraction: a file that
     extends a reached type is kept.
  3. Everything not reached is excluded (app/UI/storage-domain code that is
     either Apple-only or irrelevant to the headless core). Files the
     Android overlay proved but nothing references (e.g. screen-share,
     storage-census) stay out of v1; re-add on demand with a patch site.

Every emitted file is pinned to the SHA-256 of the current upstream bytes;
prepare.py fails closed when upstream drifts. Documented Windows patch
sites are attached to the entries that need them (see Patches/ and
PROVENANCE.md).

Usage: python3 tools/build_manifest.py
Writes: manifest/sources.json (deterministic; stable key order).
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import sys

CORE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ROOT = os.path.dirname(os.path.dirname(CORE))
UP = os.path.join(ROOT, "FloeAgent", "Sources")
VEND = os.path.join(ROOT, "FloeAndroid", "shared", "Sources")

MODULES = ["FloeCore", "FloeModels", "FloeTools", "FloeSecurity",
           "FloePersistence", "FloeProviders", "FloeAgentRuntime"]

# Authorities the headless core wires directly (host entry points).
ENTRY = {
    "FloeProviders": ["ProviderAdapter.swift", "ProviderAdapterFactory.swift",
                      "Wire/OpenAIChatCompletions.swift", "Wire/OpenAIResponses.swift",
                      "Wire/AnthropicMessages.swift", "WireTranslator.swift",
                      "SSE/SSEParser.swift", "SSE/SSEEvent.swift"],
    "FloeAgentRuntime": ["AgentRuntime.swift", "ConversationRunService.swift",
                         "Harness.swift", "ToolDiscovery.swift", "AgentCheckpoint.swift"],
    "FloeTools": ["AgentTool.swift", "ToolContext.swift", "ToolRunnerRegistry.swift",
                  "ToolCatalog.swift", "DelegateTool.swift"],
    "FloePersistence": ["DatabaseManager.swift", "ConversationStore.swift",
                        "DeviceConversationHistory.swift"],
    "FloeSecurity": ["ApprovalPolicy.swift", "DeterministicLocalApprovalPolicy.swift"],
    "FloeCore": ["FloeError.swift", "FloeLogger.swift", "ProviderProfile.swift"],
    "FloeModels": ["AgentEvent.swift", "AgentThread.swift", "ToolCall.swift"],
}

# Names too generic to serve as reachability evidence (nested-type noise).
GENERIC = set("""
CodingKeys Kind Status State Action Payload Phase Level Storage Value Item Result Error Request
Response Config Context Record Entry Row Mode Type Data Summary Snapshot Page Bounds Failure
Receipt Directive Facts Event Example Criterion Step Progress Reservation Outcome Resolution
Prompt Registry Arguments ToolCall Retained Int Violation Code Token Decoded Output Account Frozen
Message Content Element Iterator Node Edge Cell View Style Theme Font Color Size Point Rect Insets
Alignment Spacing Anchor Path Shape Text Image Icon Label Title Subtitle Body Header Footer Section
Group Stack List Grid Column Source Target Destination Origin Input Change Delta Diff Patch Hunk
Segment Range Index Cursor Selection Query Filter Sort Order Limit Offset Update Delete Insert
Replace Rename Move Copy Link Unlink Mount Unmount Upload Download Transfer Stream Buffer Channel
Port Host Peer Client Server Session Connection Pipeline Queue Job Task Work Worker Runner Driver
Engine Stage Run Batch Set Map Table Tree Graph Log Ledger Journal History Timeline Schedule Plan
Goal Metric Meter Gauge Counter Timer Clock Date Time Duration Interval Period Window Zone Locale
Language Region Country Currency Money Price Cost Rate Ratio Percent Score Grade Rank Tier Class
Category Variant Option Choice Flag Switch Toggle Setting Preference Property Attribute Field Column
Key Name ID UUID Hash Digest Checksum Signature Seal Stamp Tag Mark Note Comment Description Details
Metadata Envelope Package Bundle Resource Asset File Folder Directory Path URL URI Reference Pointer
Handle Descriptor Slot Lease Lock Mutex Semaphore Signal Notification Alert Warning Info Debug Trace
Audit Policy Rule Grant Deny Allow Permit Role Scope Realm Domain Tenant User Owner Member Admin
Guest Visitor Anonymous Identity Profile Persona Actor Agent Bot Device Machine Cluster Fleet Pool
Cloud Edge Core Shell Tension Tuner Planner Selector Collector Emitter Observer Listener Publisher
Subscriber Transformer Validator Parser Encoder Decoder Serializer Deserializer Codec Cipher Suite
DiffItem ChangeSet Snapshotter Symbol Location Span RegionKind TextStyle DisplayKind LayoutKind Axis
Unit LogSink Void Never AnyObject Sendable Hashable Codable Decodable Encodable Equatable Comparable
""".split())

DECL = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s*)*"
    r"(?:(?:public|internal|fileprivate|private|open|final|indirect|dynamic)\s+)*"
    r"(struct|class|enum|actor|protocol|extension)\s+([A-Za-z_][A-Za-z0-9_]*)")
IDENT = re.compile(r"\b[A-Za-z_][A-Za-z0-9_]*\b")


def all_upstream_files(mod: str) -> list[str]:
    out = []
    mdir = os.path.join(UP, mod)
    for dirpath, _, files in os.walk(mdir):
        for f in sorted(files):
            if f.endswith(".swift"):
                out.append(os.path.relpath(os.path.join(dirpath, f), mdir))
    return sorted(out)


def symbols_of(path: str) -> tuple[set[str], set[str]]:
    decls: set[str] = set()
    exts: set[str] = set()
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            m = DECL.match(line)
            if m:
                name = m.group(2)
                if name in GENERIC or len(name) < 5:
                    continue
                (exts if m.group(1) == "extension" else decls).add(name)
    return decls, exts


def reachability() -> dict[str, list[str]]:
    files = {m: all_upstream_files(m) for m in MODULES}
    included: dict[str, set[str]] = {}
    for m in MODULES:
        included[m] = set(ENTRY.get(m, [])) & set(files[m])

    id_tokens: dict[tuple[str, str], set[str]] = {}
    for m in MODULES:
        for rel in files[m]:
            with open(os.path.join(UP, m, rel), encoding="utf-8", errors="replace") as fh:
                id_tokens[(m, rel)] = set(IDENT.findall(fh.read()))

    for _round in range(24):
        # Identifier tokens of every currently-included file, flattened once
        # for fast membership checks against candidate declarations.
        included_tokens: set[str] = set()
        for m in MODULES:
            for rel in included[m]:
                included_tokens |= id_tokens[(m, rel)]

        # Symbols declared by included files and referenced from included
        # files (used only for the extension-attraction step below).
        sym2file: dict[str, set[tuple[str, str]]] = {}
        for m in MODULES:
            for rel in included[m]:
                decls, _ = symbols_of(os.path.join(UP, m, rel))
                for s in decls:
                    sym2file.setdefault(s, set()).add((m, rel))
        referenced: set[tuple[str, str]] = set()
        for s, declfiles in sym2file.items():
            if any(s in id_tokens[(m, rel)] for (m, rel) in declfiles):
                # referenced at least by its own declaring file; fine
                pass
            if s in included_tokens:
                referenced |= declfiles
        declared = set().union(*sym2file.values()) if sym2file else set()
        added = False
        for m in MODULES:
            for rel in files[m]:
                if rel in included[m]:
                    continue
                decls, exts = symbols_of(os.path.join(UP, m, rel))
                keep = False
                # Declares a symbol that some included file names.
                if decls & included_tokens:
                    keep = True
                if not keep:
                    for s in exts:
                        df = sym2file.get(s, set())
                        if df and (df & referenced or df & declared):
                            keep = True
                            break
                if not keep and not decls and not exts:
                    # No distinctive declarations: pure member-extension or
                    # value-only file; keep for safety (cheap on both
                    # platforms, protects against member-level references
                    # the symbol scan cannot see).
                    keep = True
                if keep:
                    included[m].add(rel)
                    added = True
        if not added:
            break
    return {m: sorted(included[m]) for m in MODULES}


def sha256_of(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


# Documented Windows patch sites (see PROVENANCE.md). Attached per file.
PATCHES: dict[str, list[str]] = {
    "FloeProviders/ProviderAdapter.swift": [
        "windows-transport-import",
        "windows-bounded-http",
        "windows-provider-transport",
        "windows-sse-pump",
    ],
    "FloeTools/MCPRemoteToolSource.swift": ["windows-mcp-corelibs"],
    "FloePersistence/ConversationStore.swift": ["windows-crypto-import"],
    "FloeTools/ChatInlineContentCatalog.swift": ["windows-inline-catalog"],
    "FloeTools/RunOutputSnapshotStore.swift": ["windows-runoutput-snapshot"],
    "FloeAgentRuntime/ToolResultCaptureStore.swift": ["windows-tool-capture"],
    "FloeCore/DesignFreezeRegistry.swift": ["windows-design-freeze"],
    "FloeCore/ASRConfiguration.swift": ["windows-network-import"],
    "FloeProviders/Speech/AlibabaSpeechAdapter.swift": ["windows-network-import"],
    "FloeProviders/Speech/OpenAITranscriptionAdapter.swift": ["windows-network-import"],
    "FloeCore/WidgetTaskSnapshot.swift": ["windows-no-app-group"],
    "FloeCore/DesignCanvasMetadata.swift": ["windows-json-bool"],
    "FloeProviders/Speech/SpeechTransport.swift": ["windows-json-number"],
    "GRDB/Core/DispatchQueueActor.swift": ["grdb-dispatch-flags"],
    "GRDB/Core/Support/Foundation/NSString.swift": ["grdb-windows-corelibs"],
    "GRDB/Core/Support/Foundation/Date.swift": ["grdb-windows-corelibs"],
    "GRDB/Core/Support/Foundation/Decimal.swift": ["grdb-windows-corelibs"],
    "GRDB/Core/Support/Foundation/NSData.swift": ["grdb-windows-corelibs"],
}


def main() -> int:
    included = reachability()
    targets: dict[str, dict] = {}

    for m in MODULES:
        entries = []
        for rel in included[m]:
            src = os.path.join(UP, m, rel)
            entries.append({
                "src": f"FloeAgent/Sources/{m}/{rel}",
                "dest": f"Sources/{m}/{rel}",
                "sha256": sha256_of(src),
                "patches": PATCHES.get(f"{m}/{rel}", []),
            })
        targets[m] = {"files": entries}

    reviewer = "FloeAgent/FloeApp/Remote/ApprovalModelBackend.swift"
    targets["FloeApproval"] = {"files": [{
        "src": reviewer, "dest": "Sources/FloeApproval/ApprovalModelBackend.swift",
        "sha256": sha256_of(os.path.join(ROOT, reviewer)), "patches": ["desktop-approval"],
    }]}

    # Standalone Foundation-only Apple utilities. Do not import Workbenches or SwiftUI.
    for module, tree, names in [
        ("FloeToolboxCore", "Sources", ["ToolboxError"]),
        ("FloeToolboxUtilities", "Sources", ["ToolboxTimekeeping", "EverydayReports", "PhotoMeasurementMath", "OpticsPageOrder", "EverydayCalculator", "EverydayMeasurements", "ToolboxFileChecksum", "ChecksumComparison"]),
        ("FloeToolboxUtilitiesTests", "Tests", ["ToolboxTimekeepingTests", "EverydayReportTests", "PhotoMeasurementTests", "OpticsPageOrderTests", "EverydayToolsTests", "FileChecksumTests"]),
    ]:
        files = []
        for name in names:
            dest = f"{tree}/{module}/{name}.swift"
            src = f"FloeAgent/Modules/FloeToolbox/{dest}"
            files.append({"src": src, "dest": dest,
                          "sha256": sha256_of(os.path.join(ROOT, src)), "patches": []})
        targets[module] = {"files": files}

    # Vendored tracked inputs (see FloeAndroid/shared PROVENANCE).
    grdb_files = []
    grdb_root = os.path.join(VEND, "GRDB")
    for dirpath, _, files in os.walk(grdb_root):
        for f in sorted(files):
            rel = os.path.relpath(os.path.join(dirpath, f), grdb_root)
            if f.endswith(".swift") or f in ("PrivacyInfo.xcprivacy",):
                grdb_files.append({
                    "src": f"FloeAndroid/shared/Sources/GRDB/{rel}",
                    "dest": f"Sources/GRDB/{rel}",
                    "sha256": sha256_of(os.path.join(grdb_root, rel)),
                    "patches": PATCHES.get(f"GRDB/{rel}", []),
                })
    targets["GRDB"] = {"files": sorted(grdb_files, key=lambda e: e["src"])}

    grdbsqlite_files = []
    gs_root = os.path.join(VEND, "GRDBSQLite")
    for f in sorted(os.listdir(gs_root)):
        p = os.path.join(gs_root, f)
        if os.path.isfile(p):
            grdbsqlite_files.append({
                "src": f"FloeAndroid/shared/Sources/GRDBSQLite/{f}",
                "dest": f"Sources/GRDBSQLite/{f}",
                "sha256": sha256_of(p),
                "patches": [],
            })
    targets["GRDBSQLite"] = {"files": grdbsqlite_files}

    transport_src = os.path.join(VEND, "FloeTransport", "IncrementalTransport.swift")
    targets["FloeTransport"] = {"files": [{
        "src": "FloeAndroid/shared/Sources/FloeTransport/IncrementalTransport.swift",
        "dest": "Sources/FloeTransport/IncrementalTransport.swift",
        "sha256": sha256_of(transport_src),
        "patches": [],
    }]}

    security_resources = os.path.join(UP, "FloeSecurity", "Resources")
    resources = []
    if os.path.isdir(security_resources):
        for f in sorted(os.listdir(security_resources)):
            p = os.path.join(security_resources, f)
            if os.path.isfile(p):
                resources.append({
                    "src": f"FloeAgent/Sources/FloeSecurity/Resources/{f}",
                    "dest": f"Sources/FloeSecurity/Resources/{f}",
                    "sha256": sha256_of(p),
                })

    manifest = {
        "version": 1,
        "comment": "Generated by tools/build_manifest.py. Do not hand-edit file lists; "
                   "re-run the tool after upstream movement, then re-verify patches.",
        "patches_dir": "Patches",
        "targets": targets,
        "resources": {"FloeSecurity/Resources": resources},
    }
    out = os.path.join(CORE, "manifest", "sources.json")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "w", encoding="utf-8") as fh:
        json.dump(manifest, fh, indent=1, sort_keys=False)
        fh.write("\n")

    total = sum(len(t["files"]) for t in targets.values())
    patched = sum(1 for t in targets.values() for e in t["files"] if e["patches"])
    print(f"wrote {out}: {total} files across {len(targets)} targets "
          f"({patched} with patch sites), {len(resources)} resource file(s)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
