// SPDX-License-Identifier: MPL-2.0
using System.Globalization;
using System.Text;
using System.Text.Json;
using Avalonia.Automation;
using Avalonia.Input;
using Floe.Windows.Host;

namespace Floe.Windows;

internal sealed record DraftScope(string Root, long Stamp)
{
    internal string Key => Utf8Text.Sha256Hex(Encoding.UTF8.GetBytes(
        Stamp.ToString(CultureInfo.InvariantCulture) + "/" + (OperatingSystem.IsWindows() ? Root.ToUpperInvariant() : Root)));
}

internal sealed record UnsentItem(long Sequence, string Id, long Saved);
internal enum UnsentAction { Cancel, Recover, CopyText, RemoveEmpty }
internal sealed record UnsentRead(ComposerDraft Draft, byte[] Encoded);

internal sealed partial class Store
{
    // Independent, never-submitted tasks only. The normal autosave still has
    // exactly one home text slot and one set of file references per project.
    internal DraftScope? DraftScopeFor(string root)
    {
        if (root == "") return new("", 0);
        if (!WorkspaceFolder.LocalName(root, out var path) || !WorkspaceFolder.Paths.Equals(path, root) ||
            !LocalRoots().Contains(path, WorkspaceFolder.Paths) || PlanStamp(path) is not { } stamp) return null;
        return new(path, stamp);
    }

    private static string Purpose(string scope, string id, long saved) =>
        $"unsent/{scope}/{id}/" + saved.ToString(CultureInfo.InvariantCulture);

    internal List<UnsentItem> UnsentChoices(DraftScope scope)
    {
        using var c = Cmd("""
            SELECT seq,id,saved FROM unsent_drafts WHERE scope=@p0 ORDER BY saved DESC, seq DESC
            """, scope.Key);
        using var r = c.ExecuteReader();
        List<UnsentItem> result = [];
        while (r.Read())
        {
            if (r[0] is long seq && r[1] is string id && Guid.TryParseExact(id,"D",out _) &&
                r[2] is long saved and >= 0 and <= 253402300799999)
                result.Add(new(seq, id, saved));
        }
        return result;
    }

    private static void ValidateUnsent(ComposerDraft draft, DraftScope scope)
    {
        if (draft.Slot != ComposerDraft.Home || draft.Text == null || draft.Files == null || draft.Empty ||
            draft.Mode is not ("agent" or "chat" or "plan" or "goal") ||
            (uint)draft.Start > draft.Text.Length || (uint)draft.End > draft.Text.Length)
            throw new InvalidDataException();
        var paths = new HashSet<string>(WorkspaceFolder.Paths);
        foreach (var f in draft.Files)
            if (f == null || !WorkspaceFolder.Paths.Equals(f.Project,scope.Root) ||
                !WorkspaceFolder.LocalName(f.Path,out var full) || !WorkspaceFolder.Paths.Equals(full, f.Path) ||
                !paths.Add(full) || f.Digest is not { Length: 64 } || !f.Digest.All(Uri.IsHexDigit) ||
                (f.Relative == null ? f.Stamp != null : scope.Root == "" || f.Stamp != scope.Stamp ||
                 !WorkspaceFolder.Paths.Equals(Path.GetFullPath(f.Relative,scope.Root),full)))
                throw new InvalidDataException();
    }

    internal UnsentRead ReadUnsent(DraftScope scope, UnsentItem item)
    {
        if (DraftScopeFor(scope.Root) != scope) throw new InvalidOperationException();
        using var c = Cmd("""
            SELECT body FROM unsent_drafts WHERE seq=@p0 AND id=@p1 AND saved=@p2 AND scope=@p3
            """,item.Sequence,item.Id,item.Saved,scope.Key);
        if (c.ExecuteScalar() is not byte[] body) throw new InvalidDataException();
        var plain = DraftBytes(Purpose(scope.Key,item.Id,item.Saved),body,false);
        var draft = JsonSerializer.Deserialize<ComposerDraft>(plain) ?? throw new InvalidDataException();
        ValidateUnsent(draft,scope);
        return new(draft,body);
    }

