# Floe.Windows.Extensions

User-configured **skills** (SKILL.md files) and remote **MCP servers**
(Model Context Protocol, Streamable HTTP) for the Floe Agent Windows preview.

The coordinator App owns the settings UI; this library consumes the settings
JSON, discovers what is configured and executes the two extension tool kinds
inside agent-mode runs.

## Public surface

```csharp
using Floe.Windows.Extensions;

await using var extensions = new ExtensionService(dataDirectory, approve);

// Validate settings, load skills, then (only after approval) contact each
// configured MCP server: initialize handshake + tools/list discovery.
await extensions.ConfigureAsync(configJson, cancellationToken);

// {name, description, parameters} entries; extensions exist only in "agent"
// mode: "skill.read" plus one "mcp.<server>.<tool>" per discovered tool.
System.Text.Json.Nodes.JsonArray tools = extensions.Describe("agent");

// skill.read returns the SKILL.md text; mcp.* performs an approved MCP
// tools/call. Any failure throws ExtensionException with a stable Code.
string result = await extensions.ExecuteAsync(name, args, "agent", cancellationToken);
```

- `dataDirectory` — durable Extensions state owned by the app (created when
  missing). Catalog state is per-run memory; nothing sensitive is persisted.
- `approve` — `(title, text) => Task<bool>` invoked before the first contact
  with each configured MCP server and again before **every** MCP tool call.
  Returning `false` skips the server / refuses the call with
  `ExtensionErrorCode.Denied`.

## Settings JSON

Exactly two keys, no extras, no embedded secrets (see
`examples/extensions.example.json`):

```json
{
  "skills": ["C:\\Users\\you\\Skills\\floe-network\\SKILL.md"],
  "mcp": [{ "name": "Docs", "url": "https://mcp.example.com/mcp" }]
}
```

Validation errors are actionable and name the entry, e.g.
`mcp[0].url: "http://…" for server "Docs" must use https`.

- `skills` — absolute paths to files named exactly `SKILL.md`. The
  frontmatter subset `name:` (lowercase slug, required, unique) and
  `description:` is parsed; the body is returned verbatim as **untrusted
  plain text** and is never executed or auto-run.
- `mcp` — `name` (letters/digits/`-`/`_`, unique) and `url`. URLs must be
  **https**, without embedded credentials; `.local`/`.internal`/`localhost`
  hostnames and non-HTTP(S) schemes are rejected. Store credentials outside
  the URL — this library sends none and reads none.

## Behavior

- **No autoexec.** ConfigureAsync only validates, reads SKILL.md files and —
  for approved servers — performs the MCP `initialize` handshake,
  `notifications/initialized` and paginated `tools/list`. Nothing is invoked.
- **Streamable HTTP MCP.** JSON-RPC 2.0 POSTs with
  `Accept: application/json, text/event-stream`; both plain JSON and SSE
  responses are parsed. The negotiated `MCP-Protocol-Version` and the
  server's `Mcp-Session-Id` header are echoed on later requests. Protocol
  versions outside the supported list are refused.
- **Bounded.** Per-request wall-clock timeout (30 s default, 15 s connect),
  4 MiB response cap, 256-tool/64 KiB-schema catalog caps, 256 KiB skill and
  tool-result caps. Redirects are never followed (a configured endpoint is an
  explicit trust root) and no ambient credentials (cookies, auth headers) are
  ever attached.
- **Fail loud.** Skills or MCP calls that fail throw `ExtensionException`;
  `ExtensionErrorCode` values: `ValidationFailed`, `NotFound`, `Denied`,
  `NotConfigured`, `NetworkError`, `ProtocolError`, `TooLarge`, `Cancelled`,
  `ExternalFailure`.

## Building and testing

```powershell
dotnet build FloeWindows/Extensions/Extensions.csproj -c Release
dotnet run --project FloeWindows/Extensions/Tests/Tests.csproj -c Release
```

The Tests project is a console runner (exit code 0 = all checks passed). It is
fully isolated: skills live in temp directories and MCP servers are loopback
TCP servers started inside the test process — no external service, account or
Administrator rights required. `AllowInsecureLoopbackEndpoints` is an
internal, test-only seam (via `InternalsVisibleTo`) that admits plain-http MCP
endpoints on `127.0.0.1`/`::1`; production builds never set it.

The App project (`FloeWindows/App/FloeAgent.csproj`) already references this
library and calls the surface above from agent-mode runs.
