# Floe Windows Core

Headless Floe agent core for Windows 11 x64 (candidate preview
`1.0.0-preview.6`), built as a single Swift executable **`FloeCoreHost`**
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
| `Sources/TemporaryProvider/` | Temporary policy compiled in FloeProviders beside the shared wire adapters |
| `Sources/FloeCoreHost/` | The executable (`main.swift`) |
| `Tests/FloeWindowsCoreTests/` | Offline XCTest suites (protocol codec + engine tool loop through a script adapter) |
| `scripts/mock_endpoint_test.py` | Offline end-to-end test: loopback mock provider (all 3 protocols, SSE + tools) driving the built executable |
| `tools/build_manifest.py` | Re-derives `manifest/sources.json` after upstream movement (re-run + re-verify patches) |

## Shared Swift sources

`prepare.py` copies the **actual tracked upstream sources** byte-identically,
minus the documented patch sites:

- `FloeAgent/Sources/FloeProviders` — the three real wire adapters
  (`OpenAIChatCompletionsAdapter`, `OpenAIResponsesAdapter`,
  `AnthropicMessagesAdapter`), `SSEParser`, `WireTranslator`,
  `CompatToolNames` (canonical dotted ⇄ wire-safe mapping), bounded HTTP.
- `FloeAgent/Sources/FloeModels` / `FloeCore` — shared conversation/event/
  provider models.
- `FloePersistence`, `FloeSecurity`, GRDB, SQLite and `FloeTransport`
  support the engine's storage and incremental network transport.
- `FloeTools` and `FloeAgentRuntime` are additional Swift package targets.
  The Windows executable uses the C# host for tool execution and approval.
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
python3 scripts/test_temporary_pipe.py .build/debug/FloeCoreHost
# Deterministic in-memory transport regression, with the exact projected source.
swiftc -parse-as-library -swift-version 6 -package-name FloeWindowsCore \
  Generated/Sources/FloeTransport/IncrementalTransport.swift scripts/test-boundary.swift \
  -o .build/test-boundary
.build/test-boundary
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
- The Windows loop calls provider adapters directly. The headless engine
  does not embed `ConversationRunService` or manage subagents.

## Private turn on the same v1 pipe

Start one fresh `FloeCoreHost --temporary-chat` process per turn. Use only
anonymous pipes with UTF-8 JSON lines. Wait up to five seconds for
`{"v":1,"op":"temporary","event":"ready"}` on stdout before sending **any**
content. Close an old or mismatched host without sending the turn. Never
put pipe contents in diagnostics, arguments, environment or history.

Send one `{"v":1,"op":"temporary","id":"turn-1","baseUrl":"https://example.invalid/v1","provider":"chat","model":"example","key":"","messages":[{"role":"user","content":"Hello"}]}`.
Messages alternate user and assistant and end with user. No store, thread
ID, images or project are accepted. The Linux text-only caller omits tools,
validates at most 63 messages (512 KiB), limits reply text to 128 KiB, and
stops after 120 seconds overall or 45 seconds idle. Only the Windows host
supplies the existing `tools` array, empty or limited to its own public
`web_fetch` and configured `web_search`. It validates each `tool` and replies
with the existing v1 `result` on the same id and callId. No local execution
or file tools are available. No automatic retries or redirects.

Consume v1 `delta` events on the same id. Only `done` with nonblank text and
a clean exit commits an in-memory turn. The required provider terminators
are Chat `[DONE]`, Responses `response.completed` and Anthropic `message_stop`.
An `error` contains a code only. On cancellation, timeout, wrong id, broken
pipe or missing terminal, terminate and reap this child, discard its
partial reply and leave the draft available. Explicit Keep is owned by
the app. The local retention policy makes no promise about provider storage.
