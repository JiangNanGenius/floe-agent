// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host — workspace path guard.
//
// Every workspace tool resolves its target through this guard. It enforces:
//   * root-relative paths only (no absolute paths, no UNC, no \\?\ devices,
//     no drive-qualified paths, no '~');
//   * lexical '..' containment (walking, never string-prefix shortcuts);
//   * Windows-specific hazards: trailing dot/space segments, reserved device
//     names (CON, PRN, AUX, NUL, COM1-9, LPT1-9), alternate data streams
//     (any segment containing ':'), wildcards, over-long segments;
//   * reparse points: symbolic links and junctions are resolved component by
//     component and must land back inside the workspace root; a link that
//     cannot be resolved (access denied, broken, dangling) fails closed;
//     directory traversal (list/search) never descends into a reparse point.
//
// Checks are best-effort against a cooperating local process (a hostile same-
// user process can still race a handle); the guard re-verifies the chain
// immediately before every mutation and the writes are atomic temp-file
// commits, so a raced path fails the final check instead of escaping.

using System.Text;

namespace Floe.Windows.Host;

public sealed class WorkspaceGuard
{
    private static readonly HashSet<string> ReservedDeviceNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "CON", "PRN", "AUX", "NUL",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
    };

    public string Root { get; }

    public WorkspaceGuard(string root)
    {
        if (string.IsNullOrWhiteSpace(root))
        {
            throw HostToolException.Validation("workspace root must not be empty");
        }
        if (root.IndexOf('\0') >= 0)
        {
            throw HostToolException.Validation("workspace root contains NUL");
        }
        string full;
        try
        {
            full = Path.GetFullPath(root);
        }
        catch (Exception ex) when (ex is ArgumentException or NotSupportedException or PathTooLongException)
        {
            throw HostToolException.Validation($"workspace root is not a valid path: {ex.Message}");
        }
        if (!Directory.Exists(full))
        {
            throw HostToolException.NotFound($"workspace root does not exist or is not a directory: {full}");
        }
        Root = TrimTrailingSeparator(full);
    }

    /// <summary>
    /// Validates a workspace-relative path and returns the absolute path when
    /// it exists (or may exist for writes). Existing ancestors and an existing
    /// final component are checked for reparse-point escapes.
    /// </summary>
    public string Resolve(string relativePath, bool allowMissingLeaf)
    {
        var segments = SplitAndValidate(relativePath);
        var full = Root;
        foreach (var segment in segments)
        {
            full = Path.Combine(full, segment);
        }
        EnsureChainInsideRoot(full, allowMissingLeaf);
        return full;
    }

    /// <summary>
    /// Re-verifies immediately before a mutation commit that the resolved path
    /// is still fully inside the root (guards against races since Resolve).
    /// </summary>
    public void EnsureChainCheckForCommit(string fullPath)
    {
        if (!IsInsideRoot(fullPath))
        {
            throw new HostToolException(HostErrorCode.Conflict,
                $"path escapes the workspace root: {fullPath}");
        }
        EnsureChainInsideRoot(fullPath, allowMissingLeaf: true);
    }

    /// <summary>True when an absolute path is the root or lives under it.</summary>
    public bool IsInsideRoot(string fullPath)
    {
        string full;
        try
        {
            full = TrimTrailingSeparator(Path.GetFullPath(fullPath));
        }
        catch (Exception ex) when (ex is ArgumentException or NotSupportedException or PathTooLongException)
        {
            return false;
        }
        return full.Equals(Root, StringComparison.OrdinalIgnoreCase)
            || full.StartsWith(Root + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase);
    }

    /// <summary>Forward-slash relative display path for tool output.</summary>
    public string DisplayRelative(string fullPath)
    {
        var prefix = Root + Path.DirectorySeparatorChar;
        var trimmed = fullPath.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)
            ? fullPath.Substring(prefix.Length)
            : fullPath;
        return trimmed.Replace(Path.DirectorySeparatorChar, '/').Replace(Path.AltDirectorySeparatorChar, '/');
    }

    /// <summary>Split, normalize and validate a workspace-relative path.</summary>
    private static List<string> SplitAndValidate(string relativePath)
    {
        if (string.IsNullOrWhiteSpace(relativePath))
        {
            throw HostToolException.Validation("path must not be empty");
        }
        if (relativePath.IndexOf('\0') >= 0)
        {
            throw HostToolException.Validation("path contains NUL");
        }
        if (Path.IsPathRooted(relativePath)
            || relativePath.StartsWith("\\\\", StringComparison.Ordinal)
            || relativePath.StartsWith("~", StringComparison.Ordinal))
        {
            throw HostToolException.Validation(
                "path must be workspace-relative (no absolute, UNC, device or '~' paths)");
        }

        var segments = new List<string>();
        foreach (var raw in relativePath.Split(new[] { '/', '\\' }, StringSplitOptions.None))
        {
            if (raw.Length == 0 || raw == ".")
            {
                continue; // collapse duplicate separators and '.' segments
            }
            if (raw == "..")
            {
                if (segments.Count == 0)
                {
                    throw HostToolException.Validation("path escapes the workspace root ('..')");
                }
                segments.RemoveAt(segments.Count - 1);
                continue;
            }
            ValidateSegment(raw);
            segments.Add(raw);
        }
        if (segments.Count == 0)
        {
            throw HostToolException.Validation("path must name a file or directory inside the workspace");
        }
        return segments;
    }

    private static void ValidateSegment(string segment)
    {
        if (segment.Length > 255)
        {
            throw HostToolException.Validation($"path segment exceeds 255 characters: {segment.Substring(0, 32)}...");
        }
        if (segment.EndsWith(".", StringComparison.Ordinal) || segment.EndsWith(" ", StringComparison.Ordinal))
        {
            throw HostToolException.Validation(
                $"path segment must not end with '.' or ' ' (Windows normalization hazard): \"{segment}\"");
        }
        if (segment.IndexOf(':') >= 0)
        {
            throw HostToolException.Validation(
                $"alternate data streams are not allowed in workspace paths: \"{segment}\"");
        }
        if (segment.IndexOfAny(new[] { '*', '?' }) >= 0)
        {
            throw HostToolException.Validation($"wildcards are not allowed in workspace paths: \"{segment}\"");
        }
        var baseName = segment;
        var dot = segment.IndexOf('.');
        if (dot >= 0)
        {
            baseName = segment.Substring(0, dot);
        }
        if (ReservedDeviceNames.Contains(baseName))
        {
            throw HostToolException.Validation($"reserved Windows device name is not allowed: \"{segment}\"");
        }
    }

    /// <summary>
    /// Walks the path from the root. Every existing component that is a
    /// reparse point must resolve to a target inside the root; otherwise the
    /// call fails closed with a conflict error.
    /// </summary>
    private void EnsureChainInsideRoot(string fullPath, bool allowMissingLeaf)
    {
        const int maxLinkHops = 32;
        var hops = 0;
        var current = Root;
        var relativePrefixLength = Root.Length + 1;
        if (fullPath.Length <= relativePrefixLength)
        {
            return; // the root itself
        }
        var rest = fullPath.Substring(relativePrefixLength);
        var segments = rest.Split(Path.DirectorySeparatorChar);

        for (var i = 0; i < segments.Length; i++)
        {
            current = Path.Combine(current, segments[i]);
            FileAttributes attributes;
            try
            {
                if (!File.Exists(current) && !Directory.Exists(current))
                {
                    if (allowMissingLeaf && i == segments.Length - 1)
                    {
                        return; // new file: nothing deeper can exist
                    }
                    if (allowMissingLeaf)
                    {
                        continue; // missing intermediate: deeper checks happen at commit time
                    }
                    throw HostToolException.NotFound($"path does not exist: {current}");
                }
                attributes = File.GetAttributes(current);
            }
            catch (HostToolException)
            {
                throw;
            }
            catch (Exception ex) when (ex is UnauthorizedAccessException or IOException)
            {
                throw new HostToolException(HostErrorCode.Conflict,
                    $"cannot inspect path component (access denied or I/O error): {current}");
            }

            if ((attributes & FileAttributes.ReparsePoint) == 0)
            {
                continue;
            }

            var target = ResolveLinkTarget(current, attributes);
            if (target == null)
            {
                // Cloud placeholder (e.g. OneDrive) without a link target: the
                // object stays at its lexical location, so it cannot escape.
                continue;
            }
            if (++hops > maxLinkHops)
            {
                throw new HostToolException(HostErrorCode.Conflict,
                    "too many nested reparse points while resolving workspace path");
            }
            if (!IsInsideRoot(target))
            {
                throw new HostToolException(HostErrorCode.Conflict,
                    $"symbolic link or junction escapes the workspace: {current} -> {target}");
            }
            // Re-verify the remaining chain from the resolved target.
            var remaining = string.Join(Path.DirectorySeparatorChar.ToString(), segments, i + 1, segments.Length - i - 1);
            var resolvedRemainder = Path.Combine(target, remaining);
            EnsureChainInsideRoot(resolvedRemainder, allowMissingLeaf);
            return;
        }
    }

    /// <summary>
    /// Returns the absolute final target of a symbolic link or junction, or
    /// null when the reparse point is a cloud placeholder without a target.
    /// Throws fail-closed when the link cannot be resolved.
    /// </summary>
    private static string? ResolveLinkTarget(string path, FileAttributes attributes)
    {
        try
        {
            string? target = (attributes & FileAttributes.Directory) != 0
                ? new DirectoryInfo(path).LinkTarget
                : new FileInfo(path).LinkTarget;
            if (target == null)
            {
                return null;
            }
            var baseDirectory = Path.GetDirectoryName(path) ?? path;
            return TrimTrailingSeparator(Path.GetFullPath(Path.Combine(baseDirectory, target)));
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException)
        {
            throw new HostToolException(HostErrorCode.Conflict,
                $"cannot resolve symbolic link or junction (failing closed): {path}: {ex.Message}");
        }
    }

    private static string TrimTrailingSeparator(string path)
    {
        if (path.Length <= 3) // keep "C:\" intact
        {
            return path;
        }
        var trimmed = path.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        return trimmed.Length < 3 ? path : trimmed;
    }
}
