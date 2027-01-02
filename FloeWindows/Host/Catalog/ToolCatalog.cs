// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host — tool catalog.
//
// One descriptor per tool with {name, description, parameters}. Describe(mode)
// filters by the lowercase Floe mode (chat/plan/agent) and by availability
// (standalone hosts with no workspace offer only the public web tools).

using System.Text.Json.Nodes;

namespace Floe.Windows.Host;

public sealed class ToolDescriptor
{
    public required string Name { get; init; }
    public required string Description { get; init; }
    public required JsonObject Parameters { get; init; }
    /// <summary>True when a workspace root is required to offer/execute.</summary>
    public required bool NeedsWorkspace { get; init; }
}

public static class ToolCatalog
{
    public static IReadOnlyList<ToolDescriptor> All { get; } = BuildCatalog();

    public static IEnumerable<ToolDescriptor> ForMode(HostMode mode, bool hasWorkspace)
    {
        foreach (var descriptor in All)
        {
            if (descriptor.NeedsWorkspace && !hasWorkspace)
            {
                continue;
            }
            if (HostModePolicy.IsOffered(descriptor.Name, mode))
            {
                yield return descriptor;
            }
        }
    }

    public static ToolDescriptor? Find(string name) =>
        All.FirstOrDefault(d => d.Name.Equals(name, StringComparison.Ordinal));

    private static JsonObject Schema(params (string Name, string Type, string Description, string? Extra)[] props)
    {
        var properties = new JsonObject();
        foreach (var (name, type, description, extra) in props)
        {
            var property = new JsonObject
            {
                ["type"] = type,
                ["description"] = description,
            };
            if (extra != null)
            {
                property["enum"] = new JsonArray(extra.Split('|').Select(static e => (JsonNode)JsonValue.Create(e)!).ToArray());
            }
            properties[name] = property;
        }
        return new JsonObject
        {
            ["type"] = "object",
            ["properties"] = properties,
            ["additionalProperties"] = false,
        };
    }

