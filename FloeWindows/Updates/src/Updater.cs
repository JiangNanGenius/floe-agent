using System.Diagnostics;

namespace Floe.Windows.Updates;

/// <summary>
/// Signed self-update entry point for the Floe Agent Windows preview.
///
/// Typical integration from the application:
///   1. On startup, before other initialisation:
///        await new Updater().RunStartupRecoveryAsync(ct);
///      and at the very top of Main:
///        if (UpdateApplyMode.TryHandleApply(args, out var code)) return code;
///      plus StartupHealth.RegisterPendingFromCommandLine(args);
///      and call StartupHealth.NotifyReady() once the UI is live.
///   2. Offer updates: var version = await updater.CheckAsync(ct);
///   3. Apply: await updater.InstallAsync(ct); on success the caller closes
///      the application; a detached apply process performs the atomic
///      version switch, health check and durable rollback.
/// </summary>
public sealed class Updater
{
    private const string ApplyArgument = "--floe-update-apply";

    private readonly UpdateOptions _options;
    private readonly InstallLayout _layout;
    private readonly UpdateDownloader _downloader;
    private FeedRelease? _pendingRelease;

    public Updater() : this(UpdateOptions.Default)
    {
    }

    public Updater(UpdateOptions options)
    {
        _options = options;
        _layout = new InstallLayout(options.InstallRoot, options.Portable);
        _downloader = new UpdateDownloader(options);
    }

    /// <summary>
    /// Checks the fixed signed feed and returns the available newer version
    /// string, or null when the installed build is current. Throws
    /// FeedVerificationException for any signature, identity, channel, arch
    /// or schema problem - a bad feed is never silently ignored.
    /// </summary>
    public async Task<string?> CheckAsync(CancellationToken token)
        => (await CheckReleaseAsync(token))?.Version;

    /// <summary>Return the exact verified selection, including its signed release notes.</summary>
    public async Task<FeedRelease?> CheckReleaseAsync(CancellationToken token)
    {
        _pendingRelease = null;
        var installed = _layout.ResolveInstalled();
        var release = await CheckForUpgradeAsync(installed, token);
        token.ThrowIfCancellationRequested();
        return _pendingRelease = release;
    }

    // Even an identical version or build from another check is not this offer.
    public bool IsPending(FeedRelease offer) => offer != null && ReferenceEquals(offer, _pendingRelease);

    public bool IsApplicable(FeedRelease offer) =>
        IsPending(offer) && VersionComparer.IsUpgrade(offer, _layout.ResolveInstalled());

    /// <summary>
    /// Downloads, verifies and stages the pending (or freshly checked)
    /// release, then starts the detached apply process which waits for the
    /// current process to exit. The caller must close the application when
    /// this method returns. The apply process performs the atomic switch,
    /// waits for the new build's health signal and rolls back durably on
    /// failure.
    /// </summary>
    public async Task InstallAsync(CancellationToken token)
    {
        var installed = _layout.ResolveInstalled();
        var release = _pendingRelease;
        if (release is null || !VersionComparer.IsUpgrade(release, installed))
        {
            release = await CheckForUpgradeAsync(installed, token)
                ?? throw new UpdateException("No applicable update is available.");
        }

        var payload = release.Artifacts.Payload
            ?? throw new FeedVerificationException("Selected release has no payload artifact.");

        _layout.EnsureUpdatesDirectories();

        // Download with signed size/hash enforcement, then re-extract and
        // revalidate the staged tree before anything is promoted.
        var stagedPayload = await _downloader.DownloadArtifactAsync(payload, _layout.DownloadDirectory, token);
        var switchId = Guid.NewGuid().ToString("N");
        File.Move(stagedPayload, Path.Combine(_layout.DownloadDirectory, switchId + ".zip"));

        var state = new UpdateState
        {
            Schema = UpdateStateStore.Schema,
            Phase = "SwitchPending",
            Release = release,
            VersionDirectoryName = InstallLayout.VersionDirectoryName(release),
            PreviousVersionDirectoryName = InstallLayout.VersionDirectoryName(installed.Manifest),
            ParentPid = Environment.ProcessId,
            SwitchId = switchId,
            InstallRoot = _layout.InstallRoot,
        };
        UpdateStateStore.Write(_layout.StateFilePath, state);

        SpawnApplyProcess(state);
    }

    /// <summary>
    /// Startup recovery hook. Call early, before other initialisation, so an
    /// interrupted switch (power loss, killed apply process) is finalised or
    /// rolled back deterministically on the next launch.
    /// </summary>
    public Task RunStartupRecoveryAsync(CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        _layout.CheckPortablePaths();
        var state = UpdateStateStore.Read(_layout.StateFilePath);
        if (state is null)
        {
            return Task.CompletedTask;
        }

        if (state.Schema != UpdateStateStore.Schema ||
            !InstallLayout.IsVersionDirectoryName(state.VersionDirectoryName ?? "") ||
            !InstallLayout.IsVersionDirectoryName(state.PreviousVersionDirectoryName ?? "") ||
            state.PreviousVersionDirectoryName == state.VersionDirectoryName)
            throw new UpdateException("Invalid update recovery state.");
        var active = InstallLayout.VersionDirectoryName(_layout.ResolveInstalled().Manifest);
        if (state.Phase == "Confirmed" && active != state.VersionDirectoryName ||
            state.Phase == "RolledBack" && active != state.PreviousVersionDirectoryName) return Task.CompletedTask;
        switch (state.Phase)
        {
            case "SwitchPending":
                RecoverInterruptedSwitch(state);
                break;
            case "Confirmed":
                PruneOldVersions(state.VersionDirectoryName, state.PreviousVersionDirectoryName);
                break;
            case "RolledBack":
                if (state.VersionDirectoryName is not null)
                {
                    DeleteVersionDirectory(state.VersionDirectoryName);
                }

                UpdateStateStore.Write(_layout.StateFilePath, state with
                {
                    Phase = "Idle",
                    FailureReason = state.FailureReason,
                    UpdatedAtUtc = DateTime.UtcNow,
                });
                break;
        }

        return Task.CompletedTask;
    }

