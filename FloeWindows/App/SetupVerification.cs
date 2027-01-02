// SPDX-License-Identifier: MPL-2.0
using System.Security.Cryptography;
using System.Text.Json;
using Floe.Windows.Updates;

namespace Floe.Windows;

// Read-only startup probe. Run from the new current junction, before setup
// changes any shortcuts or retires the previous installation.
internal static class SetupVerification
{
    internal static int Check(string destination, string index, string previous)
    {
        try
        {
            var layout = new InstallLayout(destination);
            var active = layout.ResolveInstalled();
            if (!Directory.Exists(layout.CurrentLinkPath) ||
                !File.GetAttributes(layout.CurrentLinkPath).HasFlag(FileAttributes.ReparsePoint) ||
                !new[] { layout.CurrentLinkPath, active.VersionDirectory }.Contains(
                    Path.TrimEndingDirectorySeparator(AppContext.BaseDirectory), StringComparer.OrdinalIgnoreCase) ||
                !File.Exists(Path.Combine(destination, ".floe-setup.json.new"))) return 1;
            using var files = JsonDocument.Parse(File.ReadAllBytes(index));
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var file in files.RootElement.EnumerateArray())
            {
                var relative = file.GetProperty("path").GetString()!;
                var path = Path.GetFullPath(relative, active.VersionDirectory);
                if (Path.IsPathRooted(relative) || !seen.Add(relative) ||
                    !Inside(path, active.VersionDirectory)) return 1;
                using var stream = File.OpenRead(path);
                if (!Convert.ToHexString(SHA256.HashData(stream)).Equals(
                    file.GetProperty("sha256").GetString(), StringComparison.OrdinalIgnoreCase)) return 1;
            }
            if (!seen.Contains("FloeAgent.exe") || !seen.Contains("FloeAgent.dll")) return 1;
            if (previous.Length != 0 && !string.Equals(previous, destination, StringComparison.OrdinalIgnoreCase))
                CheckPrevious(layout.InstallRoot, new InstallLayout(previous));
            return 0;
        }
        catch (Exception ex) when (ex is not OutOfMemoryException) { return 1; }
    }

    private static bool Inside(string path, string parent) =>
        path.StartsWith(Path.TrimEndingDirectorySeparator(parent) + Path.DirectorySeparatorChar,
            StringComparison.OrdinalIgnoreCase);

    private static void CheckPrevious(string destination, InstallLayout old)
    {
        var root = old.InstallRoot;
        if (Inside(destination, root) || Inside(root, destination) || Inside(Program.DataPath, root) ||
            Inside(root, Program.DataPath) || string.Equals(root, Program.DataPath, StringComparison.OrdinalIgnoreCase) ||
            !File.Exists(Path.Combine(root, ".floe-setup.json")) || !File.Exists(Path.Combine(root, "uninstall.exe")) ||
            !File.GetAttributes(old.CurrentLinkPath).HasFlag(FileAttributes.ReparsePoint))
            throw new InvalidDataException();
        for (var directory = new DirectoryInfo(root); directory != null; directory = directory.Parent)
            if (directory.Attributes.HasFlag(FileAttributes.ReparsePoint)) throw new InvalidDataException();
        old.ResolveInstalled();
        foreach (var folder in new[] { old.VersionsDirectory, old.UpdatesDirectory })
        {
            if (!Directory.Exists(folder)) continue;
            if (File.GetAttributes(folder).HasFlag(FileAttributes.ReparsePoint)) throw new InvalidDataException();
            foreach (var entry in Directory.EnumerateFileSystemEntries(folder, "*", SearchOption.AllDirectories))
                if (File.GetAttributes(entry).HasFlag(FileAttributes.ReparsePoint)) throw new InvalidDataException();
        }
        foreach (var folder in Directory.EnumerateDirectories(old.VersionsDirectory))
        {
            var manifest = InstallManifest.Read(Path.Combine(folder, UpdateConstants.InstallManifestFileName));
            if (manifest.Identity != UpdateConstants.Identity || manifest.Channel != UpdateConstants.Channel ||
                manifest.Arch != UpdateConstants.Arch || manifest.EntryPoint != UpdateConstants.EntryPointFileName ||
                InstallLayout.VersionDirectoryName(manifest) != Path.GetFileName(folder))
                throw new InvalidDataException();
        }
    }
}
