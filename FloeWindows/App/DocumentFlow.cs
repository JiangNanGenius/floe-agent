// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Host;
using System.Xml.Linq;

namespace Floe.Windows;

internal sealed partial class DocumentFlow
{
    internal sealed record Preview(IReadOnlyList<Field> Fields, bool ReadOnly);
    internal sealed record Copy(string Relative, string Sha256, Preview Reopened,
        WorkspaceTransfer.OpenPin? Delivery = null) : IDisposable
    {
        public void Dispose() => Delivery?.Dispose();
    }
    internal sealed class Changed : IOException
    {
        internal string? Observed { get; init; }
    }
    internal sealed class PublishedUnverified(string path) : IOException
    {
        internal string Relative => path;
    }

    static byte[] Source(WorkspaceFolder folder, string relative, string version, CancellationToken ct)
    {
        if (!Supports(relative)) throw new NotSupportedException();
        var data = folder.Read(relative, WorkspaceFolder.MaxBytes, ct);
        string observed = Utf8Text.Sha256Hex(data);
        if (observed != version) throw new Changed { Observed = observed };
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

    // A conflict binds the opening package and the newly observed original separately.
    // Never apply field indexes from one document to the other.
    internal sealed class Conflict
    {
        readonly WorkspaceFolder folder;
        readonly string relative;
        readonly WorkspaceFolder.Document opening;
        readonly WorkspaceTransfer.Target parent;
        readonly WorkspaceTransfer.OpenVersion file;
        readonly string observed;

        private Conflict(WorkspaceFolder folder, string relative, WorkspaceFolder.Document opening,
            WorkspaceTransfer.Target parent, WorkspaceTransfer.OpenVersion file, string observed)
        {
            this.folder = folder;
            this.relative = relative;
            this.opening = opening;
            this.parent = parent;
            this.file = file;
            this.observed = observed;
        }

        internal static Conflict Observe(WorkspaceFolder folder, string relative, WorkspaceFolder.Document opening,
            WorkspaceTransfer.Target parent, string observed, CancellationToken ct, Func<bool> current)
        {
            ct.ThrowIfCancellationRequested();
            if (!current() || observed == opening.Hash || !Supports(relative) || !opening.External ||
                opening.Bytes.Length > WorkspaceFolder.MaxBytes || Utf8Text.Sha256Hex(opening.Bytes) != opening.Hash)
                throw new Changed();
            using var pin = new WorkspaceTransfer.OpenPin(folder,relative,parent,ct);
            if (pin.Version.Path != opening.Path ||
                !WorkspaceFolder.Paths.Equals(Path.GetDirectoryName(opening.Path),
                    parent.Relative == "." ? folder.Root : Path.Combine(folder.Root,parent.Relative)))
                throw new Changed();
            if (Open(folder,relative,observed,ct).ReadOnly) throw new InvalidDataException();
            pin.Verify(folder,relative,parent);
            if (!current()) throw new Changed();
            return new(folder,relative,opening,parent,pin.Version,observed);
        }

        T WithOriginal<T>(CancellationToken ct, Func<bool> current, Func<T> action)
        {
            ct.ThrowIfCancellationRequested();
            if (!current()) throw new OperationCanceledException();
            using var pin = new WorkspaceTransfer.OpenPin(folder,relative,parent,ct);
            if (pin.Version != file) throw new Changed();
            pin.Verify(folder,relative,parent);
            // Keep the directory chain and original pinned through publication or UI handoff.
            using var read = new WorkspaceTransfer.OpenPin(folder,relative,parent,ct);
            if (read.Version != file || !current()) throw new Changed();
            Source(folder,relative,observed,ct);
            return action();
        }

        internal Copy SaveCopy(IReadOnlyDictionary<int,string> edits, bool chinese, CancellationToken ct,
            Func<bool> current) => WithOriginal(ct,current,() =>
        {
            var bytes = opening.Bytes.ToArray();
            if (Utf8Text.Sha256Hex(bytes) != opening.Hash) throw new Changed();
            return SaveCore(folder,relative,observed,edits,chinese,ct,current,bytes,parent);
        });

        internal void Reload(CancellationToken ct, Func<bool> current,
            Action<WorkspaceFolder.Document,Preview,WorkspaceTransfer.OpenVersion> install) =>
            WithOriginal(ct,current,() =>
            {
                var latest = folder.Preview(relative,ct);
                if (latest.Path != file.Path || latest.Hash != observed) throw new Changed();
                var parsed = Open(folder,relative,observed,ct);
                if (parsed.Fields.Count == 0 || !current()) throw new Changed();
                ct.ThrowIfCancellationRequested();
                install(latest,parsed,file);
                return true;
            });
    }

    // User-initiated local Save a Copy. No agent tool, shell, global grant or caller-supplied output path.
    internal static Copy Save(WorkspaceFolder folder, string relative, string version,
        IReadOnlyDictionary<int,string> edits, bool chinese, CancellationToken ct, Func<bool> current) =>
        SaveCore(folder,relative,version,edits,chinese,ct,current,null);

    static Copy SaveCore(WorkspaceFolder folder, string relative, string version,
        IReadOnlyDictionary<int,string> edits, bool chinese, CancellationToken ct, Func<bool> current, byte[]? opening,
        WorkspaceTransfer.Target? conflictParent = null)
    {
        void Check()
        {
            ct.ThrowIfCancellationRequested();
            if (!current()) throw new OperationCanceledException();
        }
        Check();
        var data = opening ?? Source(folder, relative, version, ct);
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
        (uint Volume, ulong Index)? issued = null;
        try
        {
            guard.EnsureChainCheckForCommit(temporary);
            using (var output = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                created = true;
                if (!Runtime.WorkspaceHandleMatches(output, temporary)) throw new Changed();
                output.Write(updated);
                output.Flush(true);
                if (conflictParent != null && OperatingSystem.IsWindows()) issued = Runtime.WorkspaceFileId(output);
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
                // Retain the issued file across rename so its file ID cannot be recycled
                // before the read-only destination pin takes over.
                using var staging = issued == null ? null :
                    new FileStream(temporary,FileMode.Open,FileAccess.Read,FileShare.Read | FileShare.Delete);
                if (staging != null && Runtime.WorkspaceFileId(staging) != issued) throw new Changed();
                if (!folder.Read(stage, WorkspaceFolder.MaxBytes, ct, staging).AsSpan().SequenceEqual(updated)) throw new Changed();
                Validate();
                if (opening != null) Check();
                ct.ThrowIfCancellationRequested();
                // The original and all previous copies survive a conflicting rename.
                File.Move(temporary, target, overwrite: false);
                created = false;
                string result = Path.GetRelativePath(folder.Root, target);
                WorkspaceTransfer.OpenPin? delivery = null;
                try
                {
                    if (opening != null) Validate();
                    if (issued is { } identity)
                    {
                        delivery = new WorkspaceTransfer.OpenPin(folder,result,conflictParent!,ct);
                        if (!OfficeCopyDelivery.Matches(identity,target,delivery.Version)) throw new Changed();
                    }
                    var reopened = Open(folder, result, hash, CancellationToken.None);
                    if (opening != null) Validate();
                    var copy = new Copy(result,hash,reopened,delivery);
                    delivery = null; // The editor keeps the target pinned through list refresh and preview.
                    return copy;
                }
                catch (Exception e) when (e is not OutOfMemoryException)
                {
                    // It may already belong to another writer. Do not delete or claim success.
                    throw new PublishedUnverified(result);
                }
                finally { delivery?.Dispose(); }
            }
            throw new IOException();
        }
        finally
        {
            if (created)
            {
                // Never follow a substituted root or link during cleanup.
                guard.EnsureChainCheckForCommit(temporary);
                using var remaining = issued == null ? null :
                    new FileStream(temporary,FileMode.Open,FileAccess.Read,FileShare.Read | FileShare.Delete);
                if (remaining != null && Runtime.WorkspaceFileId(remaining) != issued) throw new Changed();
                var staged = folder.Read(stage, WorkspaceFolder.MaxBytes, CancellationToken.None,remaining);
                if (updated.AsSpan().StartsWith(staged)) File.Delete(temporary);
            }
        }
    }
}

internal static class OfficeCopyDelivery
{
    internal static bool Matches((uint Volume,ulong Index) issued, string target, WorkspaceTransfer.OpenVersion opened)
        => issued.Index != 0 && issued == opened.Id && target == opened.Path;

    internal static bool SameEdits(int attempt, int submission, string? text, string? visible,
        IReadOnlyDictionary<int,string> submitted, IReadOnlyDictionary<int,string> pending)
        => attempt == submission && text == visible && submitted.Count == pending.Count &&
            submitted.All(e => pending.TryGetValue(e.Key,out var value) && value == e.Value);
}
