// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host — durable undo journal.
//
// Workspace writes append the previous bytes and the new digest after commit.
// workspace.undo replays records newest-first: a created file is deleted, a
// modified file is restored byte-for-byte. When the target changed after the
// recorded write (sha256 mismatch), the record is refused fail-closed so undo
// can never destroy newer user data.
//
// Layout under stateDirectory:
//   undo/<rootKey>/journal.jsonl   one JSON record per line, in commit order
//   undo/<rootKey>/blobs/<seq>.bin previous file content (absent for creates)

using System.Text;
using System.Text.Json;

namespace Floe.Windows.Host;

public sealed class UndoLog
{
    public sealed class Record
    {
        public long Seq { get; set; }
        // Optional for backward compatibility. Never use these fields to authorize a write.
        [System.Text.Json.Serialization.JsonIgnore(Condition=System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull)]
        public string? TaskScope { get; set; }
        public string Utc { get; set; } = string.Empty;
        public string Path { get; set; } = string.Empty;      // workspace-relative, '/' separators
        public string Kind { get; set; } = string.Empty;      // create | write | patch | download
        public string? BeforeBlob { get; set; }               // null: file did not exist
        public string AfterSha256 { get; set; } = string.Empty;
        public long AfterSize { get; set; }
    }

    private readonly object _gate = new();
    private readonly string _directory;
    private readonly string _journalPath;
    private readonly string? _taskScope;

    public static string TaskScope(string owner, string root, long stamp)
    {
        var path = Path.TrimEndingDirectorySeparator(Path.GetFullPath(root));
        if (OperatingSystem.IsWindows()) path = path.ToUpperInvariant();
        return Utf8Text.Sha256Hex(Encoding.UTF8.GetBytes(owner + "/" +
            stamp.ToString(System.Globalization.CultureInfo.InvariantCulture) + "/" + path));
    }
    private readonly List<Record> _records = new();

    public UndoLog(string stateDirectory, string workspaceRoot)
    {
        if (string.IsNullOrWhiteSpace(stateDirectory))
        {
            stateDirectory = Path.Combine(Path.GetTempPath(), "FloeWindowsHost");
        }
        var owner = Path.GetFileName(stateDirectory);
        if (workspaceRoot.Length > 0 && Guid.TryParseExact(owner, "D", out _) &&
            Path.GetFileName(Path.GetDirectoryName(stateDirectory)) == "Tasks")
            _taskScope = TaskScope(owner,workspaceRoot,Directory.GetCreationTimeUtc(workspaceRoot).Ticks);
        var rootKey = workspaceRoot.Length == 0
            ? "standalone"
            : Utf8Text.Sha256Hex(Encoding.UTF8.GetBytes(Path.GetFullPath(workspaceRoot).ToUpperInvariant()))[..16];
        _directory = Path.Combine(stateDirectory, "undo", rootKey);
        _journalPath = Path.Combine(_directory, "journal.jsonl");
        Directory.CreateDirectory(_directory);
        Directory.CreateDirectory(Path.Combine(_directory, "blobs"));
        Load();
    }

    public int Count
    {
        get { lock (_gate) { return _records.Count; } }
    }

    public IReadOnlyList<Record> Snapshot()
    {
        lock (_gate)
        {
            return _records.ToArray();
        }
    }

    public void Push(string relativePath, string kind, byte[]? beforeBytes, byte[] afterBytes)
    {
        lock (_gate)
        {
            var seq = (_records.Count == 0 ? 0 : _records[^1].Seq) + 1;
            string? blob = null;
            if (beforeBytes != null)
            {
                blob = Path.Combine("blobs", seq.ToString("D8", System.Globalization.CultureInfo.InvariantCulture) + ".bin");
                File.WriteAllBytes(Path.Combine(_directory, blob), beforeBytes);
            }
            var record = new Record
            {
                Seq = seq,
                TaskScope = _taskScope,
                Utc = DateTime.UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", System.Globalization.CultureInfo.InvariantCulture),
                Path = relativePath,
                Kind = kind,
                BeforeBlob = blob,
                AfterSha256 = Utf8Text.Sha256Hex(afterBytes),
                AfterSize = afterBytes.Length,
            };
            var line = JsonSerializer.Serialize(record);
            File.AppendAllText(_journalPath, line + "\n");
            _records.Add(record);
        }
    }

