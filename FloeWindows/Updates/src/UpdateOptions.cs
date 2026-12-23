namespace Floe.Windows.Updates;

/// <summary>
/// Configuration for <see cref="Updater"/>. Instances are immutable.
/// <see cref="Default"/> is the production configuration: the fixed public
/// feed and the per-user install directory are compile-time constants here
/// and are never influenced by environment variables, command line arguments
/// or external files - tests override values explicitly through the
/// initialiser in their own harness code.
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

    /// <summary>Production defaults; pure constants, never environment-derived.</summary>
    public static UpdateOptions Default => new()
    {
        FeedUrl = UpdateConstants.DefaultFeedUrl,
        InstallRoot = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            UpdateConstants.AppName),
    };
}