    internal void ExchangeUnsent(DraftScope from, DraftScope to, ComposerDraft outgoing, ComposerDraft home,
        UnsentItem? item, UnsentRead? incoming, UnsentAction action = UnsentAction.Recover)
    {
        if (action == UnsentAction.Cancel || (action != UnsentAction.Recover && item == null) ||
            (item == null) != (incoming == null) || item != null && from != to ||
            outgoing.Empty && item == null || home.Slot != ComposerDraft.Home)
            throw new InvalidOperationException();
        Exec("BEGIN IMMEDIATE");
        try
        {
            if (DraftScopeFor(from.Root) != from || DraftScopeFor(to.Root) != to)
                throw new InvalidOperationException();
            if (action == UnsentAction.CopyText)
            {
                // Keep the complete set-aside record. Bind the copy to the same bytes as a normal exchange.
                if (home.Text.Length == 0 || !ReadUnsent(from,item!).Encoded.SequenceEqual(incoming!.Encoded))
                    throw new InvalidOperationException();
            }
            else if (item != null && Exec("""
                DELETE FROM unsent_drafts WHERE seq=@p0 AND id=@p1 AND saved=@p2 AND scope=@p3 AND body=@p4
                """,item.Sequence,item.Id,item.Saved,from.Key,incoming!.Encoded) != 1)
                throw new InvalidOperationException();
            if (action == UnsentAction.RemoveEmpty)
            {
                if (!incoming!.Draft.Empty) throw new InvalidOperationException();
                Exec("COMMIT");
                return;
            }
            if (!outgoing.Empty)
            {
                ValidateUnsent(outgoing,from);
                var id = Uuid();
                long saved = Now;
                var data = DraftBytes(Purpose(from.Key,id,saved), JsonSerializer.SerializeToUtf8Bytes(outgoing),true);
                if (Exec("INSERT INTO unsent_drafts(id,scope,saved,body) VALUES(@p0,@p1,@p2,@p3)",
                    id,from.Key,saved,data) != 1) throw new InvalidOperationException();
            }
            WriteDraft(home);
            RememberSelection(null,to.Root);
            Exec("COMMIT");
        }
        catch { Exec("ROLLBACK"); throw; }
    }
}

internal sealed partial class Workbench
{
    private DraftScope? homeScope;
    private Button? recoverDraft;
    private long draftMenuVersion;
    private bool HomeVisible => selected == null && !OnPage && !TemporaryChatActive &&
        conversation.IsEffectivelyVisible && compose.IsEffectivelyVisible && input.IsEffectivelyVisible;
    private bool DraftBusy => Exiting || closing || updating || preparing || OwnedWindows.Count > 0 ||
        textFlow?.BlocksFind == true || FocusManager?.GetFocusedElement() is TextBox box && TextFlowView.Composing(box);

    private void BindHomeScope()
    {
        homeScope = null;
        if (selected != null) return;
        try { homeScope = db.DraftScopeFor(project); }
        catch (Exception e) when (e is not OutOfMemoryException) { Notice(DraftFailure,true); }
    }

    // Only explicit creation can set an ordinary draft aside. Changing the composer folder,
    // returning from another page or leaving a temporary chat just navigates.
    private void NewFromHome(string target)
    {
        if (DraftBusy || blockDocumentExit?.Invoke() == true) return;
        void Navigate()
        {
            if (closing || Exiting || preparing || updating) return;
            // Select leaves the current page only after its draft has been saved.
            bool wasFolded = folded.Remove(target);
            Select(null, target);
            if (wasFolded && OnPage) folded.Add(target);
        }
        if (CheckTemporaryExit(Navigate)) return;
        // Starting a project from a page or a full-width inspector can hide an unsent home draft.
        bool hiddenDraft = selected == null && !TemporaryChatActive &&
            (inSpace || target.Length > 0 && (OnPage || inspector.IsVisible));
        if (!(HomeVisible || hiddenDraft) || string.IsNullOrEmpty(input.Text) && attachments.Count == 0)
        {
            Navigate();
            return;
        }
        try
        {
            var next = db.DraftScopeFor(target);
            if (DraftUnavailable || homeScope == null || next == null) throw new InvalidOperationException();
            CommitHome(homeScope, next, null, null);
        }
        catch (Exception e) when (e is not OutOfMemoryException) { Notice(DraftFailure,true); }
    }

