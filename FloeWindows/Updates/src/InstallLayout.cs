using System.Text.RegularExpressions;

namespace Floe.Windows.Updates;

/// <summary>
/// Per-user installation layout. All application code lives under
/// InstallRoot; the separate work directory is never touched by the
/// updater, the apply process or the uninstaller.
///
///   InstallRoot\versions\&lt;version&gt;+&lt;build&gt;\   one immutable app build
///   InstallRoot\current                     junction -&gt; active version dir
///   InstallRoot\updates\                    downloads, staged state, logs
/// </summary>
public sealed class InstallLayout
{
    public const string VersionsDirectoryName = "versions";
    public const string CurrentLinkName = "current";
    public const string UpdatesDirectoryName = "updates";
    public const string StateFileName = "state.json";
    public const string DownloadDirectoryName = "download";
    public const string StagingDirectoryName = "staging";

    public InstallLayout(string installRoot)
    {
        if (string.IsNullOrWhiteSpace(installRoot))
        {
            throw new ArgumentException("Install root must not be empty.", nameof(installRoot));
        }

        InstallRoot = Path.GetFullPath(installRoot);
    }

    // Shortcuts use current, while the update helper and post-update launch
    // use the physical version directory. Both belong to the same setup.
    internal static string? ApplicationRoot(string baseDirectory)
    {
        var app = new DirectoryInfo(Path.TrimEndingDirectorySeparator(Path.GetFullPath(baseDirectory)));
        var parent = app.Parent;
        var root = app.Name.Equals(CurrentLinkName, StringComparison.OrdinalIgnoreCase)
            ? parent
            : parent != null && parent.Name.Equals(VersionsDirectoryName, StringComparison.OrdinalIgnoreCase)
                && IsVersionDirectoryName(app.Name) ? parent.Parent : null;
        return root != null && File.Exists(Path.Combine(root.FullName, ".floe-setup.json"))
            ? root.FullName : null;
    }

    public string InstallRoot { get; }

    public string VersionsDirectory => Path.Combine(InstallRoot, VersionsDirectoryName);
    public string CurrentLinkPath => Path.Combine(InstallRoot, CurrentLinkName);
    public string UpdatesDirectory => Path.Combine(InstallRoot, UpdatesDirectoryName);
    public string StateFilePath => Path.Combine(UpdatesDirectory, StateFileName);
    public string DownloadDirectory => Path.Combine(UpdatesDirectory, DownloadDirectoryName);
    public string StagingDirectory => Path.Combine(UpdatesDirectory, StagingDirectoryName);

    // version+build directory names, e.g. "1.0.0-preview.1+1". Anything that
    // does not match exactly is never created, switched to or pruned.
    private static readonly Regex VersionDirectoryNamePattern = new(
        @"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"
        + @"(?:-(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*)?"
        + @"\+[1-9]\d*$",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    /// <summary>True when the value is a safe version directory name.</summary>
    public static bool IsVersionDirectoryName(string name)
    {
        return VersionDirectoryNamePattern.IsMatch(name);
    }

    /// <summary>Version directory name for a release, e.g. "1.0.0-preview.1+1".</summary>
    public static string VersionDirectoryName(InstallManifest manifest)
    {
        return $"{manifest.Version}+{manifest.Build}";
    }

    public static string VersionDirectoryName(FeedRelease release)
    {
        return $"{release.Version}+{release.Build}";
    }

    public string VersionDirectoryPath(string versionDirectoryName)
    {
        if (!IsVersionDirectoryName(versionDirectoryName))
            throw new InstallLayoutException("Invalid version directory name.");
        return Path.Combine(VersionsDirectory, versionDirectoryName);
    }

    /// <summary>
    /// Reads the active installation through the current junction. Throws
    /// InstallLayoutException when the installation is incomplete.
    /// </summary>
    public InstalledInfo ResolveInstalled()
    {
        if (!Directory.Exists(InstallRoot))
        {
            throw new InstallLayoutException($"Installation root '{InstallRoot}' does not exist.");
        }

        string? target = null;
        if (Directory.Exists(CurrentLinkPath))
        {
            target = Junction.ReadTarget(CurrentLinkPath);
        }

        if (target is null)
        {
            // Fall back to a single version directory (pre-junction layouts).
            if (Directory.Exists(VersionsDirectory))
            {
                var candidates = Directory.GetDirectories(VersionsDirectory);
                if (candidates.Length == 1)
                {
                    target = candidates[0];
                }
            }
        }

        if (target is null || !Directory.Exists(target))
        {
            throw new InstallLayoutException(
                "The 'current' link is missing and no unique version directory exists.");
        }

        var manifestPath = Path.Combine(target, UpdateConstants.InstallManifestFileName);
        if (!File.Exists(manifestPath))
        {
            throw new InstallLayoutException(
                $"Install manifest '{UpdateConstants.InstallManifestFileName}' is missing in '{target}'.");
        }

        var manifest = InstallManifest.Read(manifestPath);
        if (!string.Equals(manifest.Identity, UpdateConstants.Identity, StringComparison.Ordinal)
            || !string.Equals(manifest.Channel, UpdateConstants.Channel, StringComparison.Ordinal)
            || !string.Equals(manifest.Arch, UpdateConstants.Arch, StringComparison.Ordinal))
        {
            throw new InstallLayoutException(
                "Install manifest identity does not match this application build.");
        }

        if (manifest.EntryPoint != UpdateConstants.EntryPointFileName ||
            !string.Equals(VersionDirectoryPath(VersionDirectoryName(manifest)), Path.GetFullPath(target),
                StringComparison.OrdinalIgnoreCase) ||
            File.GetAttributes(target).HasFlag(FileAttributes.ReparsePoint))
            throw new InstallLayoutException("Unexpected installation target.");
        var entryPoint = Path.Combine(target, manifest.EntryPoint);
        if (!File.Exists(entryPoint))
        {
            throw new InstallLayoutException($"Entry point '{entryPoint}' is missing.");
        }

        return new InstalledInfo { Manifest = manifest, VersionDirectory = target };
    }

    public void EnsureUpdatesDirectories()
    {
        Directory.CreateDirectory(DownloadDirectory);
        Directory.CreateDirectory(StagingDirectory);
    }
}
