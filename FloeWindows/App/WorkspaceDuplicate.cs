// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Host;
using System.Text;

namespace Floe.Windows;

internal static partial class WorkspaceTransfer
{
    internal enum ChangeKind { SaveCopy, Duplicate, Rename, TextCopy }
    internal sealed record VerifiedFile(string Relative, string Sha256, ChangeKind Kind = ChangeKind.SaveCopy);

    // Duplicate the original, not the preview (which may be truncated) or unsaved edits.
    // Restrict the destination to a new sibling and share the move/recycle commit gate.
    internal static Task<VerifiedFile> DuplicateAsync(WorkspaceFolder folder, string relative,
        string digest, bool chinese, CancellationToken token, Func<bool> current) =>
        CopySiblingAsync(folder,relative,digest,chinese,token,current,null,null);

    internal static Task<VerifiedFile> SaveTextCopyAsync(WorkspaceFolder folder, string relative,
        WorkspaceFolder.Document original, Target parent, string edited, bool chinese,
        CancellationToken token, Func<bool> current)
    {
        if (Path.GetDirectoryName(relative) is not { } directory ||
            (directory.Length == 0 ? "." : directory) != parent.Relative ||
            !WorkspaceFolder.Paths.Equals(Path.Combine(folder.Root,relative),original.Path))
            throw new IOException();
        var bytes = WorkspaceTextEdit.Encode(original,edited);
        return CopySiblingAsync(folder,relative,original.Hash,chinese,token,current,parent,bytes);
    }

    private static async Task<VerifiedFile> CopySiblingAsync(WorkspaceFolder folder, string relative,
        string digest, bool chinese, CancellationToken token, Func<bool> current, Target? expectedParent, byte[]? replacement)
    {
        await Gate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            return await Task.Run(() => Duplicate(folder,relative,digest,chinese,token,current,expectedParent,replacement),token)
                .ConfigureAwait(false);
        }
        finally { Gate.Release(); }
    }

    private static VerifiedFile Duplicate(WorkspaceFolder folder, string relative, string digest,
        bool chinese, CancellationToken token, Func<bool> current, Target? expectedParent, byte[]? replacement)
    {
        void Check()
        {
            token.ThrowIfCancellationRequested();
            if (!current()) throw new OperationCanceledException();
            token.ThrowIfCancellationRequested();
        }

        Check();
        string full = Resolve(folder,relative,false);
        string parent = Path.GetDirectoryName(full)!;
        var guard = new WorkspaceGuard(folder.Root);
        using var pins = new DirectoryPins();
        pins.Hold(parent);
        var stamp = ProjectGrant.RootStamp(parent);
        if (expectedParent != null && stamp != expectedParent.Stamp) throw new DocumentFlow.Changed();
        string outputHash = replacement == null ? digest : Utf8Text.Sha256Hex(replacement);
        using var source = new FileStream(full,FileMode.Open,FileAccess.Read,FileShare.Read);
        void VerifySource()
        {
            Check();
            if (!source.CanSeek || source.Length > WorkspaceFolder.MaxBytes ||
                !Runtime.WorkspaceHandleMatches(source,full) || ProjectGrant.RootStamp(parent) != stamp ||
                !WorkspaceFolder.Paths.Equals(Resolve(folder,relative,false),full) ||
                Utf8Text.Sha256Hex(folder.Read(relative,WorkspaceFolder.MaxBytes,token)) != digest)
                throw new DocumentFlow.Changed();
        }

        VerifySource();
        string extension = Path.GetExtension(full);
        string stem = Path.GetFileNameWithoutExtension(full);
        string staging = Path.Combine(parent,".floe-" + Guid.NewGuid().ToString("N") + ".tmp");
        string staged = Path.GetRelativePath(folder.Root,staging);
        bool created = false;
        try
        {
            guard.EnsureChainCheckForCommit(staging);
            if (replacement == null)
            {
                File.Copy(full,staging,overwrite:false);
                created = true;
            }
            else
            {
                using var writer = new FileStream(staging,FileMode.CreateNew,FileAccess.Write,FileShare.None);
                created = true;
                writer.Write(replacement);
                writer.Flush(true);
            }
            using var held = Open(staging,true);
            if (!Runtime.WorkspaceHandleMatches(held,staging) || held.Length != (replacement?.LongLength ?? source.Length) ||
                held.Length > WorkspaceFolder.MaxBytes) throw new IOException();
            var bytes = new byte[checked((int)held.Length)];
            held.ReadExactly(bytes);
            if (Utf8Text.Sha256Hex(bytes) != outputHash) throw new DocumentFlow.Changed();

            for (int n=1; n<=256; n++)
            {
                token.ThrowIfCancellationRequested();
                string tail = (chinese ? " 副本" : " copy") + (n == 1 ? "" : " " + n) + extension;
                int end = stem.Length;
                while (end > 0 && Encoding.UTF8.GetByteCount(stem.AsSpan(0,end)) + Encoding.UTF8.GetByteCount(tail) > 255)
                    end -= char.IsLowSurrogate(stem[end-1]) && end > 1 ? 2 : 1;
                if (end == 0) throw new IOException();
                string output = Path.Combine(parent,stem[..end] + tail);
                if (Occupied(output)) continue;
                string result = Path.GetRelativePath(folder.Root,output);
                if (!WorkspaceFolder.Paths.Equals(guard.Resolve(result,true),output)) throw new IOException();
                guard.EnsureChainCheckForCommit(staging);
                guard.EnsureChainCheckForCommit(output);
                VerifySource();
                token.ThrowIfCancellationRequested();
                if (!Rename(held,staging,output))
                {
                    if (Occupied(output)) continue;
                    throw new IOException();
                }
                created = false;
                if (!Runtime.WorkspaceHandleMatches(held,output)) throw new DocumentFlow.PublishedUnverified(result);
                // A renamed Windows handle still has DELETE access. Close it before reopening.
                held.Dispose();
                try
                {
                    if (Utf8Text.Sha256Hex(folder.Read(result,WorkspaceFolder.MaxBytes,CancellationToken.None)) != outputHash)
                        throw new IOException();
                    return new(result,outputHash,replacement == null ? ChangeKind.Duplicate : ChangeKind.TextCopy);
                }
                catch (Exception error) when (error is not OutOfMemoryException)
                { throw new DocumentFlow.PublishedUnverified(result); }
            }
            throw new IOException();
        }
        finally
        {
            // Never remove a published copy or another writer's replacement.
            if (created && Store.PlanStamp(parent) == stamp && Store.PlanStamp(folder.Root) == folder.Version)
            {
                guard.EnsureChainCheckForCommit(staging);
                if (Utf8Text.Sha256Hex(folder.Read(staged,WorkspaceFolder.MaxBytes,CancellationToken.None)) == outputHash)
                    File.Delete(staging);
            }
        }
    }
}
