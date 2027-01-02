// SPDX-License-Identifier: MPL-2.0
namespace Floe.Windows.Updates;

public sealed partial class InstallLayout
{
    // The original flat ZIP is immutable. Only the side directory belongs to
    // the updater. Its pointer contains a version name, never an absolute path.
    internal const string PortableFolder = ".floe-portable";
    public bool Portable { get; }
    private string Container => Portable ? Path.Combine(InstallRoot, PortableFolder) : InstallRoot;
    private string PortablePointer => Path.Combine(Container, "active.txt");

    internal void CheckPortablePaths()
    {
        if (!Portable) return;
        foreach (var path in new[] { InstallRoot, Container, VersionsDirectory, UpdatesDirectory,
                                     DownloadDirectory, StagingDirectory, PortablePointer, StateFilePath })
        {
            try
            {
                if (File.GetAttributes(path).HasFlag(FileAttributes.ReparsePoint))
                    throw new InstallLayoutException("Portable update directories must not use links.");
            }
            catch (FileNotFoundException) { }
            catch (DirectoryNotFoundException) { }
        }
    }

    internal void SelectPortableVersion(string name)
    {
        CheckPortablePaths();
        var original = ReadTarget(InstallRoot, original: true);
        if (name == VersionDirectoryName(original.Manifest))
        {
            File.Delete(PortablePointer);
            return;
        }
        var next = ReadTarget(VersionDirectoryPath(name));
        if (next.Build <= original.Build || VersionComparer.CompareVersions(next.Version, original.Version) < 0)
            throw new InstallLayoutException("Invalid portable update.");
        var temp = PortablePointer + "." + Guid.NewGuid().ToString("N");
        try
        {
            using (var stream = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                stream.Write(System.Text.Encoding.UTF8.GetBytes(name));
                stream.Flush(true);
            }
            File.Move(temp, PortablePointer, overwrite: true);
        }
        finally { File.Delete(temp); }
    }

    // Call only at the ordinary desktop entry point. A moved ZIP, including
    // its side directory, still works. The root application is never pruned.
    public static string? PortableLaunchTarget(string directory)
    {
        var options = UpdateOptions.ForDirectory(directory);
        if (!options.Portable ||
            !string.Equals(Path.TrimEndingDirectorySeparator(Path.GetFullPath(directory)), options.InstallRoot,
                StringComparison.OrdinalIgnoreCase)) return null;
        var layout = new InstallLayout(options.InstallRoot, true);
        if (!File.Exists(layout.PortablePointer)) return null;
        return layout.ResolveInstalled().EntryPointPath;
    }
}
