# FloeAndroid G02 shared-core overlay provenance

Promoted 2026-10-18 from the completed adaptation audit
(retained private qualification record (`adaptation-audit`), job
`job-dee5658543974844`) into this production package. Audit probe artifacts
are retained there; this overlay is the REAL shared core (not a probe).

## Original-source links (single authority)

Unmodified original iOS Swift files enter as PER-FILE RELATIVE SYMLINKS to
`../../../../FloeAgent/Sources/...` (the G01 `TaskPolicy.swift` precedent).
iOS sources and `FloeAgent/Package.swift` are NOT edited by this overlay.

| Module | Files | Form |
| --- | --- | --- |
| FloeCore | 75 | 69 links + 6 narrow patch copies (see below) |
| FloeModels | 9 | 8 links + byte-identical original `RunOutputFile.swift` snapshot at `ee1816ae41fd6d74826696f02ffeb3ebcc1f0965` |
| FloeProviders | 24 | 23 links + `ProviderAdapter.swift` copy |
| FloeSecurity | 13 → 12 | 12 links + `Resources/catastrophic-patterns.json` copy; **`KeychainStore.swift` excluded entirely** |
| FloeTools | 25 | 23 links + `MCPRemoteToolSource.swift`, `NetworkDestinationPolicy.swift` copies |
| FloeSkills | 22 | all links |
| FloePersistence | 71 | original links plus reviewed `ConversationStore.swift`, `RunLaunchStore.swift`, `ConversationPromoter.swift` and the frozen byte-identical v46 `DatabaseManager.swift` mirrors; same 46-migration chain, no second store |
| FloeAgentRuntime | 40 | links + the documented Android-owned regulars (`AgentRuntime.swift`, `SubagentRunner.swift`, `ToolWorkflowGuidance.swift`, and the Android-owned `ConversationRunService.swift` regular documented in the G09-R2 section below; from the goal-core batch also the narrow reviewed `IntelligenceStore.swift` mirror with an additive-only in-transaction block — see the dated sections below; ConversationRunService/FloeAgentRuntime actor/HarnessEventChannel authority unchanged) |
| FloeAndroidWebTools | 5 | 3 links (`WebRetrievalModels.swift`, `Tools/WebFetchTool.swift`, `Tools/WebSearchTool.swift`) + 2 narrow mirrors (`HTTPRequestService.swift`, `WebSearchService.swift`) — see D1 section |
| FloeEnvironments | 13 | 9 links + 3 narrow mirrors (`ContainerRecord.swift`, `EnvironmentRoots.swift`, `EnvironmentRegistry.swift`) + 1 Android-owned regular (`LinuxExecutionLeaseDescriptor.swift`) — see G03-R1 section |

The former `FloeSharedModels` target (G01 duplicate compile of
`FloeModels/TaskPolicy.swift`) was REMOVED: `Bridge.swift` now imports the
original `FloeModels` module, so exactly one TaskPolicy authority is compiled.
The frozen v1 handshake bytes (`"sharedModels":["TaskPolicy"]`) are unchanged.

## Documented Android mirror patches (copied overlays)

All patches are `#if canImport(Android)` / `#elseif os(Android)` /
`os(Linux) || os(Android)` additions — Darwin/macOS behaviour is identical to
the originals, which is what the host test build verifies.

1. `FloeCore/DesignCanvasMetadata.swift` — CFBoolean island. PRODUCTION
   CORRECTION #1 over the probe and over the first device run: Boolean
   identity comes from the public CoreFoundation runtime type
   (`CFGetTypeID(value) == CFBooleanGetTypeID()`) before any `as? Bool` or
   objCType heuristic. The earlier exact-dynamic-type check did not match
   Foundation.__NSCFBoolean on Android (Samsung API 33 smoke), while a genuine
   one-byte Int8 NSNumber is CFNumber and keeps integer semantics (Main
   directive).
2. `FloeCore/StorageCloneAccounting.swift` — APFS `EF_*` extflags → `false`
   off-Darwin (reader already returned `.unsupported`).
3. `FloeCore/{Digest,DesignFreezeRegistry,StorageAccounting,StorageExtentAccounting}.swift`
   — `#if canImport(Android) import Android #endif` POSIX visibility.
4. `FloeTools/NetworkDestinationPolicy.swift` — bionic `SOCK_STREAM` branch +
   `getnameinfo` socklen_t/size_t signature. PRODUCTION CORRECTION #3: the
   probe applied the bionic cast unconditionally, breaking the macOS host
   compile; the call is now platform-split with the Darwin branch byte-equal
   to the original.
5. `FloeProviders/ProviderAdapter.swift` + `FloeTools/MCPRemoteToolSource.swift`
   — `os(Linux)` → `os(Linux) || os(Android)` around the BUFFERED
   `data(for:)` fallback ONLY. Compile-probe scope; NEVER an Android product
   streaming path (Main directive). No Android bytes(for:) exists; the real
   incremental adapter is package P3.
6. `FloeSecurity` — `KeychainStore.swift` removed from the overlay (its
   non-Security branch is a process-wide RAM store; fail-closed directive).
   `BridgeEnvelope`/`CredentialBackend` provide the typed NEEDS_CONFIGURATION
   seam instead; no memory fallback exists in any compiled path.

## Vendored third-party mirrors (exact audit revisions)

