# PROVENANCE — FloeWindows/Core

## Tracked inputs (see Package.resolved for the SwiftPM download)

| Input | Origin | Role |
| --- | --- | --- |
| `FloeAgent/Sources/{FloeCore,FloeModels,FloeTools,FloeSecurity,FloePersistence,FloeProviders,FloeAgentRuntime}` | Upstream iOS/macOS sources at the checkout's pinned bytes | Generated module slices (307 Swift files) |
| `FloeAgent/FloeApp/Remote/ApprovalModelBackend.swift` | Shared iOS and Mac approval backend | FloeApproval, tool-free action review |
| `FloeAndroid/shared/Sources/GRDB` | Vendored GRDB 7.8.0 (tracked; upstream already carries Windows conditions) | GRDB target (166 files) |
| `FloeAndroid/shared/Sources/GRDBSQLite` | Vendored SQLite 3.54.1 amalgamation (tracked) | GRDBSQLite C target |
| `FloeAndroid/shared/Sources/FloeTransport/IncrementalTransport.swift` | Tracked incremental bounded transport (G02-P3) | FloeTransport target, byte-identical |
| `FloeAgent/ThirdParty/swift-crypto` | Repository-vendored 3.15.1 (+ FLOE patches) | Crypto dependency (path package) |
| `FloeAgent/Sources/FloeSecurity/Resources/catastrophic-patterns.json` | Upstream resource | FloeSecurity bundle resource |

## Selection policy

The desktop result module also projects the pinned AgentRuntime ToolLoopGuard and its decision type. Only package visibility and a package initializer are added. DesktopToolProgress supplies Windows mutation classifications and removes the shell envelope’s elapsed time from the transient comparison digest.

`tools/build_manifest.py` computes per-module reachability from the host
entry authorities (provider adapters, shared models, run service, history)
over distinctive declared symbols (≥5 chars, generic nested names excluded)
with extension-attraction. Files nobody reaches are excluded from v1 — they
are Apple-only (UIKit/SwiftUI/POSIX-heavy storage and screen-share clusters)
or app-domain code the headless core does not execute. The Android shared
overlay's per-file lists were used as a cross-check; the reachability set is
a superset of the drift that the current upstream runtime actually
references (e.g. migrations V47–V68, `AgentWait*`, `ToolResultCapture*`,
`ChatInlineContentCatalog`).

Everything is pinned by SHA-256 in `manifest/sources.json`;
`prepare.py --check` fails closed on any upstream movement. Re-derive after
intentional upstream updates: `python3 tools/build_manifest.py`, then
re-verify every patch anchor below.

## Documented Windows patch sites (applied by `prepare.py`, anchors verified)

| Patch | File | Why |
| --- | --- | --- |
| `windows-transport-import` | `FloeProviders/ProviderAdapter.swift` | Import the vendored `FloeTransport` seam |
| `windows-bounded-http` | `FloeProviders/ProviderAdapter.swift` | `BoundedHTTP.data`: real incremental collect on Windows (no `bytes(for:)`); buffered replay is never presented as streaming |
| `windows-provider-transport` | `FloeProviders/ProviderAdapter.swift` | Streaming mirror sessions (`makeSession`) + `streamingProxy`; identical ephemeral configuration |
| `windows-sse-pump` | `FloeProviders/ProviderAdapter.swift` | `SSEBytePump.events`: incremental `StreamingTransport.stream` → original `SSEParser`; thinking-field retry, `__http_error__` sentinel and cancellation semantics preserved |
| `windows-mcp-corelibs` | `FloeTools/MCPRemoteToolSource.swift` | Widen `os(Linux)` / `!os(Linux)` branches to Windows (`data(for:)` collect; `waitsForConnectivity` is Apple-only) |
| `windows-crypto-import` | `FloePersistence/ConversationStore.swift` | `CryptoKit` is Apple-only → conditional `Crypto` (swift-crypto) |
| `windows-inline-catalog` | `FloeTools/ChatInlineContentCatalog.swift` | `openat`/`fstat` walk → guarded Foundation equivalent (lexical containment already validated; digest binding intact) |
| `windows-runoutput-snapshot` | `FloeTools/RunOutputSnapshotStore.swift` | File-scope ucrt shim (`stat`/`lstat`/`S_IFMT`/`mode_t`); POSIX mask values; `st_nlink` fixed at 1 (Windows has no nlink; SHA-256 bindings remain the integrity check) |
| `windows-tool-capture` | `FloeAgentRuntime/ToolResultCaptureStore.swift` | Same ucrt shim |
| `windows-design-freeze` | `FloeCore/DesignFreezeRegistry.swift` | `stat()` helpers → `FileManager` attributes; `fileIdentity` returns nil (no dev/inode on Windows) |
| `grdb-windows-corelibs` | `GRDB/.../Foundation/{NSString,Date,Decimal,NSData}.swift` | Take the corelibs branch on Windows (`|| os(Windows)`), matching upstream's existing UUID/URL/NSNumber conditions |
| `grdb-dispatch-flags` | `GRDB/Core/DispatchQueueActor.swift` | Select the portable dispatch flags |
| `windows-json-bool`, `windows-json-number` | `DesignCanvasMetadata.swift`, `SpeechTransport.swift` | Identify NSNumber booleans without Apple CoreFoundation APIs |
| `desktop-approval` | `ApprovalModelBackend.swift` | Expose package-level action review and remove Apple local model and managed Python inspection dependencies. Keep the shared prompt, model limits, thinking policy, timeout and parser. |
| `windows-network-import` | `ASRConfiguration.swift`, `AlibabaSpeechAdapter.swift`, `OpenAITranscriptionAdapter.swift` | Import FoundationNetworking where available |
| `windows-no-app-group` | `WidgetTaskSnapshot.swift` | Disable Apple app group lookup on Windows |

## Verification

The [Windows x64 build](https://github.com/JiangNanGenius/floe-agent/actions/runs/51267633235)
compiled the host with Swift 6.4.4 and passed 12 Swift tests. The installed
executable streamed from loopback endpoints for Chat Completions, Responses
and Anthropic Messages, including a scripted tool exchange. The macOS test
host also exercises the incremental transport. All patches apply only to
generated Windows project inputs, leaving the shared source files untouched.

## Secret handling

The `key` field of `start` lives only in the in-memory
`ProviderCredentials` value for the run's lifetime. It is never persisted,
never written to stdout/stderr, and is re-derived per request by the
adapters into the provider Authorization header. The wire tests assert the
host stderr carries no key material.