    private void BuildRecoveryMenu(Grid top)
    {
        recoverDraft = null;
        draftMenuVersion++;
        if (selected != null || DraftUnavailable || homeScope is not { } scope) return;
        List<UnsentItem> choices;
        try
        {
            if (db.DraftScopeFor(project) != scope) return;
            choices = db.UnsentChoices(scope);
        }
        catch (Exception e) when (e is not OutOfMemoryException) { Notice(DraftFailure,true); return; }
        if (choices.Count == 0) return;
        var button = recoverDraft = Place(top,IconAction("schedule",T("恢复未发送草稿","Recover Unsent Draft"),
            () => Task.CompletedTask),5);
        button.Width = button.Height = 44;
        AutomationProperties.SetAutomationId(button,"workspace.recoverDraft");
        // Avalonia builds the presenter before Opening. Populate the rows first,
        // then bind this opening to the live editor and submission generation.
        button.Flyout = CreateMenu();
        MenuFlyout CreateMenu()
        {
            var menu = new MenuFlyout();
            long version = -1;
            TextBox? editor = null;
            int attempt = -1;
            Conversation? run = null;
            bool clicked = false;
            menu.Opening += (_,_) =>
            {
                version = ++draftMenuVersion;
                editor = input;
                attempt = submission;
                run = app.Active;
            };
            menu.Closed += (_,_) => Dispatcher.UIThread.Post(() =>
            {
                if (button == recoverDraft && button.Flyout == menu && !menu.IsOpen)
                    button.Flyout = CreateMenu();
            });
            bool Current() => version == draftMenuVersion && recoverDraft == button && button.IsEffectivelyVisible &&
                editor == input && HomeVisible && homeScope == scope && project == scope.Root &&
                submission == attempt && ReferenceEquals(app.Active,run) && !DraftBusy && !DraftUnavailable;
            var labels = choices.Select(c => DateTimeOffset.FromUnixTimeMilliseconds(c.Saved).ToLocalTime()
                .ToString("yyyy-MM-dd HH:mm:ss",CultureInfo.InvariantCulture)).ToArray();
            var totals = labels.CountBy(x => x).ToDictionary();
            Dictionary<string,int> seen = [];
            for (int i = 0; i < choices.Count; i++)
            {
                var choice = choices[i];
                var label = labels[i];
                if (totals[label] > 1)
                {
                    seen[label] = seen.GetValueOrDefault(label) + 1;
                    label += " · " + seen[label];
                }
                menu.Items.Add(Item(label, async () =>
                {
                    if (clicked || button.Flyout != menu || !Current() || blockDocumentExit?.Invoke() == true) return;
                    clicked = true;
                    try
                    {
                        var before = Snapshot();
                        var incoming = db.ReadUnsent(scope,choice);
                        var action = UnsentAction.Recover;
                        var files = incoming.Draft.Files;
                        if (files.Length > 0)
                        {
                            bool Unchanged()
                            {
                                if (!Current() || blockDocumentExit?.Invoke() == true) return false;
                                var after = Snapshot();
                                if (before != (after with { Files = before.Files }) ||
                                    !before.Files.SequenceEqual(after.Files)) return false;
                                if (db.DraftScopeFor(scope.Root) != scope) throw new IOException();
                                return true;
                            }

                            var observed = await Task.Run(() => InspectUnsentFiles(files));
                            if (!Unchanged()) return;
                            var kept = files.Where((f,i) => observed[i].Digest != null && observed[i].Digest == f.Digest).ToArray();
                            if (kept.Length < files.Length)
                            {
                                if (!db.ReadUnsent(scope,choice).Encoded.SequenceEqual(incoming.Encoded))
                                    throw new IOException();
                                action = await ReviewUnsentFiles(files.Length - kept.Length,kept.Length,
                                    incoming.Draft.Text.Length > 0);
                                if (action == UnsentAction.Cancel || !Unchanged()) return;
                                var checkedAgain = await Task.Run(() => InspectUnsentFiles(files));
                                if (!Unchanged()) return;
                                if (!observed.SequenceEqual(checkedAgain)) throw new IOException();
                                var next = incoming.Draft with { Files = action == UnsentAction.CopyText ? [] : kept };
                                incoming = incoming with { Draft = next };
                            }
                        }
                        CommitHome(scope,scope,choice,incoming,action);
                        if (action == UnsentAction.RemoveEmpty)
                        {
                            draftMenuVersion++;
                            choices.Remove(choice);
                            button.IsVisible = choices.Count > 0;
                            button.Flyout = CreateMenu();
                        }
                    }
                    catch (Exception e) when (e is not OutOfMemoryException)
                    {
                        if (Current()) Notice(T("无法恢复，请检查附件和存储。原稿已保留。",
                            "Could not recover. Check attachments and storage. Drafts kept."),true);
                    }
                }));
            }
            return menu;
        }
    }

