// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Host;
using System.Text;
using System.Text.Json;
using SkiaSharp;

namespace Floe.Windows;

// The picker owns a local MRU, never a device or WebUI grant. Offline folders
// remain visible. No stat, directory walk or per-conversation load on startup.
internal sealed partial class Store
{
    private bool workspaceRegistryReady;
    private void EnsureWorkspaceRegistry()
    {
        if (workspaceRegistryReady) return;
        Exec("CREATE TABLE IF NOT EXISTS local_workspace_roots(seq INTEGER PRIMARY KEY, location TEXT UNIQUE NOT NULL)");
        workspaceRegistryReady = true;
    }

    internal void RememberLocalRoot(string root)
    {
        if (!WorkspaceFolder.LocalName(root, out var path)) return;
        EnsureWorkspaceRegistry();
        var key = OperatingSystem.IsWindows() ? " COLLATE NOCASE" : "";
        using var current = Cmd("SELECT location FROM local_workspace_roots ORDER BY seq DESC LIMIT 1");
        if (WorkspaceFolder.Paths.Equals(current.ExecuteScalar() as string, path)) return;
        Exec("BEGIN IMMEDIATE");
        try
        {
            Exec("DELETE FROM local_workspace_roots WHERE location=@p0" + key, path);
            Exec("INSERT INTO local_workspace_roots(location) VALUES(@p0)", path);
            Exec("COMMIT");
        }
        catch { Exec("ROLLBACK"); throw; }
    }

    internal IReadOnlyList<string> LocalRoots()
    {
        EnsureWorkspaceRegistry();
        var seen = new HashSet<string>(WorkspaceFolder.Paths);
        var result = new List<string>();
        // Older builds only recorded an existing conversation's root.
        foreach (var sql in new[] {
            "SELECT location FROM local_workspace_roots ORDER BY seq DESC",
            "SELECT root FROM threads WHERE root<>'' GROUP BY root ORDER BY MAX(updated) DESC"
        })
        {
            using var cmd = Cmd(sql);
            using var rows = cmd.ExecuteReader();
            while (rows.Read())
                if (WorkspaceFolder.LocalName(rows.GetString(0), out var path) && seen.Add(path))
                    result.Add(path);
        }
        return result;
    }
}

internal sealed partial class Runtime
{
    // Reuse the host's Windows final-handle and hard-link check.
    internal static bool WorkspaceHandleMatches(FileStream stream, string path) => SameFile(stream, path);
}

internal sealed partial class WorkspaceFolder
{
    internal const int MaxBytes = 8 * 1024 * 1024;
    internal static readonly StringComparer Paths = OperatingSystem.IsWindows()
        ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;
    internal static bool LocalName(string root, out string path)
    {
        path = "";
        if (string.IsNullOrWhiteSpace(root) || !Path.IsPathFullyQualified(root) ||
            root.StartsWith(@"\\") || root.StartsWith("//") || root.Any(char.IsControl)) return false;
        try
        {
            path = Path.TrimEndingDirectorySeparator(Path.GetFullPath(root));
            return !Paths.Equals(path, Path.GetPathRoot(path));
        }
        catch (Exception e) when (e is ArgumentException or NotSupportedException or IOException) { return false; }
    }

    internal sealed record Item(string Relative, bool Directory, string? Kind = null, string? RecordedHash = null,
        long Sequence = 0, DateTimeOffset RecordedAt = default, long RecordedBytes = 0, bool Legacy = false, long? ListedAt = null)
    {
        public bool Matches(Document current) => RecordedBytes == current.Bytes.LongLength &&
            string.Equals(RecordedHash,current.Hash,StringComparison.OrdinalIgnoreCase);
        public override string ToString() => Directory ? Path.GetFileName(Relative) + "/" : Relative;
    }
    internal sealed record Document(string Path, byte[] Bytes, string? Text, string Hash, bool Image, bool External);
    private readonly WorkspaceGuard guard;
    private readonly long stamp;
    internal long Version => stamp;
    internal string Root => guard.Root;

    internal WorkspaceFolder(string root)
    {
        if (!LocalName(root, out var path)) throw new IOException();
        stamp = ProjectGrant.RootStamp(path);
        guard = new WorkspaceGuard(path);
    }

    internal string ListedFile(Item item)
    {
        if (item.Directory || item.RecordedHash != null) throw new IOException();
        var path = Resolve(item.Relative,false);
        if (File.GetLastWriteTimeUtc(path).Ticks != item.ListedAt) throw new IOException();
        return path;
    }

