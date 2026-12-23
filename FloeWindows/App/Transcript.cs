// SPDX-License-Identifier: MPL-2.0
using Avalonia.Controls.Documents;
using Avalonia.Input;
using Avalonia.VisualTree;
using Markdig;
using Markdig.Syntax;
using Markdig.Syntax.Inlines;
using System.Text.RegularExpressions;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    void ReadHistory()
    {
        transcript.Children.Clear();
        RefreshPlanPanel();
        RefreshGoalPanel();
        if (selected == null) { live = Plain(""); return; }
        var messages = db.DisplayHistory(selected.Id);
        bool local = db.MaySaveDraft(selected.Id);
        var lastChecklist = messages.LastOrDefault(m => m.Role == "checklist");
        foreach (var m in messages)
        {
            if (m.Role == "checklist")
            {
                if (m != lastChecklist) continue;
                var plan = System.Text.Json.Nodes.JsonNode.Parse(m.Content)!;
                var items = new StackPanel { Spacing = 6 };
                items.Children.Add(Text((string)plan["title"]!, 15, true));
                foreach (var item in plan["steps"]!.AsArray())
                {
                    string sign = (string?)item!["status"] switch { "completed" => "✓", "inProgress" => "●", "blocked" => "!", "cancelled" => "–", _ => "○" };
                    items.Children.Add(Plain(sign + "  " + (string?)item["title"]));
                }
                transcript.Children.Add(Box(items, PanelColor)); continue;
            }
            if (m.Role == "activity")
            {
                var value = TranscriptText(m.Content);
                var label = value switch
                {
                    "delegate" => T("委派子任务", "Delegate subtask"),
                    "delegate.wait" => T("等待子任务", "Wait for subtask"),
                    "plan.submit" => app.ToolLabel(value),
                    "user.ask" => T("询问用户", "Question"),
                    "goal.verify" => T("只读查证目标", "Check goal · Read only"),
                    "workspace.readFile" => T("读取文件", "Read file"),
                    "workspace.createFile" => T("创建文件", "Create file"),
                    "workspace.writeFile" => T("替换文件内容", "Replace file contents"),
                    "workspace.applyPatch" => T("应用文件补丁", "Apply file patch"),
                    _ => value
                };
                var tool = Plain("↳  " + label);
                tool.Foreground = Muted; tool.FontSize = 12; tool.LineHeight = 19;
                transcript.Children.Add(FoldText(tool, 3));
                continue;
            }
            var content = TranscriptText(m.Content);
            var stack = new StackPanel { Spacing = 6 };
            SelectableTextBlock? userText = null;
            if (m.Role == "user")
            {
                userText = Plain(content);
                var bubble = Box(FoldText(userText, 8), Tint, 15, 16);
                bubble.HorizontalAlignment = HorizontalAlignment.Right; bubble.MaxWidth = 624;
                stack.Children.Add(bubble);
            }
            else if (m.Role == "error")
            {
                var issue = Plain(content); issue.Foreground = Dark ? Brushes.Salmon : Brushes.Firebrick;
                stack.Children.Add(Box(FoldText(issue, 6), PanelColor));
            }
            else
            {
                var answer = new StackPanel { Spacing = 10 };
                var lines = new List<string>();
                Render(answer, Markdown.Parse(content), lines);
                content = string.Join("\n\n", lines);
                stack.Children.Add(answer);
            }
            if (content.Length > 0)
                stack.Children.Add(MessageActions(content, m.Role, m.Attachments, userText, local));
            transcript.Children.Add(stack);
        }
        live = Plain(""); transcript.Children.Add(live);
        TextFlowHistoryChanged();
    }
    SelectableTextBlock Plain(string value) => new()
    {
        Text = value,
        TextWrapping = TextWrapping.Wrap,
        FontSize = 15,
        LineHeight = 23,
        Foreground = Ink
    };
    // Use the same credential placeholder for display, selection, copy and reuse.
    string TranscriptText(string content) => !content.Contains("⟨credential:", StringComparison.Ordinal) ? content :
        Regex.Replace(content, @"⟨credential:[0-9A-Fa-f-]{36}⟩", T("[凭据]", "[Credential]"));

    Control FoldText(SelectableTextBlock body, int lines)
    {
        var value = body.Text ?? "";
        if (value.Length <= 64 * lines && value.Count(c => c == '\n') < lines) return body;
        var toggle = new Button
        {
            Background = Brushes.Transparent, BorderThickness = new(0),
            Padding = new(0, 4), Foreground = Accent, FontSize = 12
        };
        void Expand(bool expanded)
        {
            body.MaxLines = expanded ? 0 : lines;
            body.TextTrimming = expanded ? TextTrimming.None : TextTrimming.CharacterEllipsis;
            toggle.Content = expanded ? T("收起", "Show less") : T("展开", "Show more");
        }
        // A wide window may already show the entire message.
        void UpdateToggle() => toggle.IsVisible = body.MaxLines == 0 ||
            body.TextLayout.TextLines.LastOrDefault()?.HasCollapsed == true;
        body.Loaded += (_, _) => UpdateToggle();
        body.SizeChanged += (_, _) => UpdateToggle();
        Expand(false);
        toggle.Click += (_, _) => Expand(body.MaxLines != 0);
        return new StackPanel { Children = { body, toggle } };
    }

    Control MessageActions(string content, string role, AttachmentSummary? summary, SelectableTextBlock? userText, bool local)
    {
        // The display snapshot is the only source. Never load raw history on a click.
        string text = summary == null ? content : TranscriptText(summary.Text);
        bool legacy = summary == null && role == "user" && (content.Contains("\n\n--- ", StringComparison.Ordinal) ||
            content.Contains("\r\n\r\n--- ", StringComparison.Ordinal) || content.StartsWith("--- ", StringComparison.Ordinal));
        var owner = selected;
        var editor = input;
        var more = IconAction("more", T("更多操作", "More actions"), () => Task.CompletedTask);
        bool Current() => editor == input && owner?.Id == selected?.Id && owner?.Run == selected?.Run &&
            !TemporaryChatActive && !OnPage && !closing && !Exiting && more.IsAttachedToVisualTree() && more.IsEffectivelyVisible;
        bool CanAppend() => local && (role is "user" or "assistant") && Current() && !DraftUnavailable &&
            app.Active == null && app.Pending == null && !preparing && !updating && compose.IsVisible;
        bool Append(string value)
        {
            if (!CanAppend() || string.IsNullOrWhiteSpace(value) || (legacy && value == text)) return false;
            var draft = editor.Text ?? "";
            editor.Text = draft.Length == 0 ? value : draft + "\n\n" + value;
            editor.Focus();
            editor.SelectionStart = editor.SelectionEnd = editor.CaretIndex = editor.Text.Length;
            return true;
        }
        var choose = Item(T("选择文本", "Select text"), () =>
            Current() ? SelectTranscriptText(text, legacy, CanAppend, Append) : Task.CompletedTask);
        bool reusable = local && (role is "user" or "assistant") && !legacy && !string.IsNullOrWhiteSpace(text);
        if (reusable && app.Active == null)
            Menu(more, choose, Item(T("添加到草稿", "Add to draft"), () => { Append(text); return Task.CompletedTask; }));
        else Menu(more, choose);

        if (userText != null && text.Length != 0)
        {
            var menu = new ContextMenu();
            string value = "";
            var copy = Item(T("复制", "Copy"), async () =>
            {
                if (!Current() || value.Length == 0) return;
                try { await CopyTranscript(value); }
                catch (Exception) { if (Current()) Notice(CopyFailure, true); }
            });
            var add = Item(T("添加到草稿", "Add to draft"), () => { Append(value); return Task.CompletedTask; });
            menu.Items.Add(copy);
            if (local) menu.Items.Add(add);
            // Snapshot before focus moves to the menu. Exclude the attachment name rows.
            void Prepare()
            {
                int start = Math.Min(userText.SelectionStart, userText.SelectionEnd);
                int end = Math.Max(userText.SelectionStart, userText.SelectionEnd);
                bool range = start != end;
                value = !range ? text : start >= 0 && end <= text.Length ? text[start..end] : "";
                copy.Header = range ? T("复制选区", "Copy selection") : T("复制", "Copy");
                copy.IsEnabled = Current() && value.Length != 0;
                add.Header = range ? T("选区添加到草稿", "Add selection to draft") :
                    string.IsNullOrEmpty(editor.Text) ? T("复用消息", "Reuse message") : T("添加到草稿", "Add to draft");
                add.IsEnabled = CanAppend() && !string.IsNullOrWhiteSpace(value) && (!legacy || value != text);
            }
            menu.Opening += (_, _) => Prepare();
            userText.ContextMenu = menu;
        }
        var actions = Row(TranscriptCopy(text, T("复制整条消息", "Copy message"), Current), more);
        actions.IsVisible = text.Length != 0;
        actions.Spacing = 0;
        actions.HorizontalAlignment = role == "user" ? HorizontalAlignment.Right : HorizontalAlignment.Left;
        return actions;
    }

    Task SelectTranscriptText(string content, bool legacy, Func<bool> canAppend, Func<string, bool> append)
    {
        var editor = new TextBox
        {
            Text = content, IsReadOnly = true, AcceptsReturn = true, ClearSelectionOnLostFocus = false,
            TextWrapping = TextWrapping.Wrap, FontSize = 15, Padding = new(14)
        };
        var window = new Window
        {
            Title = T("选择文本", "Select text"), Icon = Icon, Background = Surface,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            Width = 650, Height = 460, MinWidth = 360, MinHeight = 240
        };
        var body = GridOf("*", "*,Auto");
        body.Margin = new(16);
        Place(body, editor);
        var add = Do(T("添加到草稿", "Add to draft"), () =>
        {
            if (!WholeLegacy() && append(editor.SelectedText ?? "")) { window.Close(); input.Focus(); }
        });
        add.IsVisible = canAppend();
        bool WholeLegacy() => legacy && Math.Abs(editor.SelectionEnd - editor.SelectionStart) == (editor.Text?.Length ?? 0);
        void Enable() => add.IsEnabled = canAppend() && !string.IsNullOrWhiteSpace(editor.SelectedText) && !WholeLegacy();
        editor.PropertyChanged += (_, e) =>
        {
            if (e.Property == TextBox.SelectionStartProperty || e.Property == TextBox.SelectionEndProperty) Enable();
        };
        Enable();
        var controls = Row(Do(T("全选", "Select all"), () => { editor.Focus(); editor.SelectAll(); }),
            add, Do(T("完成", "Done"), window.Close));
        controls.HorizontalAlignment = HorizontalAlignment.Right;
        controls.Margin = new(0, 12, 0, 0);
        Place(body, controls, 0, 1);
        window.Content = body;
        window.Opened += (_, _) => { editor.Focus(); editor.SelectAll(); };
        window.KeyDown += (_, e) => { if (e.Key == Key.Escape) window.Close(); };
        return window.ShowDialog(this);
    }

    string CopyFailure => T("复制失败，请选择文本后重试。", "Couldn’t copy. Select the text and try again.");

    private async Task CopyTranscript(string content)
    {
        if (Program.Smoke) { smokeCopiedText = content; return; }
        if (Clipboard == null) throw new InvalidOperationException();
        await Clipboard.SetTextAsync(content);
    }

    Button TranscriptCopy(string content, string caption, Func<bool>? current = null)
    {
        Control Icon(bool success) => new Viewbox
        {
            Width = 16, Height = 16,
            Child = new Avalonia.Controls.Shapes.Path
            {
                Width = 24, Height = 24, Stroke = success ? Accent : Muted,
                StrokeThickness = 1.8, StrokeJoin = PenLineJoin.Round, StrokeLineCap = PenLineCap.Round,
                Data = Geometry.Parse(success ? "M4 12L10 18L21 6" :
                    "M8 8H21V21H8Z M4 16H3V3H16V4")
            }
        };
        var button = new Button { Content = Icon(false), Padding = new(8), Background = Brushes.Transparent, BorderThickness = new(0) };
        Hint(button, caption);
        bool busy = false;
        button.Click += async (_, _) =>
        {
            if (busy || !button.IsAttachedToVisualTree() || !button.IsEffectivelyVisible || current?.Invoke() == false) return;
            busy = true;
            try
            {
                await CopyTranscript(content);
                if (!button.IsAttachedToVisualTree()) return;
                button.Content = Icon(true);
                Hint(button, T("已复制", "Copied"));
                await Task.Delay(1300);
                button.Content = Icon(false);
                Hint(button, caption);
            }
            catch (Exception)
            {
                if (button.IsAttachedToVisualTree())
                    Notice(CopyFailure, true);
            }
            finally { busy = false; }
        };
        return button;
    }

    void Render(StackPanel stack, ContainerBlock doc, List<string> lines)
    {
        foreach (var block in doc)
        {
            // Reference definitions are Markdown metadata, not visible paragraphs.
            if (block is LinkReferenceDefinitionGroup or LinkReferenceDefinition) continue;
            if (block is CodeBlock code)
            {
                var source = TranscriptText(code.Lines.ToString());
                lines.Add(source);
                var view = Plain(""); view.FontFamily = FontFamily.Parse("Cascadia Mono,Consolas,Menlo"); view.FontSize = 13;
                view.Inlines!.Clear();
                int last = 0;
                foreach (Match m in Regex.Matches(source, @"(?m)//[^\n]*|#[^\n]*|""[^""\n]*""|\b(if|else|return|for|while|func|let|var|const|class|import|using|def|async|await|public|private|void|true|false|null|new|static|function)\b",
                    RegexOptions.NonBacktracking, TimeSpan.FromSeconds(2)))
                {
                    if (last < m.Index) view.Inlines.Add(new Run(source[last..m.Index]));
                    view.Inlines.Add(new Run(m.Value)
                    {
                        Foreground = m.Value[0] switch
                        {
                            '"' or '#' or '/' => Dark ? Brushes.LightGreen : Brushes.DarkGreen,
                            _ => Dark ? Brushes.LightSkyBlue : Blue
                        }
                    });
                    last = m.Index + m.Length;
                    if (last > 64000) break;
                }
                view.Inlines.Add(new Run(source[last..]));
                view.TextWrapping = TextWrapping.NoWrap;
                var header = GridOf("*,Auto", "Auto");
                string? language = (code as FencedCodeBlock)?.Info;
                Place(header, Single(string.IsNullOrWhiteSpace(language) ? T("代码", "Code") : language, 12, true));
                Place(header, TranscriptCopy(source, T("复制代码", "Copy code")), 1);
                var viewport = new ScrollViewer
                {
                    Content = view,
                    HorizontalScrollBarVisibility = Avalonia.Controls.Primitives.ScrollBarVisibility.Auto,
                    VerticalScrollBarVisibility = Avalonia.Controls.Primitives.ScrollBarVisibility.Disabled
                };
                stack.Children.Add(Box(new StackPanel { Spacing = 4, Children = { header, viewport } }, PanelColor));
            }
            else if (block is ContainerBlock inner)
            {
                var child = new StackPanel { Spacing = 4, Margin = new(14, 0, 0, 0) };
                Render(child, inner, lines);
                stack.Children.Add(inner is ListItemBlock ? RowWithLabel("•", child) : child);
            }
            else if (block is LeafBlock leaf)
            {
                var text = Plain("");
                if (leaf is HeadingBlock h) { text.FontSize = 23 - Math.Min(h.Level, 5); text.FontWeight = FontWeight.Bold; text.LineHeight = 30; }
                if (leaf.Inline == null) text.Text = leaf.Lines.ToString();
                else { text.Inlines!.Clear(); AddSpans(text, leaf.Inline, false, false); }
                string visible = text.Inlines is { Count: > 0 } runs
                    ? string.Concat(runs.OfType<Run>().Select(r => r.Text)) : text.Text ?? "";
                if (visible.Length > 0) lines.Add(visible);
                stack.Children.Add(text);
            }
        }
    }
    Grid RowWithLabel(string prefix, Control body)
    {
        var grid = GridOf("Auto,*", "Auto");
        Place(grid, Text(prefix)).VerticalAlignment = VerticalAlignment.Top; Place(grid, body, 1); return grid;
    }
    void AddSpans(SelectableTextBlock text, ContainerInline parent, bool bold, bool italic)
    {
        foreach (var node in parent)
        {
            if (node is ContainerInline group)
            {
                AddSpans(text, group, bold || node is EmphasisInline { DelimiterCount: 2 }, italic || node is EmphasisInline { DelimiterCount: 1 });
                if (group is LinkInline link) text.Inlines!.Add(new Run(" (" + link.Url + ")") { Foreground = Muted });
                continue;
            }
            var value = node switch
            {
                LiteralInline literal => literal.Content.ToString(),
                LineBreakInline => "\n",
                CodeInline code => code.Content,
                _ => node.ToString() ?? ""
            };
            var run = new Run(value);
            if (bold) run.FontWeight = FontWeight.Bold;
            if (italic) run.FontStyle = FontStyle.Italic;
            if (node is CodeInline) { run.FontFamily = FontFamily.Parse("Cascadia Mono,Consolas,Menlo"); run.Background = Tint; }
            text.Inlines!.Add(run);
        }
    }
}
