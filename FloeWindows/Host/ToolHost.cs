// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host — public tool host.
//
//   new ToolHost(root, stateDirectory, approve, output)
//
//   * root: workspace root. Pass "" (or null/whitespace) for a standalone,
//     web-only host: Describe/ExecuteAsync then offer exactly web.search and
//     web.fetch and fail closed for every other tool. There is no fallback
//     project.
//   * stateDirectory: durable host state (undo journal). May be "" to use a
//     temp location.
//   * approve: (risk, detail) => Task<bool>. Called with risk "high" and the
//     exact command text unless the desktop supplies a typed approveShell callback.
//   * output: streaming sink for exec output lines and prewrite diffs.
//
//   Describe(mode)      -> JsonArray of {name, description, parameters}.
//   ExecuteAsync(...)   -> tool result text; throws HostToolException on any
//                          tool failure.
//   ToolHost.HasWsl     -> true when WSL is installed and reachable.

using System.Text;
using System.Text.Json.Nodes;

namespace Floe.Windows.Host;

public sealed class ToolHost : IDisposable
{
    private readonly WorkspaceGuard? _guard;
    private readonly UndoLog _undo;
    private readonly Func<string, string, Task<bool>> _approve;
    private readonly Action<string> _output;
    private readonly BackgroundJobRegistry _jobs = new();
    private readonly ShellTools _shell;
    private readonly WebTools _web;
    private bool _disposed;
    private readonly Dictionary<string, (long Size, DateTime Created, DateTime Written, uint Volume, ulong Index)> _filePages = new(StringComparer.Ordinal);
    private readonly Func<FileStream, string, (uint Volume, ulong Index)>? _fileIdentity;

    private void CheckPage(FileStream stream, string full, int offset)
    {
        var identity = _fileIdentity?.Invoke(stream, full) ?? (0u, 0UL);
        var now = (stream.Length, File.GetCreationTimeUtc(stream.SafeFileHandle),
            File.GetLastWriteTimeUtc(stream.SafeFileHandle), identity.Item1, identity.Item2);
        lock (_filePages)
        {
            if (offset > 0 && (!_filePages.TryGetValue(full, out var before) || before != now))
                throw HostToolException.Validation("Source changed or earlier page unavailable. Do not combine versions.");
            if (_filePages.Count >= 128 && !_filePages.ContainsKey(full))
                throw HostToolException.Validation("File version limit reached. No page was returned.");
            _filePages[full] = now;
        }
    }

    public ToolHost(string root, string stateDirectory,
        Func<string, string, Task<bool>> approve, Action<string> output,
        Func<FileStream, string, (uint Volume, ulong Index)>? fileIdentity = null, string? dataRoot = null,
        Func<ShellTools.ShellRequest, Task<bool>>? approveShell = null)
    {
        _fileIdentity = fileIdentity;
        _approve = approve ?? throw new ArgumentNullException(nameof(approve));
        _output = output ?? throw new ArgumentNullException(nameof(output));
        var hasWorkspace = !string.IsNullOrWhiteSpace(root);
        _guard = hasWorkspace ? new WorkspaceGuard(root) : null;
        _undo = new UndoLog(stateDirectory, _guard?.Root ?? string.Empty);
        _shell = new ShellTools(_approve, _output, _jobs, dataRoot, approveShell);
        _web = new WebTools(_output, _jobs);
    }

    /// <summary>True when WSL has a registered default distribution for this user.</summary>
    public static bool HasWsl => HasWslLazy.Value;

    private static readonly Lazy<bool> HasWslLazy = new(ComputeHasWsl);