    private string Resolve(string relative, bool folder)
    {
        if (ProjectGrant.RootStamp(Root) != stamp) throw new IOException();
        if (relative == "." && folder) return Root;
        if (string.IsNullOrEmpty(relative) || Path.IsPathRooted(relative)) throw new IOException();
        string full = Root;
        foreach (string part in relative.Split('/', '\\'))
        {
            if (part.Length == 0 || part is "." or ".." || part.Any(char.IsControl) ||
                part.Contains(':') || part.EndsWith('.') || part.EndsWith(' ')) throw new IOException();
            full = Path.Combine(full, part);
            if ((File.GetAttributes(full) & (FileAttributes.ReparsePoint | FileAttributes.Device |
                 FileAttributes.System | FileAttributes.Offline)) != 0) throw new IOException();
        }
        if (!Paths.Equals(guard.Resolve(relative, false), full) || Directory.Exists(full) != folder)
            throw new IOException();
        return full;
    }

    internal (List<Item> Items, bool Limited) List(string relative, CancellationToken token)
    {
        var path = Resolve(relative, true);
        var items = new List<Item>();
        bool limited = false;
        foreach (var entry in new DirectoryInfo(path).EnumerateFileSystemInfos("*", new EnumerationOptions {
            RecurseSubdirectories = false, IgnoreInaccessible = false,
            AttributesToSkip = FileAttributes.ReparsePoint | FileAttributes.Hidden | FileAttributes.System |
                               FileAttributes.Device | FileAttributes.Offline }))
        {
            token.ThrowIfCancellationRequested();
            if (items.Count == 5000) { limited = true; break; }
            if (entry.Name.Contains('\\') || entry.Name.Any(char.IsControl)) continue;
            items.Add(new(Path.GetRelativePath(Root, entry.FullName), entry is DirectoryInfo,
                ListedAt: entry.LastWriteTimeUtc.Ticks));
        }
        Resolve(relative, true);
        return (items.OrderByDescending(x => x.Directory).ThenBy(x => x.Relative, Paths).ToList(), limited);
    }

