// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host — exec.shell.
//
// One bounded command per call on an explicitly chosen Windows host
// (powershell default | cmd | wsl). The working directory is confined to the
// workspace but is NOT a sandbox. Commands inherit the desktop token.
// Every invocation, including background jobs, passes the parsed request
// to the coordinator before anything spawns. The whole process tree runs in a
// Win32 Job Object with KILL_ON_JOB_CLOSE, so cancellation, a hard timeout,
// jobs.cancel and ToolHost.Dispose all reliably reap descendants.
//
// Timeout semantics mirror the Floe shell contract: a bare timeout number is
// advisory (recorded, never kills); timeoutPolicy="hard" makes it a real
// deadline that kills the tree and reports exit=124.

using System.Diagnostics;
using System.Text;
using System.Text.RegularExpressions;

namespace Floe.Windows.Host;

public sealed partial class ShellTools
{
    private static readonly UTF8Encoding StreamEncoding = new(encoderShouldEmitUTF8Identifier: false);

    private readonly Func<ShellRequest, Task<bool>> _approve;
    private readonly Action<string> _output;
    private readonly BackgroundJobRegistry _jobs;

    private readonly string? _dataRoot;
    public ShellTools(Func<string, string, Task<bool>> approve, Action<string> output, BackgroundJobRegistry jobs, string? dataRoot = null,
        Func<ShellRequest, Task<bool>>? approveShell = null)
    {
        _approve = approveShell ?? (request => approve("high", request.ApprovalText));
        _output = output;
        _jobs = jobs;
        _dataRoot = dataRoot;
    }

    public async Task<string> ExecuteShellAsync(WorkspaceGuard guard, JsonArgs args, CancellationToken token, Action? commandFailed = null)
    {
        var request = ShellRequest.Parse(args, guard);
        var approved = await _approve(request).ConfigureAwait(false);
        if (!approved)
        {
            throw HostToolException.Denied("exec.shell");
        }

        token.ThrowIfCancellationRequested();
        var process = Launch(request, token, out var jobHandle);

        if (request.Background)
        {
            var job = BackgroundJob.ForProcess(
                _jobs.NextId(), process, jobHandle,
                Math.Min(request.MaxOutputBytes, FloeLimits.MaxBackgroundOutputBytes),
                request.Host);
            _jobs.Add(job);
            // Background pumps outlive this call: the caller's token is not valid
            // after ExecuteAsync returns, so they drain until EOF or job stop.
            var stdoutPump = PumpAsync(process.StandardOutput, "stdout", job.Capture, _output, job.Id, CancellationToken.None);
            var stderrPump = PumpAsync(process.StandardError, "stderr", job.Capture, _output, job.Id, CancellationToken.None);
            _ = Task.Run(async () =>
            {
                try
                {
                    await process.WaitForExitAsync().ConfigureAwait(false);
                    await Task.WhenAll(stdoutPump, stderrPump).ConfigureAwait(false);
                    job.MarkExited(process.ExitCode);
                }
                catch (Exception ex)
                {
                    job.MarkFailed(ex.Message);
                }
            });
            return $"jobID={job.Id} status=started host={request.Host} pid={process.Id} startedUtc={job.StartedUtc:o}";
        }

        var capture = new BoundedCapture(request.MaxOutputBytes);
        var fgStdoutPump = PumpAsync(process.StandardOutput, "stdout", capture, _output, null, token);
        var fgStderrPump = PumpAsync(process.StandardError, "stderr", capture, _output, null, token);
        try
        {
            return await AwaitAndSummarizeAsync(process, fgStdoutPump, fgStderrPump, capture, request, token, commandFailed).ConfigureAwait(false);
        }
        finally
        {
            if (jobHandle != IntPtr.Zero) NativeMethods.CloseHandle(jobHandle);
            process.Dispose();
        }
    }

    // MARK: - Process lifecycle

