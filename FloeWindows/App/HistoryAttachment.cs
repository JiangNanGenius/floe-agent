// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Media.Imaging;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    // Keep one selectable block per visible name so page search can still locate it.
    private static string FileLabel(string name, string placeholder) =>
        string.IsNullOrWhiteSpace(name) || name.Length > 255 || name.Any(char.IsControl) ||
        name.IndexOfAny(['/', '\\', ':']) >= 0 ? "…" : TaskTitle(name, placeholder);

    private static List<string> UserBlocks(Message m, string value, string placeholder)
    {
        if (m.Attachments is not { Names.Length: > 0 and <= 64 } summary) return [value];
        List<string> blocks = [];
        if (summary.Text.Length > 0) blocks.Add(MaskReferences(summary.Text, placeholder));
        foreach (var name in summary.Names) blocks.Add("▤  " + FileLabel(name, placeholder));
        return blocks;
    }

    private Control AttachmentRow(long seq, AttachmentSummary summary, int index, bool local)
    {
        string name = FileLabel(summary.Names[index], T("[凭据]", "[Credential]"));
        var label = Plain("▤  " + name);
        label.MaxLines = 1;
        label.TextTrimming = TextTrimming.CharacterEllipsis;
        if (!local || selected is not { } owner) return label;
        int version = pageVersion;
        var button = ButtonOf("", () => PreviewAttachment(owner, version, seq, summary, index, name));
        label.Foreground = Accent;
        label.IsHitTestVisible = false;
        button.Content = label;
        button.Padding = new(6, 5);
        button.Background = Surface;
        Hint(button, T("预览附件", "Preview attachment") + " · " + name);
        AutomationProperties.SetAutomationId(button, $"history.attachment.{seq}.{index}");
        return button;
    }

    private async Task PreviewAttachment(Conversation owner, int version, long seq,
        AttachmentSummary summary, int index, string name)
    {
        bool Current() => !OnPage && !TemporaryChatActive && !closing && !Exiting && !updating &&
            selected?.Id == owner.Id && selected.Run == owner.Run && selected.Root == owner.Root &&
            project == owner.Root && version == pageVersion && mounted.TryGetValue(seq, out var row) &&
            row.IsAttachedToVisualTree() && row.IsEffectivelyVisible && db.MaySaveDraft(owner.Id);
        string unavailable = T("未保留可核验的项目原件。", "No verified project original is available.");
        try
        {
            if (!Current()) return;
            var scope = db.InspectorScope(owner);
            var body = GridOf("*", "Auto,*,Auto");
            body.Margin = new(20);
            var title = Place(body, Text(name, 16, true), 0);
            title.MaxLines = 2;
            title.TextTrimming = TextTrimming.CharacterEllipsis;
            var area = Place(body, new ContentControl { Margin = new(0, 14),
                HorizontalContentAlignment = HorizontalAlignment.Stretch,
                VerticalContentAlignment = VerticalAlignment.Stretch }, 0, 1);
            var window = Dialog(T("附件预览", "Attachment preview"), new Border(), 550, 430);
            window.Content = body;
            if (Program.Smoke) window.ShowActivated = false;
            var done = Place(body, Do(T("完成", "Done"), window.Close), 0, 2);
            done.HorizontalAlignment = HorizontalAlignment.Right;
            window.KeyDown += (_,e) => { if (e.Key == Key.Escape) { e.Handled = true; window.Close(); } };
            var cancel = new CancellationTokenSource();
            var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(250) };
            bool Valid()
            {
                try { return !cancel.IsCancellationRequested && Current() && db.InspectorScope(owner) == scope; }
                catch { return false; }
            }
            timer.Tick += (_,_) => { if (!Valid()) window.Close(); };
            Bitmap? image = null;
            void Clear()
            {
                if (cancel.IsCancellationRequested) return;
                timer.Stop();
                cancel.Cancel();
                cancel.Dispose();
                area.Content = null;
                image?.Dispose();
            }
            window.Closed += (_,_) => Clear();
            void Status(string message)
            {
                if (Valid()) area.Content = Text(message);
            }
            async Task Load()
            {
                if (summary.Names.Count(n=>n.Equals(summary.Names[index], StringComparison.OrdinalIgnoreCase)) > 1)
                {
                    Status(T("有同名附件，无法确认原件。", "Duplicate names. The original cannot be identified."));
                    return;
                }
                if (scope == null)
                {
                    Status(T("项目已变更或不可访问。", "The project changed or is unavailable."));
                    return;
                }
                if (db.MessageFile(owner,seq,summary,index) is not { } file) { Status(unavailable); return; }
                Status(T("正在载入…", "Loading…"));
                var token = cancel.Token;
                var doc = await Task.Run(() =>
                {
                    var original = new WorkspaceFolder(owner.Root).Original(file,token);
                    return original.Text is { } content && SensitiveTaskText(content)
                        ? original with { Text = null } : original;
                },token);
                if (!Valid()) return;
                if (db.MessageFile(owner,seq,summary,index) != file) { Status(unavailable); return; }
                if (doc.Image)
                {
                    using var stream = new MemoryStream(doc.Bytes, false);
                    image = new Bitmap(stream);
                    area.Content = new Image { Source = image, Stretch = Stretch.Uniform };
                }
                else if (doc.Text is { } text)
                {
                    const int limit = 32768;
                    var value = text.Length <= limit ? text : text[..limit] + T("\n…（仅预览开头）", "\n… (preview truncated)");
                    area.Content = new ScrollViewer { Content = Plain(TranscriptText(value)) };
                }
                else Status(T("无法安全预览此附件。", "This attachment cannot be previewed safely."));
            }
            try
            {
                var closed = window.ShowDialog(this);
                timer.Start();
                try { await Load(); }
                catch (FileNotFoundException) { Status(T("原件已移动或删除。", "Original moved or deleted.")); }
                catch (DirectoryNotFoundException) { Status(T("原件已移动或删除。", "Original moved or deleted.")); }
                catch (InvalidDataException) { Status(T("原件已变更或无法读取。", "Original changed or unreadable.")); }
                catch (Exception) { Status(unavailable); }
                if (!Valid() && window.IsVisible) window.Close();
                await closed;
            }
            finally { Clear(); }
        }
        catch (Exception) { if (!closing && !Exiting) Notice(unavailable,true); }
    }
}
