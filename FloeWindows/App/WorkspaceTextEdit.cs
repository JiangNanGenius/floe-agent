// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using System.Text;

namespace Floe.Windows;

internal static class WorkspaceTextEdit
{
    private const int Limit = 32 * 1024;
    private static readonly UTF8Encoding Utf8 = new(false, true);

    // Never construct an edit from the shortened preview or mix line endings silently.
    internal static bool Supports(WorkspaceFolder.Document doc)
    {
        if (doc.Text is not { } text || doc.Bytes.Length > Limit ||
            Path.GetExtension(doc.Path).ToLowerInvariant() is not
                (".txt" or ".md" or ".markdown" or ".json" or ".log" or ".csv" or ".tsv") ||
            text.Any(c => char.IsControl(c) && c is not ('\r' or '\n' or '\t'))) return false;
        string rest = text.Replace("\r\n","");
        return !rest.Contains('\r') && (!text.Contains('\r') || !rest.Contains('\n'));
    }

    internal static string Body(WorkspaceFolder.Document doc) =>
        doc.Text!.StartsWith('\uFEFF') ? doc.Text[1..] : doc.Text;

    // Avalonia counts UTF-16 offsets in the editor. The saved document
    // may use CRLF even when the pasted text used single LF characters.
    internal readonly record struct Selection(int Start, int End, bool Focus);

    private static string DiskText(WorkspaceFolder.Document doc, string value) =>
        value.Replace("\r\n","\n").Replace('\r','\n').Replace("\n",doc.Text!.Contains("\r\n") ? "\r\n" : "\n");

    internal static Selection SavedSelection(WorkspaceFolder.Document doc, string value, int start, int end, bool focus)
    {
        int Offset(int index) => DiskText(doc,value[..Math.Clamp(index,0,value.Length)]).Length;
        return new(Offset(start),Offset(end),focus);
    }

    internal static byte[] Encode(WorkspaceFolder.Document original, string edited)
    {
        if (!Supports(original) || edited.Length > Limit ||
            edited.Any(c => char.IsControl(c) && c is not ('\r' or '\n' or '\t'))) throw new InvalidDataException();
        var bytes = Utf8.GetBytes((original.Text!.StartsWith('\uFEFF') ? "\uFEFF" : "") + DiskText(original,edited));
        if (bytes.Length > Limit || bytes.AsSpan().SequenceEqual(original.Bytes)) throw new InvalidDataException();
        return bytes;
    }
}