    private Process Launch(ShellRequest request, CancellationToken token, out IntPtr jobHandle)
    {
        var start = new ProcessStartInfo
        {
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            RedirectStandardInput = true,
            StandardInputEncoding = new UTF8Encoding(false),
            StandardOutputEncoding = StreamEncoding,
            StandardErrorEncoding = StreamEncoding,
            WorkingDirectory = request.WorkingDirectory,
            CreateNoWindow = true,
        };

        var system = Environment.GetFolderPath(Environment.SpecialFolder.System);
        switch (request.Host)
        {
            case "cmd":
                start.FileName = Path.Combine(system, "cmd.exe");
                // cmd parses its own quoting after /s /c. ArgumentList's CRT
                // escaping would turn quoted command arguments into literal backslashes.
                start.Arguments = "/d /s /c \"chcp 65001 >NUL & " + request.Command + "\"";
                break;
            case "wsl":
                start.FileName = Path.Combine(system, "wsl.exe");
                start.ArgumentList.Add("--exec");
                start.ArgumentList.Add("/bin/sh");
                start.ArgumentList.Add("-c");
                start.ArgumentList.Add(request.Command);
                break;
            default: // powershell
                var exe = Path.Combine(system, "WindowsPowerShell", "v1.0", "powershell.exe");
                start.FileName = File.Exists(exe) ? exe : "powershell.exe";
                start.ArgumentList.Add("-NoProfile");
                start.ArgumentList.Add("-NonInteractive");
                start.ArgumentList.Add("-Command");
                start.ArgumentList.Add("$OutputEncoding=[Console]::InputEncoding=[Console]::OutputEncoding=[System.Text.UTF8Encoding]::new($false); " + request.Command);
                break;
        }

        if (_dataRoot != null && request.Host != "wsl") TaskEnvironment.Apply(start, _dataRoot);
        foreach (var pair in request.Environment)
        {
            start.Environment[pair.Key] = pair.Value;
        }

        Process process;
        try
        {
            process = Process.Start(start)
                ?? throw new HostToolException(HostErrorCode.ExternalFailure, "failed to start process");
        }
        catch (Exception ex) when (ex is System.ComponentModel.Win32Exception or InvalidOperationException or FileNotFoundException)
        {
            throw new HostToolException(HostErrorCode.ExternalFailure,
                $"failed to start {request.Host}: {ex.Message}");
        }

        jobHandle = NativeMethods.CreateKillOnCloseJob();
        if (jobHandle != IntPtr.Zero)
        {
            try
            {
                _ = NativeMethods.AssignProcessToJobObject(jobHandle, process.Handle);
            }
            catch (Exception)
            {
                // Assignment can fail for already-exited processes; Kill(true)
                // remains as the fallback tree kill.
            }
        }

        _ = WriteInputAsync(process, request.Stdin, token);
        return process;
    }

    private static async Task WriteInputAsync(Process process, string? data, CancellationToken token)
    {
        try
        {
            await using var writer = process.StandardInput;
            if (data != null) await writer.WriteAsync(data.AsMemory(), token).ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or OperationCanceledException)
        {
            // The child may exit before consuming all input.
        }
    }

    private static async Task<string> AwaitAndSummarizeAsync(
        Process process,
        Task stdoutPump,
        Task stderrPump,
        BoundedCapture capture,
        ShellRequest request,
        CancellationToken token, Action? commandFailed)
    {
        var started = DateTime.UtcNow;
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(token);
        if (request.HardTimeout.HasValue)
        {
            linked.CancelAfter(request.HardTimeout.Value);
        }

        bool timedOut;
        try
        {
            await process.WaitForExitAsync(linked.Token).ConfigureAwait(false);
            timedOut = false;
        }
        catch (OperationCanceledException)
        {
            timedOut = !token.IsCancellationRequested;
            KillTree(process);
            try
            {
                await process.WaitForExitAsync(CancellationToken.None)
                    .WaitAsync(TimeSpan.FromSeconds(5)).ConfigureAwait(false);
            }
            catch (Exception)
            {
                // best effort: the job object still reaps the tree
            }
        }
        try
        {
            await Task.WhenAll(stdoutPump, stderrPump)
                .WaitAsync(TimeSpan.FromSeconds(5)).ConfigureAwait(false);
        }
        catch (Exception)
        {
            capture.SealIncomplete();
        }

        if (token.IsCancellationRequested)
        {
            throw new OperationCanceledException(token);
        }

        var durationMs = (long)(DateTime.UtcNow - started).TotalMilliseconds;
        var exitCode = timedOut ? 124 : SafeExitCode(process);
        if (exitCode != 0) commandFailed?.Invoke();
        var snapshot = capture.Read();
        var builder = new StringBuilder();
        builder.Append("stdoutBytes=").Append(snapshot.StdoutBytes)
            .Append(" stderrBytes=").Append(snapshot.StderrBytes)
            .Append(" stdoutTruncated=").Append(snapshot.StdoutTruncated ? "true" : "false")
            .Append(" stderrTruncated=").Append(snapshot.StderrTruncated ? "true" : "false");
        if (timedOut) builder.Append(" timedOut=true");
        builder.Append("\nhost=").Append(request.Host)
            .Append(" cwd=").Append(request.DisplayCwd)
            .Append(" exit=").Append(exitCode?.ToString(System.Globalization.CultureInfo.InvariantCulture) ?? "unknown")
            .Append(" durationMs=").Append(durationMs);
        if (request.AdvisoryTimeout.HasValue)
        {
            builder.Append(" timeoutAdvisory=").Append(
                request.AdvisoryTimeout.Value.ToString(System.Globalization.CultureInfo.InvariantCulture));
        }
        builder.Append("\n[stdout]\n").Append(snapshot.Stdout)
            .Append("\n[stderr]\n").Append(snapshot.Stderr);
        return builder.ToString();
    }

