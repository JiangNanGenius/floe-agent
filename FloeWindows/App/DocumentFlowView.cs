// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Controls.Templates;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    // A folder instance lives only for this browser. Drafts never cross browser,
    // conversation, workspace or content revision boundaries.
    private readonly System.Runtime.CompilerServices.ConditionalWeakTable<WorkspaceFolder,
        Dictionary<(string File, string Version), Dictionary<int,string>>> documentDrafts = new();

    private (Control View, Func<Task> Reload) DocumentEditor(WorkspaceFolder folder, string relative,
        WorkspaceFolder.Document opening, DocumentFlow.Preview preview, WorkspaceTransfer.Target? parent,
        CancellationToken token, Func<bool> fresh, Func<bool> authorized,
        Action<WorkspaceFolder.Document,DocumentFlow.Preview,WorkspaceTransfer.OpenVersion> replace,
        Func<DocumentFlow.Copy,Task> followCopy)
    {
        string hash = opening.Hash;
        bool Current() => !token.IsCancellationRequested && fresh();
        DocumentFlow.Conflict? conflict = null;
        (long,long)? revision = null;
        int attempt = 0;
        string? unverified = null;
        bool zh = prefs.Chinese;
        string Label(DocumentFlow.Field field) => field.Section switch {
            DocumentFlow.Region.Body => T("段落 ", "Paragraph ") + field.Location,
            DocumentFlow.Region.Header => T("页眉 ", "Header ") + field.Location,
            DocumentFlow.Region.Footer => T("页脚 ", "Footer ") + field.Location,
            DocumentFlow.Region.Slide => T("幻灯片 ", "Slide ") + field.Location,
            _ => field.Location
        };
        var draftsForFolder = documentDrafts.GetOrCreateValue(folder);
        var key = (relative, hash);
        var pending = draftsForFolder.GetValueOrDefault(key) ?? new Dictionary<int,string>();
        var panel = GridOf("*", "*,Auto,Auto,Auto");
        var list = Place(panel, new ListBox {
            Background = PanelColor, BorderThickness = new(0), ItemsSource = Enumerable.Range(0, preview.Fields.Count).ToList(),
            ItemTemplate = new FuncDataTemplate<int>((i, _) =>
            {
                var f = preview.Fields[i];
                var title = Text(Label(f), 12);
                title.Foreground = Muted;
                var line = Text(f.Value.Length > 256 ? f.Value[..256] + "…" : f.Value);
                line.MaxLines = 2;
                line.TextTrimming = TextTrimming.CharacterEllipsis;
                return new StackPanel { Spacing = 2, Children = { title, line } };
            })
        });
        var editor = Place(panel, new TextBox { Margin = new(0, 8, 0, 4),
            ClearSelectionOnLostFocus = false, TextWrapping = TextWrapping.Wrap, MinHeight = 50, MaxHeight = 110 }, 0, 1);
        var actions = Place(panel, new WrapPanel(), 0, 2);
        var statusLine = Place(panel, Text("", 12), 0, 3);
        statusLine.Foreground = Muted;
        statusLine.Margin = new(0, 5, 0, 0);
        statusLine.MaxLines = 2;
        statusLine.TextTrimming = TextTrimming.CharacterEllipsis;
        bool loading = false, saving = false;
        int active = -1;
        Button save = null!, reset = null!, recover = null!;
        bool anyEditable = !preview.ReadOnly && preview.Fields.Any(f => f.Editable);
        save = ButtonOf(T("另存副本", "Save a Copy"), () => Save(null), true);
        recover = ButtonOf(T("另存我的修改", "Save My Edits Separately"),
            () => conflict is { } observed ? Save(observed) : Task.CompletedTask);
        recover.IsVisible = false;
        AutomationProperties.SetAutomationId(recover, "document.recover");
        reset = Do(T("还原", "Reset"), () => {
            if (!saving && active >= 0 && Current()) editor.Text = preview.Fields[active].Value;
        });
        reset.Margin = new(6, 0, 0, 0);
        actions.Children.Add(save);
        actions.Children.Add(reset);
        actions.Children.Add(recover);
        AutomationProperties.SetAutomationId(list, "document.fields");
        AutomationProperties.SetAutomationId(editor, "document.value");
        AutomationProperties.SetAutomationId(save, "document.save");
        AutomationProperties.SetAutomationId(statusLine, "document.status");
        AutomationProperties.SetName(list, T("文档正文", "Document text"));
        actions.IsVisible = anyEditable;

        void RefreshEdit()
        {
            save.IsEnabled = !saving && pending.Count > 0;
            if (pending.Count == 0) conflict = null;
            recover.IsVisible = conflict != null;
            reset.IsEnabled = !saving && pending.ContainsKey(active);
            statusLine.Text = pending.Count > 0
                ? T($"{pending.Count} 处未保存", $"{pending.Count} unsaved") :
                !anyEditable ? T("只读预览", "Read-only preview") :
                editor.IsReadOnly ? T("此项只读", "Read-only item") :
                active >= 0 && preview.Fields[active].Numeric ? T("数值", "Number") : "";
        }
        list.SelectionChanged += (_, _) => {
            if (!Current() || saving || list.SelectedIndex < 0) return;
            loading = true;
            active = list.SelectedIndex;
            var field = preview.Fields[active];
            editor.IsReadOnly = preview.ReadOnly || !field.Editable;
            if (!editor.IsReadOnly) editor.MaxLength = 8192;
            else editor.MaxLength = 0;
            AutomationProperties.SetName(editor, Label(field));
            editor.Text = pending.GetValueOrDefault(active, field.Value);
            editor.CaretIndex = 0;
            editor.ClearSelection();
            editor.IsUndoEnabled = false;
            editor.IsUndoEnabled = true;
            loading = false;
            RefreshEdit();
        };
        editor.PropertyChanged += (_, change) => {
            if (change.Property != TextBox.TextProperty) return;
            if (loading || saving || active < 0 || !Current() || editor.IsReadOnly) return;
            string value = editor.Text ?? "";
            if (value == pending.GetValueOrDefault(active, preview.Fields[active].Value)) return;
            if (value == preview.Fields[active].Value) pending.Remove(active);
            else
            {
                if (!pending.ContainsKey(active) && (pending.Count >= 100 || draftsForFolder.Values.Sum(set => set.Count) >= 256))
                {
                    loading = true;
                    editor.Text = preview.Fields[active].Value;
                    loading = false;
                    statusLine.Text = T("请先另存已有修改。", "Save existing changes first.");
                    return;
                }
                pending[active] = value;
            }
            if (pending.Count == 0) draftsForFolder.Remove(key);
            else draftsForFolder[key] = pending;
            RefreshEdit();
        };
        async Task Save(DocumentFlow.Conflict? expected, bool reload = false)
        {
            if (!Current() || saving || pending.Count == 0 || !anyEditable || TextFlowView.Composing(editor)) return;
            int start = editor.SelectionStart, end = editor.SelectionEnd;
            string? text = editor.Text;
            var updates = new Dictionary<int,string>(pending);
            bool SameEdits() => !TextFlowView.Composing(editor) && OfficeCopyDelivery.SameEdits(
                attempt,submission,text,editor.Text,updates,pending);
            bool Ready()
            {
                try
                {
                    return Current() && authorized() && revision != null &&
                        revision == db.InspectorRevision() && SameEdits();
                }
                catch (Exception e) when (e is not OutOfMemoryException) { return false; }
            }
            bool OnOwner() => Dispatcher.UIThread.Invoke(Ready);
            saving = true;
            list.IsEnabled = editor.IsEnabled = actions.IsEnabled = false;
            string status = T("已保留编辑。", "Your edits are still here.");
            DocumentFlow.Copy? received = null, saved = null;
            try
            {
                if (expected == null)
                {
                    if (conflict != null && !authorized()) throw new OperationCanceledException();
                    if (unverified != null)
                    {
                        status = T("请先检查目标文件", "Check the destination file first") +
                            (unverified.Length > 0 ? " · " + unverified : "");
                        if (!await Confirm(T("已检查目标文件？","Checked the destination file?"),
                            status + T("。再次保存可能产生另一份副本。"," A new save may create another copy."))) return;
                        if (!Current() || (parent != null && !authorized()) || editor.Text != text) throw new OperationCanceledException();
                        unverified = null;
                    }
                    conflict = null;
                    attempt = submission;
                    revision = null;
                    if (parent != null)
                    {
                        try { revision = db.InspectorRevision(); }
                        catch (Microsoft.Data.Sqlite.SqliteException) { }
                    }
                }
                if (expected != null)
                {
                    if (expected != conflict || !Ready()) throw new OperationCanceledException();
                    bool confirmed = reload
                        ? await Confirm(T("放弃修改并重新读取？","Discard edits and reload?"),
                            T("将读取原件的外部修改，放弃这里未保存的编辑。",
                              "Reloading the original will discard your unsaved edits here."))
                        : await Confirm(T("另存我的修改？","Save my edits separately?"),
                            T("在原文件夹新建副本，以打开时的文档为基础，保留你的修改。不合并外部修改，不覆盖原件。",
                              "Create a new copy in the same folder using the document as opened and your edits. External changes won’t be merged. The original won’t be overwritten."));
                    if (!confirmed) return;
                    if (!Ready() || expected != conflict) throw new OperationCanceledException();
                }
                statusLine.Text = T("正在核对…", "Verifying…");
                if (reload && expected != null)
                {
                    await Task.Run(() => expected.Reload(token,OnOwner,(latest,parsed,version) =>
                        Dispatcher.UIThread.Invoke(() =>
                        {
                            if (!Ready() || expected != conflict) throw new OperationCanceledException();
                            replace(latest,parsed,version);
                            draftsForFolder.Remove(key);
                            pending.Clear();
                        })), token);
                    return;
                }
                received = await Task.Run(() => expected == null
                    ? DocumentFlow.Save(folder,relative,hash,updates,zh,token,() => Dispatcher.UIThread.Invoke(Current))
                    : expected.SaveCopy(updates,zh,token,OnOwner), token);
                if (expected != null ? expected != conflict || !Ready() : !Current() || !SameEdits())
                    throw new DocumentFlow.PublishedUnverified(received.Relative);
                status = T("已另存并核对 · ", "Saved and verified · ") + Path.GetFileName(received.Relative);
                saved = received;
            }
            catch (DocumentFlow.PublishedUnverified error)
            {
                conflict = null;
                unverified = Current() && attempt == submission && (expected == null || Ready())
                    ? Path.GetFileName(error.Relative) : "";
                status = T("副本已写入，内容未确认。再次保存前请先检查目标文件",
                    "Copy written but unverified. Check the destination file before saving again") +
                    (unverified.Length > 0 ? " · " + unverified : "");
            }
            catch (DocumentFlow.Changed change)
            {
                conflict = null;
                status = T("原件再次变化或无法核对。编辑已保留，请重新检查。","Original changed again or could not be verified. Your edits are still here.");
                if (expected == null)
                {
                    status = T("原件有变化。请先记录你的修改，再重新打开原件。","The original changed. Make a note of your edits before reopening it.");
                    if (parent != null && change.Observed is string digest)
                    {
                        try
                        {
                            var detected = await Task.Run(() => DocumentFlow.Conflict.Observe(
                                folder,relative,opening,parent,digest,token,OnOwner),token);
                            if (Ready())
                            {
                                conflict = detected;
                                status = T("原件已更改。「另存我的修改」不合并外部更改。重新读取成功后会放弃当前修改。",
                                    "The original changed. Save My Edits Separately excludes external changes. Reloading discards your edits only if it succeeds.");
                            }
                        }
                        catch (Exception e) when (e is not OutOfMemoryException)
                        { status = T("当前无法另存。请检查原件是否只读以及文件夹权限。修改仍在。","Can’t save a copy. Check whether the original is read-only and review folder access. Your edits are still here."); }
                    }
                }
            }
            catch (InvalidDataException) { status = T("无法核对输入或文档内容，请检查后重试。", "Check the values and document, then retry."); }
            catch (Exception e) when (e is not OutOfMemoryException)
            { status = T("操作未完成，请检查文件和权限。已保留编辑。", "Check the file and permissions. Your edits are still here."); }
            finally
            {
                // Never release a verified conflict copy between clearing the draft
                // and the browser's asynchronous reread of that same destination.
                using var delivery = received;
                saving = false;
                if (Current())
                {
                    if (saved != null)
                    {
                        draftsForFolder.Remove(key);
                        pending.Clear();
                        loading = true;
                        editor.Text = preview.Fields[active].Value;
                        editor.IsUndoEnabled = false;
                        editor.IsUndoEnabled = true;
                        loading = false;
                    }
                    list.IsEnabled = editor.IsEnabled = actions.IsEnabled = true;
                    if (saved == null && editor.Text == text)
                    {
                        editor.SelectionStart = start;
                        editor.SelectionEnd = end;
                    }
                    RefreshEdit();
                    statusLine.Text = status;
                    ToolTip.SetTip(statusLine, status);
                }
                if (saved != null && Current()) await followCopy(saved);
            }
        }
        list.SelectedIndex = pending.Keys.FirstOrDefault();
        return (panel,() =>
        {
            if (conflict is { } observed) return Save(observed,reload:true);
            if (Current() && !saving)
                statusLine.Text = T("当前有未保存的修改。要保留修改，请选「另存副本」。","You have unsaved edits. Choose Save a Copy to keep them.");
            return Task.CompletedTask;
        });
    }
}
