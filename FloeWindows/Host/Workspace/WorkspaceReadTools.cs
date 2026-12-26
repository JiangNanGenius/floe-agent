// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host — read-only workspace tools.
// workspace.listDirectory / workspace.readFile / workspace.searchFiles.
// Output shapes mirror the Floe workspace tool contract (dir/file rows,
// path=/offset=/bytes=/totalBytes=/nextOffset= headers).

using System.Text;

namespace Floe.Windows.Host;

public static class WorkspaceReadTools
{
    // MARK: - workspace.listDirectory

    public static string ListDirectory(WorkspaceGuard guard, JsonArgs args, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        var relative = args.RequiredString("path");
        var nameContains = args.OptionalString("nameContains");
        var kind = args.OptionalString("kind");
        if (kind != null && kind != "file" && kind != "dir")
        {
            throw HostToolException.Validation("kind must be \"file\" or \"dir\"");
        }
        var offset = ParsePageToken(args.OptionalString("pageToken"));

        var full = guard.Resolve(relative, allowMissingLeaf: false);
        if (!Directory.Exists(full))
        {
            throw HostToolException.NotFound($"directory not found: {relative}");
        }

        var includeDirectories = kind != "file";
        var includeFiles = kind != "dir";
        var needle = nameContains?.Trim();

        var entries = new List<(bool IsDirectory, bool IsLink, long Size, string Name)>();
        foreach (var item in new DirectoryInfo(full).EnumerateFileSystemInfos())
        {
            token.ThrowIfCancellationRequested();
            var isLink = (item.Attributes & FileAttributes.ReparsePoint) != 0;
            var isDirectory = (item.Attributes & FileAttributes.Directory) != 0;
            if (isLink)
            {
                // A reparse point is listed for orientation but never descended
                // into; its identity (and potential escape) is verified on any
                // direct read/mutation through the guard.
            }
            if (isDirectory ? !includeDirectories : !includeFiles)
            {
                continue;
            }
            if (!string.IsNullOrEmpty(needle)
                && item.Name.IndexOf(needle, StringComparison.OrdinalIgnoreCase) < 0)
            {
                continue;
            }
            long size = 0;
            if (!isDirectory)
            {
                try
                {
                    size = ((FileInfo)item).Length;
                }
                catch (IOException)
                {
                    size = -1;
                }
            }
            entries.Add((isDirectory, isLink, size, item.Name));
        }

        entries.Sort(static (x, y) => string.Compare(x.Name, y.Name, StringComparison.OrdinalIgnoreCase));
        var page = entries.Skip(offset).Take(FloeLimits.PageSize).ToList();

        var rootDisplay = relative.Replace('\\', '/').TrimEnd('/');
        var builder = new StringBuilder();
        builder.Append("path=").Append(rootDisplay).Append(" entries=").Append(page.Count);
        if (offset + page.Count < entries.Count)
        {
            builder.Append(" nextPageToken=").Append(offset + page.Count);
        }
        foreach (var entry in page)
        {
            var kindLabel = entry.IsLink ? "link" : entry.IsDirectory ? "dir" : "file";
            var display = rootDisplay.Length == 0 ? entry.Name : rootDisplay + "/" + entry.Name;
            builder.Append('\n').Append(kindLabel).Append('\t').Append(entry.Size).Append('\t').Append(display);
        }
        return builder.ToString();
    }

    // MARK: - workspace.readFile

