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
    private readonly object gate = new();
    private readonly int cap;
    private readonly MemoryStream stdout = new(), stderr = new();
    private long outBytes, errBytes;
    private bool outGap, errGap, sealedIncomplete;
    public BoundedCapture(int cap) => this.cap = Math.Clamp(cap, 1, FloeLimits.MaxBackgroundOutputBytes);

    // The downloader supplies one complete string. Shell pipes deliver exact
    // bytes, including an unterminated final line, without allocating a line.
    public bool Append(string label, string text) => Append(label, Utf8Text.Encode(text)) > 0;

    internal int Append(string label, ReadOnlySpan<byte> chunk)
    {
        lock (gate)
        {
            if (sealedIncomplete) return 0;
            bool error = label == "stderr";
            var target = error ? stderr : stdout;
            if (error) errBytes += chunk.Length; else outBytes += chunk.Length;
            var keep = Math.Min(chunk.Length, cap - (int)(stdout.Length + stderr.Length));
            if (keep > 0) target.Write(chunk[..keep]);
            if (keep < chunk.Length) MarkIncomplete(label);
            return keep;
        }
    }

    internal void MarkIncomplete(string label)
    {
        lock (gate)
        {
            if (label == "stderr") errGap = true; else outGap = true;
        }
    }

    // A cancelled or failed job can still have a pipe draining. Do not
    // append late bytes to a snapshot that has already been handed out.
    internal void SealIncomplete()
    {
        lock (gate) { sealedIncomplete = outGap = errGap = true; }
    }

    public readonly record struct Snapshot(string Stdout, string Stderr, long StdoutBytes,
        long StderrBytes, bool StdoutTruncated, bool StderrTruncated);

    public Snapshot Read()
    {
        lock (gate)
        {
            var output = Prefix(stdout, out var stdoutGap);
            var error = Prefix(stderr, out var stderrGap);
            return new(output, error, outBytes, errBytes, outGap || stdoutGap, errGap || stderrGap);
        }
    }

    private static string Prefix(MemoryStream stream, out bool gap)
    {
        var data = stream.GetBuffer();
        var count = (int)stream.Length;
        var end = Utf8Text.TrimToScalarBoundary(data, count);
        int binary = Array.IndexOf(data, (byte)0, 0, end);
        if (binary >= 0) end = binary;
        gap = end != count;
        try { return new UTF8Encoding(false, true).GetString(data, 0, end); }
        catch (DecoderFallbackException ex)
        {
            gap = true;
            return Encoding.UTF8.GetString(data, 0, Math.Max(0, ex.Index));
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
    internal object Gate => _gate;
    private bool completed;
    public bool Completed { get { lock (_gate) return completed; } private set => completed = value; }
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
            Capture.SealIncomplete();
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
            Capture.SealIncomplete();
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
