namespace Floe.Windows.Updates;

/// <summary>
/// Configuration for <see cref="Updater"/>. Instances are immutable.
/// The signed feed is fixed. Resolve the installation from the running
/// application, independently of the working directory, registry and arguments.
/// </summary>
public sealed record UpdateOptions
{
    /// <summary>Fixed signed feed URL.</summary>
    public required string FeedUrl { get; init; }

    /// <summary>Per-user installation root that contains versions/, current and updates/.</summary>
    public required string InstallRoot { get; init; }

    /// <summary>Expected channel inside the signed feed.</summary>
    public string Channel { get; init; } = UpdateConstants.Channel;

    /// <summary>Expected architecture inside the signed feed.</summary>
    public string Arch { get; init; } = UpdateConstants.Arch;

    /// <summary>Expected identity inside the signed feed.</summary>
    public string Identity { get; init; } = UpdateConstants.Identity;

    /// <summary>Seconds the apply process waits for the new build's health signal.</summary>
    public TimeSpan HealthTimeout { get; init; } = TimeSpan.FromSeconds(60);

    /// <summary>Overall HTTP timeout for feed and payload requests.</summary>
    public TimeSpan HttpTimeout { get; init; } = TimeSpan.FromMinutes(2);

    /// <summary>Maximum HTTP redirects followed for any download.</summary>
    public int MaxRedirects { get; init; } = 5;

    /// <summary>
    /// Testing hook only: allow plain http and non-allowlisted hosts so a
    /// loopback fixture can serve feeds and payloads. Must stay false in the
    /// shipping application; production defaults ignore all external input.
    /// </summary>
    public bool AllowInsecureTransportForTesting { get; init; }

    /// <summary>Optional real download progress (bytes received).</summary>
    public IProgress<long>? DownloadProgress { get; init; }

    public bool Portable { get; init; }

    public static UpdateOptions Default => ForDirectory(AppContext.BaseDirectory);

    public static UpdateOptions ForDirectory(string directory)
    {
        var installed = InstallLayout.ApplicationRoot(directory);
        if (installed != null) return new() { FeedUrl = UpdateConstants.DefaultFeedUrl, InstallRoot = installed };
        // AppContext.BaseDirectory has a trailing separator. Resolve the
        // directory once in the same form used by the launcher and layout.
        var app = new DirectoryInfo(Path.TrimEndingDirectorySeparator(Path.GetFullPath(directory)));
        // The root EXE stays the stable launcher. A running update lives two
        // levels below the private container. Never search the installed copy.
        var container = app.Parent?.Parent;
        if (container?.Name == InstallLayout.PortableFolder &&
            app.Parent?.Name == InstallLayout.VersionsDirectoryName &&
            InstallLayout.IsVersionDirectoryName(app.Name) && container.Parent != null)
            app = container.Parent;
        return new() { FeedUrl = UpdateConstants.DefaultFeedUrl, InstallRoot = app.FullName, Portable = true };
    }
}
