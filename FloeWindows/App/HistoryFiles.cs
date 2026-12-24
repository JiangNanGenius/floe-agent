// SPDX-License-Identifier: MPL-2.0
using System.Text.Json;
using Floe.Windows.Host;

namespace Floe.Windows;

// Reference only. Neither a copy of the attachment nor a permission to read it.
internal sealed record HistoryFile(string Scope, string Relative, string Digest, long Bytes, long Created, long Modified);

internal sealed partial class Store
{
    private const int MaxFileIndex = 256 * 1024;

    private static byte[]? SealFiles(string owner,string slot,HistoryFile?[]? files)
    {
        if (files is not { Length: >0 and <=64 }) return null;
        try
        {
            var data = JsonSerializer.SerializeToUtf8Bytes(files);
            if (data.Length>MaxFileIndex) return null;
            var blob = DraftBytes($"history-files/{owner}/{slot}",data,true);
            return blob.Length<=MaxFileIndex ? blob : null;
        }
        catch (Exception e) when (e is not OutOfMemoryException) { return null; }
    }

    private static HistoryFile?[]? UnsealFiles(string owner,string slot,byte[]? blob)
    {
        if (blob is not { Length: >0 and <=MaxFileIndex }) return null;
        try
        {
            var files = JsonSerializer.Deserialize<HistoryFile?[]>(DraftBytes($"history-files/{owner}/{slot}",blob,false));
            return files is { Length: >0 and <=64 } ? files : null;
        }
        catch (Exception e) when (e is not OutOfMemoryException) { return null; }
    }

    internal HistoryFile? MessageFile(Conversation owner,long seq,AttachmentSummary shown,int index)
    {
        if (InspectorScope(owner) is not { Root.Length: >0 } scope ||
            (uint)index>=shown.Names.Length) return null;
        using var q = Cmd("""
            SELECT a.summary,h.data FROM messages m
            JOIN attachment_summaries a ON a.seq=m.seq JOIN history_files h ON h.seq=m.seq
            WHERE m.owner=@p0 AND m.role='user' AND m.seq=@p1 AND length(h.data)<=@p2
            """,owner.Id,seq,MaxFileIndex);
        using var r = q.ExecuteReader();
        if (!r.Read() || r.GetValue(0) is not string json ||
            JsonSerializer.Deserialize<AttachmentSummary>(json) is not { Names:not null } actual ||
            shown.Text!=actual.Text || !shown.Names.SequenceEqual(actual.Names)) return null;
        var files = UnsealFiles(owner.Id,seq.ToString(System.Globalization.CultureInfo.InvariantCulture),r.GetValue(1) as byte[]);
        var name = shown.Names[index];
        if (files==null || files.Length!=shown.Names.Length || files[index] is not { } file ||
            file.Scope!=scope.Key || string.IsNullOrWhiteSpace(file.Relative) ||
            file.Relative.Length>4096 || Path.GetFileName(file.Relative)!=name ||
            file.Digest?.Length!=64 || file.Bytes is <0 or >WorkspaceFolder.MaxBytes ||
            shown.Names.Count(n=>n.Equals(name,StringComparison.OrdinalIgnoreCase))!=1) return null;
        return file;
    }
}

internal sealed partial class WorkspaceFolder
{
    internal static HistoryFile? IndexFile(string root,long expected,string path,byte[] sent)
    {
        try
        {
            if (!LocalName(root,out var local) || !Path.IsPathFullyQualified(path) ||
                !path.StartsWith(local+Path.DirectorySeparatorChar,OperatingSystem.IsWindows()
                    ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal)) return null;
            var folder = new WorkspaceFolder(local);
            string relative = path[(local.Length+1)..];
            if (relative.Length>4096 || folder.Version!=expected ||
                !Paths.Equals(folder.Resolve(relative,false),path)) return null;
            var file = new FileInfo(path);
            if (file.Length!=sent.LongLength) return null;
            return new(new DraftScope(root,expected).Key,relative,Utf8Text.Sha256Hex(sent),
                file.Length,file.CreationTimeUtc.Ticks,file.LastWriteTimeUtc.Ticks);
        }
        catch (Exception e) when (e is not OutOfMemoryException) { return null; }
    }

    internal Document Original(HistoryFile file,CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (file.Scope!=new DraftScope(Root,Version).Key) throw new UnauthorizedAccessException();
        string path = Resolve(file.Relative,false);
        void Verify()
        {
            var info = new FileInfo(path);
            if (info.Length!=file.Bytes || info.CreationTimeUtc.Ticks!=file.Created ||
                info.LastWriteTimeUtc.Ticks!=file.Modified) throw new InvalidDataException();
        }
        Verify();
        var bytes = Read(file.Relative,file.Bytes,token);
        var digest = Utf8Text.Sha256Hex(bytes);
        if (digest!=file.Digest) throw new InvalidDataException();
        token.ThrowIfCancellationRequested();
        var doc = DecodePreview(path,bytes,digest);
        Verify();
        return doc;
    }
}