    // Read only the current conversation's host journal. Opening a browser must
    // not construct an UndoLog (its constructor creates directories).
    internal List<Item> Changes(string store, string conversation, CancellationToken token)
    {
        if (!Store.CanonicalTaskId(conversation) || !Store.ExactCacheName(Path.Combine(store,"Tasks"),conversation))
            throw new UnauthorizedAccessException();
        Resolve(".",true);
        string scope = UndoLog.TaskScope(conversation,Root,stamp);
        long last = 0;
        var key = Utf8Text.Sha256Hex(Encoding.UTF8.GetBytes(Root.ToUpperInvariant()))[..16];
        var journal = Path.Combine("Tasks", conversation, "undo", key, "journal.jsonl");
        var history = new WorkspaceFolder(store);
        var entries = new List<Item>();
        byte[] data;
        try { data = history.Read(journal, MaxBytes, token); }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException) { return entries; }
        foreach (var line in new UTF8Encoding(false, true).GetString(data).Split('\n', StringSplitOptions.RemoveEmptyEntries))
        {
            token.ThrowIfCancellationRequested();
            if (string.IsNullOrWhiteSpace(line)) continue;
            var record = JsonSerializer.Deserialize<UndoLog.Record>(line);
            if (record == null || string.IsNullOrEmpty(record.Path) || record.Path.Length > 4096 ||
                record.Path.Any(char.IsControl) || record.Path.Contains('\\') ||
                record.Path.Split('/').Any(part => part is "" or "." or ".." || part.Contains(':') ||
                    part.EndsWith(' ') || part.EndsWith('.')) || record.Seq <= last ||
                record.AfterSha256?.Length != 64 || !record.AfterSha256.All(Uri.IsHexDigit) || record.AfterSize < 0 ||
                !DateTimeOffset.TryParseExact(record.Utc,"yyyy-MM-dd'T'HH:mm:ss'Z'",System.Globalization.CultureInfo.InvariantCulture,
                    System.Globalization.DateTimeStyles.AssumeUniversal,out var saved) ||
                record.Kind is not ("write" or "create" or "patch" or "download")) throw new InvalidDataException();
            last = record.Seq;
            if (record.TaskScope != null && record.TaskScope != scope) continue;
            // Older journal dates have second precision. Do not attach entries that
            // predate this folder, even if the name and task cache still match.
            if (record.TaskScope == null && saved.UtcTicks + TimeSpan.TicksPerSecond <= stamp) continue;
            entries.Add(new(record.Path,false,record.Kind,record.AfterSha256,record.Seq,saved,record.AfterSize,record.TaskScope==null));
        }
        entries.Reverse();
        return entries;
    }

    internal Document PreviewChange(string store,string owner,Item item,CancellationToken token)
    {
        // A stale row may have been undone or superseded while the list was open.
        if (!Changes(store,owner,token).Contains(item)) throw new InvalidDataException();
        Document document;
        try { document = Preview(item.Relative,token); }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException)
        { throw new FileNotFoundException(); }
        if (item.Legacy && !item.Matches(document)) throw new InvalidDataException();
        return document;
    }

    internal byte[] Read(string relative, long limit, CancellationToken token) =>
        Read(relative, limit, token, null);

    internal byte[] Read(string relative, long limit, CancellationToken token, FileStream? approved)
    {
        string full = Resolve(relative, false);
        var before = File.GetLastWriteTimeUtc(full);
        using var opened = approved == null ? new FileStream(full, FileMode.Open, FileAccess.Read, FileShare.Read) : null;
        var file = approved ?? opened!;
        if (approved != null && !Paths.Equals(approved.Name, full)) throw new IOException();
        if (!file.CanSeek || !Runtime.WorkspaceHandleMatches(file, full)) throw new IOException();
        long size = file.Length;
        if (size > Math.Min(MaxBytes, limit)) throw new InvalidDataException();
        token.ThrowIfCancellationRequested();
        var bytes = new byte[(int)size];
        file.ReadExactly(bytes);
        token.ThrowIfCancellationRequested();
        if (file.Length != size || before != File.GetLastWriteTimeUtc(full) ||
            !Paths.Equals(Resolve(relative, false), full) || !Runtime.WorkspaceHandleMatches(file, full)) throw new IOException();
        return bytes;
    }

    internal Document Preview(string relative, CancellationToken token, FileStream? approved = null)
    {
        string path = Resolve(relative, false);
        byte[] data = Read(relative, MaxBytes, token, approved);
        return DecodePreview(path,data,Utf8Text.Sha256Hex(data));
    }

    private static Document DecodePreview(string path,byte[] data,string digest)
    {
        string ext = Path.GetExtension(path).ToLowerInvariant();
        if (ext is ".png" or ".jpg" or ".jpeg" or ".webp")
        {
            using var stream = new MemoryStream(data, false);
            using var codec = SKCodec.Create(stream) ?? throw new InvalidDataException();
            var format = ext switch { ".png" => SKEncodedImageFormat.Png, ".webp" => SKEncodedImageFormat.Webp,
                                      _ => SKEncodedImageFormat.Jpeg };
            var info = codec.Info;
            if (codec.EncodedFormat != format || info.Width <= 0 || info.Height <= 0 ||
                (long)info.Width * info.Height > 12_000_000) throw new InvalidDataException();
            using var bitmap = new SKBitmap(info.Width, info.Height);
            if (codec.GetPixels(bitmap.Info, bitmap.GetPixels()) != SKCodecResult.Success) throw new InvalidDataException();
            return new(path, data, null, digest, true, true);
        }
        if (ext is ".pdf" or ".docx" or ".xlsx" or ".pptx")
        {
            if (ext == ".pdf")
            {
                if (!data.AsSpan().StartsWith("%PDF-"u8) ||
                    data.AsSpan(Math.Max(0, data.Length - 1024)).IndexOf("%%EOF"u8) < 0) throw new InvalidDataException();
            }
            else
            {
                using var zip = new System.IO.Compression.ZipArchive(new MemoryStream(data, false));
                var main = ext switch { ".docx" => "word/document.xml", ".xlsx" => "xl/workbook.xml", _ => "ppt/presentation.xml" };
                if (zip.GetEntry(main) == null || zip.GetEntry("[Content_Types].xml") == null) throw new InvalidDataException();
            }
            return new(path, data, null, digest, false, true);
        }
        var text = new UTF8Encoding(false, true).GetString(data);
        if (text.Contains('\0')) throw new InvalidDataException();
        // Never ShellExecute code, shortcuts, application bundles or unknown formats.
        return new(path, data, text, digest, false, ext is ".txt" or ".md" or ".json" or ".log" or ".csv");
    }
}
