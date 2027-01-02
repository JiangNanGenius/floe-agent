# Floe Windows Host

Standalone native tool host for Floe on Windows — namespace `Floe.Windows.Host`,
target `net10.0`, Windows 11 x64 `1.0.6`.

The host exposes Floe's canonical tool surface (workspace file tools, bounded
shell execution, public web tools) behind one small API that a coordinator
(app, bridge or agent runtime) drives directly. It stores no credentials,
inherits the desktop process token and confines workspace file tools and command working directories to a single workspace root.

## Public API

```csharp
using System.Text.Json.Nodes;
using Floe.Windows.Host;

// root: "" (or null/whitespace) creates a STANDALONE web-only host: Describe
// and ExecuteAsync offer exactly web.search and web.fetch and fail closed
// for every other tool. There is no fallback project.
using var host = new ToolHost(
    root: workspaceRoot,              // "" for standalone
    stateDirectory: hostStateDir,     // durable undo journal; "" = temp
    approve: async (risk, detail) =>  // risk "high", exact command text
        await AskUserAsync(detail),   // false = denied (HostErrorCode.Denied)
    output: line => Emit(line));      // exec stream lines + prewrite diffs

JsonArray descriptors = host.Describe("agent");   // "chat" | "plan" | "agent"
string result = await host.ExecuteAsync(
    "workspace.readFile",
    new JsonObject { ["path"] = "notes/a.txt" },
    mode: "agent",
    cancellationToken);

bool wsl = ToolHost.HasWsl;
```

* `Describe(mode)` returns entries `{name, description, parameters}` where
  `parameters` is a JSON Schema object. Modes are the lowercase Floe names:
  `chat` (web.search, web.fetch, workspace.readFile), `plan` (adds
  workspace.listDirectory / workspace.searchFiles; no mutation), `agent`
  (full catalog). Unknown/mixed-case modes throw.
* `ExecuteAsync` returns the tool result text and throws `HostToolException`
  (`Code` is a stable `HostErrorCode`) for every tool failure: validation,
  notFound, alreadyExists, conflict, denied, tooLarge, unsupported,
  networkBlocked, cancelled, externalFailure. A non-zero shell exit never
  throws; it is reported as `exit=N` in the result text.
* `Dispose()` stops all retained background jobs.

## Tools

| Name | Workspace | Effect |
| --- | --- | --- |
| `workspace.listDirectory` | yes | paged listing (200/page, `nextPageToken`), `nameContains`/`kind` filters, reparse points listed as `link` |
| `workspace.readFile` | yes | bounded UTF-8 pages (64 KiB) with `offset`/`nextOffset`; binary bytes refused |
| `workspace.searchFiles` | yes | case-insensitive content (`path:line: context`, ≤100 hits) or filename search |
| `workspace.createFile` | yes | atomic create; fails unless `overwrite=true` |
| `workspace.writeFile` | yes | atomic overwrite with `expectedSHA256`/`expectedMtime` conflict guards |
| `workspace.applyPatch` | yes | single-file unified diff, all-or-nothing, unique-context fallback |
| `workspace.undo` | yes | replays the durable undo journal (create→delete, write→restore) |
| `exec.shell` | yes | PowerShell (default)/CMD/WSL command, approval-gated, Job Object tree cleanup |
| `jobs.submit` / `jobs.status` / `jobs.result` / `jobs.cancel` | yes | retained background jobs (exec.shell, network.download targets) |
| `web.search` | no | public search via caller-supplied `endpoint` (HTTPS JSON API); no stored credentials |
| `web.fetch` | no | bounded public HTTPS read (text/markdown/html/json), SSRF-guarded redirects |
| `network.download` | yes | bounded streaming download into the workspace, atomic, undoable |

Behavior notes:

* **Prewrite diff**: every mutating workspace write pushes a unified diff
  through the `output` callback before committing.
* **Atomic + undoable**: writes go to a temp file in the target directory and
  move into place; each commit records the previous bytes in
  `stateDirectory/undo/<rootKey>/` and is reversible via `workspace.undo`
  (refused if the file changed after the recorded write).
* **exec.shell** passes a typed request to the desktop approval policy before
  every spawn, including background starts. Hosts without that callback use
  the interactive review callback. Commands inherit the current Windows
  privileges and can access paths outside the working directory. `timeoutPolicy="hard"`
  kills the tree at `timeout` (reported `exit=124`); a bare `timeout` is
  advisory and never kills. stdout/stderr stream line-by-line to `output`
  (`[stdout] …`) and are captured with a 64 KiB cap (max 256 KiB).
  `background=true` returns `jobID=…` and retains the job for the life of the
  host; whole process trees are reaped through a Win32 Job Object
  (`KILL_ON_JOB_CLOSE`) on cancel/timeout/stop/Dispose.
* **Windows path safety**: root-relative paths only; `..` walking; reserved
  device names, trailing dot/space, alternate data streams (`:`), wildcards
  and `~`/absolute/UNC/device paths are rejected; symbolic links and
  junctions must resolve inside the root or the operation fails closed;
  directory traversal never descends into reparse points.
* **Network safety**: public HTTPS only (unless `localNetwork=true` for a
  user-requested LAN diagnostic); loopback/link-local/private/reserved ranges,
  credential URLs and DNS results that resolve non-publicly are blocked; up to
  8 redirects, each revalidated; sizes are capped (fetch 2 MiB, download
  32 MiB default / 64 MiB max).
* **Secrets**: the shared HTTP handler sends no cookies or authorization
  headers; env overrides are never echoed; blocked-URL error text strips the
  query; nothing secret-bearing is written to Describe output or results.

## Build

```bash
dotnet build FloeWindows/Host/Host.csproj -c Release
```

No packages beyond the `net10.0` shared framework. `Tests/` is a separate
console project excluded from the library.

## Tests (Win32 CI)

```bash
dotnet run -c Release --project FloeWindows/Host/Tests
```

Exit code 0 = all checks passed. Windows-only checks (exec.shell, jobs.*,
junctions) self-skip off Windows. Live-network checks are opt-in:

```bash
FLOE_HOST_LIVE_NETWORK=1 dotnet run -c Release --project FloeWindows/Host/Tests
```

## Coordinator integration checklist

1. Create one `ToolHost` per conversation workspace; create
   `new ToolHost("", stateDirectory, approve, output)` for standalone (no
   project) conversations — the app gets exactly `web.search` + `web.fetch`.
2. Offer `Describe(mode)` verbatim to the model; enforce `mode` per turn.
3. Render `approve` as a high-risk approval card showing `detail` verbatim;
   `false` surfaces the tool's `Denied` error to the model.
4. Forward `output` lines to the run's live output; the prewrite diff is the
   user's review surface for file writes.
5. Handle `HostToolException.Code` (`Conflict` → tell the model to re-read;
   `Denied` → stop or ask; `NetworkBlocked` → explain the public-web limit).
6. Git/repository review, MCP and Skills live in the coordinator, not here.

## Known limits

* Path checks are best-effort against a cooperating same-user process; a
  hostile local process can race handles. The guard re-verifies immediately
  before every commit and writes are atomic, so a raced check fails rather
  than escapes.
* `exec.shell` deliberately runs arbitrary approved commands — the approval
  prompt is the security boundary.
* `web.search` needs a provider endpoint per call (`args.endpoint`); the host
  holds no credentials by design.
