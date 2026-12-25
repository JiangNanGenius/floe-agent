// SPDX-License-Identifier: MPL-2.0
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Floe.Windows.Host;

namespace Floe.Windows;

// No grant, model credentials, message history, file bytes, run or operation IDs.
internal sealed record FileReference(string Project, string Path, string? Relative, long? Stamp, string? Digest);
internal sealed record ComposerDraft(string Slot, string Text, string Mode, int Start, int End, FileReference[] Files)
{
    internal const string Home = "new/";
    internal bool Empty => Text.Length == 0 && Files.Length == 0;
}

internal sealed partial class Store
{
    internal bool MaySaveDraft(string slot)
    {
        if (slot == ComposerDraft.Home) return true;
        using var cmd = Cmd("""
            SELECT 1 FROM threads WHERE id=@p0 AND mode IN ('chat','agent','plan','goal')
              AND NOT EXISTS(SELECT 1 FROM web_runs WHERE owner=@p0)
              AND NOT EXISTS(SELECT 1 FROM device_owners WHERE owner=@p0)
              AND NOT EXISTS(SELECT 1 FROM device_origins WHERE owner=@p0)
            """, slot);
        return cmd.ExecuteScalar() != null;
    }

    // These drafts are local to this Windows user. The portable test host uses its isolated SQLite profile.
    private static byte[] DraftBytes(string slot, byte[] bytes, bool save)
    {
        if (!OperatingSystem.IsWindows()) return bytes;
        var purpose = Encoding.UTF8.GetBytes("Floe.Composer.v1/" + slot);
        return save ? ProtectedData.Protect(bytes, purpose, DataProtectionScope.CurrentUser)
            : ProtectedData.Unprotect(bytes, purpose, DataProtectionScope.CurrentUser);
    }

    internal List<ComposerDraft> ReadDrafts(HashSet<string>? unavailable = null)
    {
        var result = new List<ComposerDraft>();
        using var cmd = Cmd("SELECT slot,body FROM composer_drafts");
        using var rows = cmd.ExecuteReader();
        while (rows.Read())
        {
            string slot = rows.GetString(0);
            if (!MaySaveDraft(slot)) continue;
            try
            {
                var draft = JsonSerializer.Deserialize<ComposerDraft>(DraftBytes(slot, (byte[])rows[1], false));
                if (draft == null || draft.Slot != slot || draft.Mode is not ("agent" or "chat" or "plan" or "goal") ||
                    draft.Text == null || draft.Files == null ||
                    draft.Files.Any(f => f == null || f.Project == null || !Path.IsPathFullyQualified(f.Path)))
                    throw new InvalidDataException();
                result.Add(draft);
            }
            catch (Exception ex) when (unavailable != null && ex is not OutOfMemoryException)
            {
                // Preserve the original bytes. One inaccessible slot must not hide the others.
                unavailable.Add(slot);
            }
        }
        return result;
    }

    internal void WriteDraft(ComposerDraft draft)
    {
        if (!MaySaveDraft(draft.Slot)) return;
        if (draft.Empty) { Exec("DELETE FROM composer_drafts WHERE slot=@p0", draft.Slot); return; }
        var data = DraftBytes(draft.Slot, JsonSerializer.SerializeToUtf8Bytes(draft), true);
        Exec("""
            INSERT INTO composer_drafts(slot,owner,body) VALUES(@p0,@p1,@p2)
            ON CONFLICT(slot) DO UPDATE SET body=excluded.body
            """, draft.Slot, draft.Slot == ComposerDraft.Home ? null : draft.Slot, data);
    }

    internal void MoveDraft(string source, ComposerDraft destination)
    {
        Exec("BEGIN IMMEDIATE");
        try
        {
            if (source == destination.Slot || !MaySaveDraft(source) || !MaySaveDraft(destination.Slot)) throw new InvalidOperationException();
            WriteDraft(destination);
            Exec("DELETE FROM composer_drafts WHERE slot=@p0", source);
            Exec("COMMIT");
        }
        catch { Exec("ROLLBACK"); throw; }
    }
}

internal sealed partial class Workbench
{
    private readonly DispatcherTimer draftClock = new();
    private readonly Dictionary<(string Draft, string File), FileReference> draftVersions = [];
    private readonly HashSet<string> unavailableDrafts = [];
    private bool draftReadError, draftWriteFailed;
    private bool DraftUnavailable => draftReadError || unavailableDrafts.Contains(DraftTextKey);
    private ComposerDraft? AfterAdmission() => DraftUnavailable ? null : Snapshot(clearText: true, consumeFiles: true);
    private string DraftFailure => T("草稿未保存，请检查存储后重试。", "Draft not saved. Check storage and retry.");