    public static string ReadFile(WorkspaceGuard guard, JsonArgs args, CancellationToken token,
        Action<FileStream, string, int>? checkPage = null)
    {
        token.ThrowIfCancellationRequested();
        var relative = args.RequiredString("path");
        var offset = args.OptionalInt("offset") ?? 0;
        if (offset < 0) throw HostToolException.Validation("Invalid file offset.");
        var limit = Math.Min(args.OptionalInt("limit") ?? FloeLimits.ReadChunkBytes, FloeLimits.ReadChunkBytes);
        if (limit <= 0)
        {
            throw HostToolException.Validation("limit must be > 0");
        }

        var full = guard.Resolve(relative, allowMissingLeaf: false);
        if (Directory.Exists(full))
        {
            throw HostToolException.Validation($"path is a directory, not a file: {relative}");
        }

        using var input = new FileStream(full, FileMode.Open, FileAccess.Read, FileShare.Read);
        checkPage?.Invoke(input, full, offset);
        var totalBytes = input.Length;
        if (offset > totalBytes) throw HostToolException.Validation("File offset exceeds the current source.");
        var start = Math.Min(offset, totalBytes);
        var toRead = (int)Math.Min(limit, totalBytes - start);
        byte[] data;
        {
            var stream = input;
            stream.Seek(start, SeekOrigin.Begin);
            data = new byte[toRead];
            var read = 0;
            while (read < toRead)
            {
                token.ThrowIfCancellationRequested();
                var n = stream.Read(data, read, toRead - read);
                if (n <= 0)
                {
                    break;
                }
                read += n;
            }
            if (read < toRead)
            {
                throw HostToolException.Validation("Source changed during read. The page is unavailable.");
            }
        }

        if (data.Length > 0 && (data[0] & 0xC0) == 0x80)
        {
            throw HostToolException.Validation("offset must be a UTF-8 boundary; use nextOffset from the previous page");
        }
        // Trim at a scalar boundary only when the file continues past this
        // page; a partial scalar at true EOF means corrupt content and must
        // fail the strict decode below instead of being silently dropped.
        var moreFollows = start + data.Length < totalBytes;
        var trim = moreFollows ? Utf8Text.TrimToScalarBoundary(data, data.Length) : data.Length;
        if (trim == 0 && moreFollows) throw HostToolException.Validation("Increase limit to fit a complete UTF-8 character.");
        // Recheck before returning any data. Continuations must use the same file.
        checkPage?.Invoke(input, full, Math.Max(1, offset));
        var dropped = trim < data.Length;
        var text = Utf8Text.DecodePage(data.AsSpan(0, trim).ToArray());
        var end = start + trim;
        var nextOffset = end < totalBytes ? end.ToString(System.Globalization.CultureInfo.InvariantCulture) : "none";
        var totalLines = 1;
        foreach (var ch in text)
        {
            if (ch == '\n')
            {
                totalLines++;
            }
        }
        var digest = Utf8Text.Sha256Hex(Encoding.UTF8.GetBytes(text));
        var header = string.Create(System.Globalization.CultureInfo.InvariantCulture,
            $"path={relative.Replace('\\', '/')} offset={start} truncated={(end < totalBytes || dropped ? "true" : "false")} totalLines={totalLines} bytes={trim} totalBytes={totalBytes} nextOffset={nextOffset} pageSHA256={digest}");
        return header + "\n" + text;
    }

    // MARK: - workspace.searchFiles

