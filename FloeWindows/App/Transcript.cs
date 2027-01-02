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
    private string ActivityText(Message m)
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
        return "↳  " + label;
    }

    private (string Title, string[] Steps)? ChecklistText(Message m)
    {
        try
        {
            using var doc = System.Text.Json.JsonDocument.Parse(m.Content);
            var plan = doc.RootElement;
            if (!plan.TryGetProperty("title", out var title) || title.GetString() is not { } name ||
                !plan.TryGetProperty("steps", out var steps) || steps.GetArrayLength() is < 1 or > 64) return null;
            var lines = new List<string>();
            foreach (var item in steps.EnumerateArray())
            {
                if (!item.TryGetProperty("title", out var text) || text.GetString() is not { } row ||
                    !item.TryGetProperty("status", out var state)) return null;
                string sign = state.GetString() switch
                {
                    "completed" => "✓", "inProgress" => "●", "blocked" => "!", "cancelled" => "–", _ => "○"
                };
                lines.Add(sign + "  " + TranscriptText(row));
            }
            return (TranscriptText(name), lines.ToArray());
        }
        catch (Exception ex) when (ex is System.Text.Json.JsonException or InvalidOperationException) { return null; }
    }

    // Providers sometimes return a full proxy page (or its truncated prefix).
    // Only project errors, keeping selection, copy and find on the same text.
    private string TranscriptBody(Message message)
    {
        if (message.Role == "error")
        {
            var head = message.Content[..Math.Min(message.Content.Length, 4096)];
            const RegexOptions options = RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.NonBacktracking;
            var page = Regex.Match(head,
                @"\A[\s\uFEFF]*(?:(?:HTTP(?:/[\d.]+)?\s+(?:error\s+)?)?([45]\d\d)\b[^<\r\n]*\s*)?(?:<!doctype\s+html\b|<html(?:\s|>))", options);
            if (page.Success && Regex.IsMatch(head, @"<html(?:\s|>)", options) &&
                Regex.IsMatch(head, @"<(?:head|body|title|/html)(?:\s|>)", options))
            {
                var code = page.Groups[1].Value;
                if (code.Length == 0)
                    code = Regex.Match(head, @"<(?:title|h1|p)>\s*(?:error code:\s*|HTTP\s+)?([45]\d\d)\b", options).Groups[1].Value;
                return T("模型服务请求失败", "Model request failed") + (code.Length == 0 ? "" : $" (HTTP {code})");
            }
        }
        return TranscriptText(message.Content);
    }

    private Control RenderMessage(Message m, bool local, long seq)
    {
        if (m.Role == "unreadable") return Text(T("消息无法读取", "Message unavailable"), 13);
        if (m.Role == "checklist")
        {
            if (ChecklistText(m) is not { } plan) return Text(T("清单无法读取", "Checklist unavailable"), 13);
            var items = new StackPanel { Spacing = 6 };
            items.Children.Add(Text(plan.Title, 15, true));
            foreach (var step in plan.Steps) items.Children.Add(Plain(step));
            return Box(items, PanelColor);
        }
        if (m.Role == "activity")
        {
            var tool = Plain(ActivityText(m));
            tool.Foreground = Muted; tool.FontSize = 14; tool.LineHeight = 22;
            return FoldText(tool, 3);
        }
        var content = TranscriptBody(m);
        var stack = new StackPanel { Spacing = 6 };
        SelectableTextBlock? userText = null;
        if (m.Role == "user")
        {
            var body = new StackPanel { Spacing = 5 };
            if (m.Attachments is { Names.Length: > 0 and <= 64 } summary)
            {
                if (summary.Text.Length != 0)
                {
                    userText = Plain(TranscriptText(summary.Text));
                    body.Children.Add(FoldText(userText, 8));
                }
                for (int i=0; i<summary.Names.Length; i++)
                    body.Children.Add(AttachmentRow(seq, summary, i, local));
            }
            else
            {
                userText = Plain(content);
                body.Children.Add(FoldText(userText, 8));
                if (m.Attachments != null)
                    body.Children.Add(Text(T("附件预览不可用", "Attachment preview unavailable"), 13));
            }
            if (local && userText?.Text is { } visible && (m.Attachments != null ||
                !(visible.Contains("\n--- ") || visible.StartsWith("--- ", StringComparison.Ordinal))))
                Linkify(userText, visible);
            var bubble = Box(body, bubbleFill, 15, 16);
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
            RenderAnswer(answer, content, lines, local && m.Role == "assistant");
            content = string.Join("\n\n", lines);
            stack.Children.Add(answer);
        }
        if (content.Length > 0)
            stack.Children.Add(MessageActions(content, m.Role, m.Role == "user" ? m.Attachments : null, userText, local));
        return stack;
    }
    SelectableTextBlock Plain(string value) => new()
    {
        Text = value,
        TextWrapping = TextWrapping.Wrap,
        FontSize = 16,
        LineHeight = 25,
        Foreground = Ink
    };
    // Use the same credential placeholder for display, selection, copy and reuse.
    string TranscriptText(string content) => MaskReferences(content, T("[凭据]", "[Credential]"));
    private static string MaskReferences(string content, string placeholder) =>
        !content.Contains("⟨credential:", StringComparison.Ordinal) ? content :
        Regex.Replace(content, @"⟨credential:[0-9A-Fa-f-]{36}⟩", placeholder);

    Control FoldText(SelectableTextBlock body, int lines)
    {
        var value = body.Text ?? "";
        if (value.Length <= 64 * lines && value.Count(c => c == '\n') < lines) return body;
        var toggle = new Button
        {
            Background = Brushes.Transparent, BorderThickness = new(0),
            Padding = new(0, 4), Foreground = Accent, FontSize = 14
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
            app.Active == null && app.Pending == null && !app.Stopping && !preparing && !updating &&
            editor.IsEnabled && !editor.IsReadOnly && textFlow?.CanMove == true;
        bool Append(string value)
        {
            if (!CanAppend() || string.IsNullOrWhiteSpace(value) || (legacy && value == text)) return false;
            if (owner == null || !db.MaySaveDraft(owner.Id)) return false;
            if (!TryAppendQuote(Snapshot(),draftMenuVersion,value,status))
            {
                Notice(status.Text ?? DraftFailure,true);
                return false;
            }
            editor.Focus();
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
            TextWrapping = TextWrapping.Wrap, FontSize = 16, Padding = new(14)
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

    // The same projection supplies find and copy. Offscreen messages need no Avalonia controls.
    private List<string> SearchableText(Message message)
    {
        if (message.Role == "unreadable") return [];
        if (message.Role == "checklist") return ChecklistText(message) is { } plan ? [.. plan.Steps] : [];
        if (message.Role == "activity") return [ActivityText(message)];
        var value = TranscriptBody(message);
        if (message.Role == "user") return UserBlocks(message, value, T("[凭据]", "[Credential]"));
        if (message.Role == "error") return [value];
        return AnswerBlocks(value);
    }

    // Shared by find and the task list. No controls or application state on the reader thread.
    internal static List<string> VisibleTaskText(Message message, string placeholder)
    {
        if (message.Role is not ("user" or "assistant")) return [];
        var value = MaskReferences(message.Content, placeholder);
        if (message is { Role: "user", Attachments: null })
        {
            // Older clients embedded text files without an attachment summary.
            if (value.StartsWith("--- ", StringComparison.Ordinal)) return [];
            int edge = value.IndexOf("\n--- ", StringComparison.Ordinal);
            if (edge >= 0) value = value[..edge].TrimEnd();
        }
        if (SensitiveTaskText(value)) return [];
        return message.Role == "user" ? UserBlocks(message, value, placeholder) : AnswerBlocks(value);
    }

    internal static bool SensitiveTaskText(string value) =>
        value.Contains("⟨credential:", StringComparison.OrdinalIgnoreCase) ||
            Regex.IsMatch(value, @"(?i)(?:\b(?:bearer\s+|sk-|gh[pousr]_|AIza)|(?:api[ _-]?key|password|secret|token|密钥|密码)\s*[:=：]|-----BEGIN .*PRIVATE KEY)",
                RegexOptions.NonBacktracking | RegexOptions.CultureInvariant);

    internal static string TaskTitle(string value, string placeholder)
    {
        var title = MaskReferences(value, placeholder);
        return SensitiveTaskText(title) ? placeholder : title;
    }

    private string TaskTitle(string value) => TaskTitle(value, T("[凭据]", "[Credential]"));

    private static List<string> AnswerBlocks(string content)
    {
        List<string> lines = [];
        void Visit(ContainerBlock parent)
        {
            foreach (var block in parent)
            {
                if (block is LinkReferenceDefinitionGroup or LinkReferenceDefinition) continue;
                if (block is ContainerBlock inner) Visit(inner);
                else if (block is LeafBlock leaf)
                {
                    var line = leaf.Inline == null ? leaf.Lines.ToString() :
                        string.Concat(SpanValues(leaf.Inline, false, false).Select(x => x.Value));
                    if (line.Length > 0) lines.Add(line);
                }
            }
        }
        try { Visit(Markdown.Parse(content)); }
        catch (Exception ex) when (ex is ArgumentException or InvalidOperationException or RegexMatchTimeoutException)
        { lines.Clear(); }
        return lines;
    }

    private void RenderAnswer(StackPanel stack, string content, List<string> lines, bool links)
    {
        try { Render(stack, Markdown.Parse(content), lines, links); }
        catch (Exception ex) when (ex is ArgumentException or InvalidOperationException or RegexMatchTimeoutException)
        {
            stack.Children.Clear();
            lines.Clear();
            stack.Children.Add(Text(T("消息无法读取", "Message unavailable"), 13));
        }
    }

    void Render(StackPanel stack, ContainerBlock doc, List<string> lines, bool links)
    {
        foreach (var block in doc)
        {
            // Reference definitions are Markdown metadata, not visible paragraphs.
            if (block is LinkReferenceDefinitionGroup or LinkReferenceDefinition) continue;
            if (block is CodeBlock code)
            {
                var source = TranscriptText(code.Lines.ToString());
                lines.Add(source);
                var view = Plain(""); view.FontFamily = FontFamily.Parse("Cascadia Mono,Consolas,Noto Sans Mono CJK SC,Menlo"); view.FontSize = 13;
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
                Render(child, inner, lines, links);
                stack.Children.Add(inner is ListItemBlock ? RowWithLabel("•", child) : child);
            }
            else if (block is LeafBlock leaf)
            {
                var text = Plain("");
                if (leaf is HeadingBlock h) { text.FontSize = 23 - Math.Min(h.Level, 5); text.FontWeight = FontWeight.Bold; text.LineHeight = 30; }
                if (leaf.Inline == null) text.Text = leaf.Lines.ToString();
                else { text.Inlines!.Clear(); AddSpans(text, leaf.Inline, links); }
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
    private static IEnumerable<(string Value, bool Bold, bool Italic, bool Code, bool Link, string? Target)>
        SpanValues(ContainerInline parent, bool bold, bool italic)
    {
        foreach (var node in parent)
        {
            if (node is ContainerInline group)
            {
                foreach (var part in SpanValues(group, bold || node is EmphasisInline { DelimiterCount: 2 },
                    italic || node is EmphasisInline { DelimiterCount: 1 }))
                    yield return group is LinkInline linked
                        ? (part.Value,part.Bold,part.Italic,part.Code,part.Link,linked.IsImage ? "" : linked.Url ?? "")
                        : part;
                if (group is LinkInline link)
                    yield return (" (" + link.Url + ")", false, false, false, true, link.IsImage ? "" : link.Url ?? "");
                continue;
            }
            var value = node switch
            {
                LiteralInline literal => literal.Content.ToString(),
                LineBreakInline => "\n",
                CodeInline code => code.Content,
                _ => node.ToString() ?? ""
            };
            yield return (value, bold, italic, node is CodeInline, false, node is LiteralInline or AutolinkInline ? null : "");
        }
    }

    void AddSpans(SelectableTextBlock text, ContainerInline parent, bool links)
    {
        Dictionary<Run,string> targets = [];
        foreach (var (value, bold, italic, code, link, target) in SpanValues(parent, false, false))
        {
            var run = new Run(value);
            if (link) run.Foreground = Muted;
            if (bold) run.FontWeight = FontWeight.Bold;
            if (italic) run.FontStyle = FontStyle.Italic;
            if (code) { run.FontFamily = FontFamily.Parse("Cascadia Mono,Consolas,Noto Sans Mono CJK SC,Menlo"); run.Background = Tint; }
            text.Inlines!.Add(run);
            if (links && target != null) targets.Add(run,target);
        }
        if (links) Linkify(text, targets:targets);
    }
}