    private void InitializeDrafts()
    {
        draftClock.Tick += (_, _) => FlushDraft();
        Deactivated += (_, _) => FlushDraft();
        try
        {
            foreach (var d in db.ReadDrafts(unavailableDrafts))
            {
                string[] paths = d.Files.Select(f => f.Path).ToArray();
                if (d.Slot == ComposerDraft.Home)
                {
                    foreach (var group in d.Files.GroupBy(f => f.Project, WorkspaceFolder.Paths))
                        homeFiles[group.Key] = group.Select(f => f.Path).ToArray();
                    paths = [];
                }
                foreach (var f in d.Files)
                    draftVersions[(d.Slot == ComposerDraft.Home ? d.Slot + f.Project : d.Slot, f.Path)] = f;
                drafts[d.Slot] = (d.Text, paths, d.Mode);
                draftSelections[d.Slot] = (d.Start, d.End);
            }
            RestoreEditor();
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            draftReadError = true;
            drafts.Clear(); draftSelections.Clear(); homeFiles.Clear(); draftVersions.Clear();
        }
    }

    private void RestoreEditor()
    {
        attachments.Clear();
        if (selected == null && homeFiles.Remove(project, out var pending)) attachments.AddRange(pending);
        if (drafts.Remove(DraftTextKey, out var saved))
        {
            input.Text = saved.Text;
            attachments.AddRange(saved.Files);
            // Removing a goal may have committed just before the draft slot was refreshed.
            mode = selected?.Mode == "goal" ? "goal" : selected != null && saved.Mode == "goal" ? selected.Mode : saved.Mode;
        }
        else input.Text = "";
    }

    private ComposerDraft Snapshot(bool clearText = false, bool consumeFiles = false)
    {
        var refs = new List<FileReference>();
        void AddFiles(string scope, string key, IEnumerable<string> paths)
        {
            foreach (var path in paths)
            {
                if (workspaceAttachments.TryGetValue((key, path), out var ws))
                    refs.Add(new(scope, path, ws.Relative, ws.Folder.Version, ws.Hash));
                else refs.Add(draftVersions.GetValueOrDefault((key, path)) ?? new(scope, path, null, null, null));
            }
        }
        if (selected == null)
            foreach (var (folder, paths) in homeFiles)
                AddFiles(folder, ComposerDraft.Home + folder, paths);
        if (!consumeFiles) AddFiles(project, DraftKey, attachments);
        return new(DraftTextKey, clearText ? "" : input.Text ?? "", mode,
            clearText ? 0 : input.SelectionStart, clearText ? 0 : input.SelectionEnd, refs.ToArray());
    }

    private void ScheduleDraft(int milliseconds = 300)
    {
        if (TemporaryChatActive || DraftUnavailable || Exiting || closing) return;
        draftClock.Stop();
        draftClock.Interval = TimeSpan.FromMilliseconds(milliseconds);
        draftClock.Start();
    }

    private bool FlushDraft(bool transfer = false)
    {
        draftClock.Stop();
        if (TemporaryChatActive || Exiting) return true;
        if (DraftUnavailable)
        {
            if (transfer) Notice(DraftFailure, true);
            return !transfer;
        }
        try
        {
            db.WriteDraft(Snapshot(clearText: transfer));
            if (draftWriteFailed && status.Text == DraftFailure) status.IsVisible = false;
            draftWriteFailed = false;
            return true;
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            if (!draftWriteFailed || transfer) Notice(DraftFailure, true);
            draftWriteFailed = true;
            ScheduleDraft(2000);
            return false;
        }
    }

    private string AttachmentFailure => T("附件已更改、不可读或合计超过 8 MB，请重新选择。",
                                          "Attachment changed, unreadable or over the 8 MB total. Select it again.");

    // The picker, project preview, and multi-selection all share one draft budget.
    private async Task<long?> RemainingAttachmentBytes(string[] existing, Func<bool> current)
    {
        long remaining = WorkspaceFolder.MaxBytes;
        foreach (string path in existing)
        {
            try { remaining -= (await ReadAttachmentBytes(path, remaining)).Length; }
            catch (IOException) when (!current()) { return null; }
            if (!current()) return null;
        }
        return remaining;
    }

    private async Task AddPickedFiles(string[] paths)
    {
        var existing = attachments.ToArray();
        var seen = new HashSet<string>(existing, WorkspaceFolder.Paths);
        var additions = paths.Where(seen.Add).ToArray();
        if (additions.Length == 0) return;
        var owner = (DraftKey, project, input, submission, files.Tag);
        bool Current() => owner == (DraftKey, project, input, submission, files.Tag) &&
            !TemporaryChatActive && !Exiting && !closing && !updating && !preparing && !OnPage &&
            attachments.SequenceEqual(existing);
        if (!Current() || await RemainingAttachmentBytes(existing,Current) is not long remaining) return;
        var refs = new List<FileReference>();
        foreach (var path in additions)
        {
            byte[] bytes;
            try { bytes = await ReadAttachmentBytes(path, remaining); }
            catch (IOException) when (!Current()) { return; }
            if (!Current()) return;
            remaining -= bytes.Length;
            refs.Add(new(project, path, null, null, Utf8Text.Sha256Hex(bytes)));
        }
        foreach (var reference in refs) draftVersions[(DraftKey, reference.Path)] = reference;
        AttachFiles(refs.Select(r => r.Path));
    }
}
