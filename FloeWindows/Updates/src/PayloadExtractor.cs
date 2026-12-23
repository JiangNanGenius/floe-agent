using System.IO.Compression;

namespace Floe.Windows.Updates;

/// <summary>
/// Extracts a verified payload zip into a staging directory, then revalidates
/// the staged tree (entry point present, install manifest matching the signed
/// release) before it is promoted to versions/.
/// </summary>
public static class PayloadExtractor
{
    /// <summary>
    /// Extracts payloadPath into stagingDirectory. Refuses zip-slip entries,
    /// absolute paths and duplicate entries.
    /// </summary>
    public static void Extract(string payloadPath, string stagingDirectory)
    {
        if (Directory.Exists(stagingDirectory))
        {
            Directory.Delete(stagingDirectory, recursive: true);
        }

        Directory.CreateDirectory(stagingDirectory);

        using var archive = ZipFile.OpenRead(payloadPath);
        var seenEntries = new HashSet<string>(StringComparer.Ordinal);
        foreach (var entry in archive.Entries)
        {
            var relativeName = entry.FullName.Replace('\\', '/');
            if (relativeName.Length == 0)
            {
                continue;
            }

            if (relativeName.StartsWith("/", StringComparison.Ordinal)
                || relativeName.StartsWith("~", StringComparison.Ordinal)
                || relativeName.Split('/').Any(segment => segment == ".."))
            {
                throw new PayloadIntegrityException(
                    $"Payload entry '{entry.FullName}' is not a safe relative path.");
            }

            var destinationPath = Path.GetFullPath(Path.Combine(stagingDirectory, relativeName));
            var stagingRoot = Path.GetFullPath(stagingDirectory)
                .TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)
                + Path.DirectorySeparatorChar;
            if (!destinationPath.StartsWith(stagingRoot, StringComparison.Ordinal))
            {
                throw new PayloadIntegrityException(
                    $"Payload entry '{entry.FullName}' escapes the staging directory.");
            }

            if (!seenEntries.Add(relativeName))
            {
                throw new PayloadIntegrityException(
                    $"Payload contains duplicate entry '{entry.FullName}'.");
            }

            if (relativeName.EndsWith("/", StringComparison.Ordinal))
            {
                Directory.CreateDirectory(destinationPath);
                continue;
            }

            Directory.CreateDirectory(Path.GetDirectoryName(destinationPath)!);
            entry.ExtractToFile(destinationPath, overwrite: false);
        }
    }

    /// <summary>
    /// Revalidates a staged application directory before the atomic switch:
    /// install manifest present and equal to the signed release identity,
    /// entry point file present.
    /// </summary>
    public static void RevalidateStagedDirectory(string stagedDirectory, FeedRelease release)
    {
        var manifestPath = Path.Combine(stagedDirectory, UpdateConstants.InstallManifestFileName);
        if (!File.Exists(manifestPath))
        {
            throw new PayloadIntegrityException(
                $"Staged payload has no '{UpdateConstants.InstallManifestFileName}'.");
        }

        InstallManifest manifest;
        try
        {
            manifest = InstallManifest.Read(manifestPath);
        }
        catch (Exception ex) when (ex is IOException or System.Text.Json.JsonException or InstallLayoutException)
        {
            throw new PayloadIntegrityException("Staged install manifest is unreadable.", ex);
        }

        if (!string.Equals(manifest.Identity, UpdateConstants.Identity, StringComparison.Ordinal)
            || !string.Equals(manifest.Channel, UpdateConstants.Channel, StringComparison.Ordinal)
            || !string.Equals(manifest.Arch, UpdateConstants.Arch, StringComparison.Ordinal)
            || !string.Equals(manifest.Version, release.Version, StringComparison.Ordinal)
            || manifest.Build != release.Build
            || !string.Equals(manifest.EntryPoint, UpdateConstants.EntryPointFileName, StringComparison.Ordinal))
        {
            throw new PayloadIntegrityException(
                "Staged install manifest does not match the signed release.");
        }

        var entryPoint = Path.Combine(stagedDirectory, manifest.EntryPoint);
        if (!File.Exists(entryPoint))
        {
            throw new PayloadIntegrityException(
                $"Staged entry point '{manifest.EntryPoint}' is missing.");
        }
    }
}
