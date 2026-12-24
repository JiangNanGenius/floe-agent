// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Host;

namespace Floe.Windows;

internal sealed partial class WorkspaceFolder
{
    // The listing is not permission to read a replacement file. Keep the
    // exact same formats, handle checks and root identity as single preview.
    internal (string Path, string Digest, int Size) InspectAttachment(Item item, long remaining,
        string? expected, CancellationToken token)
    {
        if (item.Directory || item.RecordedHash != null || item.ListedAt == null)
            throw new InvalidDataException();
        string path = Resolve(item.Relative, false);
        byte[] bytes = Read(item.Relative, remaining, token);
        if (File.GetLastWriteTimeUtc(path).Ticks != item.ListedAt) throw new IOException();
        string hash = Utf8Text.Sha256Hex(bytes);
        if (expected != null)
        {
            if (hash != expected) throw new IOException();
        }
        else
        {
            var document = DecodePreview(path, bytes, hash);
            if (!document.Image && document.Text == null) throw new InvalidDataException();
        }
        return (path, hash, bytes.Length);
    }
}

internal sealed partial class Workbench
{
    private const int BatchFileLimit = 8;

    // Only references survive validation. Recheck the draft's existing files
    // as well as the selected versions before publishing the entire new set.
    private async Task CommitAttachmentBatch(WorkspaceFolder source, WorkspaceFolder.Item[] selectedFiles,
        Dictionary<WorkspaceFolder.Item,string> digests, Func<bool> current, CancellationToken token)
    {
        var editor = input;
        var existing = attachments.ToArray();
        string root = project, key = DraftKey;
        var saved = Snapshot();
        bool SameDraft() => current() && input == editor && project == root && DraftKey == key &&
            (input.Text ?? "") == saved.Text && mode == saved.Mode && existing.SequenceEqual(attachments) &&
            saved.Files.SequenceEqual(Snapshot().Files);
        long remaining = WorkspaceFolder.MaxBytes;
        var paths = new HashSet<string>(existing, WorkspaceFolder.Paths);
        foreach (string path in existing)
        {
            remaining -= (await ReadAttachmentBytes(path, remaining)).Length;
            if (!SameDraft()) return;
        }
        var additions = await Task.Run(() =>
        {
            List<FileReference> files = [];
            foreach (var item in selectedFiles)
            {
                token.ThrowIfCancellationRequested();
                bool duplicate = !paths.Add(Path.Combine(source.Root,item.Relative));
                var entry = source.InspectAttachment(item, duplicate ? WorkspaceFolder.MaxBytes : remaining,
                    digests[item], token);
                if (duplicate) continue;
                remaining -= entry.Size;
                files.Add(new(root, entry.Path, item.Relative, source.Version, entry.Digest));
            }
            return files;
        }, token);
        if (!SameDraft() || Store.PlanStamp(root) != source.Version) return;
        if (paths.Count > BatchFileLimit) throw new InvalidDataException();
        if (additions.Count > 0)
        {
            var updated = Snapshot();
            db.WriteDraft(updated with { Files = [..updated.Files, ..additions] });
            foreach (var entry in additions)
            {
                workspaceAttachments[(key,entry.Path)] = new(source,entry.Relative!,entry.Digest!);
                draftVersions.Remove((key,entry.Path));
                attachments.Add(entry.Path);
            }
            Refresh();
        }
        CloseFiles();
        FocusComposer();
    }
}
