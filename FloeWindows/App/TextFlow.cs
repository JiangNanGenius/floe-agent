// SPDX-License-Identifier: MPL-2.0
using Avalonia.Controls.Presenters;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    // UI positions only. Text and attachments still belong to the existing composer.
    private readonly Dictionary<string, (int Start, int End)> draftSelections = [];
    private readonly Dictionary<string, (double Offset, long First, long Last)> readingOffsets = [];
    private TextFlowView? textFlow;

    private Task ExpandComposer()
    {
        textFlow?.Expand();
        return Task.CompletedTask;
    }

    private Task FindInConversation()
    {
        textFlow?.Find();
        return Task.CompletedTask;
    }

    private void CloseTextFlow()
    {
        if (moveDraftDialog?.IsVisible == true) moveDraftDialog.Close(false);
        textFlow?.Leave();
    }
    private void TextFlowHistoryChanged() => textFlow?.Changed(true);
    private void TextFlowStreamChanged() => textFlow?.Changed(false);
    private void LocateInConversation(string query)
    {
        if (!string.IsNullOrWhiteSpace(query)) textFlow?.Find(query.Trim());
    }

    private void BindTextFlow(Grid body)
    {
        textFlow?.Dispose();
        textFlow = new TextFlowView(this, body);
    }

    private sealed partial class TextFlowView : IDisposable
    {
        private readonly Workbench host;
        private readonly string key, textKey;
        private readonly Grid shell;
        private readonly TextBox editor;
        private readonly StackPanel transcript;
        private readonly ScrollViewer viewport;
        private Grid? expanded;
        private Grid? original;
        private double oldMaxHeight;
        private int oldIndex;
        private Control[] suspended = [];
        internal bool CanMove => Current && expanded == null && !Composing(editor) && host.compose.IsVisible;
        private bool disposed;
        private bool Current => !disposed && !host.TemporaryChatActive && host.textFlow == this && host.input == editor &&
            host.DraftKey == key && host.scroll == viewport && !host.Exiting && !host.closing;
        private string T(string zh, string en) => host.T(zh, en);

        internal TextFlowView(Workbench owner, Grid body)
        {
            host = owner;
            key = owner.DraftKey;
            textKey = owner.DraftTextKey;
            shell = owner.shell;
            editor = owner.input;
            editor.ClearSelectionOnLostFocus = false;
            transcript = owner.transcript;
            viewport = owner.scroll;
            if (owner.draftSelections.TryGetValue(textKey, out var range)) Select(range.Start, range.End);
            if (owner.readingOffsets.TryGetValue(key, out var saved))
            {
                reading = saved.Offset;
                ReadingWindow = (saved.First, saved.Last);
            }
            shell.AddHandler(InputElement.KeyDownEvent, Preview, RoutingStrategies.Tunnel);
            InstallFind(body);
        }

        internal bool BlocksFind => expanded != null || Composing(editor) || Composing(query);

        internal static bool Composing(TextBox box) => box.GetVisualDescendants()
            .OfType<TextPresenter>().Any(p => !string.IsNullOrEmpty(p.PreeditText));

        private void Preview(object? sender, KeyEventArgs e)
        {
            if (!Current || e.Handled || host.dismissTaskSearch != null) return;
            if (e.Key is not (Key.Enter or Key.Escape or Key.F3)) return;
            if (host.taskBrowser is { } reader && e.Source is Visual hit &&
                (reader == hit || reader.IsVisualAncestorOf(hit))) return;
            bool inEditor = e.Source == editor || editor.IsKeyboardFocusWithin;
            // If a raw Enter reaches the control while preedit is still visible,
            // leave the composition intact. Native IME events stay with the platform.
            if (e.Key == Key.Enter && ((inEditor && Composing(editor)) ||
                (query.IsKeyboardFocusWithin && Composing(query)) ||
                (inEditor && expanded != null && e.KeyModifiers is KeyModifiers.Control or KeyModifiers.Meta)))
            {
                e.Handled = true;
                return;
            }
            if (expanded != null)
            {
                if (e.Key == Key.Escape && !Composing(editor))
                {
                    e.Handled = true;
                    Collapse(true);
                }
                return;
            }
            if (host.OnPage || !host.conversation.IsVisible || host.selected == null || Composing(editor) || Composing(query)) return;
            if (e.Key == Key.F3 && e.KeyModifiers is KeyModifiers.None or KeyModifiers.Shift)
            {
                e.Handled = true;
                if (bar.IsVisible) Navigate(e.KeyModifiers == KeyModifiers.Shift ? -1 : 1);
                else Find();
            }
        }

        private void Select(int start, int end)
        {
            int length = editor.Text?.Length ?? 0;
            editor.SelectionStart = Math.Clamp(start, 0, length);
            editor.SelectionEnd = Math.Clamp(end, 0, length);
        }

        // Move the existing editor. No detached draft copy, second undo stack or submit handler.
        internal void Expand()
        {
            if (!Current || expanded != null || !host.compose.IsVisible || host.preparing || host.updating ||
                editor.Parent is not Grid parent || Composing(editor)) return;
            EndFind(false);
            var start = editor.SelectionStart;
            var end = editor.SelectionEnd;
            original = parent;
            oldIndex = parent.Children.IndexOf(editor);
            oldMaxHeight = editor.MaxHeight;
            var panel = GridOf("*", "Auto,*");
            expanded = panel;
            panel.Background = host.Surface;
            Grid.SetColumnSpan(panel, shell.ColumnDefinitions.Count);
            var head = Place(panel, GridOf("*,Auto"));
            head.Margin = new(22, 10, 14, 8);
            Place(head, host.Single(host.selected?.Title ?? T("草稿", "Draft"), 15, true));
            Place(head, host.Do(T("完成", "Done"), () => { if (expanded == panel && Current && !Composing(editor)) Collapse(true); }), 1);
            parent.Children.Remove(editor);
            var inset = Place(panel, new Border { Padding = new(24, 10, 24, 24), MaxWidth = 880 }, 0, 1);
            inset.Child = editor;
            editor.MaxHeight = double.PositiveInfinity;
            shell.Children.Add(panel);
            suspended = shell.Children.Where(c => c != panel && c.IsEnabled).ToArray();
            foreach (var child in suspended) child.IsEnabled = false;
            editor.Focus();
            Select(start, end);
        }

        private void Collapse(bool focus)
        {
            if (expanded == null || original == null) return;
            var start = editor.SelectionStart;
            var end = editor.SelectionEnd;
            ((Border)editor.Parent!).Child = null;
            shell.Children.Remove(expanded);
            expanded = null;
            foreach (var child in suspended) child.IsEnabled = true;
            suspended = [];
            editor.MaxHeight = oldMaxHeight;
            original.Children.Insert(Math.Min(oldIndex, original.Children.Count), editor);
            original = null;
            if (focus && Current) host.FocusComposer();
            Select(start, end);
        }

        internal void Leave()
        {
            if (disposed) return;
            Collapse(false);
            EndFind(false);
            if (Current)
            {
                if (string.IsNullOrEmpty(editor.Text)) host.draftSelections.Remove(textKey);
                else host.draftSelections[textKey] = (editor.SelectionStart, editor.SelectionEnd);
                if (reading.HasValue && ReadingWindow is { } window)
                    host.readingOffsets[key] = (reading.Value, window.First, window.Last);
                else host.readingOffsets.Remove(key);
            }
            revision++;
            restoring = false;
        }

        public void Dispose()
        {
            disposed = true;
            debounce.Stop();
            shell.RemoveHandler(InputElement.KeyDownEvent, Preview);
            viewport.ScrollChanged -= Scrolled;
        }
    }
}