| Component | Pin | Form |
| --- | --- | --- |
| swift-crypto | `95ba0316a9b733e92bb6b071255ff46263bbe7dc` (3.15.1) | Exact-revision remote SwiftPM dependency (`revision:` pin, no floating version/tag) + generated `Package.resolved` lock (transitive swift-asn1 `3b6410f7…` 1.7.3). Main reproducibility directive 2026-10-18: the audit's absolute DerivedData path symlink was REMOVED from product source. |
| GRDB | `18497b68fdbb3a09528d260a0a0e1e7e61c8c53d` (v7.8.0) | 166-file mirror under `Sources/GRDB`, exactly 9 platform-condition patch sites (`DispatchQueueActor`, `StatementAuthorizer`, Support/Foundation `Date/Decimal/NSData/NSNumber/NSString/URL/UUID`), Android treated as corelibs-Linux; no `.docc`, no unrelated deps |
| SQLite | 3.54.1 official amalgamation ZIP: SHA3-256 `92281c86e2957f9b9305890f9ac04204caa7b677cc868dc326d942689df28e30` (verified against the sqlite.org published value, same as the audit; re-verified 2026-10-18 on the retained zip). Extracted `sqlite3.c`: SHA3-256 `e2b869d3003b33c942b7dd7063604fbc53553e1b66609570df39b9b7b558ee81`, SHA256 `0c657666d819f261cc4007526ad57e1669de9949df7a8ea847aa284a2bf0ee52`, 9,582,521 B — byte-identical to the audit probe tree | `Sources/GRDBSQLite` C target, `SQLITE_ENABLE_FTS5=1`, `SQLITE_THREADSAFE=2`, `SQLITE_ENABLE_SNAPSHOT=1` (NDK ships no sqlite3; SNAPSHOT is PRODUCTION CORRECTION #4 — the probe left `sqlite3_snapshot_*` undefined in the Android `.so`) |
| ZIPFoundation | `22787ffb59de99e5dc1fbfe80b19c97a904ad48d` (0.9.20) | 21-file mirror `Sources/ZIPFoundation` (Swift 5 mode), `funopen`/`mmap` bionic rewrites, `import Android` chain. PRODUCTION CORRECTION #2: the probe's dormant `lchmod→chmod` fallback was replaced with an Android no-op matching upstream non-Darwin semantics (the only Android caller path is already a no-op, so symlink-following chmod is not retained; regular-file permissions are untouched). Main reviewed this 2026-10-18. |
| CZLib | vendored shim (`shim.h` + modulemap `link "z"`) | NDK public zlib; mirrors upstream's host-evaluated `canImport(Compression)` binding gap |

Licenses: `FloeAndroid/shared/licenses/` (GRDB MIT, swift-crypto Apache-2.0 +
NOTICE, ZIPFoundation MIT; SQLite is public-domain per its header statement).

## Android-authored seam sources (native/JNI stage 2026-10-18, job-f86ae143808f47b5)

These are NEW Android-owned files (no iOS original behind them; the original
iOS sources are untouched — nothing was edited through a symlink):

- `Sources/FloeAndroidCore/QualificationSeam.swift` — verified security
  corpus init (`AndroidCatastrophicCorpus`: pinned SHA-256
  `b20667f2…`, same `Corpus{patterns:[Pattern]}` Codable shape and same
  `CatastrophicActionGate.init(patterns:)` regex path as the iOS bundle
  loader; missing/hash/decode/compile failure = rejection, never empty
  patterns) plus bounded `@_cdecl` qualification surface
  (`floe_gate_create_from_corpus/_create_fail_closed/_evaluate/_release`,
  `floe_db_smoke`, `floe_json_kind_smoke`). Classification only; no bridge
  operation, no grant/task authority, no command execution.
- `Package.swift`: `FloeAndroidCore` gained a `GRDBSQLite` target dependency
  so the seam can call the vendored `sqlite3_snapshot_*` C APIs directly.
  The amalgamation was already compiled into the product via GRDB; this only
  imports the existing C target.
- Companion packaging outside `shared/`: `build-swift.sh` now exports the
  corpus byte-copy to `core/swiftbridge/src/main/assets/security/` with the
  pinned-hash gate; `native-manifest.py` records both corpus copies inside
  the provenance `inputDigest` and refuses to generate if they differ;
  `core/swiftbridge/src/main/cpp/floe_qualification.cpp` + CMake target
  `floe_qualification_jni` (debug instrumentation wrapper, loaded only by
  the androidTest `QualificationNative`), the frozen `floe_jni.cpp` is
  byte-unchanged.

## D1 minimal web closure — `FloeAndroidWebTools` (2026-10-19, job-35f36db9026e4076)

Main-decided minimal `web.search`/`web.fetch` closure (BRIDGE_V3_MAIN_DECISIONS
context + runtime-facade-contract D1/RB-6): exactly the FIVE original
`FloeExecution` web files, nothing else. No tool registration, no facade/
service binding, no SSH/shell/workspace code, no full `FloeExecution` port.
The future facade resolver supplies the settings store and the secure
credential gateway by `credentialAccount`; nothing here fabricates
configuration or credential fallbacks. `FloeAndroidCore` depends on the
target so the closure links into the actual `.so` (dependency only).

Three files are unmodified per-file links. `HTTPRequestService.swift` and
`WebSearchService.swift` are narrow copied mirrors; every delta is an
`#if` platform split or an import/type visibility addition — the Apple
branch stays byte-equal to the original, and ALL original policy semantics
(public-HTTPS/DNS fail-closed validation, per-redirect revalidation,
cross-origin credential stripping, header allow/block lists, ephemeral
no-cookie/no-credential-session isolation, cap+1 bounded `truncated` body
return (NOT `responseTooLarge`), download staged-save/cancellation,
provider status/parse/failover taxonomy) are preserved. Documented deltas:

1. Imports: `Android/Glibc/Darwin` POSIX visibility split and
   `FoundationNetworking` guard (SDK-proven on the pinned Swift 6.4.1
   Android toolchain); `FloeTransport` import for the qualified seam.
2. `addrinfo.ai_protocol: Int32(IPPROTO_TCP)` — bionic defines the macro as
   `Int`; identity cast on Darwin, same value, no behavior change.
3. Session construction on `os(Linux)/os(Android)`:
   `StreamingTransport.makeSession(configuration:policyDelegate:)` with the
   ORIGINAL redirect delegate object as the router's policy authority
   (redirect AND authentication/trust callbacks are forwarded; no
   invented policy or trust decision). Apple keeps the original
   `URLSession(configuration:delegate:delegateQueue:)` construction. The
   configuration hardening (copy + cookies/credential storage detached) is
   byte-equal original code above the split.
4. `HTTPRequestService.send` on `os(Linux)/os(Android)`: `WebBoundedStream.execute`
   (compiled on EVERY platform; host suite runs this exact body) consumes
   the real `StreamingTransport.stream` chunks until the ORIGINAL `cap+1`
   crossing, then cancels the owned task; the shared
   `prefix(cap)`/`truncated`/status/headers/finalURL code below is
   unchanged, so an oversized body is still a successful truncated
   response, never an error. Differences documented in-source: explicit
   owned-task cancellation after the break (strictly safer than abandoning
   the iterator); a bounded 1 MiB in-flight queue (the original
   `bytes(for:)` had platform-internal buffering; saturating it is an
   explicit recoverable error mapped to the original `requestFailed`
   taxonomy — it can only fire if the consumer task was starved, since a
   capped read stops at `cap+1 ≤ 256 KiB+1` bytes); a transport failure
   before the response head surfaces as `sessionNotStreamable`/
   `noHTTPResponse`-class detail text under the same
   `requestFailed(…)`, so only the diagnostic wording can differ.
   Declared `Content-Length` beyond the cap does NOT cancel early (stream
   mode matches the original read-anyway behavior).
5. `WebSearchService.run` on `os(Linux)/os(Android)`: `WebSearchCollect.execute`
   (compiled on EVERY platform; host suite runs it) performs the bounded-
   at-saturation full-body collect with `maxBytes: .max`, preserving the
   ORIGINAL `data(for:)` budget exactly — no application ceiling invented
   and no check-after-full-buffer pattern added; status/parse/failure
   strings below the split are byte-equal original code. Apple keeps the
   original `session.data(for:)` line.
6. `download`/`commitDownload` (generic download in the same file):
   UNCHANGED original code; SDK probe confirmed `download(for:)` compiles
   for android28. Async-download cancellation and delegate-parity on
   Android FoundationNetworking is object/proven-only here; DEVICE proof
   remains Main's gate.
7. New seams are `internal` (module/test visibility only):
   `makeStreamingSession` (×2) and the platform bodies. No public API was
   added, removed or renamed.

The original iOS sources behind the links are byte-unchanged (verified by
the manifest link records and `source-hashes`). Android/Linux never uses
the host interpreter, no RAM business store, no trust exception, no
production cleartext; tests use only synthetic loopback fixtures plus the
ORIGINAL internal test seams (`validateDestination` injection, package
resolver seam) — production destination policy was not weakened.

## G03-R1 environment authority — `FloeEnvironments` (2026-10-22, job-d15dbb99ae374286)

G03-R1 Android port of the EXISTING `FloeAgent/Sources/FloeEnvironments`
authority — NOT a second Kotlin/Swift registry and NOT an executor. Depends on
FloeCore+FloeTools only, exactly like `FloeAgent/Package.swift`. Main owns
architecture/isolation; the FloeAndroid/core/linuxruntime lane
(job-32b3d5dded1d4e70) owns the backend launch transport that later consumes
the approved lease descriptor.

**Nine per-file links** reuse the original authority byte-for-byte:
`ContainerCAS.swift`, `ContainerLifecycle.swift`, `ContainerPromote.swift`,
`EnvironmentExecutionCoordinator.swift` (the lease authority: workspace-hash
owner check, layer-stack derivation, lease cancellation tracking,
stopAndWait), `EnvironmentFileTransaction.swift`, `FloeEnvCommand.swift`,
`LayerPackageControl.swift`, `LayerPackageDatabase.swift`, `LayerStack.swift`.
All are portable Foundation+FloeCore(+FloeTools) code; the only platform hook
(`clonefile`) is already `#if canImport(Darwin)`-guarded in the originals, so
non-Darwin falls back to plain copies unchanged.

**Three narrow mirrors**, every delta `#if os(Android)`-split with the Apple
branch byte-equal to the original:

1. `ContainerRecord.swift` — ONE additive enum case
   `EnvironmentExecutionBackend.linuxPRoot`: the Android/Linux
   resolved-execution candidate consumed by the backend launch transport.
   Per Main decision (retained private qualification record (`ARCHITECTURE_DECISIONS.json`) `proot-isolation`) it is a COMPATIBILITY
   CANDIDATE, NOT a security boundary (same-UID PRoot is not an app sandbox);
   it is never a default and never advertised as an executable capability
   merely because a record exists. The additive case keeps every persisted
   registry decode-compatible.
2. `EnvironmentRoots.swift` — Android has NO implicit root fallback at all:
   the default `init()` fail-closes (preconditionFailure directing to
   `makeTrusted`), and a non-nil `init(rootURL:)` is validated with the same
   rules as `makeTrusted` (malformed input traps instead of silently owning
   an unintended location). Adds `makeTrusted(rootURL:) throws`, the
   validated trusted-composition entry point (absolute, normalized,
   app-private directory only). `shared`/defaulted `roots:` parameters stay
   source-compatible but trap if evaluated on Android without an explicit
   root.
3. `EnvironmentRegistry.swift` — on Android the three `.linuxVM` iOS-TinyEMU
   DEFAULTS are removed (`defaultExecutionBackend` init parameter,
   `createPinnedEnvironment`, `registerOfficialTemplate`): the trusted
   composition must supply the backend explicitly, so neither TinyEMU nor
   `.native` host execution can be silently selected. `ensureProjectContainer`/
   `ensureSessionContainer` still honor an explicit per-record choice and
   otherwise use the composition-supplied registry default; the legacy
   nil→default migration is unchanged and stays recoverable.

**One Android-owned regular**, `LinuxExecutionLeaseDescriptor.swift`: the
narrow Swift-side routing input handed to the backend launch transport.
Both entry points acquire through the ORIGINAL
`EnvironmentExecutionCoordinator.acquire` (all authority decisions stay
there), then add the Android ownership gates and package the snapshot:
explicit-backend refusal (`.native`/`.linuxVM` rejected), the session
conversation gate (pre-acquire on the addressed record AND re-checked on the
resolved record after prepare/acquire, so a nil or foreign conversation can
never select a session environment), record/backend cross-check (no silent
retargeting), and identity survival (runID, conversationID, workspaceID+root,
environmentID, projectContainerID, ordered layer stack, validated
HOME/TMPDIR/variables). Lease ownership discipline (Main review 2026-10-22):
`acquireHolder` is the ONLY launchable path — its holder keeps the lease
until the transport confirms the owned process ACTUALLY quiesced, and
`release()` before quiescence is a typed refusal (a cancellation request is
not termination). `resolveMetadata` is metadata-only and hands the lease
back BEFORE returning; its bare descriptor is never launch authority.
Exactly one code path finishes any acquired lease (the acquiring entry point
on failure, the holder on release) — no helper finishes, no double finish.

Truthful scope: the descriptor contains only validated existing lease/record
roots/identities and the ordered layer stack (session > project > template >
shared > base). The stack is LOOKUP ORDER, not a kernel overlayfs or process
sandbox; the merged apt rootfs and PRoot mount mechanics belong to the
backend lane and are NOT claimed here. No second persistent DB, no pretend
backend lifecycle, no host/language aliases — later model code runs resolved
Linux `exec.shell` only. NO `ToolEnvironmentRouting` registration in this
target: Main's composition wires routing and supplies the trusted root +
selected backend. Host-runnable ownership/rejection suites:
`Tests/FloeAndroidCoreTests/EnvironmentOwnershipTests.swift` (authored, not
executed by the authoring job).

## What is and is not claimed

COMPILED (host macOS, this package): the whole graph above incl. GRDB +
vendored SQLite + FloePersistence + FloeAgentRuntime + bridge v1/v2.
NOT yet compiled here for android28 at delivery time: the actual product
`libFloeAndroidCore.so` (native build stays serialized; see HANDOFF.md).
Host tests prove schema/bridge/store semantics ONLY — no device runtime,
streaming cadence, Keystore, WAL kill/restart or UI claim.
G03-R1 ADDITION (2026-10-22): the `FloeEnvironments` target + lease
descriptor above are source-ready but NOT yet compiled (object compilation
and the ownership suites run in Main's integrated batch; the descriptor's
Android-only backend-gate branches are compile-checked on the android28
cross build).

## G02 model configuration publication + host qualification (2026-10-19, job-059dc09dd7bd48f1)

Main-reviewed parent candidate (archive
`b7c2aa550681871182c031345af81df307bf73105d29e0366cc08d7314116b28`, 17 files)
plus the admitted physical/web-search successor (job-97a740a3dbb946ce, archive
`5f8ae1ed67a18b12dc7467954b0e6900597570dfadb649f3d2a34a46337e8edc`, 21 files),
published by the serialized host qualifier:

- 10 NEW core sources (`AndroidProviderSecretSaving`, `ModelConfigPendingCleanup`,
  `ModelConfigurationCommitter`, `ProviderOperationCoordinator`, `RuntimeFacadeConfig`,
  `RuntimeFacadeConfigBinding`, `RuntimeFacadeConfigIngress`, `RuntimeFacadeConfigModels`,
  `RuntimeFacadeConfigOwnedWork`, `WebSearchSecretSaving`) + 7 test files under
  `Tests/FloeAndroidCoreTests/`.
- 3 reviewed additive mirrors replaced the live gateway files in place
  (`CredentialBackend.swift` preimage `e485fb99…`, `SecretGatewayMailbox.swift`
  preimage `64f28bf9…`, `SecretSaveIntentVault.swift` preimage `64eac84b…`):
  existing CRUD, error cases, namespaces and the C/JNI ABI are unchanged.
- `Sources/FloePersistence/ModelConfigurationStore.swift`: the overlay SYMLINK
  to `../../../../FloeAgent/Sources/FloePersistence/ModelConfigurationStore.swift`
  was REPLACED BY ATOMIC RENAME with the reviewed copied regular file (the link
  itself, never a write-through). The protected upstream pin
  `7b8fc23a0e225954e5dd4b0f3108115232ae06b5df9a416d94702ddde4ab7983` was verified
  byte-unchanged before AND after publication. Narrow additive delta only:
  `ProviderBundleExpectedState` expected-state CAS on
  `saveProviderBundle`/`deleteProvider` (nil/default preserves every existing
  caller byte-for-byte).
- Host qualification repaired compiler/concurrency/test defects (delta vs the
  reviewed candidate is exactly
  retained private qualification record (`QUALIFIER_REPAIR_DELTA.patch`)):
  GRDB `changesCount` spelling; explicit `ProviderBundleCommitting` /
  `OwnedWorkRegistryPort` conformances; `Error` conformances for the
  `Result<…>` carriers; `SecretDispositionClassifier` `.internal` case;
  settlement-subscription state transitions moved UNDER the mailbox lock;
  per-attempt physical observation resolution for a mutable registry
  (`PhysicalObservationResolving`); the pending record retains the EXACT
  attempt observer (`ProviderPendingRecord.witness`, MC-OBSERVER-PENDING-OWNER)
  so removal/replacement of the registry cannot strand an old owner; scalar
  Codable (OptionSet) fragment decoding; camelCase raw-credential name
  recognition; the legacy web-search metadata CAS commit in the keep path.
- Final closure repairs (Main model-witness readback, 2026-10-19, same job):
  (a) pending-record `physicalSnapshot`/`resolvePhysical` now require the
  EXACT captured witness — a receipt whose original witness is missing stays
  `.notRecorded` and is never inspected/ACK'd through the current registry
  (a replacement gateway with a colliding claim cannot answer for it);
  (b) the transient per-provider witness slot is consumed into the pending
  record (transfer) or cleared at terminal flow end, so repeated completed
  distinct-provider operations retain no observer objects while an
  outstanding pending owner keeps its original until real settlement.
  Five qualifier-authored regressions cover: immediate-terminal/cancel race,
  non-observing replacement classification, no-reinstall pending settlement,
  witness lifetime (terminal vs pending), and missing-witness collision
  refusal. Runtime-only metadata; no wire/ABI/namespace/persistence change.

## G02 conversation history domain publication (2026-10-19, job-6766e95388c342f0)

Main-reviewed 7-file candidate (archive
`96e2c5a89a90928cda40494135051b88ea913c4a440d9ef005c1be37edc481f8`, parent
archive `5cc3c33dbcdf46b7191fb92c45a1ae1602c98ae70a2b408de1d0e04b2b96b58c`
with only two test-syntax lines repaired per `MAIN_SYNTAX_REPAIR.patch`)
published by the serialized host qualifier after Main accepted the RB1
foundation (`runtime-bootstrap-qualification/MAIN_ACCEPTANCE.json`):

- 6 NEW files: `Sources/FloeAndroidCore/RuntimeFacadeConversations.swift`
  (`f79e1e9b…`), `Sources/FloeAndroidCore/RuntimeFacadeConversationContent.swift`
  (`5563e7cf…`), `Tests/FloeAndroidCoreTests/RuntimeFacadeConversationsTests.swift`
  (`db6dadb4…`), `RuntimeFacadeConversationContentTests.swift` (`eee68e83…`),
  `RuntimeFacadeConversationDeleteTests.swift` (`3b8814d2…`),
  `RuntimeFacadeConversationTestSupport.swift` (`48e74e46…`). All 53 authored
  test methods were source-authored-not-run before this publication; the
  host qualification below executed them for the first time.
- `Sources/FloePersistence/ConversationStore.swift`: the overlay SYMLINK to
  `../../../../FloeAgent/Sources/FloePersistence/ConversationStore.swift` was
  REPLACED BY ATOMIC RENAME with the reviewed copied regular file (the link
  itself, never a write-through; no patch/open/cp of the protected original).
  The protected upstream pin
  `e7f5f616034683672bd740e3a921496f04b5382dd720fdd2af7787fd04e1d876` was
  verified byte-unchanged before AND after publication. Narrow additive delta
  only: ONE 46-line insertion (`RB3-CH-R1 ADDITIVE BEGIN/END`) adding the
  `deleteConversation(id:expectedRow:beforeDelete:)` overload that runs the
  raw-row `expectedRow` CAS, the exact original memory-preservation SQL and
  the original `RunLifecycleRetention` cascade + `DELETE FROM conversations`
  inside ONE `DatabaseManager.writer` transaction, removing spool artifacts
  only AFTER commit. The original default `deleteConversation(id:)` method,
  row codec, cascades and cleanup semantics are unchanged; no schema/data-file
  fork. Published mirror hash `c77dc07c…`.
- Contracts preserved per Main source review CH-R1/R2/R3: same-writer CAS +
  ownership/fence seams at source scope; the actual RB4 producer
  (job-f677…) and the composed all-domain App remain honest gates — no fake
  ready flags, no global-B wait in these sources.
- Host qualification evidence:
  retained private qualification record (`runtime-conversation-history-qualification`).
  Build-cohort policy (G02_BUILD_COHORT_POLICY_20261019.json): hostQualified
  only; nativeQualified=false / productQualified=false until Main's one
  composed native/App batch.
- Host-qualification repairs (delta vs the reviewed candidate is exactly
  retained private qualification record (`QUALIFIER_REPAIR_DELTA.patch`)):
  (a) cursor tokens: `ConversationCursorCodec.wrap` now base64url-ENCODES the
  JSON keyset payload so it matches the existing `unwrap` decoder (previously
  every minted `nextCursor` was rejected as `invalidCursor` on the next page);
  (b) the delete path maps `drainOwnedWork` `ConversationDeletionLifecycleFailure`s
  onto the SAME frozen wire vocabulary as `beginDeletionFence` (a raw adapter
  failure escaped the facade before);
  (c) Swift 6 strict-concurrency repairs in the reviewed sources/tests:
  immutable capture of the list keyset, public scalar-newline spelling for the
  content-read handle check, an explicit `withLocked` seam for `noasync`
  NSLock use in async test doubles, exhaustive catches, hoisted `await`
  autoclosure arguments, `GRDB.DatabaseError` (GRDB 7 name), sendable-actor
  capture instead of the non-Sendable test bundle, and argument-order fixes.
  No assertion was weakened or removed; the original 4 failing tests
  (generation-retired handles, drain-failure abort/retry, two cursor
  pagination cases) now pass against the repaired sources.
- `Tests/FloeAndroidCoreTests/RuntimeFacadeConfigSameBaseCASRaceTests.swift`
  is the Main-directed dependency regression (NOT part of the 53 conversation
  methods): TWO independent `ModelConfigurationCommitter` actors over the same
  file-backed DB, both staged `.editAtRevision(0)`, committing the same
  observed base concurrently with NO raw/external writer — exactly one typed
  success, one typed `ModelConfigurationRevisionConflict` (expected 0,
  observed 1), persisted revision 1 with the winner's payload, and a late
  base-0 attempt that writes nothing. No model production source changed.


## G02 empty-header first activation (2026-10-20)

`Sources/FloePersistence/RunLaunchStore.swift` is a regular Android mirror of
upstream SHA-256 `71b35d16cf332a7e8bcb45ff9034dfed52631ecea5849128608b1a688d3872fd`.
The existing `prepare(_:)` remains the original default. A trusted request
opt-in, default false and absent from the wire grammar, permits a genuinely
empty ordinary, unarchived header to acquire its canonical private-task
workspace and policy in the original launch writer. Prior runs, messages,
attachments, policy or malformed ownership refuse activation. The existing
conversation identity is retained and `createdConversation` stays false.

An additive `ExistingConversationRunLaunchStore.prepare(_:expectedRow:)`
capability runs a trusted `(Database, Row?)` verifier in that same writer,
before any configuration or launch writes. Only ordinary existing-header
wire starts require it. The facade reuses the exact full raw-row revision
algorithm to reject stale writes. A short per-conversation wire-admission
reservation rejects overlapping admission before its first await and is
released when that start returns; the original parallel live-service
contract remains intact. Missing capability fails closed. New-task, retry and
RAM-only temporary preparation retain the original protocol. Neither the
upstream source, schema, wire grammar nor credential rules change.

The corresponding regression suite is
`RuntimeFacadeEmptyHeaderActivationTests`; authored, compiled and executed
status must be taken from the current qualification receipt, not this source
provenance note.


## G02 temporary-session package — actual qualification (2026-10-20, job-10f263aaecec4d4d)

`Sources/FloePersistence/ConversationPromoter.swift`: the overlay SYMLINK to
`../../../../FloeAgent/Sources/FloePersistence/ConversationPromoter.swift`
was atomically replaced (link itself, never written through) with a reviewed
regular Android mirror of upstream SHA-256
`314dc5e671623e7b21dff65998177b6ed1b0239eea86f0ae965a39dfff1918a4`, whose
upstream bytes remain byte-identical and untouched. The mirror is purely
additive: `promote(_:)` keeps byte-compatible behavior by delegating with a
nil fence; the new `PromotionCommitFence`
(`allowsCommit`/`beginFinalCommit`/`finishFinalCommit`) plus
`promote(_:commitFence:)` implement the TMP-COMMIT-1 repair — discard is
linearized against the ACTUAL SQLite COMMIT (the final guard registers the
commit attempt atomically inside the writer closure; `finishFinalCommit`
resolves only after the writer await really committed or really threw).
No schema, no journal, no second DB, no behavior change for any existing
caller. Mirror SHA-256: `2f1ae3ff90fab50a981d39f3939000c3857adafb05d76f70c8936bf9cea94729`.

New FloeAndroidCore files (this package, all original Android-owned):
`RuntimeFacadeTemporarySupport.swift` (closed vocabulary, the commit-boundary
fence state machine, the synchronous `TemporaryNavigationGate` and the typed
`value.navigationFence` acknowledgement), `RuntimeFacadeTemporary.swift`
(one service-owned RAM session per accepted epoch; start/end/keep/launch;
original Ephemeral stores; original promoter Keep pipeline; retirement),
`RuntimeFacadeTemporaryBridge.swift` (the frozen three binder keys with the
TMP-NAV-2 synchronous admission in the submit path and the
`G02TemporaryDomainExtension` production attach) and
`RuntimeFacadeTemporaryRunAdapter.swift` (the sole production
`TemporaryRunDomainPort` over the live RUN-S2 `start(query:…bundleOverride:)`
seam, RB5 T1-T5).

Narrow additive host edits: `RuntimeFacadeRuns.swift` gained exactly two
public actor methods (`dispatchTemporaryRunCancel(runID:)`,
`hasLiveTemporaryRun(runID:)`) for the RB5 T5 explicit cancel dispatch —
the first-send activation bytes and everything else are unchanged;
`RuntimeFacadeBootstrap.swift` gained exactly one pre-bootstrap line
(`G02TemporaryDomainRegistration.registerIfNeeded()`) so the ordinary base
still installs INDEPENDENTLY of this optional graph. Tests:
`RuntimeFacadeTemporary{Support,Session,Keep,Ceiling,PositiveLaunch}Tests.swift`
carry all 51 original authored intents against the current live API, and
`RuntimeFacadeTemporaryNavigationFenceTests.swift` covers the two mandatory
boundary repairs on the real binder/mailbox/pump/file-backed DB. Three
`G02CompositionIntegrationTests` expectations were rebased because the
temporary family is now REAL-integrated (ready via actual bound keys;
privacy stays honestly blocked; the frozen-family substitute rule kept).
Authored/compiled/executed status lives in the qualification receipt, not
this note.

### G02 DatabaseManager v46 freeze (2026-10-20, Main integration guard)

`Sources/FloePersistence/DatabaseManager.swift`: the overlay SYMLINK was
atomically replaced (link itself; upstream never written) with a byte-identical
regular mirror of upstream `currentSchemaVersion = 46` at SHA-256
`5ab9f989…`-verified freeze (full hash recorded in
retained private qualification record (`databasemanager-v46-freeze.txt`)).
This freezes the Android binding at the existing v46 chain while tracked iOS
main moves to v47 (`V47ShortcutInbox`, NOT included on Android); no Swift
logic, schema or migration changed. A later coordinated portable migration is
documented separately (shared/ANDROID_PERSISTENCE_BASELINE.md is a Main-owned
future note), never by silently repointing to newer upstream bytes.

### goal-core code batch (2026-10-21, job-7efd60bb51d14f02 — SOURCE ONLY, NOT compiled/tested)

Additive native run-control batch (plan.accept / goal.confirm /
conversation.compact, structured `goalDefinition` on ordinary `run.start`,
and the original post-run goal evidence-review/gate/CAS/continuation lane).
Ledger deltas (accepted by MAIN_RUN_CONTROL_CLOSURE_DECISION_20261020.json):
bridge matrix 84→87 tuples / 82→85 distinct commands (three appended
tuples, no rename/delete, mailbox 64/16/64KiB unchanged, no `child.create`);
feature baseline 182→183 operations / 40→41 G02 (ONE explicit
`CHA-MANUAL-COMPACT` operation, append-only; 36 families / 85 work packages
unchanged); `RunDomainError.Reason` gained exactly ONE additive closed case
`conversationActive`; `RunStartQuery.allowedKeys` gained exactly ONE
optional additive key `goalDefinition` (goal mode only, create-intent
refuses).

Module deltas in this overlay:

1. `Sources/FloeAgentRuntime/IntelligenceStore.swift` — the overlay SYMLINK
   was replaced with a regular reviewed mirror. Upstream bytes are
   PRESERVED VERBATIM (upstream SHA-256 at mirror time
   `ce8febbfc7ea31c8d6d769ceb172ee42aaadd79a219ec0c4660491282acca1b5`; the
   mirror's first 1611 lines diff clean against upstream). Everything added
   is a documented suffix block only: closed typed
   `IntelligenceAtomicCommitRefusal`, statement twins that run INSIDE a
   caller-provided writer `Database` (`latestPlanInTransaction`,
   `commitPlanRevisionInTransaction`, `commitGoalInTransaction`,
   `commitStructuredGoalAtLaunch`, `commitManualCompactionInTransaction`,
   `messageTimelineFingerprint`) plus two actor entry points
   (`messageTimelineFingerprint(conversationID:)`,
   `commitManualCompaction(...)`). All existing actor methods/callers above
   the marker are byte-equal to the original; no schema change; ONE
   DatabaseManager; no new table.
2. `Sources/FloePersistence/RunLaunchStore.swift` — reviewed Android mirror
   (already regular): SECOND documented delta only — additive
   `AtomicIntelligenceRunLaunchStore` protocol + `prepare(_, expectedRow:,
   atomicIntelligence:)` overload executing the trusted commit hook AFTER
   the existing-row digest CAS and BEFORE the first durable write of the
   SAME transaction. Original `RunLaunchRequest`/`PreparedRun` fields, the
   first-mirror `activatesEmptyOrdinaryHeader` behavior and every existing
   signature/caller are unchanged (the private helper only gains a
   nil-defaulted parameter).
3. `Sources/FloeAndroidCore` — two new Android-owned regular sources:
   `RuntimeFacadeRunControls.swift` (the three wire handlers + structured
   goal factory + canonical prompt + compaction engine selection) and
   `RuntimeFacadeGoalContinuation.swift` (original post-run lane; real
   `.conversation` owned leases + single flight + CAS + in-process
   continuation via the SAME pipeline with the frozen role vocabulary).
   Narrow additive edits: `BridgeEnvelopeV3.swift` (three appended
   `CommandRule` tuples), `RuntimeFacadeRuns.swift` (launch-pipeline
   internal threading: optional `messageRole` default `"user"`, optional
   `atomicIntelligence` hook (ordinary + digest-CAS paths only), optional
   `capturedLaunch` frozen pair; ONE shared `compactingConversations`
   reservation checked at step 1 AND the step-6 pre-commit re-check;
   goal-mode/frozen-route registration + retire dispatch/cleanup; `Run
   DomainComponents.settings` additive nil-defaulted original settings
   store binding), `RuntimeFacadeRunModels.swift` (`conversationActive`
   reason; goal/plan revision identities; `StructuredGoalDefinition`;
   `PlanAcceptQuery`/`GoalConfirmQuery`/`ConversationCompactQuery`; three
   handler-plan bindings), `RuntimeFacadeRunBridge.swift` (three processor
   cases + retirement Task cancel), `RuntimeFacadeRunIngress.swift`
   (`RunModelAssembly.resolvePreferred` for the compaction lane),
   `G02DomainServices.swift` (bind `cluster.settingsStore`),
   `RuntimeFacadeConversations.swift` (additive `plan`/`goal` durable
   read-projection fields on `conversation.get`, nil-honest, trimmed first
   under page pressure; `checklist` stays OMITTED).
4. Tests (authored, deferred): `BridgeEnvelopeV3Tests` /
   `RunDomainHandlerPlan` counts synced 84→87 / 15→18;
   `GoalCoreRunControlTests.swift` added (real store/handler/lane paths,
   no mirrored constants as proof). The Kotlin
   `SettingsDomainV1Test` matrix case synced 84→87.

`Sources/FloePersistence/DatabaseManager.swift` stays the frozen byte-
identical v46 mirror (verified this batch:
`5ab9f9893f5297b5554b2afd5bbd42fbe6677151bc57accf7e0dd4085676c971`).
Overlay link total moves 257→256 (the IntelligenceStore link became a
regular mirror). The iOS `FloeAgent` tree was NOT written through any link.

Out-of-scope follow-ups Main must apply when composing (NOT edited here):
`scripts/check-settings-domain.py` / `scripts/tests/test_settings_domain_checks.py`
pin 84 entries and the old test literals; `scripts/check-fixtures.py` pins
182/40 operation counts. These constants belong to the same approved
additive ledger (87/85 tuples; 183/41 operations) and must be raised by the
integration owner, never silently bypassed.

### goal-core code batch — additive rounds 2/3 (2026-10-21, SAME job-7efd60bb51d14f02 — SOURCE ONLY, NOT compiled/tested)

Review-accepted follow-up rounds on the SAME candidate files above, per the
Main steers recorded under retained private qualification record (`goal-core-code-batch-20261021`)
(MAIN_UTF8_BOUND_CORRECTION_STEER / MAIN_APP_API_ADMISSION_AND_DETAIL_READ_DECISION /
MAIN_POSTRUN_STOP_SOURCE_REVIEW / MAIN_ACTIVATION_SUPERSESSION_STEER).
The three action-command wire contracts (`plan.accept` / `goal.confirm` /
`conversation.compact`) and the structured-`goalDefinition` `run.start`
payload declared in API_READY stay byte-stable; every delta below is a
body-only correction, an additive read member on an EXISTING command, or
internal control wiring. Ledger counts stay 87/85/183/41 (no new tuples).

1. UTF-8 prefix BODY correction: `ConversationTextBound.bound`
   (`RuntimeFacadeConversations.swift`) and `FacadeRunDomain.boundText`
   (`RuntimeFacadeRuns.swift`) now walk WHOLE UTF-8 sequences (lead byte
   determines width 1–4) and stop before a sequence that does not fully
   fit. Result is a genuinely valid UTF-8 prefix of at most `maxBytes`
   bytes with zero U+FFFD and correct zero-boundary behavior; the Main
   counterexamples `("中中",3)=="中"` and `("aa中中",3)=="aa"` hold.
   JSON/frame/page budgets are unaffected (measured after the fix; the old
   replacement chars only made output LARGER). No payload contract change.
2. Additive bounded DETAIL read on the EXISTING `conversation.get` (no new
   command tuple/label/store/table/schema; absent `detail` keeps the legacy
   reply byte-identical; a malformed `detail` is a typed envelope refusal
   BEFORE any read): closed request grammar `detail{kind goal|plan,
   id?, offset?(raw UTF-8 bytes), digest?, maxBytes?(1...32768, default
   32768)}` (continuation requires id+digest; mixed legacy arguments
   refused); paged canonical-JSON (sorted-keys, deterministic) delivery of
   the REAL durable `PlanDraft`/`ConversationGoal` rows with exact
   `kind/id/status/revision/digest/encoding/offset/nextOffset/totalBytes/
   truncated/content` plus the action-proof identities
   `revisionResourceID/revisionVersion` (goal `goal.<id>/rev:<n>`) and
   `planDigest`/`isDecisionComplete` (plan). First page without `id`
   resolves the current durable plan / latest NON-terminal goal, falling
   back to the latest TERMINAL goal so a completed goal stays inspectable
   (labelled by real status, never faked active). Every continuation
   re-resolves the owning durable row, proves digest/revision and the
   current owner/epoch/delete fences inside the read (stale content is a
   typed refusal; foreign/nonexistent identities reuse the SAME absence
   response). The FINAL serialized page (with real JSON escaping) is
   measured to fit the frozen 49152 page inside the 65536 frame via
   `FacadeFrameBudget.serializedBytes` shrinkage — never String.count.
   Additive `planAvailability`/`goalAvailability` flags explicitly
   distinguish summary TRIMMING from true ABSENCE. The ORIGINAL task
   checklist stays a SEPARATE service: the documented gap handed to Main
   (`TaskChecklistStore.latest(conversationID:/runID:)` →
   `TaskChecklist{conversationID,runID,revision,title,steps[{id,title,
   status,pending|inProgress|completed|blocked|cancelled,evidence[]}],
   updatedAt}`; `ConversationGoal` has NO checks field; the store is the
   already-linked shared authority; not waived, no parallel model, no new
   write, no arbitrary content/file handle API).
3. Real explicit Stop for the post-run review/continuation lane, wired
   through the EXISTING `run.cancel` only after the authoritative durable
   record/owner/state/revision proof and BEFORE the retired/terminal fast
   paths: `requestGoalReviewStop(runID:conversationID:)` synchronously
   (no await before the revoke) inserts the stop permit and removes the
   goal's continuation admission reservation for the EXACT completed run,
   then cancels the actual conversation-leased Task (transport unwinds
   cooperatively); the `.conversation` `RuntimeOwnedWork` lease stays
   attached until the handler REALLY returns (drain semantics unchanged;
   the existing retirement/privacy drain still waits it). Cancel acks
   `reviewStopping` honestly — never a fake settled/`alreadyRequested`
   while the review can still act, never a completed-history rewrite,
   never touching an unrelated or replacement run. `evaluateAndContinueGoal`
   gained stop/cancellation guards at stream entry, after the review
   await (a cancelled stream yields the ORIGINAL empty verdict and the
   caller then REFUSES), before the goal CAS, and at the final
   pre-`prepare`/launch boundary; the in-process continuation launch
   carries the additive default-nil `continuationStopPermit` through the
   SAME `start` pipeline and refuses at admission AND pre-prepare if the
   user's Stop won (a won C1 settles as the real same-activation run —
   no lossy bypass).
4. Activation SUPERSESSION fence (no timestamps anywhere in the proof):
   the review captures the real conversation-row activation
   stamp/digest via the mirror's additive `conversationRowStamp` actor
   entry, re-proves liveness before launch selection, and the durable goal
   commit now runs in ONE writer transaction via
   `saveGoalIfCurrent(goal,expectedRevision:conversationID:
   expectedConversationStamp:)` — so an OLD delayed review cannot
   re-order/mutate or auto-launch its old objective/frozen route after a
   NEWER explicit user goal/run C1 committed in the same conversation/root
   epoch; the existing `LaunchEpochFence` launch-fence primitive carries
   the liveness proof. Cancelling/invalidating an old review never fences
   or kills the newer user activation. Explicit user resume stays the
   original goal start/checkpoint path; no startup/background
   resurrection.
5. `RunDomainError.Reason` is now cumulative +2 additive closed cases over
   upstream: `conversationActive` (round 1) and `continuationStopped`
   (round 2/3; `.sessionFenced` code). No other vocabulary change.
6. `run.snapshot` gained ONE additive bounded read member `goalReview`
   (`none|active|stopping`, from the real work/stop registry via
   `goalReviewActivity(runID:)`) so the App can keep Stop available during
   review and show stopping until the REAL settlement; an inactive goal
   status is explicitly not a stopped proof. Page/frame budgets re-measured
   with the field present; all existing snapshot members unchanged.
7. Mirror integrity re-verified this round: the `IntelligenceStore.swift`
   regular mirror's first 1611 lines are STILL byte-identical to frozen
   upstream `ce8febbf…a1b5`; the additive tail now also carries the two
   extra actor entry points `conversationRowStamp(conversationID:)` and
   `saveGoalIfCurrent(…)` next to the round-1 `messageTimelineFingerprint`
   / `commitManualCompaction`. The iOS `FloeAgent` tree remains untouched
   (`git status` clean for it; nothing was written through any symlink).
8. Tests (authored, DEFERRED — not compiled/run): new
   `GoalCoreDetailReadTests.swift` (UTF-8 prefix helpers incl. the Main
   counterexamples, 2/3/4-byte cuts, exact/zero boundaries, cross-helper
   agreement; closed detail grammar and mixed-argument refusals; canonical
   reassembly + identity proof; stale-digest/foreign/mid-byte-boundary
   refusals; plan action-identity + availability flags; measured
   page-fit/progress loop) and `GoalCoreRunControlTests.swift` additions
   (stop-during-live-review lease-held-until-real-drain with no late
   writes; delayed review cannot mutate or launch after a newer user
   activation via the controlled barrier; stop scoping refuses
   foreign/replacement/new-generation targets; `reviewStopping` ack +
   snapshot readback follows real settlement).


## Alpha3 native freeze (2026-10-21)

The Android RunStore and IntelligenceStore are reviewed regular mirrors with
additive goal/resume behavior over the original v46 stores. Explicit resume
commits the original preparing state transition and native activation marker
in one writer transaction; cancellation and retirement recheck the exact run
owner before handing off. No Android database migration was added.

ConversationRunService.swift is now an exact-byte regular mirror of the
source used by this Android batch (SHA-256
`8dcb6ce34a18155438daad664c6ee2d691fd04dcbe6d9916d6bdad03a5d307f2`).
The relative link previously resolved to a different body on current iOS main;
this mirror preserves Android build provenance without changing that iOS file.
The remaining 254 relative source links retain their original authority.
This normalization changes file ownership only, not the compiled behavior.
Future upstream adoption requires an explicit diff and relevant checks.

The current ARM64 Android release core was crosslinked with Swift 6.4.1,
API 28 as the compatibility floor and 16 KiB ELF load alignment. Its runtime
closure contains 19 libraries; the ten SDK libraries outside that closure are
excluded from staging. Native compilation and static packaging evidence are
separate from App/device acceptance. Original symbols and canonical versus
packaged hashes are retained with the private exact-source artifacts.

## G02-R7 private-workspace cleanup repair (2026-10-21)

`Sources/FloePersistence/WorkspaceStore.swift` was previously a relative
symlink into the protected iOS tree (`../../../../FloeAgent/Sources/
FloePersistence/WorkspaceStore.swift`). The bridge normalized a symlink
scope to the iOS destination, so the Android owner atomically replaced ONLY
this Android path with an exact byte-for-byte regular mirror before the
cleanup repair. The upstream file was not modified and still has SHA-256
`be046a7c7365116498d724bebf5bf176eb824b39678fe70d01a9c859f63c1da6`;
the regular mirror had the same hash at conversion and carries the
Android-only additions below. Future upstream adoption of this file
requires an explicit diff; the remaining relative links are unchanged.

The Android-only additions are marked `ANDROID-ONLY (G02-R7)` and are the
only changes to that file: `retirePrivateTaskForCleanup(workspaceID:
expectedRelativePath:)` performs the survivor/kind/exact-path/durable-queue
admission and the conditional `workspaces` delete in ONE original
`DatabaseManager.writer` transaction (no rehoming), and
`finishLocalCleanup(workspaceID:expectedRelativePath:)` deletes only the
exact queue binding after a real file effect. The original `pendingLocalCleanup`,
`finishLocalCleanup(workspaceID:)`, `deleteWorkspace`, schema, V36 trigger and
queue are byte-unchanged. No new migration or parallel ownership registry was
introduced.
Main qualification, 2026-10-22: the focused `EnvironmentOwnershipTests`
suite passed all 20 tests after correcting five actor-property assertions
in the test source (the original compiler failure was retained). The
`FloeEnvironments` target then produced all 13 ARM64 object files with
Swift 6.4.1, `aarch64-unknown-linux-android28`, six jobs and the pinned Android
SDK. This is actual object compilation, not typecheck-only evidence. The
nine linked original files were checked against the integration source.
This verifies the environment component; it does not prove the future
App/JNI lease-to-process bridge, merged rootfs, service or tool routing.

G03-R1 integration source check: the occupied iOS checkout predates main's
`ToolExecutionOutput.outputFiles` and `ArtifactNamespace.runOutputs`
additions. Main's shared Tool contracts require the original
`FloeModels/RunOutputFile.swift`, which the older Android per-file source
list omitted. Its byte-identical source at
`ee1816ae41fd6d74826696f02ffeb3ebcc1f0965` is included as an explicit
snapshot, preserving the occupied iOS checkout. Qualification materializes
original linked inputs from the actual public base, retaining only the
existing documented Android overlays; this avoids mistaking the older
local iOS branch for the published integration source. The same source
form must be used for the next full shared-core build.
The integration component was then compiled with the explicit OSS Swift
6.4.1 compiler and matching Android SDK against the actual public-base
originals, including that missing model. All 13 environment object files
were produced for `aarch64-unknown-linux-android28`; this was not a full
App rebuild and did not repeat the device cohort. Initial minimal-host
resource setup and accidental system-compiler failures were retained.


## G03-R2 shell, jobs and lifecycle integration (2026-10-22, implementation)

This section describes source ownership and platform deltas. It does not
claim a qualified native library, product APK or device behavior. The
integration uses the immutable public-main originals plus Android overlays;
the occupied older iOS checkout is not the qualification source.

`FloeAndroidShellTools` retains six original relative links:
`DesignGuestWriteGate`, `SessionExpiryScheduler`, `ShellCommandPolicy`,
`ShellInputValidation`, `ShellOperationJournal`, and `ShellOutputSanitizer`.
Its narrow mirrors retain the original service/session/tool contract:
`LocalShellBackend`, `LocalShellService`, `LocalShellTool`,
`ShellSessionCenter`, `ShellSessionTools`, and `ShellToolRegistration`.
The Android mirrors omit Apple-only guest-shape/backend references and
carry the real original run, conversation, environment and tool-call
identities into the typed Android transport. The additional tool-call
identity is Core-private correlation metadata and is removed before the
runtime command payload. `AndroidLinuxShellBackend` and
`LinuxShellTransport` are Android-owned. They admit only the resolved
Linux backend; uncertain transport, cancellation and caller timeout retain
ownership until actual stop/release proof. A host interpreter is never a
fallback. The single workload gate also covers detached reconciliation.

`FloeAndroidJobTools/NativeJobHandlers` is an original relative link.
`BackgroundJobService` is a narrow original mirror with additive observation
and cancellation of its actual owned processor tasks. The original durable
store, runtime-issued submission provenance, terminal state writes and
dependency resolution remain authoritative. `BackgroundJobTools` requires
an explicit trusted output root and permits composition without tool
advertisement; it does not expose unfinished execution. Android-owned
`JobLiveWork` and `ExecShellJobRunner` bind processor lifetime to actual
Root/foreground ownership and require remote settlement proof before
terminalizing a shell job. An awaited independent task carries stop
reconciliation after cancellation of the processor's caller.

`FloePersistence/RunLifecycleRetention` is now a narrow mirror of the
original file: only the canonical spool-root resolver changes. The accepted
native Root binds an explicit directory and epoch; writer and retention
consume that same resolver. Unbinding follows actual native store close
for that epoch. There is no process-global Application Support fallback.
The original retention transaction and ownership checks stay intact.

Core-owned composition in `RuntimeFacadeLinuxBindings`,
`RuntimeFacadeJobBindings`, `G03JobLifecycle`, `LinuxShellJobSettlement`,
`LinuxShellMailbox` and `RunForegroundProjection` reuses the existing
accepted Root, database, conversation deletion fence and runtime work
registry. Job processors acquire their actual foreground protection before
target execution; original terminal callbacks retain ownership through
output/dependency writes. Root retirement first suspends new admission,
then leaves the proof channel available until real job and shell cleanup
has drained. A stop request, notification click, Binder death, PTY EOF or
reaped root PID alone never releases the environment.

Model shell/job advertisement remains disabled until the actual independent
workspace exchange and runtime capability are qualified. API/JNI binding,
object compilation and App acceptance are separately recorded in the
current progress document; historical component checks do not cover later
source changes automatically.

A configured shell work-tracking hook now fails closed when original Root
ownership is refused; omitting the hook retains standalone module behavior.
The product composition advertises only qualified `exec.shell` at this stage.
Interactive `shell.*` implementations remain reusable source, pending their
IDE/session ownership integration, and are not advertised merely because
an engine can start a PTY. Process exit and Core file-save receipt are distinct:
a zero command exit cannot produce a successful tool result while workspace
save is conflicted or unknown. The trusted host confirms file status from the
Core grant's actual export receipt and drains entered Core file callbacks
before completing the native poll/job proof.


### G03-R2 remote-advance link audit (2026-10-22, job-4d35db884ec64d95)

Origin/main advanced 6b76ede0 → 12e36ba7b41d24634526ea55568fe88e4de26745
(parallel iOS merge; the Android diff from 6b76 is empty). All 268 per-file
original links were independently re-verified against the 12e36 blobs
(`git cat-file` byte compare, 264 identical). Exactly four linked targets
changed upstream and are handled as follows:

| Link | Handling |
| --- | --- |
| `FloeAgentRuntime/DelegateTool.swift` | refreshed to the 12e36 blob: additive `runner(for:)` getter over the existing live-run map; no new platform surface. |
| `FloeAgentRuntime/ChildToolDiscovery.swift` | refreshed to the 12e36 blob: additive bounded durable-checkpoint snapshot of the child's OWN selection; resume re-derives the offered universe from the CURRENT parent ceiling. |
| `FloeSkills/OfficialBundledSkills.generated.swift` | refreshed to the 12e36 blob: generated skill-catalog asset/markdown revision only (floe-office 1.4.0→1.5.0 exact-text guidance). |
| `FloePersistence/TaskScheduleStore.swift` | **pinned Android regular mirror at the OLD 6b76 blob `b9e261f9dbc9dc1bd2fa416f0fb5a3c2386dc035`** (git-blob verified; file is no longer a symlink). The 12e36 version adds cleanup-reminder SQL whose GRDB/schema dependencies are NOT part of the Android R2 package; porting them (or unrelated iOS schedule/migration work) into R2 is out of scope. The mirror preserves the exact previously-qualified bytes; the iOS original was never written through. |

### G03-R2 shell ledger ↔ conversation-deletion lifetime (2026-10-22, job-4d35db884ec64d95, coordinator steer)

A detached `exec.shell` may outlive its parent run. `ledgerIndex` retains
settled dispatches while engine leases or claimed `shell.start` tickets
remain, but the ORIGINAL `RunDomainDeletionLifecycle.drainOwnedWork` loop
previously only saw run ownership (empty once the parent is terminal) and
durable-job tokens. The contract is now closed with the EXISTING
authorities, no new stores:

* admission requires the ORIGINAL `ToolContext.conversationID`; without it
  the tracking hook returns nil and `LocalShellService` refuses dispatch
  (fail closed, no workspace guessing);
* every ledger worker attaches a REAL `RuntimeOwnedWorkRegistry` receipt
  (kind `.tool`, owner `linux-shell:<conversation>:<run>`, durable-job lane
  precedent) before dispatch and detaches it exactly once only on the
  proven release — never on cancel/timeout/EOF;
* target-only surface `tokensForConversation(_:epoch:)` and
  `drainConversationTick(conversationID:epoch:)` mirror the durable-job
  shape and run INSIDE the original fence loop; unrelated conversations and
  global counts never block a target drain;
* the ledger end predicate became run-scoped
  (`LinuxShellMailbox.hasLiveTickets(runID:)` + `ownedSessions(runID:)`),
  while process retirement (`isDrained()`) keeps the conservative global
  view.

### G03-R3 independent Android cohort (2026-10-23)

`FloeAgentRuntime/Personalization.swift` is an exact regular mirror of the
previously qualified e3b0d629 Android input (SHA-256
`666d80cc6c8721f28543cd1a268001b0e41f2693e5d7dfca25f24cfd63467f9c`).
The concurrent iOS update replaces revision-history APIs and requires its
new persistence migration. Android retains its existing API and schema for
this Linux-runtime delivery; importing that independent feature is deferred
to a complete API/persistence integration batch. No iOS file is modified.
The Android implementation bytes are unchanged; only the source link is
replaced so builds from the published commit remain reproducible.


### G04-R1 workspace, native Git, archive and browser source integration

The G04 overlay uses the immutable public `3fd597b537590b4e6c11c0a25f413361a66b42b6`
interfaces for workspace files/editor, archive and Git services. New Android-owned
facades keep native task/workspace/revision authority, bounded content channels
and provider transport separate from rendering. Platform patches and exact
upstream file hashes are retained beside their vendored sources.

`Vendor/Archive/*/SOURCE-PIN.json`, `Vendor/Archive/*/floe/SOURCE-PIN.json`,
`Vendor/Network/SMBClient-0.2.1/SOURCE-PIN.json` and `Vendor/Git/PINS.json`
freeze archive codecs, network mounts and the native Git graph. The liblzma and
libarchive target source lists/configs are the exact exported portable recipes;
Android compiles their C sources into the same shared product. ZIPFoundation's
existing MIT notice is unchanged. Dependency/license metadata is indexed in
`planning/SHARED_SOURCE_PINS.json` and bundled legal assets.

Git remote operations install the verified current Android TrustManager bundle
through the bounded host/native seam and serialize the global libgit2 TLS
configuration for the entire operation. HTTP API clients retain the existing
FoundationNetworking system-CA transport; user-added CA behavior differs and is
not represented as identical. No credential URL or trust-all fallback is added.

This records source integration. Actual Swift 6 Android object compilation,
linking, App entry binding and device behavior are independent qualification
steps; component-host success is not full App acceptance.


## G04 vendor-input provenance coverage (2026-10-24)

`native-manifest.py` records relevant Swift and native inputs from both
`shared/Sources` and the reviewed `shared/Vendor` tree. This includes the
Archive, SMBClient, SwiftGitX, MbedTLS, libgit2 and Floe shim sources, headers,
module maps, assembly (`.s`/`.S`) and include parts (`.inc`). Existing
`sharedSources`, `cInputs` and `sourceLinks` fields and schema version 1 are
retained. Source links bind their actual target bytes; unreadable, broken or
out-of-repository file links remain errors. `--check` remains read-only.

Coverage does not prove every upstream platform file compiled into the
library. Generating a manifest also does not retroactively qualify a prior
binary: preserve the exact successful build/source snapshot and library
hash, then generate the packaging manifest from the final source and that
artifact. Local iteration may reuse an unchanged separate LinuxAuthority
library after checking its source dependency closure and saved artifact;
regenerating source provenance is distinct from rebuilding the library.

Fifteen focused synthetic regressions verify vendor mutation/deletion,
source-link identity and refusal, existing minimal fixtures and read-only
checks. The pre-change failures are retained in the local qualification
record. The G04-R1 Core cohort has actual Swift 6.4.1 Android ARM64 object
compilation and linking evidence, including 16 KiB load alignment; App/JNI,
behavior and device acceptance remain separate delivery gates.

## G06 Notes authority (2026-10-29, job-f82af38369cb4b96)

- Source: public iOS `FloeAgent/Sources/FloeNotes` at immutable commit
  `96cd41c92ad20a8070776887ccbf3a3967e7d8a3`, imported per file into the frozen
  native mirror `FloeAgent/Sources/FloeNotes` and linked from
  `Sources/FloeNotes`. The iOS source, `FloeAgent/Package.swift` and the rest of
  the frozen mirror were not refreshed.
- Android adaptations (both documented in the mirror and
  retained private qualification record (`SOURCE_BINDING.json`)):
  1. `NoteLocalization.swift` replaces Apple-only
     `String(localized:defaultValue:)` with the product `FloeL10n` lookup plus
     the exact English fallback; the iOS target keeps the original.
  2. `NotesStore.resourceRecord(_:)` / `NoteResourceRecord` is a read-only
     metadata projection used by the Android resource contract. No mutation,
     reference or collection rule changed.
  3. `NotesStore.deleteNotebook(_:)` permits deleting only an EMPTY notebook;
     a populated notebook is refused with `notebookNotEmpty` so documents are
     never silently orphaned. Required by the C1 library contract.
- The module keeps the original FloeNotes SQLite/GRDB schema (`notes.v1`–`v5`),
  content-addressed resource store, FTS5 search, archive codec, edit/rebase,
  cover policy, proposals and mind-map layout. No second Kotlin notes database
  exists.
- Target `FloeNotes` (Swift 6 language mode) depends only on `FloeCore`, `GRDB`,
  `ZIPFoundation` and the pinned `swift-crypto`; no new third-party product
  dependency was added. Host builds of `FloeNotes` and `FloeAndroidCore` passed
  on 2026-10-30; see the lane CONTRACT.json for exact commands and limits.

## G07.1 phone-network tools and terminal timing overlays (2026-10-30)

`FloeAndroidNetwork` is Android-owned MPL-2.0 source. Its six `network.*`
AgentTools use the existing ToolCatalog/ToolRunnerRegistry and a bounded,
epoch-fenced host mailbox (`G07NetworkHostMailbox`, `G07NetworkToolBindings`).
The Kotlin phone-network service owns the Android API measurements; the Swift
module validates the measured envelope and emits bounded structured JSON.
Neither guest DNS nor WebDAV/SMB mounts are represented as phone diagnostics.
No Apple Network.framework implementation or privileged capture backend is
silently substituted. Temporary chat's public-web ceiling is preserved.

`Sources/FloeAndroidShellTools/ShellOperationJournal.swift` is now a copied
Android overlay of the previously linked original under
`FloeExecution/Shell/ShellOperationJournal.swift` (original SHA-256
`bde51ea4bee81bc4d66381314eacb71a108ed7248664b85c8ecdf70fa753bbd8`).
The frozen iOS mirror remains byte-identical to that original. The G1 delta
adds optional `phaseTimings` to the existing journal entry, omitted when nil;
old journal records and existing field meanings remain valid. The historical
G03-R2 six-link inventory above is unchanged as a dated record; this entry
supersedes its classification for this file only.

The existing Android `LocalShellBackend`, `LocalShellService` and
`AndroidLinuxShellBackend` overlays add a per-call `ShellRunReport` carrying
the outcome and its own measured timing together. A separately read global
"last timing" is not used to attribute journal records. New
`TerminalLatencyPhases` reports monotonic closed-name phases with absent
measurements explicitly unobserved, without command text or paths. Buffered
output pages skip the prior 50 ms sleep only while bytes and output capacity
remain; cancellation, timeout, process/lease release and workspace export
proofs are retained. Host compilation/tests do not establish Android device
latency or an installable release; those results are recorded separately.

## G09-R1 creative Canvas/media project store (2026-11-01)

`Sources/FloeAndroidWorkbench` is a new target containing the SEVEN portable
`FloeWorkbench` files identified by discovery, copied byte-for-byte from public
main `b192df7e6ea36dd3bd5a0ca50446cb91df017fdb` (the frozen App source baseline
`bb2afce0f238d84625240da87a1d4ce618ba74af` shares the same Android subtree):

| File | SHA-256 (b192 source == Android copy) |
| --- | --- |
| `MediaProjectModel.swift` | `0b7dbcdd1abc98b2dfd9511f07c44521ed9f89ff6b7e7caa6523714e79e56cab` |
| `MediaProjectStore.swift` | `21736b273b36dfafbbf4a8f9f6145780ba0431b007eb9565d88ef2013e236cb3` |
| `MediaTransactions.swift` | `86da795685f7a6e29e4013bfb7e37577fa2566e1ea9a5117ae8aad757be57be8` |
| `MediaEditCommands.swift` | `c0aec0953856e5e3c4c7fe4438264b8af6b2676ef1eab5f7e858f4f1f3680ac7` |
| `MediaTimelineMath.swift` | `4d8929d37075a62cbcaa92519c20597ad87ac4181ebacfa0e3e120985a669c9d` |
| `LayerLayout.swift` | `9086fc6ad2a604d0aa7eb711812ee30d4a180409aeb7cca5025643fca96b6552` |
| `MigrationSupport.swift` | `a3d938e8fe84339253cf91d6a2aefc84fb3205a97fc8a393266e477738c999c2` |

No platform patch was needed: all seven files import only Foundation and (where
required) `FloeCore`; no AVFoundation, Media3, CoreGraphics, CAD, renderer,
tool, proposal, UI or app file is vendored. The target compiles under the
package's Swift 6 strict-concurrency settings. Canvas project/asset/revision
authority reuses the already-linked original `FloeCore/CanvasProjectModels.swift`,
`CanvasOperations.swift`, `CanvasDrawingRevisionHistory.swift` and
`FloePersistence/CreativeAssetStore.swift`; no second Canvas or media store was
added. The new G09 files under `FloeAndroidCore` are Android-owned MPL-2.0
host/wire code; Android-only storage rules (accepted-root derivation,
durable receipts/journal, explicit workspace resolution) are documented in
the lane handoff.

## G09-R2 image/video provider refresh (2026-11-01)

Nine `Sources/FloeProviders` entries were refreshed from the public source
commit `10fc0083c0f8e341ec97ec517c20cfa4e45d7d09` (tree
`24045043df0418a3a96f0162517691f475320488`, provider subtree
`b1fa7c173d5a4e573ab448c67a4cb44680ba84a1`). Three files are additions and
six replace per-file symlinks into the older `FloeAgent` donor
(`49222ba1edd558645900a18909aa2c80aad13d5b`). The symlink directory entries
were replaced with regular files via atomic rename; the link targets were
never opened for writing. The donor targets' SHA-256 and modification times
are unchanged.

| File | SHA-256 (10fc source == Android regular) |
| --- | --- |
| `AlibabaEndpointIdentity.swift` | `8dc91836e93e619a3d71ba242159654498e59d1ff6d9cf041df3affbe253e464` |
| `Seedream5ImageFamily.swift` | `a3bb5193bb3be6102adffd64a907c0ba9f94b3c9fe4f2eea7e545d5553ee34cd` |
| `KimiImageAdapter.swift` | `b113e69bb9ab92a1445a42366b98520b7cd9fb58d9d4b070ba25dd632fda8d56` |
| `ImageAdapters.swift` | `53b28c6170760e31411350ebe769e57f8da56798f3fa08db4f03f41da5fa1537` |
| `ImageProviderAdapter.swift` | `3f412815cc1e3e3c33edda615c8efc3330059d0a128e85684fc1550610effe5a` |
| `ImageGenerationPresetResolver.swift` | `1dfd80c057a3c152591a954a51577a5c6bf0382525a1f480ce0c31176de77e67` |
| `VideoProviderAdapter.swift` | `ad00b5237fc49d04c342133909f8d489b09ab0750ed1f931281828538e7b1de0` |
| `VideoModelRegistry.swift` | `5fecd1a979ea5ca9b08a0588be8f96f3ad25ae2dc23814237445dd61e6cfa207` |
| `VideoReferenceImageSupport.swift` | `138218dc86e41260e78619b0fad30fa19698e23f9ee2c7d6a9dab050d568d4ac` |

This supersedes the G09-R1 link classification for exactly these nine entries.
`ProviderAdapter.swift` (the Android incremental-transport copy) is untouched:
SHA-256 `689d0b8f36c242a8211554c3bb0e9ccf1f4be3bae9e1b3cbf4db2d01e6cf4c46`
before and after. No chat/SSE/speech/authentication/catalog/settings/Package/
API-contract/App UI file changed.

The refreshed routing requires two support types that did not exist in the
older donor. Main supplied them as separate regular files (no whole-file
`ProviderProfile.swift` replacement):

| FloeCore file | SHA-256 | Provenance |
| --- | --- | --- |
| `ProviderBillingEndpoint.swift` | `90b71095372bf31268a95d6e6cfc475eca084028d477deedc2f66b1152d2dd62` | byte-identical 10fc file |
| `KimiCodeEndpointIdentity.swift` | `9feb4c96172e07bede78c930ae34bb8929e549376bc83e46402d8750fab6ea36` | exact `KimiCodeEndpointIdentity` enum section from 10fc `ProviderProfile.swift` plus Foundation/SPDX/provenance header |

Targeted Swift 6 object compile of `FloeProviders` (Apple Swift 6.4,
Xcode 27.1, warm `swift-native` scratch) completed with rc=0 on 2026-11-01.
The synthetic `G09R2ProviderRoutingTests.swift` source was authored and
typechecked against the built modules, but was not executed in this package;
the coherent R2 batch owns test execution. `ProviderCatalog.json` is not part
of this refresh (the older catalog may not list every new plan/seed model
until the separate catalog slice lands). R3 owns ARM64/APK/device/real
provider/media/visual acceptance.

## G09-R2 media-only catalog slice (2026-11-01)

`core/swiftbridge/src/main/assets/provider/ProviderCatalog.json` retains its
20-provider Android catalog and chat/authentication behavior. Only Alibaba
image/video metadata and service-offer model lists were selected from the
public iOS resource at `10fc0083c0f8e341ec97ec517c20cfa4e45d7d09`
(upstream resource SHA-256
`fe603289604db6f060d640104447e57394d62209c67d96334d3ead8671565fa6`).
The Android result is SHA-256
`b72cb804f702a6c85be95b3c2c4443e35e809f49ea4c4e7c0bd2d8a36b72af81`.
The remaining 19 provider records and existing chat model ordering are
unchanged. Companion presentation code reads the actual image/video
service-offer models rather than guessing media support from chat names.

Plan-specific preset templates were not added to this catalog slice.
The provider adapters support explicit configured endpoints; this record
does not claim all plan presets or real-provider behavior are qualified.
No provider call, credential migration or paid test was performed.

## Provider catalog refresh (2026-11-24)

The Android packaged catalog now uses the unmodified iOS resource
`FloeAgent/FloeApp/Resources/ProviderCatalog.json` at `d38a0dd26`.
Its SHA-256 is
`ef68de9f4c5b6b1ec23e58cfa0b6945845961c96af5695de95906805ead8e7a8`.
The 23 entries include Google Gemini Chat, Volcengine Agent Plan and Alibaba
Token Plan. The existing schema validator and hidden-preset list apply.

## G09-R2 portable media tool source (2026-11-01)

Four additional `FloeAndroidWorkbench` files are byte-identical exports from
public source `10fc0083c0f8e341ec97ec517c20cfa4e45d7d09`. The existing
`FloeTools` target is added as a dependency; no platform renderer is copied.

| File | SHA-256 |
| --- | --- |
| `MediaProjectHostSupport.swift` | `47f869f6145786a015e44a096af6002732faa441f4e0d75b839c9cf82627e9ea` |
| `MediaProposal.swift` | `f0b3449851dcd4f241d82cc130ca450b0da8e885a636ef036e57c6ed25fba243` |
| `MediaProposalGrantStore.swift` | `1f5bcb1a203ff4aca5525d975a53efea4f536c80e9eddec090a16a8a003d5bf3` |
| `MediaProjectTool.swift` | `f5b1737c3098b1a9f582cbc83735790984a8faf54fc87eeeaaac5f25fd82cb6a` |

These define the original media tool, proposal/grant rules, command coding and
`MediaProjectHost` protocol. Source integration does not register the tool:
Android still must supply the real owner-bound host and render-ticket
export path before discovery may advertise it. No export/inference/device
result follows from copying or compiling these files.

`MediaPlatformExportReceipts.swift` carries only the two receipt value types
from the same source commit (`WorkbenchImageRenderer.swift` and
`WorkbenchVideoRenderer.swift`), with public memberwise initializers for the
separate Android host target. Fields and conformances are unchanged. No
CoreImage, AVFoundation or substitute renderer is included. The initial
object-build failure identified these missing value types and is retained.

## G09-R2 task-context data-only overlay (2026-11-01)

`Sources/FloeAgentRuntime/ConversationRunService.swift` is an Android-owned
REGULAR file (not a relative symlink), so nothing here writes through to the
iOS tree. Its original public-source anchor is
`FloeAgent/Sources/FloeAgentRuntime/ConversationRunService.swift`, SHA-256
`8dcb6ce34a18155438daad664c6ee2d691fd04dcbe6d9916d6bdad03a5d307f2`; that iOS
file was NOT modified. The Android preimage for this round was
`a333e19b38ed39ebfb9c3af81dd8b0ea80e453c752f177195da49b870767161b`.

This round adds ONE narrow, DATA-ONLY overlay, nothing else:

* `ConversationRunService.RunContext.taskResources: [String]` (default `[]`);
* one bounded data section in `buildContextMessage` ("Connected task
  resources") that explicitly frames the identities as reference data, not
  permission.

An empty/default `taskResources` reproduces the previous prompt exactly, and no
permission, approval, tool-authority, history or temporary-session semantics
change. The value comes only from the accepted creative generation's durable
explicit-selection marker
(`G09CreativeDomainService.r2MediaTaskContext` →
`G09R2MediaTaskBindingStore.currentSelection(taskID:)`), is excluded for
Notes/temporary runs at assembly, and is rechecked against the same
un-stopped accepted epoch/root after the read await. It grants nothing: every
`media.project` call still goes through the original runtime authority and the
exact task/environment/workspace binding CAS.

The additive task-association table (Android-owned store, same accepted
database, no `user_version` change, no migration-registry change) also gains
one nullable `selected_at REAL` marker, written ONLY by an explicit Ask AI
selection (a same-project reselection refreshes it; pin/background updates
never touch it). Existing pre-fix tables are altered idempotently and
backfilled from `created_at`, which was itself the selection time. No optional
V50 patch is required or applied.

Final Android regular hash after this round:
`5e19292574adaf36fe69a8e6a022e9d151c322ea36b7b326809cd0c40b8b737f`
(bytes 110,384). Original source untouched; future upstream adoption requires
an explicit diff and relevant checks.

## C01/C03 additive Android source overlays (2026-11-02)

`FloeCore/ProviderSaveRunner.swift` and `FloePersistence/SettingsStore.swift` are materialized Android overlay files. The former preserves the provider region through read-edit-save; the latter adds atomic raw-value compare-and-set on the existing app_settings table. Their frozen donor preimages were respectively `7fbf0a39b5341b7e51ce8a0692f85481a78fde2daadebc9ca4a37e731730cd33` and `aa48dc53b4e7efad03dfa640f07c682c1114753ab3f1000b96521adfebaee67f`. Frozen donors and the native iOS checkout were not modified. No database table is added by the settings CAS method.

C01 conversation pinning uses schema 50 and preserves R2 tables/selected_at. C03 system/cloud speech and media transcription are source integrations; object compilation, Android linking, App/device behavior and provider qualification are pending the unified all-code cohort. Existing packaged native libraries do not prove these new sources are linked.

## C02 Android Hub overlays (2026-11-02)

The Android FloeSkills per-file source links were materialized byte-for-byte before the Android platform and full-catalog consumer changes. CuratedSkillHub/Models/Review/Upgrade and SkillDependency/RuntimeDependency reuse fixed iOS Git object a59b4d4005f616c611df67fab7620e9853c525b9; the legacy four-package client remains separate. Original frozen donors, compiled trust keys and the native iOS checkout were not changed. Android dependency preparation uses the existing selected guest exec.shell/jobs services and verifies signed evidence plus actual installed bytes; shell registration glue is a separately tracked integration dependency. These are uncompiled source changes pending the unified cohort.

## phone.act known-password input protection (2026-11-10, n02-password-runtime72)

`Sources/FloeAgentRuntime/ToolArgumentSanitizer.swift` is a narrow overlay
copy of `FloeAgent/Sources/FloeAgentRuntime/ToolArgumentSanitizer.swift` in
this source checkpoint. Both files have SHA256
`eed6adee580141bb741a39c6901f179610894888b666d0863f0175449324b5cd`.
The identical copy keeps the Android runtime subset self-contained; it is
not an independently evolving scanner. Scope: header/cookie credential names plus the
conservative phone.act rule (any root-level `text`/`sensitiveText` key,
case-insensitive, action-agnostic; malformed/non-object phone.act payloads
omitted whole; the `phone_act` alias normalised exactly). The live dispatch
copy always keeps the exact authorized bytes.

Android copied-runtime integration (the shipping runtime copies, NOT a
blanket port of current iOS `AgentRuntime`):

* `ConversationRunService.swift` — `toolRequest` event input is scrubbed over
  the FULL argument data BEFORE the 32 KiB bounded projection (truncating raw
  JSON first could cut a credential in half and defeat the scrubber).
* `AgentRuntime.swift` — the pre-dispatch durable dispatch snapshot, the
  recovery checkpoint's pending calls and settled replayed pairs, and a
  persisted `.waitingApproval` state are written through
  `ToolArgumentSanitizer.sanitizedForPersistence` COPIES; live dispatch,
  approval and executor bytes are untouched. Scrubbed call IDs are persisted
  as the new additive checkpoint field `sensitiveToolCallIDs` and restored
  into a non-replay set on resume; `repairInterruptedToolPairs` fails those
  calls closed (never-dispatched vs interrupted-after-dispatch variants) so
  neither automatic resume nor a restored pending approval can dispatch
  redacted input. Ordinary actions and user.ask recovery keep their prior
  behavior; execution-ledger/digest semantics are unchanged.
* `AgentCheckpoint.swift` — one optional `sensitiveToolCallIDs: [String]?`
  (synthesized Codable, decode-if-present): older checkpoints decode
  unchanged, no format-version bump, no migration stack.
* `RuntimeFacadeRunEvents.swift` — the live pump RETAINS encoded harness
  frames, so `handleTracked` ingests/classifies a scrubbed COPY of
  argument-carrying events (toolLifecycle requested/started, approvalRequested)
  via `FacadeRunDomain.sanitizedProjectionCopy(of:)`; the business run is
  never mutated. The snapshot wire builder's pendingApproval page already
  emits callID/tool/reason only (verified, no arguments on that path).
* `Tests/FloeAndroidCoreTests/PhoneTextInputRedactionTests.swift` — synthetic
  regressions on the real boundaries: exact fake-executor live bytes vs redacted durable event /
  checkpoint / dispatch snapshot; pending-sensitive resume without dispatch;
  unchanged ordinary action; additive marker round-trip incl. older-checkpoint
  decode; facade durable event + live projection copy scrubbing across a
  cancel/retry resume. The five focused host cases passed on the exact
  production runtime after the checkpoint constructor was connected to its
  sanitized pending-call copy. An already settled cancellation keeps its
  denied receipt; only unpaired sensitive calls receive the non-replay
  failure. Host evidence does not establish Android device acceptance.

Frozen inputs untouched: the n02-known-password72 donor, the last public
Android71/code97 source `e9f94bd602efda39be91a39e4486bf60abc578ee`, all
`FloeAgent/` iOS sources and tests. No APK or device-delivery claim is made
by this source record.

## Device-namespace tool rename (2026-11-11, n02-device-tool-names81)

`device.observe` / `device.act` / `device.screenshot` are now the ONE
canonical tool chain for BOTH phones and tablets (previously published as
`phone.observe` / `phone.act` / `phone.screenshot`). Source-only packet;
no compilation, build, device or delivery claim is made here.

What changed:

* `app/src/full/.../DeviceAccessToolCatalog.kt` — the trusted FULL catalog
  now publishes the three `device.*` names and descriptions. The
  `PHONE_OBSERVE/PHONE_ACT/PHONE_SCREENSHOT` Kotlin identifiers are retained
  with the canonical device values (internal names avoid churn; an
  out-of-lane legacy JVM test references the identifiers). The catalog never
  advertises the old spellings, so a tool cannot be discovered twice.
* `DeviceAccessHost.kt` — dispatch/fence keyed on the canonical names
  (exact set, not a prefix); the `phone_observation_required` recovery code
  and every other host error code keep their historical `phone_*` spelling
  so legacy receipts stay readable; the recovery detail teaches
  `device.observe`.
* Shared Swift (`ToolArgumentSanitizer.swift`) — the new public
  `DeviceToolNames` table is the single bounded compatibility rule: exactly
  the three pre-rename spellings map to the canonical names (closed map,
  never a prefix/family match), and `ceilingAllows` makes persisted task
  policies written under either spelling admit the canonical tools. The
  sanitizer redacts `text`/`sensitiveText` for BOTH `device.act` and the
  legacy `phone.act` spellings, so previously persisted sensitive arguments
  stay scrubbed when re-persisted.
* `AgentRuntime.swift` — provider tool calls are canonicalised at intake
  (after `ToolAliasTable`), and the `allowedToolNames` ceiling checks
  (catalog filtering, main dispatch, child dispatch) are alias-aware.
* `PlatformToolHostMailbox.swift` — the trusted bridge normalises the
  bounded legacy spellings before catalog lookup; the task-policy ceiling
  check is alias-aware; the pause/presence question path accepts canonical
  and legacy device names.
* `UserQuestionCoordinator.swift` / `PhoneObservationReviewCache.swift` —
  interrupted-question recovery and observation evidence accept the
  canonical names plus the bounded legacy spellings; evidence keeps the
  call's original `sourceTool` spelling so identity carries truthfully
  across old/new persisted runs.
* Kotlin `PlatformToolHostPump.kt` (per-call interaction budget),
  `ConversationHostController.kt` (handover-question discovery),
  `ScreenScopeConsent.kt`, `PhoneActionArguments.kt`,
  `PhoneControlModels.kt`, `PhoneControlObservationReadiness.kt` — current
  contract docs and name-keyed gates updated; historical device-trace
  narratives in test files keep their original wording.
* Model-facing texts teach the canonical names only:
  `RuntimeFacadeRunAssembly.swift` (platform guidance),
  `G04ExternalEditTool.swift` (external-edit description),
  `FloeSkills/AndroidBundledSkillGuides.swift` (floe-android-device guide
  manifest + markdown).
* Focused regression source: `PhoneActObservationContractTest.kt` (pins the
  contract under the canonical names + asserts the catalog never advertises
  the legacy spellings), `DeviceToolNamesAliasTests` and
  `testSanitizerTreatsCanonicalAndLegacyActIdentically` (bounded alias +
  redaction parity) in `PhoneTextInputRedactionTests.swift`,
  `PhoneObservationApprovalTests.swift` (canonical + mixed-spelling
  evidence), `AndroidExecutionGuidanceTests.swift` and
  `G08PlatformToolAutoAdmissionTests.swift` (canonical names are ordinary-
  budget and never auto-admitted, legacy spellings retained as coverage).

Compatibility boundary: no historical data is rewritten; checkpoints,
committed steps, task policies, stored questions and persisted argument
records written under `phone.*` remain readable and resumable through the
closed 3-entry alias. Unknown `phone.*` names pass through unchanged and
fail closed at exact-name catalog lookup — never a universal alias. Existing
`device.*`-adjacent system tools are untouched: no collision, no new
capability, no broader grants.

Recommended follow-up (out of this lane's write scope): add the three
entries to `FloeTools/ToolAliasTable.swift` `renamed` so the generic rename
mechanism (discovery alias display, registry lookup) also covers this
rename; it can only ship AFTER the catalog rename, because
`PlatformToolHostBridge.validateName` refuses to bind any catalog name that
is itself a registered alias.

Frozen inputs untouched: the n02-owninput-launch81 lane
(`MainActivity.kt`, `OwnAppUserPresence.kt`, `PhoneControlSession.kt`), the
053a146cc DeviceAccessHost status-refresh implementation, all
`FloeAgent/` iOS sources and tests, and every historical PROVENANCE entry.

Primary integration, 2026-11-12: the recommended generic alias follow-up
above is now implemented in `FloeTools/ToolAliasTable.swift`. Its exact
three-entry `deviceInteractionRenames` is also the runtime ceiling's sole
rename source. Registry lookup resolves old names to canonical runners,
discovery advertises each tool once, and unrelated aliases cannot enlarge
the device ceiling. Fresh fixture descriptors use the canonical names;
historical calls/checkpoints and sensitive-input assertions remain intact.
Actual Swift object/test compilation passes 45 focused cases, and the
Android Full Release Kotlin consumer plus 46 affected JVM cases pass.
The primary's actual-input/NO_USER_ACTION relock repair is included in that
consumer build. ARM64 production, installation and fresh device behavior
remain separate evidence; no released Alpha80 bytes are changed.


## 2026-11-14 — paged device evidence and revocable controls

`PhoneObservationReviewCache.swift` retains successful pages of the exact same
observation in activation-local RAM, bounded by the host's 400-node/64,000-character
limits. The requested node keeps its original source-page header. A changed
observation/screen, failed or unknown result clears prior evidence; conflicting
node definitions remain ambiguous. The review prompt describes that page binding.
No observation lifetime, permission, approval decision or dispatch check is extended.

The Full host removes its floating control and notification synchronously on user
Stop/Takeover before backend cleanup, and queued presentation callbacks recheck
the existing live owner. The existing task observer also follows approval phases
so a wait for the user overrides the previous operation's visual completion.
The presentation remains separate from authority and cannot approve or restart work.

## 2026-11-14 — task-scoped stops and Linux background package review

Device Stop/Takeover state and asynchronous cleanup are bound to the exact
task/run and stop generation. A separately authorized live owner uses the
existing automatic admission path without inheriting another owner's stop or
grant. Global phone-service cleanup is serialized with admission; screenshot
consent remains independent from structured UI availability.

The package reviewer receives a distinct, app-resolved `localLinuxPRoot` route
for actual task shell work, including the bounded `jobs.submit` wrapper around
`exec.shell`. This route is not a VM or disposability claim and enables none of
the existing deterministic VM carve-outs. Supported argument normalization
occurs before review; authority retains the exact approved payload digest.

Shell reconciliation continues reading an exact retained session after a
transient read failure, within its original observation budget. Only a real
engine release receipt or proven runtime-generation replacement settles it;
errors, EOF and elapsed time do not.

Twenty focused methods passed in the actual Swift host modules, with unchanged
source inputs and package locks. The original missing-fixture compiler failure
was retained before completing the host inputs. ARM64 production, Kotlin and
Samsung evidence are recorded separately with the final candidate delivery.

## Shared Skill Hub publication loader

Only `Sources/FloeSkills/CuratedSkillHub+Publication.swift` links to the
corresponding Apple source in `FloeAgent/Sources/FloeSkills`. Both targets
use the same publication pin, catalog and signature loading, validation
order and retry logic. The Android overlay retains its verified bytes for
sidecar re-verification, package staging, transport and runtime policy.
Keep the relative link and its target together in source snapshots.
