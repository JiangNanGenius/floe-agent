using System.Text.Json;
using System.Text.Json.Serialization;

namespace Floe.Windows.Updates;

/// <summary>Contents of .floe-install.json inside every version directory.</summary>
public sealed record InstallManifest
{
    [JsonPropertyName("identity")]
    public required string Identity { get; init; }

    [JsonPropertyName("channel")]
    public required string Channel { get; init; }

    [JsonPropertyName("arch")]
    public required string Arch { get; init; }

    [JsonPropertyName("version")]
    public required string Version { get; init; }

    [JsonPropertyName("build")]
    public required int Build { get; init; }

    [JsonPropertyName("entryPoint")]
    public required string EntryPoint { get; init; }

    private static readonly JsonSerializerOptions SerializerOptions = new()
    {
        WriteIndented = true,
    };

    public static InstallManifest Read(string path)
    {
        var json = File.ReadAllText(path);
        var manifest = JsonSerializer.Deserialize<InstallManifest>(json, SerializerOptions);
        if (manifest is null)
        {
            throw new InstallLayoutException($"Install manifest at '{path}' is empty.");
        }

        return manifest;
    }

    public void Write(string path)
    {
        var json = JsonSerializer.Serialize(this, SerializerOptions);
        File.WriteAllText(path, json);
    }
}

/// <summary>The currently installed build as read from disk.</summary>
public sealed record InstalledInfo
{
    public required InstallManifest Manifest { get; init; }

    /// <summary>Absolute path of the active version directory (junction target).</summary>
    public required string VersionDirectory { get; init; }

    public string Version => Manifest.Version;
    public int Build => Manifest.Build;

    /// <summary>Absolute path of the running/updating entry point in the active version.</summary>
    public string EntryPointPath => Path.Combine(VersionDirectory, Manifest.EntryPoint);
}