    internal static void KillTree(Process process)
    {
        try
        {
            process.Kill(true);
        }
        catch (Exception)
        {
            // already exited
        }
    }

    private static int? SafeExitCode(Process process)
    {
        try
        {
            return process.HasExited ? process.ExitCode : null;
        }
        catch (Exception)
        {
            return null;
        }
    }

    private static async Task PumpAsync(
        StreamReader reader,
        string label,
        BoundedCapture capture,
        Action<string> output,
        string? jobPrefix,
        CancellationToken token)
    {
        var prefix = jobPrefix == null ? $"[{label}] " : $"[{jobPrefix}] [{label}] ";
        var buffer = new byte[8192];
        var decoder = StreamEncoding.GetDecoder();
        var chars = new char[StreamEncoding.GetMaxCharCount(buffer.Length)];
        var displayRemaining = FloeLimits.DefaultOutputBytes;
        try
        {
            while (true)
            {
                int n = await reader.BaseStream.ReadAsync(buffer.AsMemory(), token).ConfigureAwait(false);
                if (n == 0) return;
                int saved = capture.Append(label, buffer.AsSpan(0, n));
                // Display is independently bounded. Keep draining the pipe after either limit.
                int show = Math.Min(saved, displayRemaining);
                if (show == 0) continue;
                displayRemaining -= show;
                var length = decoder.GetChars(buffer, 0, show, chars, 0, false);
                if (length != 0) output(prefix + new string(chars, 0, length));
            }
        }
        catch (Exception ex) when (ex is OperationCanceledException or IOException or ObjectDisposedException)
        {
            capture.MarkIncomplete(label);
        }
    }

    // MARK: - Request model

    public sealed partial class ShellRequest
    {
        public required string Host { get; init; }
        public required string Command { get; init; }
        public required string WorkingDirectory { get; init; }
        public required string DisplayCwd { get; init; }
        public required Dictionary<string, string> Environment { get; init; }
        public required string? Stdin { get; init; }
        public required int MaxOutputBytes { get; init; }
        public required bool Background { get; init; }
        public double? AdvisoryTimeout { get; init; }
        public TimeSpan? HardTimeout { get; init; }

        public string ApprovalText =>
            $"exec.shell host={Host} cwd={DisplayCwd}\n{WorkingDirectory}\n{Command}" +
            (Background ? "\n[background]" : "") +
            (Environment.Count > 0 ? "\n[env] " + System.Text.Json.JsonSerializer.Serialize(Environment) : "") +
            (Stdin is null ? "" : "\n[stdin] " + System.Text.Json.JsonSerializer.Serialize(Stdin));

        private static readonly HashSet<string> BlockedEnvironmentKeys = new(StringComparer.OrdinalIgnoreCase)
        {
            "PATH", "TEMP", "TMP", "SystemRoot", "WINDIR",
            "HOMEDRIVE", "HOMEPATH", "USERPROFILE",
        };