    private Task<UnsentAction> ReviewUnsentFiles(int changed, int kept, bool hasText)
    {
        var message = kept > 0
            ? T($"有 {changed} 个附件已更改或缺失。移除失效附件后，仍可恢复其余 {kept} 个附件。",
                $"Changed or missing attachments: {changed}. Recover the draft with the remaining attachments ({kept}).")
            : hasText
                ? T("附件均已更改或缺失。要移除这些附件并取回文字吗？",
                    "All attachments changed or are missing. Remove them and recover the text?")
                : T("这份草稿只有失效附件。要移除草稿吗？不会删除文件。",
                    "This draft contains only unavailable attachments. Remove it? Files won't be deleted.");
        bool copy = kept > 0 && hasText;
        if (copy) message += T(" 仅取文字副本会保留完整的原草稿。",
            " Recovering a text copy leaves the original draft intact.");
        var panel = new StackPanel { Spacing = 12, Children = { Text(message,16,true) } };
        var w = Dialog(T("附件已更改或缺失","Attachments changed or missing"),panel,460,330);
        if (Program.Smoke) w.ShowActivated = false;
        var cancel = Do(T("取消","Cancel"), () => w.Close(UnsentAction.Cancel));
        panel.Children.Add(cancel);
        if (kept > 0 || hasText)
            panel.Children.Add(Do(kept > 0 ? T("保留有效附件并恢复","Recover with valid attachments") :
                T("仅取回文字","Recover text only"), () => w.Close(UnsentAction.Recover)));
        else
            panel.Children.Add(Do(T("移除此草稿","Remove this draft"), () => w.Close(UnsentAction.RemoveEmpty)));
        if (copy) panel.Children.Add(Do(T("仅取文字副本","Recover a text copy"), () => w.Close(UnsentAction.CopyText)));
        w.Opened += (_,_) => cancel.Focus();
        w.KeyDown += (_,e) =>
        {
            if (!e.Handled && e.Key == Key.Escape) { e.Handled = true; w.Close(UnsentAction.Cancel); }
        };
        return w.ShowDialog<UnsentAction>(this);
    }

    private static (long Root, string? Digest)[] InspectUnsentFiles(FileReference[] files)
    {
        long remaining = WorkspaceFolder.MaxBytes;
        var observed = new (long Root, string? Digest)[files.Length];
        for (int i = 0; i < files.Length; i++)
        {
            var f = files[i];
            var folder = new WorkspaceFolder(f.Relative == null ? Path.GetDirectoryName(f.Path)! : f.Project);
            if (f.Relative != null && folder.Version != f.Stamp) throw new IOException();
            string relative = f.Relative ?? Path.GetFileName(f.Path);
            string? digest = null;
            try
            {
                var bytes = folder.Read(relative,remaining,CancellationToken.None);
                digest = Utf8Text.Sha256Hex(bytes);
                remaining -= bytes.Length;
            }
            // Only a missing path or a verified digest mismatch can be reviewed.
            catch (IOException ex) when (ex is FileNotFoundException or DirectoryNotFoundException)
            {
                var guard = new WorkspaceGuard(folder.Root);
                if (!WorkspaceFolder.Paths.Equals(guard.Resolve(relative,true),f.Path)) throw;
            }
            if (ProjectGrant.RootStamp(folder.Root) != folder.Version) throw new IOException();
            observed[i] = (folder.Version,digest);
        }
        return observed;
    }

    private void CommitHome(DraftScope from, DraftScope to, UnsentItem? item, UnsentRead? incoming,
        UnsentAction action = UnsentAction.Recover)
    {
        var all = Snapshot();
        bool Here(FileReference f) => WorkspaceFolder.Paths.Equals(f.Project,from.Root);
        var outgoing = all with { Files = all.Files.Where(Here).ToArray() };
        var next = incoming?.Draft ?? new ComposerDraft(ComposerDraft.Home,"",prefs.DefaultMode,0,0,[]);
        var home = next with { Files = all.Files.Where(f => !Here(f)).Concat(next.Files).ToArray() };
        db.ExchangeUnsent(from,to,outgoing,home,item,incoming,action);
        if (action == UnsentAction.RemoveEmpty) return;

        // Publish only after the two slots and the selected workspace committed.
        draftClock.Stop();
        CloseTextFlow();
        textFlow?.Dispose();
        textFlow = null;
        ForgetWorkspaceAttachments(DraftKey);
        homeFiles.Remove(from.Root);
        project = to.Root;
        homeScope = to;
        foreach (var f in next.Files) draftVersions[(DraftKey,f.Path)] = f;
        draftSelections[ComposerDraft.Home] = (next.Start,next.End);
        drafts[ComposerDraft.Home] = (next.Text,next.Files.Select(f => f.Path).ToArray(),next.Mode);
        RestoreEditor();
        draftWriteFailed = false;
        ResetHistory();
        folded.Remove(project);
        LeavePage();
        LayoutApp();
        FocusComposer();
    }
}
