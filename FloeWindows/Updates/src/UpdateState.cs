using System.Text.Json;
using System.Text.Json.Serialization;

namespace Floe.Windows.Updates;

/// <summary>Durable update state persisted in updates/state.json.</summary>
public sealed record UpdateState
{
    [JsonPropertyName("schema")]
    public required int Schema { get; init; } = UpdateStateStore.Schema;

    /// <summary>Idle | Downloaded | SwitchPending | Confirmed | RolledBack.</summary>
    [JsonPropertyName("phase")]
    public required string Phase { get; init; }

    [JsonPropertyName("release")]
    public FeedRelease? Release { get; init; }

    [JsonPropertyName("versionDirectoryName")]
    public string? VersionDirectoryName { get; init; }

    [JsonPropertyName("previousVersionDirectoryName")]
    public string? PreviousVersionDirectoryName { get; init; }

    [JsonPropertyName("parentPid")]
    public int? ParentPid { get; init; }

    [JsonPropertyName("switchId")]
    public string? SwitchId { get; init; }

    [JsonPropertyName("installRoot")]
    public string? InstallRoot { get; init; }

    /// <summary>The feed URL that authorized this switch (testing override).</summary>
    [JsonPropertyName("feedUrl")]
    public string? FeedUrl { get; init; }

    /// <summary>Transport relaxation for the loopback test fixture only.</summary>
    [JsonPropertyName("allowInsecureTransport")]
    public bool AllowInsecureTransport { get; init; }

    [JsonPropertyName("healthTimeoutMs")]
    public int? HealthTimeoutMs { get; init; }

    [JsonPropertyName("failureReason")]
    public string? FailureReason { get; init; }

    [JsonPropertyName("updatedAtUtc")]
    public DateTime UpdatedAtUtc { get; init; } = DateTime.UtcNow;
}

/// <summary>Atomic JSON persistence for <see cref="UpdateState"/>.</summary>
public static class UpdateStateStore
{
    public const int Schema = 1;

    private static readonly JsonSerializerOptions SerializerOptions = new()
    {
        WriteIndented = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    };

    public static UpdateState? Read(string path)
    {
        if (!File.Exists(path))
        {
            return null;
        }

        try
        {
            return JsonSerializer.Deserialize<UpdateState>(File.ReadAllText(path), SerializerOptions);
        }
        catch (JsonException ex)
        {
            throw new UpdateException($"Update state file '{path}' is corrupt.", ex);
        }
    }

    public static void Write(string path, UpdateState state)
    {
        var directory = Path.GetDirectoryName(Path.GetFullPath(path))!;
        Directory.CreateDirectory(directory);
        var tempPath = path + ".tmp-" + Guid.NewGuid().ToString("N");
        File.WriteAllText(tempPath, JsonSerializer.Serialize(state, SerializerOptions));
        File.Move(tempPath, path, overwrite: true);
    }
}