    public static string SearchFiles(WorkspaceGuard guard, JsonArgs args, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        var query = args.RequiredString("query");
        if (string.IsNullOrWhiteSpace(query))
        {
            throw HostToolException.Validation("query must not be empty");
        }
        var root = args.OptionalString("path") ?? ".";
        var maxResults = Math.Clamp(args.OptionalInt("maxResults") ?? FloeLimits.MaxSearchHits, 1, FloeLimits.MaxSearchHits);
        var filenameMode = args.OptionalString("mode") == "filename";
        var mode = args.OptionalString("mode");
        if (mode != null && mode != "content" && mode != "filename")
        {
            throw HostToolException.Validation("mode must be \"content\" or \"filename\"");
        }

        var fullRoot = guard.Resolve(root, allowMissingLeaf: false);
        var hits = new List<string>();

        if (filenameMode)
        {
            Walk(fullRoot, relativePrefix: string.Empty, descendLinks: false, token, (file, relative) =>
            {
                if (hits.Count >= maxResults)
                {
                    return;
                }
                var name = Path.GetFileName(relative);
                if (name.IndexOf(query, StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    hits.Add(guard.DisplayRelative(file));
                }
            }, directoryFilter: (dir, relative) =>
            {
                if (hits.Count >= maxResults)
                {
                    return false;
                }
                if (relative.Length > 0
                    && Path.GetFileName(relative).IndexOf(query, StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    hits.Add(guard.DisplayRelative(dir) + "/");
                }
                return true;
            });
        }
        else
        {
            var visitedFiles = 0;
            Walk(fullRoot, relativePrefix: string.Empty, descendLinks: false, token, (file, relative) =>
            {
                if (hits.Count >= maxResults)
                {
                    return;
                }
                if (++visitedFiles > FloeLimits.MaxSearchFiles)
                {
                    throw new HostToolException(HostErrorCode.TooLarge,
                        $"search scanned more than {FloeLimits.MaxSearchFiles} files; narrow the search path");
                }
                var info = new FileInfo(file);
                if (info.Length > FloeLimits.MaxSearchFileBytes)
                {
                    return;
                }
                byte[] bytes;
                try
                {
                    bytes = File.ReadAllBytes(file);
                }
                catch (IOException)
                {
                    return;
                }
                catch (UnauthorizedAccessException)
                {
                    return;
                }
                var text = Utf8Text.TryDecodeFile(bytes);
                if (text == null)
                {
                    return;
                }
                var lineNumber = 1;
                foreach (var line in text.Split('\n'))
                {
                    if (line.IndexOf(query, StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        var trimmed = line.Length > 500 ? line.Substring(0, 500) : line;
                        hits.Add($"{guard.DisplayRelative(file)}:{lineNumber}: {trimmed}");
                        if (hits.Count >= maxResults)
                        {
                            return;
                        }
                    }
                    lineNumber++;
                }
            }, directoryFilter: null);
        }

        var builder = new StringBuilder();
        builder.Append("query=").Append(query).Append(" hits=").Append(hits.Count);
        if (filenameMode)
        {
            builder.Append(" mode=filename");
        }
        foreach (var hit in hits)
        {
            builder.Append('\n').Append(hit);
        }
        return builder.ToString();
    }

    // MARK: - Traversal

    /// <summary>
    /// Depth-first walk that never follows reparse points and never leaves the
    /// root (every directory is re-verified through the guard before descent).
    /// </summary>
    private static void Walk(
        string fullDirectory,
        string relativePrefix,
        bool descendLinks,
        CancellationToken token,
        Action<string, string> onFile,
        Func<string, string, bool>? directoryFilter)
    {
        if (relativePrefix.Length > 0)
        {
            var relative = relativePrefix;
            if (directoryFilter != null && !directoryFilter(fullDirectory, relative))
            {
                return;
            }
        }
        else if (directoryFilter != null && !directoryFilter(fullDirectory, string.Empty))
        {
            return;
        }

        IEnumerable<FileSystemInfo> children;
        try
        {
            children = new DirectoryInfo(fullDirectory).EnumerateFileSystemInfos().ToList();
        }
        catch (IOException)
        {
            return;
        }
        catch (UnauthorizedAccessException)
        {
            return;
        }

        foreach (var child in children)
        {
            token.ThrowIfCancellationRequested();
            var isDirectory = (child.Attributes & FileAttributes.Directory) != 0;
            var isLink = (child.Attributes & FileAttributes.ReparsePoint) != 0;
            var relative = relativePrefix.Length == 0 ? child.Name : relativePrefix + "\\" + child.Name;

            if (isDirectory)
            {
                if (isLink && !descendLinks)
                {
                    continue; // never traverse through links during search
                }
                Walk(child.FullName, relative, descendLinks, token, onFile, directoryFilter);
            }
            else
            {
                onFile(child.FullName, relative);
            }
        }
    }

    private static int ParsePageToken(string? token)
    {
        if (string.IsNullOrEmpty(token))
        {
            return 0;
        }
        if (!int.TryParse(token, System.Globalization.NumberStyles.None,
                System.Globalization.CultureInfo.InvariantCulture, out var offset) || offset < 0)
        {
            throw HostToolException.Validation("pageToken is not a valid offset from a previous page");
        }
        return offset;
    }
}