internal sealed partial class Workbench
{
    private Func<bool> EditWorkspaceText(ContentControl view, WrapPanel actions, TextBlock info,
        WorkspaceFolder folder, WorkspaceTransfer.Target parent, string relative, WorkspaceFolder.Document doc,
        CancellationToken token, Func<bool> fresh, Func<bool> current, WorkspaceTextEdit.Selection? position,
        Func<WorkspaceTransfer.VerifiedFile,WorkspaceTextEdit.Selection,Task> follow)
    {
        var previous = view.Content;
        var panel = GridOf("*","*,Auto");
        string original = WorkspaceTextEdit.Body(doc);
        var editor = Place(panel,new TextBox
        {
            Text = original, TextWrapping = TextWrapping.Wrap, AcceptsReturn = true,
            ClearSelectionOnLostFocus = false, VerticalContentAlignment = VerticalAlignment.Top
        });
        AutomationProperties.SetName(editor,Path.GetFileName(relative));
        AutomationProperties.SetAutomationId(editor,"workspace.text.editor");
        var bar = Place(panel,new WrapPanel { Margin = new(0,8,0,0) },0,1);
        bool saving = false;
        bool Active() => !token.IsCancellationRequested && view.Content == panel;
        // Keep dirty tracking local, but recheck the owner before restoring cached content.
        bool Current() => Active() && fresh();
        bool Changed() => (editor.Text ?? "") != original;
        bool Dirty() => Active() && (saving || Changed() || TextFlowView.Composing(editor));
        Button save = null!, reset = null!, done = null!;
        save = ButtonOf(T("另存副本","Save a Copy"), Save,true);
        reset = Do(T("还原","Reset"), () =>
        {
            if (!Current() || saving || TextFlowView.Composing(editor)) return;
            editor.Text = original;
            editor.Focus();
        });
        done = Do(T("完成","Done"), () =>
        {
            if (!Current() || Dirty()) return;
            info.Text = "";
            view.Content = previous;
            actions.IsVisible = actions.IsEnabled = true;
            actions.Children.OfType<Button>().FirstOrDefault(x =>
                AutomationProperties.GetAutomationId(x) == "workspace.edit")?.Focus();
        });
        AutomationProperties.SetAutomationId(save,"workspace.text.save");
        ToolTip.SetTip(save,T("另存副本","Save a Copy")+"  Ctrl+Shift+S");
        AutomationProperties.SetAutomationId(reset,"workspace.text.reset");
        AutomationProperties.SetAutomationId(done,"workspace.text.done");
        bar.Children.Add(save);
        bar.Children.Add(reset);
        bar.Children.Add(done);
        void RefreshEditor()
        {
            editor.IsReadOnly = saving;
            save.IsEnabled = reset.IsEnabled = !saving && Changed();
            done.IsEnabled = !saving && !Changed();
        }
        editor.PropertyChanged += (_,e) =>
        {
            if (e.Property != TextBox.TextProperty || !Active() || saving) return;
            RefreshEditor();
            info.Text = Changed() ? T("未保存","Unsaved") : "";
        };
        editor.KeyDown += async (_,e) =>
        {
            if (e.Handled || !Active() || TextFlowView.Composing(editor) || e.Key != Key.S ||
                e.KeyModifiers != (KeyModifiers.Control | KeyModifiers.Shift)) return;
            e.Handled = true;
            if (save.IsEnabled) await Save();
        };
        actions.IsVisible = actions.IsEnabled = false;
        if (position == null) info.Text = "";
        view.Content = panel;
        RefreshEditor();
        if (position is { } range)
        {
            editor.CaretIndex = Math.Min(original.Length,range.End);
            editor.SelectionStart = Math.Min(original.Length,range.Start);
            editor.SelectionEnd = Math.Min(original.Length,range.End);
        }
        Dispatcher.UIThread.Post(() =>
        {
            if (!Active() || !current() || position is { Focus:false }) return;
            if (position != null && FocusManager?.GetFocusedElement() is { } target && target != editor) return;
            editor.Focus();
        }, DispatcherPriority.Loaded);
        return Dirty;

        async Task Save()
        {
            if (!Active() || saving || !Changed() || transferringWorkspaceFile || TextFlowView.Composing(editor)) return;
            string text = editor.Text ?? "";
            bool Ready() => Active() && current() && (editor.Text ?? "") == text;
            if (!Ready())
            {
                if (!Current()) return;
                info.Text = T("当前无法另存，已保留编辑。","Cannot save a copy now. Your edits are still here.");
                return;
            }
            saving = transferringWorkspaceFile = true;
            RefreshEditor();
            info.Text = T("正在另存…","Saving a copy…");
            try
            {
                var copy = await WorkspaceTransfer.SaveTextCopyAsync(folder,relative,doc,parent,text,prefs.Chinese,
                    token, () => !token.IsCancellationRequested && Dispatcher.UIThread.Invoke(Ready));
                if (!Ready())
                {
                    if (Current()) info.Text = T("已另存 · ","Saved · ") + Path.GetFileName(copy.Relative);
                    return;
                }
                var next = WorkspaceTextEdit.SavedSelection(doc,text,editor.SelectionStart,editor.SelectionEnd,
                    panel.IsKeyboardFocusWithin || FocusManager?.GetFocusedElement() == null);
                view.Content = previous;
                actions.IsVisible = actions.IsEnabled = true;
                await follow(copy,next);
            }
            catch (Exception error) when (error is not OutOfMemoryException)
            {
                if (!Current()) return;
                info.Text = error switch
                {
                    DocumentFlow.Changed => T("原件已变更，已保留编辑。","Original changed. Your edits are still here."),
                    DocumentFlow.PublishedUnverified changed => T("已创建，未能核对 · ","Created but not verified · ") +
                        Path.GetFileName(changed.Relative),
                    InvalidDataException or EncoderFallbackException =>
                        T("请检查文本和大小，最多 32 KB。","Check the text and size. Limit 32 KB."),
                    _ => T("未能另存，请检查文件和权限。","Could not save a copy. Check the file and permissions.")
                };
            }
            finally
            {
                saving = transferringWorkspaceFile = false;
                if (Active()) { RefreshEditor(); if (fresh()) editor.Focus(); }
            }
        }
    }
}