    private static bool ComputeHasWsl()
    {
        if (!OperatingSystem.IsWindows())
        {
            return false;
        }
        try
        {
            var system = Environment.GetFolderPath(Environment.SpecialFolder.System);
            if (!File.Exists(Path.Combine(system, "wsl.exe")))
            {
                return false;
            }
            using var distributions = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(
                @"Software\Microsoft\Windows\CurrentVersion\Lxss");
            if (distributions?.GetValue("DefaultDistribution") is not string id ||
                !Guid.TryParse(id, out _)) return false;
            using var selected = distributions.OpenSubKey(id);
            return selected?.GetValue("DistributionName") is string { Length: > 0 };
        }
        catch (Exception)
        {
            return false;
        }
    }

    /// <summary>Tool descriptors offered for the mode on this host.</summary>
    public JsonArray Describe(string mode)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        var parsed = HostModePolicy.Parse(mode);
        var array = new JsonArray();
        foreach (var descriptor in ToolCatalog.ForMode(parsed, hasWorkspace: _guard != null))
        {
            var parameters = descriptor.Parameters.DeepClone();
            var description = descriptor.Description;
            if (descriptor.Name == "exec.shell" && !HasWsl)
            {
                parameters["properties"]!["host"]!["enum"] = new JsonArray("powershell", "cmd");
                description = description.Replace("cmd, or wsl", "or cmd");
            }
            array.Add(new JsonObject
            {
                ["name"] = descriptor.Name,
                ["description"] = description,
                ["parameters"] = parameters,
            });
        }
        return array;
    }

    /// <summary>Executes one tool call; throws HostToolException on failure.</summary>
    public Task<string> ExecuteAsync(string name, JsonObject args, string mode, CancellationToken token) =>
        ExecuteAsync(name, args, mode, token, null);

    public async Task<string> ExecuteAsync(string name, JsonObject args, string mode, CancellationToken token, Action? commandFailed)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        var parsedMode = HostModePolicy.Parse(mode);
        var descriptor = ToolCatalog.Find(name)
            ?? throw HostToolException.Validation($"unknown tool '{name}'");
        if (descriptor.NeedsWorkspace && _guard == null)
        {
            throw HostToolException.Validation(
                $"tool '{name}' is unavailable: this ToolHost was created without a workspace (standalone hosts offer only web.search and web.fetch)");
        }
        if (!HostModePolicy.IsOffered(name, parsedMode))
        {
            throw HostToolException.Validation($"tool '{name}' is not available in {mode} mode");
        }
        token.ThrowIfCancellationRequested();
        return await ExecuteCoreAsync(descriptor.Name, new JsonArgs(args), token, commandFailed).ConfigureAwait(false);
    }

    private async Task<string> ExecuteCoreAsync(string name, JsonArgs args, CancellationToken token, Action? commandFailed = null) =>
        name switch
        {
            "workspace.listDirectory" => WorkspaceReadTools.ListDirectory(Guard, args, token),
            "workspace.readFile" => WorkspaceReadTools.ReadFile(Guard, args, token, CheckPage),
            "workspace.searchFiles" => WorkspaceReadTools.SearchFiles(Guard, args, token),
            "workspace.createFile" => WorkspaceWriteTools.CreateFile(Guard, _undo, _output, args, token),
            "workspace.writeFile" => WorkspaceWriteTools.WriteFile(Guard, _undo, _output, args, token),
            "workspace.applyPatch" => WorkspaceWriteTools.ApplyPatch(Guard, _undo, _output, args, token),
            "workspace.undo" => ExecuteUndo(args),
            "exec.shell" => await _shell.ExecuteShellAsync(Guard, args, token, commandFailed).ConfigureAwait(false),
            "jobs.submit" => await JobsSubmitAsync(args, token, commandFailed).ConfigureAwait(false),
            "jobs.status" => JobsStatus(args),
            "jobs.result" => JobsResult(args),
            "jobs.cancel" => JobsCancel(args),
            "web.search" => await _web.SearchAsync(args, token).ConfigureAwait(false),
            "web.fetch" => await _web.FetchAsync(args, token).ConfigureAwait(false),
            "network.download" => await _web.DownloadAsync(Guard, _undo, args, token).ConfigureAwait(false),
            _ => throw HostToolException.Validation($"unknown tool '{name}'"),
        };

    private WorkspaceGuard Guard =>
        _guard ?? throw HostToolException.Validation("this ToolHost has no workspace");

    // MARK: - workspace.undo

    private string ExecuteUndo(JsonArgs args)
    {
        var steps = Math.Clamp(args.OptionalInt("steps") ?? 1, 1, 32);
        var path = args.OptionalString("path");
        return _undo.Undo(Guard, steps, path);
    }

    // MARK: - jobs.*

    private async Task<string> JobsSubmitAsync(JsonArgs args, CancellationToken token, Action? commandFailed)
    {
        var target = args.RequiredString("tool");
        if (target is not ("exec.shell" or "network.download"))
        {
            throw HostToolException.Validation(
                $"unsupported job target '{target}'; admitted: exec.shell, network.download");
        }
        var argumentsText = args.RequiredString("arguments");
        JsonNode? parsed;
        try
        {
            parsed = JsonNode.Parse(argumentsText);
        }
        catch (System.Text.Json.JsonException ex)
        {
            throw HostToolException.Validation($"arguments must be a JSON-encoded object: {ex.Message}");
        }
        if (parsed is not JsonObject inner)
        {
            throw HostToolException.Validation("arguments must decode to a JSON object for the target tool");
        }
        var purpose = args.OptionalString("purpose");
        if (purpose != null && Utf8Text.Encode(purpose).Length > 240)
        {
            throw HostToolException.Validation("purpose must be at most 240 bytes");
        }
        var wait = args.OptionalBool("wait", defaultValue: true);
        // Never search foreground stdout for a job identity, even for wait=false.
        if (!new JsonArgs(inner).OptionalBool("background", defaultValue: true))
            throw HostToolException.Validation("jobs.submit requires a background job. Nothing was submitted.");
        inner["background"] = true;

        var submitted = await ExecuteCoreAsync(target, new JsonArgs(inner), token).ConfigureAwait(false);
        if (!wait)
        {
            return submitted;
        }
        var jobId = ExtractJobId(submitted);
        var job = _jobs.Require(jobId);
        while (!job.Completed)
        {
            await Task.Delay(200, token).ConfigureAwait(false);
        }
        if (job.Cancelled || job.Failure != null || job.ExitCode is not (null or 0))
            commandFailed?.Invoke();
        return JobsResultText(job, offset: 0, maxBytes: FloeLimits.MaxBackgroundOutputBytes);
    }

    private static string ExtractJobId(string submitted)
    {
        const string prefix = "jobID=";
        if (!submitted.StartsWith(prefix, StringComparison.Ordinal))
            throw new HostToolException(HostErrorCode.ExternalFailure,
                "Background submission unconfirmed. Do not repeat it.");
        int start = prefix.Length;
        var end = submitted.IndexOfAny(new[] { ' ', '\n', '\r' }, start);
        return end < 0 ? submitted.Substring(start) : submitted.Substring(start, end - start);
    }

    private string JobsStatus(JsonArgs args)
    {
        var id = args.OptionalString("jobID");
        if (id == null)
        {
            var jobs = _jobs.Snapshot();
            if (jobs.Count == 0)
            {
                return "jobs=0";
            }
            var builder = new StringBuilder();
            builder.Append("jobs=").Append(jobs.Count);
            foreach (var job in jobs)
            {
                builder.Append('\n').Append(DescribeJob(job));
            }
            return builder.ToString();
        }
        return DescribeJob(_jobs.Require(id));
    }

    private static string DescribeJob(BackgroundJob job)
    {
        lock (job.Gate) return DescribeJobLocked(job);
    }

    private static string DescribeJobLocked(BackgroundJob job)
    {
        string status;
        if (job.Cancelled)
        {
            status = "cancelled";
        }
        else if (!job.Completed)
        {
            status = "running";
        }
        else if (job.Failure != null)
        {
            status = "failed";
        }
        else
        {
            status = "completed";
        }
        var builder = new StringBuilder();
        builder.Append("jobID=").Append(job.Id)
            .Append(" kind=").Append(job.Kind)
            .Append(" status=").Append(status)
            .Append(" startedUtc=").Append(job.StartedUtc.ToString("o"));
        if (job.FinishedUtc.HasValue)
        {
            builder.Append(" finishedUtc=").Append(job.FinishedUtc.Value.ToString("o"));
        }
        if (job.ExitCode.HasValue)
        {
            builder.Append(" exit=").Append(job.ExitCode.Value);
        }
        if (job.Failure != null)
        {
            builder.Append(" failure=unconfirmed");
        }
        var pid = job.ProcessId;
        if (pid.HasValue)
        {
            builder.Append(" pid=").Append(pid.Value);
        }
        builder.Append(" summary=").Append(job.Summary);
        return builder.ToString();
    }

    private string JobsResult(JsonArgs args)
    {
        var job = _jobs.Require(args.RequiredString("jobID"));
        var offset = args.OptionalInt("offset") ?? 0;
        if (offset < 0) throw HostToolException.Validation("Invalid job offset.");
        var maxBytes = Math.Clamp(args.OptionalInt("maxBytes") ?? FloeLimits.MaxBackgroundOutputBytes,
            1, FloeLimits.MaxBackgroundOutputBytes);
        return JobsResultText(job, offset, maxBytes);
    }

    private static string JobsResultText(BackgroundJob job, int offset, int maxBytes)
    {
        var builder = new StringBuilder();
        BoundedCapture.Snapshot capture;
        string description;
        bool completed;
        lock (job.Gate)
        {
            completed = job.Completed;
            capture = job.Capture.Read();
            description = DescribeJobLocked(job);
        }
        var text = "[stdout]\n" + capture.Stdout + "\n[stderr]\n" + capture.Stderr;
        // This source uses UTF-16 offsets, unlike tools.readResult's UTF-8 bytes.
        if (offset > text.Length || (offset < text.Length && char.IsLowSurrogate(text[offset])))
            throw HostToolException.Validation("Invalid job offset. Use a previous nextOffset.");
        if (!completed && offset != 0)
            throw HostToolException.Validation("Job output is still changing. Read a completed job before continuing.");
        var bytes = Utf8Text.Encode(text[offset..]);
        var truncated = bytes.Length > maxBytes;
        var end = truncated ? Utf8Text.TrimToScalarBoundary(bytes, maxBytes) : bytes.Length;
        if (truncated && end == 0)
            throw HostToolException.Validation("maxBytes cannot hold the next character. Increase maxBytes.");
        var page = Utf8Text.DecodePage(bytes.AsSpan(0, end).ToArray());
        var next = truncated && completed
            ? (offset + page.Length).ToString(System.Globalization.CultureInfo.InvariantCulture) : "none";
        builder.Append("stdoutBytes=").Append(capture.StdoutBytes)
            .Append(" stderrBytes=").Append(capture.StderrBytes)
            .Append(" stdoutTruncated=").Append(capture.StdoutTruncated ? "true" : "false")
            .Append(" stderrTruncated=").Append(capture.StderrTruncated ? "true" : "false")
            .Append('\n').Append(description)
            .Append(" resultTruncated=").Append(truncated ? "true" : "false")
            .Append(" offset=").Append(offset).Append(" nextOffset=").Append(next)
            .Append('\n').Append(page);
        return builder.ToString();
    }

    private string JobsCancel(JsonArgs args)
    {
        var job = _jobs.Require(args.RequiredString("jobID"));
        job.Stop();
        return $"jobID={job.Id} status=cancelled";
    }

    // MARK: - Dispose

    /// <summary>Stops all retained background jobs and releases the host.</summary>
    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }
        _disposed = true;
        _jobs.StopAll();
    }
}
