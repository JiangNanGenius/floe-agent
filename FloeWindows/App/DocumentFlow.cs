// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Host;
using System.Xml.Linq;

namespace Floe.Windows;

internal sealed partial class DocumentFlow
{
    internal sealed record Preview(IReadOnlyList<Field> Fields, bool ReadOnly);
    internal sealed record Copy(string Relative, string Sha256, Preview Reopened);
    internal sealed class Changed : IOException;
    internal sealed class PublishedUnverified(string path) : IOException
    {
        internal string Relative => path;
    }

    static byte[] Source(WorkspaceFolder folder, string relative, string version, CancellationToken ct)
    {
        if (!Supports(relative)) throw new NotSupportedException();
        var data = folder.Read(relative, WorkspaceFolder.MaxBytes, ct);
        if (Utf8Text.Sha256Hex(data) != version) throw new Changed();
        return data;
    }

    internal static Preview Open(WorkspaceFolder folder, string relative, string version, CancellationToken ct)
    {
        var doc = new DocumentFlow(Source(folder, relative, version, ct), Path.GetExtension(relative).ToLowerInvariant(), ct);
        Source(folder, relative, version, ct);
        return new(doc.Fields, doc.locked);
    }

    byte[] Patch(string ext, IReadOnlyDictionary<int,string> edits)
    {
        Require(!locked && edits.Count is > 0 and <= 100);
        var changed = new HashSet<string>();
        foreach (var (key, value) in edits)
        {
            token.ThrowIfCancellationRequested();
            Update(key, value, changed);
        }
        var bytes = Encode(changed);
        var verify = new DocumentFlow(bytes, ext, token);
        Require(!verify.locked && verify.parts.Count == parts.Count && verify.entries.Count == entries.Count);
        foreach (var (name, data) in parts)
        {
            if (changed.Contains(name)) Require(XNode.DeepEquals(trees[name], verify.trees[name]));
            else Require(verify.parts[name].AsSpan().SequenceEqual(data));
        }
        for (int i = 0; i < entries.Count; i++)
        {
            var original = entries[i].Field;
            Require(verify.entries[i].Field == (original with { Value = edits.GetValueOrDefault(i, original.Value) }));
        }
        return bytes;
    }

    // User-initiated local Save a Copy. No agent tool, shell, global grant or caller-supplied output path.
    internal static Copy Save(WorkspaceFolder folder, string relative, string version,
        IReadOnlyDictionary<int,string> edits, bool chinese, CancellationToken ct, Func<bool> current)
    {
        void Check()
        {
            ct.ThrowIfCancellationRequested();
            if (!current()) throw new OperationCanceledException();
        }
        Check();
        var data = Source(folder, relative, version, ct);
        var guard = new WorkspaceGuard(folder.Root);
        string full = guard.Resolve(relative, false);
        string dir = Path.GetDirectoryName(full)!;
        string extension = Path.GetExtension(full);
        string ext = extension.ToLowerInvariant();
        string stem = Path.GetFileNameWithoutExtension(full) + (chinese ? " - 副本" : " - Copy");
        using var pin = new FileStream(full, FileMode.Open, FileAccess.Read, FileShare.Read);
        if (!Runtime.WorkspaceHandleMatches(pin, full)) throw new Changed();
        var doc = new DocumentFlow(data, ext, ct);
        var updated = doc.Patch(ext, edits);
        string hash = Utf8Text.Sha256Hex(updated);
        void Validate()
        {
            Check();
            if (!Runtime.WorkspaceHandleMatches(pin, full)) throw new Changed();
            Source(folder, relative, version, ct);
        }

        Validate();
        string temporary = Path.Combine(dir, ".floe-" + Guid.NewGuid().ToString("N") + ".tmp");
        string stage = Path.GetRelativePath(folder.Root, temporary);
        bool created = false;
        try
        {
            guard.EnsureChainCheckForCommit(temporary);
            using (var output = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                created = true;
                if (!Runtime.WorkspaceHandleMatches(output, temporary)) throw new Changed();
                output.Write(updated);
                output.Flush(true);
            }
            var check = folder.Read(stage, WorkspaceFolder.MaxBytes, ct);
            Require(updated.AsSpan().SequenceEqual(check));
            for (int n = 1; n <= 100; n++)
            {
                string leaf = stem + (n == 1 ? "" : " " + n) + extension;
                string target = guard.Resolve(Path.GetRelativePath(folder.Root, Path.Combine(dir, leaf)), true);
                if (File.Exists(target) || Directory.Exists(target)) continue;
                Validate();
                guard.EnsureChainCheckForCommit(target);
                guard.EnsureChainCheckForCommit(temporary);
                if (!folder.Read(stage, WorkspaceFolder.MaxBytes, ct).AsSpan().SequenceEqual(updated)) throw new Changed();
                Validate();
                ct.ThrowIfCancellationRequested();
                // The original and all previous copies survive a conflicting rename.
                File.Move(temporary, target, overwrite: false);
                created = false;
                string result = Path.GetRelativePath(folder.Root, target);
                try
                {
                    var reopened = Open(folder, result, hash, CancellationToken.None);
                    return new(result, hash, reopened);
                }
                catch (Exception e) when (e is not OutOfMemoryException)
                {
                    // It may already belong to another writer. Do not delete or claim success.
                    throw new PublishedUnverified(result);
                }
            }
            throw new IOException();
        }
        finally
        {
            if (created)
            {
                // Never follow a substituted root or link during cleanup.
                guard.EnsureChainCheckForCommit(temporary);
                var staged = folder.Read(stage, WorkspaceFolder.MaxBytes, CancellationToken.None);
                if (updated.AsSpan().StartsWith(staged)) File.Delete(temporary);
            }
        }
    }
}
