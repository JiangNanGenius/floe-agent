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

    private async Task<(Control View, DocumentFlow.Preview? Original)> DocumentPreview(WorkspaceFolder folder, string relative, string hash,
        CancellationToken token, Func<bool> fresh, Func<DocumentFlow.Copy,Task> followCopy)
    {
        bool Current() => !token.IsCancellationRequested && fresh();
        string failure = T("无法读取，文件可能已更改、损坏或不受支持。",
                           "Cannot open this file. It may have changed, be damaged or unsupported.");
        DocumentFlow.Preview preview;
        try
        {
            preview = await Task.Run(() => DocumentFlow.Open(folder, relative, hash, token), token);
        }
        catch (Exception e) when (e is not OutOfMemoryException) { return (Text(failure), null); }
        if (!Current()) return (new Border(), null);
        if (preview.Fields.Count == 0) return (Text(T("没有可预览的正文。", "No visible text to preview.")), null);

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
        Button save = null!, reset = null!;
        bool anyEditable = !preview.ReadOnly && preview.Fields.Any(f => f.Editable);
        save = ButtonOf(T("另存副本", "Save a Copy"), Save, true);
        reset = Do(T("还原", "Reset"), () => {
            if (!saving && active >= 0 && Current()) editor.Text = preview.Fields[active].Value;
        });
        reset.Margin = new(6, 0, 0, 0);
        actions.Children.Add(save);
        actions.Children.Add(reset);
        AutomationProperties.SetAutomationId(list, "document.fields");
        AutomationProperties.SetAutomationId(editor, "document.value");
        AutomationProperties.SetAutomationId(save, "document.save");
        AutomationProperties.SetAutomationId(statusLine, "document.status");
        AutomationProperties.SetName(list, T("文档正文", "Document text"));
        actions.IsVisible = anyEditable;

        void RefreshEdit()
        {
            save.IsEnabled = !saving && pending.Count > 0;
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
        async Task Save()
        {
            if (!Current() || saving || pending.Count == 0 || !anyEditable) return;
            saving = true;
            list.IsEnabled = editor.IsEnabled = actions.IsEnabled = false;
            statusLine.Text = T("正在核对…", "Verifying…");
            var updates = new Dictionary<int,string>(pending);
            string status;
            DocumentFlow.Copy? saved = null;
            try
            {
                var copy = await Task.Run(() => DocumentFlow.Save(folder, relative, hash, updates, zh,
                    token, () => Dispatcher.UIThread.Invoke(Current)), token);
                status = T("已另存并核对 · ", "Saved and verified · ") + Path.GetFileName(copy.Relative);
                saved = copy;
            }
            catch (DocumentFlow.PublishedUnverified error)
            {
                status = T("已写入但未能核对，请检查 ", "Written but could not verify. Check ") + Path.GetFileName(error.Relative);
            }
            catch (DocumentFlow.Changed) { status = T("原件已变化，请重新打开。", "Source changed. Reopen it."); }
            catch (InvalidDataException) { status = T("无法核对输入或文档内容，请检查后重试。", "Check the values and document, then retry."); }
            catch (Exception e) when (e is not OutOfMemoryException)
            { status = T("无法保存，请检查文件和权限。", "Cannot save. Check file and permissions."); }
            if (!Current()) return;
            saving = false;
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
            RefreshEdit();
            statusLine.Text = status;
            ToolTip.SetTip(statusLine, status);
            if (saved != null && Current()) await followCopy(saved);
        }
        list.SelectedIndex = pending.Keys.FirstOrDefault();
        return (panel, preview);
    }
}