    /// <summary>
    /// Reverts up to <paramref name="steps"/> newest matching records.
    /// Throws on the first refused record (target changed or missing blob).
    /// </summary>
    public string Undo(WorkspaceGuard guard, int steps, string? pathFilter)
    {
        List<Record> pending;
        lock (_gate)
        {
            IEnumerable<Record> query = _records;
            if (!string.IsNullOrEmpty(pathFilter))
            {
                var normalized = pathFilter.Replace('\\', '/').Trim('.', '/');
                query = query.Where(r => r.Path.Equals(normalized, StringComparison.OrdinalIgnoreCase)
                    || r.Path.StartsWith(normalized + "/", StringComparison.OrdinalIgnoreCase));
            }
            pending = query.Reverse().Take(steps).ToList();
        }
        if (pending.Count == 0)
        {
            return "undone=0";
        }

        var restored = new List<string>();
        var deleted = new List<string>();
        foreach (var record in pending)
        {
            var fullPath = guard.Resolve(record.Path, allowMissingLeaf: true);

            byte[]? current = File.Exists(fullPath) ? File.ReadAllBytes(fullPath) : null;
            if (current == null)
            {
                throw new HostToolException(HostErrorCode.Conflict,
                    $"cannot undo {record.Kind} of {record.Path}: the file no longer exists");
            }
            var currentSha = Utf8Text.Sha256Hex(current);
            if (!currentSha.Equals(record.AfterSha256, StringComparison.OrdinalIgnoreCase))
            {
                throw new HostToolException(HostErrorCode.Conflict,
                    $"cannot undo {record.Kind} of {record.Path}: the file changed after the recorded write (expected sha256 {record.AfterSha256}, actual {currentSha})");
            }

            if (record.BeforeBlob == null)
            {
                // The write created the file: undo deletes it.
                File.Delete(fullPath);
                deleted.Add(record.Path);
            }
            else
            {
                var blobPath = Path.Combine(_directory, record.BeforeBlob);
                if (!File.Exists(blobPath))
                {
                    throw new HostToolException(HostErrorCode.Conflict,
                        $"cannot undo {record.Kind} of {record.Path}: the recorded previous content is missing");
                }
                var beforeBytes = File.ReadAllBytes(blobPath);
                AtomicCommit(guard, fullPath, beforeBytes);
                restored.Add(record.Path);
            }
            RemoveRecord(record);
        }

        var builder = new StringBuilder();
        builder.Append("undone=").Append(pending.Count);
        foreach (var path in restored)
        {
            builder.Append("\nrestored=").Append(path);
        }
        foreach (var path in deleted)
        {
            builder.Append("\ndeleted=").Append(path);
        }
        return builder.ToString();
    }

    /// <summary>Best-effort atomic replacement used by undo (temp file + move).</summary>
    private static void AtomicCommit(WorkspaceGuard guard, string fullPath, byte[] bytes)
    {
        guard.EnsureChainCheckForCommit(fullPath);
        var directory = Path.GetDirectoryName(fullPath)!;
        var temp = Path.Combine(directory, ".floe-undo-" + Guid.NewGuid().ToString("N") + ".tmp");
        try
        {
            File.WriteAllBytes(temp, bytes);
            File.Move(temp, fullPath, overwrite: true);
        }
        catch (IOException ex)
        {
            throw new HostToolException(HostErrorCode.Conflict,
                $"cannot restore file (it may be in use): {fullPath}: {ex.Message}");
        }
        finally
        {
            TryDelete(temp);
        }
    }

    private void RemoveRecord(Record record)
    {
        lock (_gate)
        {
            _records.Remove(record);
            RewriteJournal();
        }
    }

    private void Load()
    {
        if (!File.Exists(_journalPath))
        {
            return;
        }
        foreach (var line in File.ReadAllLines(_journalPath))
        {
            if (string.IsNullOrWhiteSpace(line))
            {
                continue;
            }
            var record = JsonSerializer.Deserialize<Record>(line);
            if (record != null)
            {
                _records.Add(record);
            }
        }
    }

    private void RewriteJournal()
    {
        var builder = new StringBuilder();
        foreach (var record in _records)
        {
            builder.Append(JsonSerializer.Serialize(record)).Append('\n');
        }
        var temp = _journalPath + ".tmp";
        File.WriteAllText(temp, builder.ToString());
        File.Move(temp, _journalPath, overwrite: true);
    }

    private static void TryDelete(string path)
    {
        try
        {
            if (File.Exists(path))
            {
                File.Delete(path);
            }
        }
        catch (IOException)
        {
            // best effort
        }
        catch (UnauthorizedAccessException)
        {
            // best effort
        }
    }
}
