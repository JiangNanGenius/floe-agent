using System.Text.Json.Serialization;

namespace Floe.Windows.Updates;

/// <summary>One downloadable artifact of a release.</summary>
public sealed record FeedArtifact
{
    [JsonPropertyName("name")]
    public required string Name { get; init; }

    [JsonPropertyName("url")]
    public required string Url { get; init; }

    [JsonPropertyName("size")]
    public required long Size { get; init; }

    [JsonPropertyName("sha256")]
    public required string Sha256 { get; init; }
}

/// <summary>A single release entry inside the signed feed document.</summary>
public sealed record FeedRelease
{
    [JsonPropertyName("version")]
    public required string Version { get; init; }

    [JsonPropertyName("build")]
    public required int Build { get; init; }

    [JsonPropertyName("notes")]
    public string Notes { get; init; } = string.Empty;

    [JsonPropertyName("artifacts")]
    public required FeedArtifactSet Artifacts { get; init; }
}

/// <summary>Named artifact roles. "payload" is what the updater installs.</summary>
public sealed record FeedArtifactSet
{
    [JsonPropertyName("installer")]
    public FeedArtifact? Installer { get; init; }

    [JsonPropertyName("payload")]
    public FeedArtifact? Payload { get; init; }
}

/// <summary>The signed feed payload (the bytes inside the base64 "signed" field).</summary>
public sealed record FeedDocument
{
    [JsonPropertyName("schema")]
    public required int Schema { get; init; }

    [JsonPropertyName("identity")]
    public required string Identity { get; init; }

    [JsonPropertyName("channel")]
    public required string Channel { get; init; }

    [JsonPropertyName("arch")]
    public required string Arch { get; init; }

    [JsonPropertyName("releasedAt")]
    public string ReleasedAt { get; init; } = string.Empty;

    [JsonPropertyName("releases")]
    public required IReadOnlyList<FeedRelease> Releases { get; init; }
}

/// <summary>Signature block of the single signed envelope.</summary>
public sealed record FeedSignature
{
    [JsonPropertyName("alg")]
    public required string Alg { get; init; }

    [JsonPropertyName("keyId")]
    public required string KeyId { get; init; }

    [JsonPropertyName("publicKey")]
    public required string PublicKey { get; init; }

    [JsonPropertyName("sig")]
    public required string Signature { get; init; }
}

/// <summary>Top-level envelope served at the fixed feed URL.</summary>
public sealed record SignedFeedEnvelope
{
    [JsonPropertyName("signed")]
    public required string Signed { get; init; }

    [JsonPropertyName("signature")]
    public required FeedSignature Signature { get; init; }
}
