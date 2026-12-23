# Building FloeCoreHost (Windows 11 x64)

Public preview `1.0.0-preview.1`. Swift 6.4 (Swift 6.4.4 x64 verified in CI).

## Prerequisites

1. **Swift 6.4 for Windows** — install via the swift.org Windows toolchain
   installer (Visual Studio 2022+ with the C++ desktop workload and the
   Windows SDK are pulled in by the installer). Verify:

   ```powershell
   swift --version        # Swift version 6.4 (swiftlang-6.4.x)
   ```

2. **Python 3.9+** (`py -3`) for `prepare.py` — stdlib only, no packages.

3. This repository checkout (the package reads tracked upstream sources via
   relative paths). swift-crypto itself is the repository-vendored copy at
   `FloeAgent/ThirdParty/swift-crypto`; its one transitive dependency
   (`swift-asn1`, pinned in the committed `Package.resolved`) is fetched by
   SwiftPM from GitHub on first build — CI/build machines need network for
   that one small fetch, or a warm SwiftPM cache.

## Build steps

```powershell
cd floe-agent\FloeWindows\Core
py -3 prepare.py            # materialize Generated\ (fails closed on drift)
$flags = @('--build-system','native','--jobs','6','-c','release','-Xcc','-D_ALLOW_COMPILER_AND_STL_VERSION_MISMATCH','-Xcxx','-D_ALLOW_COMPILER_AND_STL_VERSION_MISMATCH')
swift build @flags --product FloeCoreHost
swift test @flags
# artifact: .build\release\FloeCoreHost.exe
```

Notes:

- `Generated\` is git-ignored and rebuilt by `prepare.py`; CI should run
  `py -3 prepare.py --check` first so upstream drift fails before compiling.
- Do **not** point the scratch path at a network drive; SQLite/GRDB and the
  compiler temp files assume a local volume.
- Debug builds work identically (`swift build`); the release flag only
  changes optimization.

## Verify

```powershell
py -3 scripts\mock_endpoint_test.py .build\release\FloeCoreHost.exe
```

Expected: `PASS chat / responses / anthropic` — loopback only, no external
network, no real keys.

## Windows CI

The [workflow](../../.github/workflows/windows-preview.yml) builds the product,
runs the Swift tests, packages the app and repeats the provider checks on
the installed copy. The loopback servers exercise real adapters without
sending requests to a commercial provider.

## The three provider protocols

`provider` in the `start` operation selects the wire protocol:

| `provider` | Endpoint style | Adapter |
| --- | --- | --- |
| `chat` | OpenAI Chat Completions (`POST {base}/chat/completions`, SSE) | `OpenAIChatCompletionsAdapter` |
| `responses` | OpenAI Responses (`POST {base}/responses`, SSE) | `OpenAIResponsesAdapter` |
| `anthropic` | Anthropic Messages (`POST {base}/v1/messages`, SSE) | `AnthropicMessagesAdapter` |

Streaming on Windows rides the bounded incremental
`URLSessionDataDelegate` transport (`FloeTransport`) because
swift-corelibs-foundation implements no `URLSession.bytes(for:)`; see
PROVENANCE.md for the exact patch sites. Tool names travel wire-safe
automatically for endpoints with strict function-name grammars
(`CompatToolNames`); the wire protocol always uses canonical dotted names.
