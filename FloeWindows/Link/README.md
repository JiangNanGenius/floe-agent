# Floe Windows Link

Windows 11 x64 DeviceLink transport for Floe — interoperability with the
existing Apple (`FloeDeviceLink`, iroh-ffi **1.2.0**) and Android
(`FloeAndroid/core/devicelink`, iroh-android **1.2.0**) peers. No UI.

`Floe.Windows.Link` hosts the Floe **`remoteControl` v1** protocol: an
authenticated peer (paired Apple/Android device) can list tasks, page, read
details, resolve approvals, answer/cancel questions, steer and stop runs on
this Windows host through the coordinator's callback. The v1 history catalog stays empty (`offers: []`).

The working tree also supports [Device Network v2](../../docs/FLOE_DEVICE_NETWORK_V2.zh-CN.md).
`SetTaskHost` advertises project-scoped task operations separately from v1 trust.
`ConfigureNetworkAsync` supplies discovery and opaque packet forwarding policy.
Explicit per-peer project grants live in the app. File results require file permission.
An authenticated inner Iroh session enforces the same identity checks through a
forwarder. Public and custom relays are opt-in through `RelayPolicy`.

## Layout

```
FloeWindows/Link/
├── README.md                       (this file)
├── src/Floe.Windows.Link/          .NET 10 library, namespace Floe.Windows.Link
│   ├── LinkService.cs              public API
│   ├── Wire/                       frozen v1 envelope + remoteControl codec,
│   │                               pairing ticket (floe-device: handshake)
│   ├── Vault/                      DPAPI-protected identity + peer store
│   └── Internal/                   engine, broker, native + loopback transports
├── native/floe-link-native/        Rust cdylib (iroh =1.2.0, ALPN floe/device-link/1)
└── tests/Floe.Windows.Link.Tests/  managed tests; no native DLL or DPAPI needed
```

## v1 entry points

```csharp
namespace Floe.Windows.Link;

public sealed record Peer(string Id, string Name, bool Trusted);

public sealed class LinkService : IAsyncDisposable
{
    public LinkService(
        string dataDirectory,
        Func<string, System.Text.Json.Nodes.JsonObject,
             Task<System.Text.Json.Nodes.JsonObject>> handle, RelayPolicy? relay = null);

    public Task StartAsync();                       // bind + listen (idempotent)
    public Task<string> PairingTextAsync();         // local "floe-device:" ticket ("" if offline)
    public Task<string> PairAsync(string peerText); // parse peer ticket -> canonical peer ID
    public Task SetTrustedAsync(string peerId, bool enabled);
    public Task RevokeAsync(string peerId);
    public IReadOnlyList<Peer> Peers { get; }
    public ValueTask DisposeAsync();
}

public sealed class LinkException : Exception       // single failure type
{
    public LinkErrorCode Code { get; }              // Unavailable, NotShared,
}                                                   // PeerNotFound, TimedOut, ...
```

## Exact callback contract

`handle` is invoked once per authenticated `remoteControl` request:

```
Func<string, JsonObject, Task<JsonObject>> handle
   │        │                └─ unwrapped v1 RESPONSE (you build it)
   │        └─ unwrapped v1 REQUEST (deep copy; safe to keep)
   └─ authenticated peer Iroh endpoint ID (canonical native ID;
      always the TLS identity of the connection, never peer text)
```

Unwrapped request (inner `remotePayload` of the outer envelope):

```json
{"version":1,"operation":"listTasks"}
{"version":1,"operation":"listPage","offset":0}                      // offset % 200 == 0, < 10000
{"version":1,"operation":"taskDetail","conversationID":"<uuid>"}
{"version":1,"operation":"resolveApproval","operationID":"<uuid>","conversationID":"<uuid>","runID":"<uuid>","callID":"…","decision":{"allow":true}}
{"version":1,"operation":"answerQuestion","operationID":"<uuid>","target":{"requestID":"…","questionID":"…","conversationID":"<uuid>","runID":"<uuid>","expectedRevision":1},"answer":{"selectedOptionIDs":[],"freeText":null,"customText":null}}
{"version":1,"operation":"cancelQuestion","operationID":"<uuid>","conversationID":"<uuid>","runID":"<uuid>","requestID":"…"}
{"version":1,"operation":"steer","operationID":"<uuid>","conversationID":"<uuid>","runID":"<uuid>","text":"…"}   // ≤ 16 KiB, non-blank
{"version":1,"operation":"stop","operationID":"<uuid>","conversationID":"<uuid>","runID":"<uuid>"}
```

