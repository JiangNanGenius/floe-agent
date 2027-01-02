using System.Diagnostics;

namespace Floe.Windows.Updates;

/// <summary>
/// Junction (directory reparse point) helpers. Junctions need no elevated
/// privileges or developer mode on Windows, unlike symbolic links. Removal never recurses into the linked target.
/// </summary>
internal static class Junction
{
    /// <summary>Creates a junction at linkPath pointing at targetPath.</summary>
    public static void Create(string linkPath, string targetPath)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(linkPath))!);
        // Pass literal Unicode paths through the child environment. cmd expands
        // percent expressions in command text even inside double quotes.
        var startInfo = new ProcessStartInfo
        {
            FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "cmd.exe"),
            Arguments = "/d /v:off /c mklink /J \"%FLOE_LINK%\" \"%FLOE_TARGET%\"",
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };
        startInfo.Environment["FLOE_LINK"] = linkPath;
        startInfo.Environment["FLOE_TARGET"] = targetPath;
        using var process = Process.Start(startInfo)
            ?? throw new InstallLayoutException("Failed to start mklink.");
        var stdout = process.StandardOutput.ReadToEnd();
        var stderr = process.StandardError.ReadToEnd();
        process.WaitForExit();
        if (process.ExitCode != 0)
            throw new InstallLayoutException($"mklink failed with exit code {process.ExitCode}: {stderr}{stdout}");
    }

    /// <summary>Removes only the junction itself.</summary>
    public static void Delete(string linkPath)
    {
        if (Directory.Exists(linkPath))
            Directory.Delete(linkPath, recursive: false);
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
}
