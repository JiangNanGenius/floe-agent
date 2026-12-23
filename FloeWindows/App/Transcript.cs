// SPDX-License-Identifier: MPL-2.0
using Avalonia.Controls.Documents;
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
        if (selected == null)
        {
            var welcome = new StackPanel { Spacing = 16, Margin = new(24, 72, 24, 30), MaxWidth = 560 };
            welcome.Children.Add(new Image { Source = LoadLogo(), Width = 66, Height = 66, HorizontalAlignment = HorizontalAlignment.Left });
            welcome.Children.Add(Text(T("今天想完成什么？", "What would you like to do?"), 30, true));
            if (prefs.Current() == null)
            {
                welcome.Children.Add(Text(T("连接模型，开始第一段对话。", "Connect a model to start your first conversation."), 16));
                welcome.Children.Add(ButtonOf(T("添加模型", "Add a model"), SettingsDialog, true));
            }
            else
            {
                var actions = new[] { T("整理一份工作计划", "Make a work plan"), T("梳理项目的目录结构", "Explore this project's structure"), T("检查最近的代码改动", "Review recent code changes") };
                foreach (string action in actions)
                {
                    var button = Do(action, () => { input.Text = action; input.Focus(); input.CaretIndex = action.Length; });
                    button.Background = PanelColor; button.HorizontalAlignment = HorizontalAlignment.Stretch;
                    button.HorizontalContentAlignment = HorizontalAlignment.Left; button.Padding = new(16);
                    welcome.Children.Add(button);
                }
            }
            transcript.Children.Add(welcome); return;
        }
        var messages = db.History(selected.Id);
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
                var label = m.Content switch
                {
                    "user.ask" => T("询问用户", "Question"),
                    "workspace.createFile" => T("创建文件", "Create file"),
                    "workspace.writeFile" => T("替换文件内容", "Replace file contents"),
                    "workspace.applyPatch" => T("应用文件补丁", "Apply file patch"),
                    _ => RuntimeText(m.Content, 240)
                };
                var tool = Text("↳  " + label, 12); tool.Foreground = Muted;
                transcript.Children.Add(tool); continue;
            }
            if (m.Role == "user")
            {
                var bubble = Box(Plain(m.Content), Tint, 15, 16);
                bubble.HorizontalAlignment = HorizontalAlignment.Right; bubble.MaxWidth = 624;
                transcript.Children.Add(bubble);
            }
            else if (m.Role == "error")
            {
                var issue = Plain(m.Content); issue.Foreground = Dark ? Brushes.Salmon : Brushes.Firebrick;
                transcript.Children.Add(Box(issue, PanelColor));
            }
            else
            {
                var stack = new StackPanel { Spacing = 10 };
                stack.Children.Add(Text("Floe", 13, true));
                Render(stack, Markdown.Parse(m.Content));
                transcript.Children.Add(stack);
            }
        }
        live = Plain(""); transcript.Children.Add(live);
        Dispatcher.UIThread.Post(scroll.ScrollToEnd, DispatcherPriority.Loaded);
    }
    SelectableTextBlock Plain(string value) => new()
    {
        Text = value,
        TextWrapping = TextWrapping.Wrap,
        FontSize = 15,
        LineHeight = 23,
        Foreground = Ink
    };
    void Render(StackPanel stack, ContainerBlock doc)
    {
        foreach (var block in doc)
        {
            if (block is CodeBlock code)
            {
                var source = code.Lines.ToString();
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
                var copy = ButtonOf(T("复制", "Copy"), async () => { if (Clipboard != null) await Clipboard.SetTextAsync(source); });
                stack.Children.Add(Box(new StackPanel { Children = { Row(Text((code as FencedCodeBlock)?.Info ?? "Code", 12, true), copy), view } }, PanelColor));
            }
            else if (block is ContainerBlock inner)
            {
                var child = new StackPanel { Spacing = 4, Margin = new(14, 0, 0, 0) };
                Render(child, inner);
                stack.Children.Add(inner is ListItemBlock ? RowWithLabel("•", child) : child);
            }
            else if (block is LeafBlock leaf)
            {
                var text = Plain("");
                if (leaf is HeadingBlock h) { text.FontSize = 23 - Math.Min(h.Level, 5); text.FontWeight = FontWeight.Bold; text.LineHeight = 30; }
                if (leaf.Inline == null) text.Text = leaf.Lines.ToString();
                else { text.Inlines!.Clear(); AddSpans(text, leaf.Inline, false, false); }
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
