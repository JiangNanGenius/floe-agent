// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host — bounded output capture and background job registry.
//
// Background jobs are retained for the life of the ToolHost: the registry
// owns either a process tree (with its Win32 job object handle) or an async
// workload with its CancellationTokenSource, plus the captured streams, and
// answers jobs.status / jobs.result / jobs.cancel. ToolHost.Dispose cancels
// every still-running job; process jobs are killed through their job object
// so the whole descendant tree is reaped.

using System.Diagnostics;
using System.Text;

namespace Floe.Windows.Host;

/// <summary>Per-run bounded stdout/stderr capture.</summary>
public sealed class BoundedCapture
{
    private readonly int _cap;
    private readonly StringBuilder _stdout = new();
    private readonly StringBuilder _stderr = new();

    public BoundedCapture(int cap)
    {
        _cap = cap;
    }

    public int StdoutBytes { get; private set; }
    public int StderrBytes { get; private set; }
    public bool StdoutTruncated { get; private set; }
    public bool StderrTruncated { get; private set; }
    public string Stdout => _stdout.ToString();
    public string Stderr => _stderr.ToString();

    public bool Append(string label, string line)
    {
        var bytes = Utf8Text.Encode(line).Length + 1;
        if (label == "stdout")
        {
            StdoutBytes += bytes;
            if (_stdout.Length < _cap)
            {
                _stdout.Append(line).Append('\n');
                return true;
            }
            StdoutTruncated = true;
            return false;
        }
        else
        {
            StderrBytes += bytes;
            if (_stderr.Length < _cap)
            {
                _stderr.Append(line).Append('\n');
                return true;
            }
            StderrTruncated = true;
            return false;
        }
    }
}

public sealed class BackgroundJob
{
    private readonly object _gate = new();
    private readonly Process? _process;
    private readonly IntPtr _jobHandle;
    private bool _handleReleased;
    private readonly CancellationTokenSource? _workCts;

    private BackgroundJob(string id, Process? process, IntPtr jobHandle,
        CancellationTokenSource? workCts, int captureCap, string kind, string summary)
    {
        Id = id;
        _process = process;
        _jobHandle = jobHandle;
        _workCts = workCts;
        Kind = kind;
        Summary = summary;
        Capture = new BoundedCapture(captureCap);
        StartedUtc = DateTime.UtcNow;
    }

    public string Id { get; }
    /// <summary>"shell" for exec.shell trees, "download" for network.download.</summary>
    public string Kind { get; }
    /// <summary>Human-readable one-line description safe to show the user.</summary>
    public string Summary { get; }
    public DateTime StartedUtc { get; }
    public DateTime? FinishedUtc { get; private set; }
    public bool Completed { get; private set; }
    public int? ExitCode { get; private set; }
    public string? Failure { get; private set; }
    public bool Cancelled { get; private set; }
    public int? ProcessId => _process == null ? null : SafePid(_process);

    internal BoundedCapture Capture { get; }

    /// <summary>The workload cancellation source (non-process jobs only).</summary>
    internal CancellationTokenSource? WorkCts => _workCts;

    public static BackgroundJob ForProcess(string id, Process process, IntPtr jobHandle, int captureCap, string commandSummary)
    {
        return new BackgroundJob(id, process, jobHandle, null, captureCap, "shell", commandSummary);
    }

    public static BackgroundJob ForWorkload(string id, CancellationTokenSource cts, int captureCap, string summary)
    {
        return new BackgroundJob(id, null, IntPtr.Zero, cts, captureCap, "download", summary);
    }

    internal void MarkExited(int exitCode)
    {
        lock (_gate)
        {
            if (Completed)
            {
                return; // a cancel/stop already settled this job
            }
            Completed = true;
            ExitCode = exitCode;
            FinishedUtc = DateTime.UtcNow;
            ReleaseJobHandle();
        }
    }

    internal void MarkFailed(string message)
    {
        lock (_gate)
        {
            if (Completed)
            {
                return;
            }
            Completed = true;
            Failure = message;
            FinishedUtc = DateTime.UtcNow;
            ReleaseJobHandle();
        }
    }

    internal void MarkCompleted()
    {
        lock (_gate)
        {
            if (Completed)
            {
                return;
            }
            Completed = true;
            FinishedUtc = DateTime.UtcNow;
            ReleaseJobHandle();
        }
    }

    public void Stop()
    {
        lock (_gate)
        {
            if (Completed)
            {
                return;
            }
            Cancelled = true;
            Completed = true;
            FinishedUtc = DateTime.UtcNow;
            try
            {
                _workCts?.Cancel();
            }
            catch (ObjectDisposedException)
            {
                // already torn down
            }
            if (_process != null)
            {
                ShellTools.KillTree(_process);
            }
            ReleaseJobHandle();
        }
    }

    private void ReleaseJobHandle()
    {
        if (_handleReleased)
        {
            return;
        }
        _handleReleased = true;
        if (_jobHandle != IntPtr.Zero)
        {
            _ = NativeMethods.TerminateJobObject(_jobHandle, 0);
            _ = NativeMethods.CloseHandle(_jobHandle);
        }
    }

    private static int? SafePid(Process process)
    {
        try
        {
            return process.Id;
        }
        catch (Exception)
        {
            return null;
        }
    }
}

/// <summary>Retains background jobs for the life of one ToolHost.</summary>
public sealed class BackgroundJobRegistry
{
    private readonly object _gate = new();
    private readonly Dictionary<string, BackgroundJob> _jobs = new(StringComparer.Ordinal);
    private long _nextId;

    public string NextId()
    {
        lock (_gate)
        {
            return "job-" + (++_nextId).ToString(System.Globalization.CultureInfo.InvariantCulture);
        }
    }

    public void Add(BackgroundJob job)
    {
        lock (_gate)
        {
            _jobs[job.Id] = job;
        }
    }

    public BackgroundJob Require(string id)
    {
        lock (_gate)
        {
            if (!_jobs.TryGetValue(id, out var job))
            {
                throw HostToolException.NotFound($"background job not found: {id}");
            }
            return job;
        }
    }

    public IReadOnlyList<BackgroundJob> Snapshot()
    {
        lock (_gate)
        {
            return _jobs.Values.OrderBy(static j => j.Id, StringComparer.Ordinal).ToArray();
        }
    }

    public void StopAll()
    {
        lock (_gate)
        {
            foreach (var job in _jobs.Values)
            {
                job.Stop();
            }
        }
    }
}