    private void RecoverInterruptedSwitch(UpdateState state)
    {
        string? currentTarget = null;
        try
        {
            currentTarget = _layout.Portable
                ? InstallLayout.VersionDirectoryName(_layout.ResolveInstalled().Manifest)
                : Junction.ReadTarget(_layout.CurrentLinkPath);
        }
        catch (Exception)
        {
            // Unreadable link: leave state for the next attempt.
            return;
        }

        var currentName = currentTarget is null ? null : Path.GetFileName(Path.GetFullPath(currentTarget));
        if (currentName is not null && currentName == state.VersionDirectoryName)
        {
            // The switch completed before the interruption and this running
            // build is the new one - confirm and clean up.
            UpdateStateStore.Write(_layout.StateFilePath, state with
            {
                Phase = "Confirmed",
                UpdatedAtUtc = DateTime.UtcNow,
            });
            PruneOldVersions(state.VersionDirectoryName, state.PreviousVersionDirectoryName);
            return;
        }

        if (currentName is not null && currentName == state.PreviousVersionDirectoryName)
        {
            // The switch never happened; drop the staged build.
            if (state.VersionDirectoryName is not null)
            {
                DeleteVersionDirectory(state.VersionDirectoryName);
            }

            UpdateStateStore.Write(_layout.StateFilePath, state with
            {
                Phase = "Idle",
                Release = null,
                UpdatedAtUtc = DateTime.UtcNow,
            });
        }
    }

    private async Task<FeedRelease?> CheckForUpgradeAsync(InstalledInfo installed, CancellationToken token)
    {
        var envelopeJson = await _downloader.DownloadFeedAsync(token);
        var document = FeedVerifier.VerifyEnvelope(envelopeJson, _options);

        FeedRelease? best = null;
        foreach (var release in document.Releases)
        {
            if (!VersionComparer.IsUpgrade(release, installed))
            {
                continue;
            }

            if (best is null
                || release.Build > best.Build
                || (release.Build == best.Build
                    && VersionComparer.CompareVersions(release.Version, best.Version) > 0))
            {
                best = release;
            }
        }

        return best;
    }

    private void SpawnApplyProcess(UpdateState state)
    {
        var installed = _layout.ResolveInstalled();
        var applyPath = installed.EntryPointPath;
        var startInfo = new ProcessStartInfo
        {
            FileName = applyPath,
            Arguments = $"{ApplyArgument} \"{_layout.StateFilePath}\"",
            UseShellExecute = false,
            WorkingDirectory = _layout.InstallRoot,
            CreateNoWindow = true,
        };

        // The child inherits no standard handles; it logs to updates/apply.log.
        using var process = Process.Start(startInfo)
            ?? throw new UpdateException("Failed to start the update apply process.");
        process.Dispose();
    }

    internal static bool IsApplyArgument(string arg) =>
        string.Equals(arg, ApplyArgument, StringComparison.Ordinal);

    private void PruneOldVersions(string? currentName, string? previousName)
    {
        if (!Directory.Exists(_layout.VersionsDirectory))
        {
            return;
        }

        foreach (var directory in Directory.GetDirectories(_layout.VersionsDirectory))
        {
            var name = Path.GetFileName(directory);
            if (name == currentName || name == previousName)
            {
                continue;
            }

            // Never prune unidentified directories: only well-formed version
            // directories created by this updater are eligible.
            if (!InstallLayout.IsVersionDirectoryName(name) || !OwnedVersion(directory))
            {
                continue;
            }

            try
            {
                Directory.Delete(directory, recursive: true);
            }
            catch (IOException)
            {
                // A running process may still hold files; retry next launch.
            }
            catch (UnauthorizedAccessException)
            {
                // best effort cleanup
            }
        }
    }

    private static bool OwnedVersion(string directory)
    {
        try
        {
            if (File.GetAttributes(directory).HasFlag(FileAttributes.ReparsePoint)) return false;
            var manifest = InstallManifest.Read(Path.Combine(directory, UpdateConstants.InstallManifestFileName));
            return manifest.Identity == UpdateConstants.Identity && manifest.Channel == UpdateConstants.Channel &&
                manifest.Arch == UpdateConstants.Arch && manifest.EntryPoint == UpdateConstants.EntryPointFileName &&
                InstallLayout.VersionDirectoryName(manifest) == Path.GetFileName(directory);
        }
        catch { return false; }
    }

    private void DeleteVersionDirectory(string versionDirectoryName)
    {
        var path = _layout.VersionDirectoryPath(versionDirectoryName);
        try
        {
            if (Directory.Exists(path) && OwnedVersion(path))
            {
                Directory.Delete(path, recursive: true);
            }
        }
        catch (IOException)
        {
            // best effort cleanup
        }
        catch (UnauthorizedAccessException)
        {
            // best effort cleanup
        }
    }
}