Unwrapped response you must return (`kind` must match the operation family;
`*` key equals `kind`; mutation `operationID`s must echo the request):

| operation | kind | body key | required bounds |
|---|---|---|---|
| listTasks | `taskList` | `tasks` | ≤ 200 entries |
| listPage | `taskPage` | `page` | `offset` echo, `totalCount` ≤ 10000, `hasMore == offset+count<totalCount` |
| taskDetail | `taskDetail` | `detail` | `detail.conversationID` echo |
| resolveApproval | `approval` | `approval` | `operationID` echo |
| answerQuestion / cancelQuestion | `question` | `question` | `operationID` echo |
| steer | `steer` | `steer` | `operationID` echo |
| stop | `stop` | `stop` | `operationID` echo; `terminal.runID` echo when present |

Hard bounds enforced by the library before anything reaches the wire:
request ≤ 1 MiB (transport), response ≤ 900 KiB
(`DeviceRemoteControlLimits.maximumResponseBytes`), page size 200, total
tasks 10 000, steer text 16 384 bytes, identifiers 256 bytes.

Throwing from the callback returns an `unavailable` failure reply to the
peer and keeps serving. Returning a malformed response returns
`invalidResponse`.

Wire types (UUIDs, dates) follow the Apple/Android contract: UUIDs are
lowercase hyphenated strings; `Date` fields are Swift reference-date seconds
(seconds since 2001-01-01 UTC) — the same convention the Android codec
documents. The library never rewrites your payload; it validates shape,
bounds and echoes only.

## Trust model (default denied)

- `PairAsync` stores the peer without control until explicitly granted (`Trusted = false`).
- A **paired** peer may connect; an unpaired peer is closed at the
  connection boundary without entering any handler.
- `offers` replies advertise `remoteControl: true/false` per peer trust.
- `SetTrustedAsync(peer, false)` keeps pairing but denies remote control:
  requests fail with `notShared`, and any request already inside the
  callback fails closed when it returns (revision revalidation).
- `RevokeAsync` removes the peer, its grant and its live sessions.
- The identity key and peer table live under `dataDirectory` as
  DPAPI-protected files (current Windows user only), written atomically.

## Build instructions (Windows 11 x64, coordinator-run)

```powershell
# 1. Native transport (iroh 1.2.0 — matches iroh-ffi/iroh-android 1.2.0)
cd FloeWindows\Link\native\floe-link-native
cargo build --release                          # needs rustup + VS C++ tools
copy target\release\floe_link_native.dll <next to your exe or on PATH>

# 2. Managed library + tests (.NET 10 SDK)
cd FloeWindows\Link
dotnet build src\Floe.Windows.Link\Floe.Windows.Link.csproj -c Release
dotnet test tests\Floe.Windows.Link.Tests\Floe.Windows.Link.Tests.csproj -c Release
```

The test suite is fully managed (in-memory loopback transport speaks the
real envelope bytes end-to-end; the v2 vectors live in `docs/vectors/device-network-v2` and the legacy vectors come from
`FloeAndroid/app/src/test/resources/devicesync/wire-examples.json`), so it
runs on any OS without the native DLL. DPAPI `FileVault` tests self-skip off
Windows.

## Production wiring

```csharp
await using var link = new LinkService(dataDirectory, async (peerId, request) =>
{
    // coordinator dispatch; the peerId is authenticated
    return request["operation"]!.GetValue<string>() switch
    {
        "listTasks" => new JsonObject { ["version"] = 1, ["kind"] = "taskList", ["tasks"] = new JsonArray() },
        _ => throw new InvalidOperationException("unsupported"),
    };
});
await link.StartAsync();
string ticket = await link.PairingTextAsync();   // show/share this
```

If `floe_link_native.dll` is missing at runtime, `StartAsync` throws
`LinkException(NativeUnavailable)` with the build pointer.

## Verification status (this handoff)

- Managed library + 59 tests: **built and passing** with the local .NET
  10.0.405 SDK (`dotnet build`/`dotnet test`, Release).
- Rust native helper: written against the pinned iroh **1.2.0** API
  (`Endpoint::builder(presets::Minimal)`, `accept()` → `Incoming` future,
  `read_to_end(usize)`, `SendStream::finish(&mut self) -> Result`,
  `set_max_concurrent_bi_streams(VarInt)`); parse-checked with `cargo fmt`.
  **Compile on the Windows runner is coordinator-owned.**
- No UI, no history/file sharing, no other project paths touched.