        public static ShellRequest Parse(JsonArgs args, WorkspaceGuard guard)
        {
            var command = args.OptionalString("command");
            var script = args.OptionalString("script");
            var resolved = !string.IsNullOrWhiteSpace(command) ? command!
                : !string.IsNullOrWhiteSpace(script) ? script!
                : throw HostToolException.Validation("command (or script) must not be empty");
            if (resolved.Contains('\0'))
            {
                throw HostToolException.Validation("command contains NUL");
            }

            var host = args.OptionalString("host")?.Trim().ToLowerInvariant() ?? "powershell";
            if (host is not ("powershell" or "cmd" or "wsl"))
            {
                throw HostToolException.Validation("host must be \"powershell\", \"cmd\" or \"wsl\"");
            }
            if (host == "wsl" && !ToolHost.HasWsl)
            {
                throw new HostToolException(HostErrorCode.Unsupported,
                    "host=\"wsl\" was requested but WSL is not installed on this machine");
            }

            var cwd = args.OptionalString("cwd") ?? ".";
            var fullCwd = guard.Resolve(cwd, allowMissingLeaf: false);
            if (!Directory.Exists(fullCwd))
            {
                throw HostToolException.NotFound($"cwd is not an existing directory: {cwd}");
            }

            var environment = args.OptionalStringMap("env") ?? new Dictionary<string, string>();
            if (environment.Count > FloeLimits.MaxEnvEntries)
            {
                throw HostToolException.Validation($"env accepts at most {FloeLimits.MaxEnvEntries} variables");
            }
            foreach (var pair in environment)
            {
                if (!EnvKeyPattern().IsMatch(pair.Key))
                {
                    throw HostToolException.Validation($"invalid environment variable name: {pair.Key}");
                }
                if (BlockedEnvironmentKeys.Contains(pair.Key))
                {
                    throw HostToolException.Validation($"the shell manages its own runtime paths: {pair.Key}");
                }
                if (Utf8Text.Encode(pair.Value).Length > FloeLimits.MaxEnvValueBytes || pair.Value.Contains('\0'))
                {
                    throw HostToolException.Validation($"environment variable {pair.Key} exceeds 16 KiB or contains NUL");
                }
            }

            var stdin = args.OptionalString("stdin");
            if (stdin != null && Utf8Text.Encode(stdin).Length > FloeLimits.MaxStdinBytes)
            {
                throw HostToolException.Validation($"stdin exceeds the {FloeLimits.MaxStdinBytes}-byte limit");
            }

            var timeout = ResolveTimeout(args);
            var timeoutPolicy = (args.OptionalString("timeoutPolicy") ?? string.Empty).Trim().ToLowerInvariant();
            if (timeoutPolicy.Length == 0)
            {
                timeoutPolicy = "advisory";
            }
            if (timeoutPolicy is not ("advisory" or "hard"))
            {
                throw HostToolException.Validation("timeoutPolicy must be \"hard\" or \"advisory\"");
            }
            TimeSpan? hardTimeout = null;
            double? advisoryTimeout = null;
            if (timeout.HasValue)
            {
                if (timeoutPolicy == "hard")
                {
                    hardTimeout = TimeSpan.FromSeconds(timeout.Value);
                }
                else
                {
                    advisoryTimeout = timeout.Value;
                }
            }

            var requestedOutput = args.OptionalInt("maxOutputBytes");
            var maxOutput = requestedOutput ?? FloeLimits.MaxBackgroundOutputBytes;
            if (requestedOutput is <= 0 or > FloeLimits.MaxOutputBytes)
            {
                throw HostToolException.Validation(
                    $"maxOutputBytes must be between 1 and {FloeLimits.MaxOutputBytes}");
            }

            return new ShellRequest
            {
                Host = host,
                Command = resolved,
                WorkingDirectory = fullCwd,
                DisplayCwd = cwd.Replace('\\', '/'),
                Environment = environment,
                Stdin = stdin,
                MaxOutputBytes = maxOutput,
                Background = args.OptionalBool("background"),
                AdvisoryTimeout = advisoryTimeout,
                HardTimeout = hardTimeout,
            };
        }

        private static double? ResolveTimeout(JsonArgs args)
        {
            var timeout = args.OptionalDouble("timeout");
            var alias = args.OptionalDouble("timeoutSeconds");
            if (timeout.HasValue && alias.HasValue && Math.Abs(timeout.Value - alias.Value) > double.Epsilon)
            {
                throw HostToolException.Validation(
                    "timeout and timeoutSeconds disagree; pass one value or make both equal");
            }
            var value = timeout ?? alias;
            if (value.HasValue)
            {
                if (!double.IsFinite(value.Value) || value.Value <= 0)
                {
                    throw HostToolException.Validation("timeout must be > 0");
                }
                if (value.Value > FloeLimits.MaxHardTimeoutSeconds)
                {
                    throw HostToolException.Validation(
                        $"timeout exceeds the {FloeLimits.MaxHardTimeoutSeconds}-second ceiling; omit timeout for unlimited execution");
                }
            }
            return value;
        }

        [GeneratedRegex("^[A-Za-z_][A-Za-z0-9_]*$")]
        private static partial Regex EnvKeyPattern();
    }
}
