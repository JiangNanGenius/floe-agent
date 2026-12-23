# Floe Windows Core

Headless Floe agent core for Windows 11 x64 (public preview
`1.0.0-preview.1`), built as a single Swift executable **`FloeCoreHost`**
speaking a typed UTF-8 JSONL protocol on stdin/stdout. The C# host owns the
UI, project tools, settings/vault and process stdio; this package owns the
model transport, streaming tool loop, cancellation/steering and the isolated
engine database.

## Layout

| Path | Role |
| --- | --- |
| `Package.swift` | SwiftPM 6.4 manifest (macOS 15 compile-check twin; Windows x64 is the product target) |
| `prepare.py` | Materializes `Generated/` from pinned tracked upstream sources + documented Windows patch sites (no symlinks) |
| `manifest/sources.json` | Per-target file lists with SHA-256 pins (emitted by `tools/build_manifest.py`) |
| `Patches/` | Documented Windows patch sites (anchor → replacement, verified by `prepare.py --check`) |
| `Generated/` | **Ignored.** Rebuilt deterministically by `prepare.py` |
| `Sources/FloeWindowsCore/` | Windows adapters: wire protocol, run engine, host service, engine history |
| `Sources/FloeCoreHost/` | The executable (`main.swift`) |
| `Tests/FloeWindowsCoreTests/` | Offline XCTest suites (protocol codec + engine tool loop through a script adapter) |
| `scripts/mock_endpoint_test.py` | Offline end-to-end test: loopback mock provider (all 3 protocols, SSE + tools) driving the built executable |
| `tools/build_manifest.py` | Re-derives `manifest/sources.json` after upstream movement (re-run + re-verify patches) |

## Reused upstream authority (this is not a rewrite)

`prepare.py` copies the **actual tracked upstream sources** byte-identically,
minus the documented patch sites:

- `FloeAgent/Sources/FloeProviders` — the three real wire adapters
  (`OpenAIChatCompletionsAdapter`, `OpenAIResponsesAdapter`,
  `AnthropicMessagesAdapter`), `SSEParser`, `WireTranslator`,
  `CompatToolNames` (canonical dotted ⇄ wire-safe mapping), bounded HTTP.
- `FloeAgent/Sources/FloeModels` / `FloeCore` — shared conversation/event/
  provider models.
- `FloeAgent/Sources/FloeAgentRuntime`, `FloeTools`, `FloeSecurity`,
  `FloePersistence` (+ vendored GRDB 7.8.0 / SQLite amalgamation and the
  incremental `FloeTransport` from `FloeAndroid/shared`) — persistence,
  approval and tool value layers, compiled as libraries.
- File selection = cross-module reachability from the host entry points
  (see `tools/build_manifest.py`): app/UI/storage-domain files that nothing
  references are excluded from v1. Re-add on demand with a patch site.

Upstream drift is fail-closed: any pinned file that changes makes
`prepare.py` (and CI) stop with a clear error instead of silently building
different bytes.

## Quick start (macOS compile-check twin)

```sh
cd FloeWindows/Core
python3 prepare.py                       # materialize Generated/
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift build -j 4                       # needs swift-crypto via ../FloeAgent/ThirdParty
swift test                               # offline protocol + engine loop tests
python3 scripts/mock_endpoint_test.py \
  .build/debug/FloeCoreHost              # loopback end-to-end, all 3 providers
```

## Build

See [BUILDING.md](BUILDING.md) for the Windows 11 x64 Swift 6.4 toolchain
instructions and CI notes. [PROVENANCE.md](PROVENANCE.md) documents every
input and every patch site.

## Wire protocol (v1)

One UTF-8 JSON object per line, both directions, `"v": 1` on every envelope.
Exactly one run active per process. Full contract and C# integration notes:
`Sources/FloeWindowsCore/WireProtocol.swift` (the authority) and
`scripts/mock_endpoint_test.py` (a complete worked example).

## Current limitations (v1)

- `steer` re-issues the in-flight provider request with the text appended as
  a new user turn; deltas already emitted stay on the wire.
- Reasoning summaries stream as ordinary `delta` text (the v1 envelope has
  no reasoning event).
- Engine history persists conversation + message rows through the runtime's
  own `SQLiteConversationStore`; tool exchanges are stored as bounded
  `role: "tool"` records.
- The runtime libraries (`FloeAgentRuntime`, `FloeTools`, `FloeSecurity`)
  compile into the package as reused authority; the v1 host loop drives the
  provider adapters directly rather than embedding
  `ConversationRunService` (which pulls in environment/subagent ownership
  the headless host does not need yet).
