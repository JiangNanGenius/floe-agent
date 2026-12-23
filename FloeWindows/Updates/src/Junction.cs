using System.Diagnostics;

namespace Floe.Windows.Updates;

/// <summary>
/// Junction (directory reparse point) helpers. Junctions need no elevated
/// privileges or developer mode on Windows, unlike symbolic links. Creation
/// and removal go through cmd's rmdir/mklink so deletion can never recurse
/// into the linked target.
/// </summary>
internal static class Junction
{
    /// <summary>Creates a junction at linkPath pointing at targetPath.</summary>
    public static void Create(string linkPath, string targetPath)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(linkPath))!);
        RunCommand(
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "cmd.exe"),
            $"/d /c mklink /J \"{linkPath}\" \"{targetPath}\"");
    }

    /// <summary>Removes a junction. Never recurses into the target.</summary>
    public static void Delete(string linkPath)
    {
        if (!Directory.Exists(linkPath))
        {
            return;
        }

        RunCommand(
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "cmd.exe"),
            $"/d /c rmdir \"{linkPath}\"");
    }

    /// <summary>Returns the absolute junction target, or null when the path is not a junction.</summary>
    public static string? ReadTarget(string linkPath)
    {
        var info = new DirectoryInfo(linkPath);
        if (!info.Exists || !info.Attributes.HasFlag(FileAttributes.ReparsePoint))
        {
            return null;
        }

        var target = info.LinkTarget;
        if (target is null)
        {
            return null;
        }

        // mklink /J stores absolute targets, but normalise anyway.
        return Path.GetFullPath(Path.IsPathRooted(target) ? target : Path.Combine(Path.GetDirectoryName(Path.GetFullPath(linkPath))!, target));
    }

    private static void RunCommand(string fileName, string arguments)
    {
        var startInfo = new ProcessStartInfo
        {
            FileName = fileName,
            Arguments = arguments,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };

        using var process = Process.Start(startInfo)
            ?? throw new InstallLayoutException($"Failed to start '{fileName}'.");
        var stdout = process.StandardOutput.ReadToEnd();
        var stderr = process.StandardError.ReadToEnd();
        process.WaitForExit();
        if (process.ExitCode != 0)
        {
            throw new InstallLayoutException(
                $"'{fileName} {arguments}' failed with exit code {process.ExitCode}: {stderr}{stdout}");
        }
    }
}
