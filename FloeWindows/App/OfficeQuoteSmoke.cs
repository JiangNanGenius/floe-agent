// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Microsoft.Data.Sqlite;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckOfficeQuote(Action<string,Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Active != null || app.Link != null) throw new InvalidOperationException();
        bool zh = prefs.Chinese = Environment.GetEnvironmentVariable("FLOE_TEST_OFFICE_QUOTE") == "zh";
        string phase = Environment.GetEnvironmentVariable("FLOE_QUOTE_PHASE")!;
        string stage = zh ? "zh-wide" : "en-compact";
        prefs.Notifications = false;
        prefs.Theme = zh ? "Light" : "Dark";
        Program.ApplyTheme(prefs);
        LayoutApp();
        if (OperatingSystem.IsMacOS()) SystemDecorations = Avalonia.Controls.SystemDecorations.None;
        Width = zh ? 1150 : 740;
        Height = 978;
        await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
        await Task.Delay(300);
        string root = Path.Combine(Path.GetTempPath(), "Studio");
        string keep = Path.Combine(root,"Keep.txt");
        string prompt = T("对照两份资料", "Compare the drafts");
        void Check(bool ok, string label)
        {
            if (!ok) throw new InvalidDataException(label);
            File.AppendAllText(Path.Combine(db.DirectoryPath,phase+".log"), $"PASS {stage} {label}\n");
        }
        async Task Wait(string name, Func<bool> ready)
        {
            for (int i=0; !ready(); i++)
            {
                if (i > 220) throw new TimeoutException(name);
                await Task.Delay(25);
            }
            await Task.Delay(140);
        }
        TControl? Find<TControl>(string name) where TControl : Control => workspaceBrowser?.GetLogicalDescendants()
            .OfType<TControl>().FirstOrDefault(t => AutomationProperties.GetAutomationId(t) == name);
        ListBox List() => Find<ListBox>("workspace.entries")!;
        Button? Btn(string name) => Find<Button>("workspace."+name);
        Task Press(string name) => PressDesktopButton(Btn(name)!);
        bool Loaded(string name) => Find<ListBox>("workspace.entries") is { IsEffectivelyVisible:true } list && list.Items.Contains(name);
        void Sql(string statement)
        {
            using var dbFile = new SqliteConnection(new SqliteConnectionStringBuilder
                { DataSource = Path.Combine(db.DirectoryPath,"desktop.sqlite"), Pooling = false }.ToString());
            dbFile.Open();
            using var cmd = dbFile.CreateCommand();
            cmd.CommandText = statement;
            cmd.ExecuteNonQuery();
        }
        async Task Open()
        {
            await ChooseInspectorAction("files");
            await Wait("root", () => Loaded("Report.docx"));
        }
        string? Status() => Find<TextBlock>("workspace.status")?.Text;
        async Task Preview(string file)
        {
            List().SelectedIndex = List().Items.IndexOf(file);
            await Wait(file, () => Find<TextBox>("document.value")?.IsEffectivelyVisible == true);
        }
        var examples = new[] { ("Report.docx","Report draft\n> 第二行"), ("Costs.xlsx","Cost draft"), ("Plan.pptx","Plan draft") };
        string expected = prompt;
        string Quoted((string File,string Value) doc) => "\n\n" + doc.File + "\n\n> " + doc.Value;
        bool Safe() => input.Text == expected && input.SelectedText == prompt[1..3] && attachments.SequenceEqual([keep]) &&
            app.Active == null && app.Pending == null;
        if (phase == "reopen")
        {
            expected += string.Concat(examples.Select(Quoted));
            Check(Safe() && mode == "chat", "only the visible projection, draft selection, mode and reference survive restart");
            capture(stage+"-reopen",this);
            await Open();
            await Preview("Report.docx");
            var stale = Btn("quote")!;
            var second = db.New("Second",root,"chat");
            Select(second,root);
            input.Text = "Separate draft";
            stale.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await Task.Delay(300);
            Check(input.Text == "Separate draft" && attachments.Count == 0 && db.ReadDrafts().Any(d => d.Text == expected),
                "old action cannot quote into another conversation");
            return;
        }
        var task = db.New(T("引用文档","Quote documents"),root,"chat");
        Select(task,root);
        input.Text = prompt;
        await AddPickedFiles([keep]);
        input.SelectionStart = 1;
        input.SelectionEnd = 3;
        await Task.Delay(480);
        await PressDesktopButton(space);
        await Wait("space", () => Loaded("Report.docx"));
        await Preview("Report.docx");
        Check(Btn("quote") == null && Safe(), "no quoting from detached workspace");
        ReturnToTask();
        await Wait("return", () => workspaceBrowser == null && selected == task);
        foreach (var invalid in new[] { "Long.docx", "Restricted.docx" })
        {
            await Open();
            await Preview(invalid);
            await Press("quote");
            string hint = invalid == "Long.docx"
                ? T("正文过长，无法完整引用。","The full document is too long to quote.")
                : T("没有可安全引用的正文。","No text available to quote safely.");
            await Wait("blocked", () => Status() == hint);
            Check(Safe(), invalid+" cannot leak or truncate");
            HideInspector();
            await Wait("closed", () => workspaceBrowser == null);
        }
        foreach (var example in examples)
        {
            await Open();
            await Preview(example.Item1);
            Check(Btn("quote") is { IsEffectivelyVisible:true, IsEffectivelyEnabled:true } && Safe(), example.Item1+" preview");
            if (example.Item1 == "Report.docx")
            {
                capture(stage+"-preview",this);
                var field = Find<TextBox>("document.value")!;
                field.Text = "Unsaved";
                await Press("quote");
                Check(Safe() && field.Text == "Unsaved" && Status() ==
                    T("请先另存或还原文档修改。","Save a copy or reset your document edits first."), "unsaved edits retained");
                capture(stage+"-unsaved",this);
                await PressDesktopButton(workspaceBrowser!.GetLogicalDescendants().OfType<Button>()
                    .Single(b=> b.Content as string == T("还原","Reset")));
                await Wait("reset", () => field.Text == "Report draft");
                var path = Path.Combine(root,"Report.docx");
                byte[] original = File.ReadAllBytes(path);
                var time = File.GetLastWriteTimeUtc(path);
                try
                {
                    var changed = original.ToArray();
                    changed[changed.Length/2] ^= 1;
                    File.WriteAllBytes(path,changed);
                    File.SetLastWriteTimeUtc(path,time);
                    await Press("quote");
                    await Wait("version", () => Status() == T("原件已变化或不可用，请重新打开。","Source changed or unavailable. Reopen it."));
                    Check(Safe(),"same size and timestamp, different bytes refused");
                    capture(stage+"-changed",this);
                }
                finally { File.WriteAllBytes(path,original); }
                Sql("CREATE TRIGGER no_quote BEFORE INSERT ON composer_drafts BEGIN SELECT RAISE(ABORT,'fixture'); END");
                try
                {
                    await Press("quote");
                    await Wait("storage", () => Status() == DraftFailure);
                    Check(Safe() && db.ReadDrafts().Single(d=>d.Slot==task.Id).Text == prompt, "failed storage leaves the draft intact");
                }
                finally { Sql("DROP TRIGGER no_quote"); }
            }
            var old = Btn("quote")!;
            await Press("quote");
            await Wait("quoted", () => workspaceBrowser == null);
            old.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await Task.Delay(180);
            expected += Quoted(example);
            Check(Safe() && selected == task && input.IsFocused && db.ReadDrafts().Single(d=>d.Slot==task.Id).Text == expected,
                example.Item1+" appended just once, visible fields only, no draft or reference lost");
            capture(stage+"-"+Path.GetExtension(example.Item1)[1..],this);
        }
    }
}
#endif
