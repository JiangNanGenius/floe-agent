// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;
using Microsoft.Data.Sqlite;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckTranscriptPages(string stage, Action<string, Window?> capture,
        Action<bool, string> check, Func<string, Func<bool>, Task> wait)
    {
        if (!Program.Smoke) throw new InvalidOperationException();
        var task = db.New(T("项目周报", "Project notes"), "", "chat");
        var other = db.New("Second", "", "chat");
        db.Append(other.Id, new("user", "Unrelated"));
        db.Append(task.Id, new("user", "oldest · boundary"));
        db.Append(task.Id, new("assistant", "**First** reply\n\n```txt\nread-only sample\n```"));
        db.Append(task.Id, new("user", "hidden-body", Attachments: new("notes ⟨credential:01234567-0123-0123-0123-0123456789ab⟩", ["scan.txt"])));
        db.Append(task.Id, new("checklist", """{"title":"old","steps":[{"title":"Superseded","status":"completed"}]}"""));
        for (int i = 1; i <= 520; i++)
            db.Append(task.Id, new(i % 2 == 0 ? "assistant" : "user", T($"项目记录 · {i}", $"Project note · {i}")));
        db.Append(task.Id, new("checklist", "{bad"));
        db.Append(task.Id, new("user", "hidden-body-bad", Attachments: new("Damaged", ["broken"])));
        using (var connection = new SqliteConnection(new SqliteConnectionStringBuilder
            { DataSource = Path.Combine(db.DirectoryPath, "desktop.sqlite"), Pooling = false }.ToString()))
        {
            connection.Open();
            using var corrupt = connection.CreateCommand();
            corrupt.CommandText = "UPDATE attachment_summaries SET summary='{' WHERE seq=(SELECT max(seq) FROM messages WHERE owner=@id)";
            corrupt.Parameters.AddWithValue("@id", task.Id);
            check(corrupt.ExecuteNonQuery() == 1, "isolated damaged summary prepared");
        }
        db.Append(task.Id, new("assistant", "latest · boundary"));
        var original = db.History(task.Id);
        var shown = db.DisplayHistory(task.Id);
        var exported = ExportBytes(task, ExportKind.Markdown);
        string markdown = System.Text.Encoding.UTF8.GetString(exported);
        check(markdown.Contains("oldest · boundary") && markdown.Contains("latest · boundary") &&
            markdown.Contains("scan.txt") && !markdown.Contains("hidden-body") && !markdown.Contains("01234567"),
            "full-length Markdown uses the redacted display projection");
        check(db.Threads("hidden-body").Count == 0 && shown.Count == original.Count &&
            shown.All(m => !m.Content.Contains("hidden-body")), "sidebar and export never recover raw attachments");
        Select(task, "");
        input.Text = "Draft";
        input.SelectionStart = 0;
        input.SelectionEnd = 3;
        Button By(string key) => this.GetLogicalDescendants().OfType<Button>().Single(x =>
            AutomationProperties.GetAutomationId(x) == key || AutomationProperties.GetName(x) == key);
        bool Label(string label) => this.GetLogicalDescendants().OfType<TextBlock>().Any(x =>
            x.Inlines is { Count: > 0 } spans
                ? string.Concat(spans.OfType<Avalonia.Controls.Documents.Run>().Select(r => r.Text)) == label
                : x.Text == label);
        TextBox FindBox() => this.GetLogicalDescendants().OfType<TextBox>().Single(t =>
            AutomationProperties.GetName(t) == T("会话内查找", "Find in conversation"));
        void Press(Key key, KeyModifiers modifiers = KeyModifiers.None) => FindBox().RaiseEvent(
            new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = key, KeyModifiers = modifiers });
        bool Hit(string term) => transcript.GetLogicalDescendants().OfType<SelectableTextBlock>().Any(x =>
            x.SelectionEnd - x.SelectionStart == term.Length && x.TranslatePoint(
                x.TextLayout.HitTestTextPosition(x.SelectionStart).Position, scroll) is { } point &&
                point.Y >= 0 && point.Y < scroll.Viewport.Height);
        await wait("latest page", () => mounted.Count == PageSize && scroll.Offset.Y > 0);
        check(!moreRecent && mounted.Keys.Last() == bounds.Last && !Label("oldest · boundary") &&
            Label(T("清单无法读取", "Checklist unavailable")) && Label(T("消息无法读取", "Message unavailable")),
            "bounded tail with damaged records safely marked");
        capture(stage + "-latest", this);
        for (int i = 0; i < 4; i++)
        {
            scroll.Offset = default;
            await Task.Delay(160);
            var anchor = mounted.First();
            double y = anchor.Value.TranslatePoint(default, scroll)!.Value.Y;
            var back = By("history.earlier");
            await PressDesktopButton(back);
            await wait("previous page", () => mounted.Keys.First() < anchor.Key);
            double after = mounted[anchor.Key].TranslatePoint(default, scroll)!.Value.Y;
            check(Math.Abs(after - y) < 2 && mounted.Count <= PageSize * 2, $"page {i} anchor {y:0.0} -> {after:0.0}");
            long first = mounted.Keys.First();
            back.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            check(mounted.Keys.First() == first, "retired page callback ignored");
        }
        capture(stage + "-earlier", this);
        long end = mounted.Keys.Last();
        await PressDesktopButton(By("history.newer"));
        await wait("newer page", () => mounted.Keys.Last() > end);
        check(moreRecent && mounted.Count <= PageSize * 2, "newer direction bounded");
        input.Focus();
        scroll.Offset = new(0, 520);
        await Task.Delay(200);
        var offset = scroll.Offset.Y;
        var marker = mounted.First().Key;
        check(exported.SequenceEqual(ExportBytes(task, ExportKind.Markdown)), "paging leaves exported bytes unchanged");
        live.Text = "streaming";
        TextFlowStreamChanged();
        db.Append(task.Id, new("assistant", "New response"));
        ReadHistory();
        await Task.Delay(300);
        check(input.IsFocused && Math.Abs(offset - scroll.Offset.Y) < 2 && marker == mounted.First().Key &&
            !Label("New response") && !Label("streaming"), "incoming output does not jump or steal draft focus");
        Select(other, "");
        await Task.Delay(180);
        check(!moreRecent && mounted.Count == 1 && Label("Unrelated"), "new task starts independently");
        Select(task, "");
        await Task.Delay(220);
        check(marker == mounted.First().Key && Math.Abs(offset - scroll.Offset.Y) < 2 && input.Text == "Draft",
            "return to prior window, offset and draft");
        LocateInConversation("boundary");
        await wait("oldest hit", () => Label("1 / 2") && Hit("boundary"));
        check(mounted.Keys.First() == bounds.First && Label("oldest · boundary") &&
            !Label("hidden-body") && FindBox().IsFocused, "oldest visible hit across all pages");
        capture(stage + "-oldest", this);
        Press(Key.F3);
        await wait("latest hit", () => Label("2 / 2") && Hit("boundary"));
        check(!moreRecent && mounted.Keys.Last() == bounds.Last, "next hit opens latest page");
        Press(Key.F3, KeyModifiers.Shift);
        await wait("oldest again", () => Label("1 / 2") && Hit("boundary"));
        foreach (var value in new[] { "hidden-body", "01234567", "Superseded", "Unrelated" })
        {
            LocateInConversation(value);
            await wait("hidden input", () => Label("0 / 0"));
            check(Label("0 / 0"), "excluded " + value);
        }
        foreach (var value in new[] { "First reply", "read-only sample", "scan.txt" })
        {
            LocateInConversation(value);
            await wait("visible hit", () => Label("1 / 1") && Hit(value));
            check(Hit(value), "search rendered " + value);
        }
        Press(Key.Escape);
        await Task.Delay(160);
        check(input.Text == "Draft" && input.SelectedText == "Dra", "find preserves unsent draft selection");
        await PressDesktopButton(By(T("最新消息", "Latest message")));
        await wait("jump", () => !moreRecent && scroll.ScrollBarMaximum.Y - scroll.Offset.Y < 2);
        live.Text = string.Join("\n", Enumerable.Repeat("streaming", 30));
        TextFlowStreamChanged();
        await Task.Delay(220);
        check(scroll.ScrollBarMaximum.Y - scroll.Offset.Y < 2, "explicit return resumes stream following");
        await FindInConversation();
        await wait("empty find", () => FindBox().IsFocused);
        Press(Key.Escape);
        check(textFlow is { Reading: false }, "closing an empty find still follows the latest turn");
        LocateInConversation("not-in-this-transcript");
        await wait("no match while following", () => Label("0 / 0"));
        Press(Key.Escape);
        ReadHistory();
        await wait("follow after find", () => !moreRecent && scroll.ScrollBarMaximum.Y - scroll.Offset.Y < 2);
        check(textFlow is { Reading: false } && input.Text == "Draft" && input.SelectedText == "Dra",
            "unmatched find keeps following without changing the draft selection");
        LocateInConversation("boundary");
        Select(other, "");
        await Task.Delay(450);
        check(selected == other && Label("Unrelated") && mounted.Count == 1 && !Label("oldest · boundary"),
            "late search cannot mutate another conversation");
        check(db.History(task.Id).Take(original.Count).SequenceEqual(original) &&
            db.DisplayHistory(task.Id).Count == original.Count + 1, "raw model history and full export remain intact");
        await FindInConversation();
        await wait("second conversation find", () => FindBox().IsFocused);
        db.Append(other.Id, new("assistant", "Subsequent reply"));
        ReadHistory();
        Press(Key.Escape);
        await wait("next reply while finding", () => Label("Subsequent reply") && !moreRecent);
        check(selected == other && mounted.Keys.Last() == bounds.Last && textFlow is { Reading: false },
            "an empty find cannot hide the next reply in the active conversation");
    }
}