    private static IReadOnlyList<ToolDescriptor> BuildCatalog() => new[]
    {
        new ToolDescriptor
        {
            Name = "workspace.listDirectory",
            NeedsWorkspace = true,
            Description = "List the contents of a workspace directory, one page (up to 200 entries) at a time. Pass nextPageToken back as pageToken to continue. Optional filters: nameContains (case-insensitive substring on names) and kind (\"file\" or \"dir\"). Reparse points are listed as \"link\" and are never followed.",
            Parameters = Schema(
                ("path", "string", "Workspace-relative directory path (use \".\" for the root)", null),
                ("pageToken", "string", "Offset cursor from a previous call (nextPageToken value)", null),
                ("nameContains", "string", "Only entries whose names contain this substring (case-insensitive)", null),
                ("kind", "string", "Only files or only directories", "file|dir")),
        },
        new ToolDescriptor
        {
            Name = "workspace.readFile",
            NeedsWorkspace = true,
            Description = "Read up to 64 KiB of any UTF-8 plain-text workspace file with truncation reporting. Binary or non-UTF-8 bytes are refused. Returns path/offset/truncated/totalLines/bytes/totalBytes/nextOffset/pageSHA256 headers followed by the page text; use nextOffset only if another page is needed. A changed source cannot continue a previous read.",
            Parameters = Schema(
                ("path", "string", "Workspace-relative file path", null),
                ("offset", "integer", "UTF-8 byte boundary (0-based); use the previous nextOffset", null),
                ("limit", "integer", "Maximum bytes to read; clamped to 65536", null)),
        },
        new ToolDescriptor
        {
            Name = "workspace.searchFiles",
            NeedsWorkspace = true,
            Description = "Case-insensitive substring search. mode=\"content\" (default) searches text files and returns up to 100 hits as path:line: context. mode=\"filename\" matches file and directory names (directories end with /).",
            Parameters = Schema(
                ("query", "string", "Substring to search for (case-insensitive)", null),
                ("path", "string", "Workspace-relative directory to search; defaults to the root", null),
                ("maxResults", "integer", "Maximum hits; clamped to 100", null),
                ("mode", "string", "Search file contents (default) or file/directory names", "content|filename")),
        },
        new ToolDescriptor
        {
            Name = "workspace.createFile",
            NeedsWorkspace = true,
            Description = "Create a new UTF-8 text workspace file (parents are created automatically). Fails when the file already exists unless overwrite=true. A unified diff of the change is shown before the write and the commit is atomic and undoable via workspace.undo.",
            Parameters = Schema(
                ("path", "string", "Workspace-relative path for the new text file", null),
                ("content", "string", "Full UTF-8 text content (max 4 MiB)", null),
                ("overwrite", "boolean", "Replace the file when it already exists (default false)", null)),
        },
        new ToolDescriptor
        {
            Name = "workspace.writeFile",
            NeedsWorkspace = true,
            Description = "Overwrite an existing UTF-8 text workspace file atomically. Pass the observed expectedSHA256 (and optionally expectedMtime) to guard against concurrent edits; stale values fail with a conflict and leave the file untouched. A unified diff is shown before the write; the change is undoable via workspace.undo.",
            Parameters = Schema(
                ("path", "string", "Workspace-relative target path", null),
                ("content", "string", "New full UTF-8 text content (max 4 MiB)", null),
                ("expectedSHA256", "string", "SHA-256 of the complete file before editing (64 hex digits)", null),
                ("expectedMtime", "number", "Observed target mtime in seconds since 1970", null)),
        },
        new ToolDescriptor
        {
            Name = "workspace.applyPatch",
            NeedsWorkspace = true,
            Description = "Apply a single-file unified diff (diff -u or single-file git diff) to an existing UTF-8 text file. Uses the stated line position or uniquely matching unchanged context; if any hunk fails the file is left untouched. Pass expectedSHA256 from workspace.readFile to guard against concurrent edits.",
            Parameters = Schema(
                ("path", "string", "Workspace-relative plain-text file path to patch", null),
                ("patch", "string", "Unified diff for one existing file with @@ -old[,count] +new[,count] @@ headers", null),
                ("expectedSHA256", "string", "SHA-256 of the complete file before editing", null)),
        },
        new ToolDescriptor
        {
            Name = "workspace.undo",
            NeedsWorkspace = true,
            Description = "Undo recent mutating workspace writes (createFile/writeFile/applyPatch/network.download), newest first. Restores previous bytes atomically or deletes files that the write created. Refuses to touch a file that changed after the recorded write.",
            Parameters = Schema(
                ("steps", "integer", "Number of undo records to replay (default 1, max 32)", null),
                ("path", "string", "Only undo records under this workspace-relative path", null)),
        },
        new ToolDescriptor
        {
            Name = "exec.shell",
            NeedsWorkspace = true,
            Description = "Execute one bounded command on this Windows host (powershell default, cmd, or wsl) with the working directory confined to the workspace. The cwd is not a sandbox: commands inherit Floe’s current Windows privileges. Every command is checked for destructive actions and follows the local task approval policy. Check the actual exit code separately from output truncation. Nonzero exit diagnostics remain readable. Do not repeat the command to fetch more output. A missing tail is not recoverable by paging; timeoutPolicy=\"hard\" enforces a real deadline (exit 124), a bare timeout is advisory and never kills. Cancellation, timeout and stop kill the whole process tree via a Job Object. Pass background=true to retain the command as a background job (see jobs.status/jobs.result/jobs.cancel).",
            Parameters = Schema(
                ("command", "string", "Command line or whole script body", null),
                ("script", "string", "Alias for command when passing a multi-line script body", null),
                ("host", "string", "Execution host", "powershell|cmd|wsl"),
                ("cwd", "string", "Workspace-relative working directory (default: workspace root)", null),
                ("env", "object", "Extra environment variables for this run only (max 32; runtime paths are managed by the shell)", null),
                ("stdin", "string", "Optional stdin content (max 256 KiB)", null),
                ("timeout", "number", "Duration seconds. Advisory unless timeoutPolicy=\"hard\". Canonical name; timeoutSeconds is an accepted alias.", null),
                ("timeoutSeconds", "number", "Alias for timeout; must equal timeout when both are present", null),
                ("timeoutPolicy", "string", "hard = a real user-requested deadline; advisory (default) never kills", "hard|advisory"),
                ("maxOutputBytes", "integer", "Optional smaller combined capture limit in bytes (1-262144). Omit for up to 1 MiB", null),
                ("background", "boolean", "Start as a retained background job and return jobID instead of waiting", null)),
        },
        new ToolDescriptor
        {
            Name = "jobs.submit",
            NeedsWorkspace = true,
            Description = "Submit a long-running operation as a background job and return a jobID. Admitted targets: exec.shell and network.download. arguments is a JSON-encoded object for the target tool. Omit background or use true. A completed job may have a nonzero exit code. Track with jobs.status, collect output with jobs.result, stop with jobs.cancel. wait=true (default) blocks until the job settles and returns its result.",
            Parameters = Schema(
                ("tool", "string", "Target tool name: exec.shell or network.download", null),
                ("arguments", "string", "JSON-encoded arguments object for the target tool", null),
                ("purpose", "string", "Short human-visible reason (max 240 bytes)", null),
                ("wait", "boolean", "Default true: block until the job settles and return its result", null)),
        },
        new ToolDescriptor
        {
            Name = "jobs.status",
            NeedsWorkspace = true,
            Description = "Report one background job (or all jobs when jobID is omitted): running/completed/failed/cancelled, exit code, started/finished times.",
            Parameters = Schema(
                ("jobID", "string", "Background job ID from jobs.submit/exec.shell background=true", null)),
        },
        new ToolDescriptor
        {
            Name = "jobs.result",
            NeedsWorkspace = true,
            Description = "Read a captured job snapshot. Running output can change. For completed jobs, resultTruncated with nextOffset means more captured data is available. Truncated streams or a cancelled job can still have missing source data.",
            Parameters = Schema(
                ("jobID", "string", "Background job ID", null),
                ("offset", "integer", "UTF-16 offset from nextOffset of a completed job only", null),
                ("maxBytes", "integer", "Maximum output bytes (default and maximum 1048576)", null)),
        },
        new ToolDescriptor
        {
            Name = "jobs.cancel",
            NeedsWorkspace = true,
            Description = "Stop a running background job and its whole process tree.",
            Parameters = Schema(
                ("jobID", "string", "Background job ID", null)),
        },
        new ToolDescriptor
        {
            Name = "web.search",
            NeedsWorkspace = false,
            Description = "Search public web sources through a caller-supplied search API endpoint (args.endpoint, HTTPS). This host stores no provider credentials; without an endpoint the call fails with a clear error. Returns up to 20 title/URL/snippet results.",
            Parameters = Schema(
                ("query", "string", "Search query", null),
                ("endpoint", "string", "Public HTTPS search API URL returning a JSON results array (q/count parameters are appended)", null),
                ("maxResults", "integer", "Maximum results (default 5, max 20)", null),
                ("recencyDays", "number", "Optional recency filter passed through to the endpoint", null),
                ("domains", "string", "Optional comma-separated domains to include", null),
                ("excludeDomains", "string", "Optional comma-separated domains to exclude", null),
                ("timeout", "number", "Timeout in seconds (default 30, max 120)", null)),
        },
        new ToolDescriptor
        {
            Name = "web.fetch",
            NeedsWorkspace = false,
            Description = "Fetch a public HTTPS page without a browser. Every redirect is revalidated against the public-target policy (loopback, private, link-local and credential URLs are blocked). Returns status/finalURL/contentType/format headers and readable text. Explicit startCharacter pages require the same captured response. Set localNetwork=true only for a user-requested LAN diagnostic.",
            Parameters = Schema(
                ("url", "string", "HTTPS URL, or local HTTP URL for user-requested diagnostics", null),
                ("format", "string", "Output format", "text|markdown|html|json"),
                ("maxCharacters", "integer", "Optional smaller page in UTF-16 units (1000-200000). Omit for the bounded response", null),
                ("startCharacter", "integer", "Character offset into the extracted output for long pages", null),
                ("timeout", "number", "Timeout in seconds (default 30, max 120)", null),
                ("localNetwork", "boolean", "Enable only for a local-network target requested by the user", null)),
        },
        new ToolDescriptor
        {
            Name = "network.download",
            NeedsWorkspace = true,
            Description = "Download a public URL directly into the workspace as a file (GET only). The download streams to a temporary file first and is size-capped (default 32 MB, max 64 MB); every redirect is revalidated against the public-target policy. The destination is never overwritten unless overwrite=true is passed after user confirmation. The commit is atomic and undoable via workspace.undo. Pass background=true to retain it as a background job.",
            Parameters = Schema(
                ("url", "string", "HTTPS URL (or local HTTP diagnostic endpoint)", null),
                ("destination", "string", "Workspace-relative output path; must not already exist unless overwrite is confirmed", null),
                ("maxBytes", "integer", "Download cap in bytes (default 33554432, max 67108864)", null),
                ("timeout", "number", "Timeout in seconds (default 60, max 120)", null),
                ("localNetwork", "boolean", "Enable only for a local-network target requested by the user", null),
                ("overwrite", "boolean", "Set true only after the user confirms replacing an existing destination file", null),
                ("background", "boolean", "Run as a retained background job and return jobID", null)),
        },
    };
}
