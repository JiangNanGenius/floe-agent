using System.Diagnostics;

namespace Floe.Windows.Updates;

/// <summary>
/// Detached apply process. The application entry point must call
/// <see cref="TryHandleApply"/> as the first statement of Main; when the
/// updater spawned this process with --floe-update-apply it performs the
/// version switch after the parent application exits, health-checks the new
/// build and rolls back durably on failure.
/// </summary>
public static class UpdateApplyMode
{
    private const string ApplyArgument = "--floe-update-apply";
    private static readonly TimeSpan ParentExitTimeout = TimeSpan.FromMinutes(10);

    /// <summary>
    /// Returns true when this process was started as the update apply
    /// process; exitCode is the code Main should return. Normal application
    /// startup is unaffected.
    /// </summary>
    public static bool TryHandleApply(string[] args, out int exitCode) =>
        TryHandleApply(args, out exitCode, UpdateOptions.Default);

    public static bool TryHandleApply(string[] args, out int exitCode, UpdateOptions options)
    {
        var index = Array.FindIndex(args, static a =>
            string.Equals(a, ApplyArgument, StringComparison.Ordinal));
        if (index < 0 || index + 1 >= args.Length)
        {
            exitCode = 0;
            return false;
        }

        var allowed = new InstallLayout(options.InstallRoot, options.Portable).StateFilePath;
        exitCode = index == 0 && args.Length == 2 && string.Equals(args[1], allowed, StringComparison.OrdinalIgnoreCase)
            ? RunApplyAsync(allowed, options).GetAwaiter().GetResult() : 3;
        return true;
    }

