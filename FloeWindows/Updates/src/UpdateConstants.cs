namespace Floe.Windows.Updates;

/// <summary>
/// Product identity and channel constants for the Floe Agent Windows preview
/// update system. These values are part of the signed trust domain: a feed
/// that does not repeat them exactly is rejected.
/// </summary>
public static class UpdateConstants
{
    /// <summary>Stable application identity carried in every feed and install manifest.</summary>
    public const string Identity = "Floe.Agent";

    /// <summary>Release channel served by the fixed preview feed.</summary>
    public const string Channel = "preview";

    /// <summary>Supported processor architecture.</summary>
    public const string Arch = "x64";

    /// <summary>Fixed public update feed (single signed envelope).</summary>
    public const string DefaultFeedUrl =
        "https://raw.githubusercontent.com/JiangNanGenius/floe-agent/main/FloeWindows/feed/preview.json";

    /// <summary>GitHub release asset base for floe-windows tags.</summary>
    public const string ReleaseAssetBase =
        "https://github.com/JiangNanGenius/floe-agent/releases/download";

    /// <summary>Human friendly application name used for directories and shortcuts.</summary>
    public const string AppName = "Floe Agent";

    /// <summary>Entry point executable inside every published application directory.</summary>
    public const string EntryPointFileName = "FloeAgent.exe";

    /// <summary>Install manifest file name written into every version directory.</summary>
    public const string InstallManifestFileName = ".floe-install.json";

    /// <summary>Feed schema version this library implements.</summary>
    public const int FeedSchema = 1;
}