    private static async Task<int> RunApplyAsync(string stateFilePath, UpdateOptions options)
    {
        var logPath = Path.Combine(
            Path.GetDirectoryName(Path.GetFullPath(stateFilePath)) ?? ".", "apply.log");
        UpdateState? state = null;
        try
        {
            ValidateStatePath(stateFilePath);
            state = UpdateStateStore.Read(stateFilePath);
            if (state is null || state.Phase != "SwitchPending")
            {
                Log(logPath, $"apply: no SwitchPending state at '{stateFilePath}'; nothing to do.");
                return 0;
            }

            ValidateState(state);

            var layout = new InstallLayout(options.InstallRoot, options.Portable);
            var release = state.Release
                ?? throw new UpdateException("SwitchPending state has no release.");

            Log(logPath, $"apply: waiting for parent pid {state.ParentPid} to exit.");
            if (!WaitForParentExit(state.ParentPid ?? 0, logPath))
            {
                UpdateStateStore.Write(stateFilePath, state with
                {
                    Phase = "Idle",
                    FailureReason = "Apply aborted: parent process did not exit in time.",
                    UpdatedAtUtc = DateTime.UtcNow,
                });
                Log(logPath, "apply: parent did not exit; aborted without switching.");
                return 2;
            }

            // Authorize the switch against the pinned, freshly verified feed:
            // the staged release must still be exactly what the signed feed
            // advertises, otherwise the local state file is not trusted.
            try
            {
                await AuthorizeAgainstFeedAsync(state.Release, options, CancellationToken.None);
            }
            catch (Exception ex) when (ex is UpdateException or System.Net.Http.HttpRequestException or System.IO.IOException)
            {
                UpdateStateStore.Write(stateFilePath, state with
                {
                    Phase = "Idle",
                    FailureReason = $"Apply refused: {ex.Message}",
                    UpdatedAtUtc = DateTime.UtcNow,
                });
                Log(logPath, $"apply: refused: {ex.Message}");
                return 4;
            }

            var installed = layout.ResolveInstalled();
            if (state.Schema != UpdateStateStore.Schema ||
                !string.Equals(state.InstallRoot, layout.InstallRoot, StringComparison.OrdinalIgnoreCase) ||
                state.PreviousVersionDirectoryName != InstallLayout.VersionDirectoryName(installed.Manifest) ||
                state.VersionDirectoryName != InstallLayout.VersionDirectoryName(release) ||
                !VersionComparer.IsUpgrade(release, installed))
                throw new UpdateException("Staged update no longer matches the installation.");
            var newDirectory = layout.VersionDirectoryPath(state.VersionDirectoryName!);
            var archive = Path.Combine(layout.DownloadDirectory, state.SwitchId + ".zip");
            var stage = Path.Combine(layout.StagingDirectory, state.SwitchId!);
            try
            {
                // Deny modifications between digest verification and extraction.
                using var bytes = File.Open(archive, FileMode.Open, FileAccess.Read, FileShare.Read);
                var expected = release.Artifacts.Payload!;
                if (bytes.Length != expected.Size || !string.Equals(
                        Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(bytes)),
                        expected.Sha256, StringComparison.OrdinalIgnoreCase))
                    throw new PayloadIntegrityException("Update changed after download.");
                if (Directory.Exists(stage) || Directory.Exists(newDirectory))
                    throw new UpdateException("Update destination already exists.");
                PayloadExtractor.Extract(archive, stage);
                PayloadExtractor.RevalidateStagedDirectory(stage, release);
                Directory.Move(stage, newDirectory);
            }
            finally { File.Delete(archive); }
            var newEntryPoint = Path.Combine(newDirectory, UpdateConstants.EntryPointFileName);

            var previousName = state.PreviousVersionDirectoryName;
            Log(logPath, $"apply: switching current -> {state.VersionDirectoryName}.");
            SwitchCurrentLink(layout, state.VersionDirectoryName!);

            Log(logPath, $"apply: launching {newEntryPoint} with health switch {state.SwitchId}.");
            using var healthEvent = new System.Threading.EventWaitHandle(
                initialState: false,
                System.Threading.EventResetMode.ManualReset,
                StartupHealth.EventName(state.SwitchId ?? string.Empty));
            Process? newProcess = null;
            try
            {
                newProcess = Process.Start(new ProcessStartInfo
            {
                FileName = newEntryPoint,
                Arguments = $"{StartupHealth.HealthArgument} \"{state.SwitchId}\"",
                UseShellExecute = false,
                WorkingDirectory = layout.InstallRoot,
            });

            }
            catch (Exception ex) { Log(logPath, "Launch failed: " + ex.Message); }

            var healthy = newProcess is not null
                && WaitForHealth(healthEvent, newProcess, options.HealthTimeout, logPath);
            if (healthy)
            {
                UpdateStateStore.Write(stateFilePath, state with
                {
                    Phase = "Confirmed",
                    FailureReason = null,
                    UpdatedAtUtc = DateTime.UtcNow,
                });
                Log(logPath, "apply: new build signalled health; switch confirmed.");
                return 0;
            }

            // Roll back: restore the previous junction target, remove the
            // failed build, restart the previous build normally.
            Log(logPath, "apply: health signal missing; rolling back.");
            if (newProcess is { HasExited: false })
            {
                try { newProcess.Kill(true); newProcess.WaitForExit(5000); }
                catch (Exception ex) { Log(logPath, "Failed to stop unhealthy build: " + ex.Message); }
            }
            SwitchCurrentLink(layout, previousName!);
            try
            {
                Directory.Delete(newDirectory, recursive: true);
            }
            catch (IOException ex)
            {
                Log(logPath, $"apply: failed to delete failed build directory: {ex.Message}");
            }
            catch (UnauthorizedAccessException ex)
            {
                Log(logPath, $"apply: failed to delete failed build directory: {ex.Message}");
            }

            UpdateStateStore.Write(stateFilePath, state with
            {
                Phase = "RolledBack",
                FailureReason = healthy ? null : "New build did not signal health within the timeout.",
                UpdatedAtUtc = DateTime.UtcNow,
            });
            var previousDirectory = layout.ResolveInstalled().VersionDirectory;
            var previousEntryPoint = Path.Combine(previousDirectory, UpdateConstants.EntryPointFileName);
            if (File.Exists(previousEntryPoint))
            {
                Process.Start(new ProcessStartInfo
                {
                    FileName = previousEntryPoint,
                    UseShellExecute = false,
                    WorkingDirectory = layout.InstallRoot,
                });
            }

            Log(logPath, "apply: rollback complete.");
            return 1;
        }
        catch (Exception ex)
        {
            // Never downgrade the phase here: if the switch already happened,
            // RunStartupRecovery finalises it on next launch; if it did not,
            // recovery cleans the staged build. Only log.
            Log(logPath, $"apply: fatal: {ex}");
            return 3;
        }
    }

    /// <summary>
    /// Fetches the pinned feed, verifies the envelope and requires the staged
    /// release to match it field for field. A switch is only ever authorized
    /// by the pinned verified feed, never by local state alone.
    /// </summary>
    private static async Task AuthorizeAgainstFeedAsync(
        FeedRelease stagedRelease, UpdateOptions options, CancellationToken token)
    {
        var downloader = new UpdateDownloader(options);
        var envelopeJson = await downloader.DownloadFeedAsync(token);
        var document = FeedVerifier.VerifyEnvelope(envelopeJson, options);

        var authorized = document.Releases.FirstOrDefault(release =>
            release.Version == stagedRelease.Version
            && release.Build == stagedRelease.Build);
        if (authorized is null)
        {
            throw new UpdateException(
                $"Staged release {stagedRelease.Version}+{stagedRelease.Build} is not published by the pinned feed.");
        }

        var stagedPayload = stagedRelease.Artifacts.Payload
            ?? throw new UpdateException("Staged release has no payload artifact.");
        var feedPayload = authorized.Artifacts.Payload
            ?? throw new UpdateException("Pinned feed release has no payload artifact.");
        if (stagedPayload.Name != feedPayload.Name
            || stagedPayload.Url != feedPayload.Url
            || stagedPayload.Size != feedPayload.Size
            || !string.Equals(stagedPayload.Sha256, feedPayload.Sha256, StringComparison.Ordinal))
        {
            throw new UpdateException("Staged release payload does not match the pinned feed.");
        }
    }

    /// <summary>
    /// The apply process only ever touches the canonical per-installation
    /// state file; an arbitrary path on the command line is refused.
    /// </summary>
    private static void ValidateStatePath(string stateFilePath)
    {
        var fullPath = Path.GetFullPath(stateFilePath);
        if (!string.Equals(Path.GetFileName(fullPath), InstallLayout.StateFileName, StringComparison.Ordinal)
            || fullPath.Split(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)
                .Any(segment => segment == ".."))
        {
            throw new UpdateException("Refusing to apply update state from a non-canonical path.");
        }
    }

    /// <summary>
    /// Every field that came from local disk is validated before use: no
    /// traversal, no unexpected identity, well-formed version directory names
    /// and a strictly formatted switch id (it becomes a kernel object name).
    /// </summary>
    private static void ValidateState(UpdateState state)
    {
        if (state.Release is null
            || string.IsNullOrEmpty(state.VersionDirectoryName)
            || string.IsNullOrEmpty(state.PreviousVersionDirectoryName)
            || string.IsNullOrEmpty(state.SwitchId)
            || string.IsNullOrEmpty(state.InstallRoot))
        {
            throw new UpdateException("Update state is incomplete.");
        }

        if (!InstallLayout.IsVersionDirectoryName(state.VersionDirectoryName)
            || !InstallLayout.IsVersionDirectoryName(state.PreviousVersionDirectoryName))
        {
            throw new UpdateException("Update state carries an invalid version directory name.");
        }

        if (state.VersionDirectoryName == state.PreviousVersionDirectoryName)
        {
            throw new UpdateException("Update state switches to the same version directory.");
        }

        if (!System.Text.RegularExpressions.Regex.IsMatch(
                state.SwitchId, "^[0-9a-f]{32}$", System.Text.RegularExpressions.RegexOptions.None))
        {
            throw new UpdateException("Update state carries an invalid switch id.");
        }

        var installRoot = Path.GetFullPath(state.InstallRoot);
        if (!Path.IsPathRooted(installRoot)
            || installRoot.Split(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)
                .Any(segment => segment == ".."))
        {
            throw new UpdateException("Update state carries an invalid install root.");
        }

    }

    /// <summary>
    /// Atomic-enough junction switch: build the new link under a temporary
    /// name, retire the old one, promote. The window where current is absent
    /// is milliseconds and no application is running during the switch.
    /// </summary>
    private static void SwitchCurrentLink(InstallLayout layout, string versionDirectoryName)
    {
        if (layout.Portable)
        {
            layout.SelectPortableVersion(versionDirectoryName);
            return;
        }
        var newLink = layout.CurrentLinkPath + ".new-" + Guid.NewGuid().ToString("N");
        var oldLink = layout.CurrentLinkPath + ".old-" + Guid.NewGuid().ToString("N");
        Junction.Create(newLink, layout.VersionDirectoryPath(versionDirectoryName));
        try
        {
            if (Directory.Exists(layout.CurrentLinkPath))
            {
                Directory.Move(layout.CurrentLinkPath, oldLink);
            }

            Directory.Move(newLink, layout.CurrentLinkPath);
        }
        finally
        {
            if (!Directory.Exists(layout.CurrentLinkPath) && Directory.Exists(oldLink))
                Directory.Move(oldLink, layout.CurrentLinkPath);
            else Junction.Delete(oldLink);
            Junction.Delete(newLink);
        }
    }

    private static bool WaitForParentExit(int parentPid, string logPath)
    {
        if (parentPid <= 0)
        {
            return true;
        }

        Process? parent;
        try
        {
            parent = Process.GetProcessById(parentPid);
        }
        catch (ArgumentException)
        {
            return true; // already gone
        }

        return parent.WaitForExit(ParentExitTimeout);
    }

    private static bool WaitForHealth(
        System.Threading.EventWaitHandle healthEvent,
        Process? newProcess,
        TimeSpan timeout,
        string logPath)
    {
        var deadline = DateTime.UtcNow + timeout;
        while (DateTime.UtcNow < deadline)
        {
            var slice = TimeSpan.FromMilliseconds(200);
            if (healthEvent.WaitOne(slice))
            {
                return true;
            }

            if (newProcess is { HasExited: true })
            {
                Log(logPath, "apply: new build exited before signalling health.");
                return false;
            }
        }

        return false;
    }

    private static void Log(string path, string message)
    {
        try
        {
            File.AppendAllText(path, $"{DateTime.UtcNow:O} {message}{Environment.NewLine}");
        }
        catch (IOException)
        {
            // diagnostics are best effort
        }
        catch (UnauthorizedAccessException)
        {
            // diagnostics are best effort
        }
    }
}
