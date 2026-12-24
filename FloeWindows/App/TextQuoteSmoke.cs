// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Microsoft.Data.Sqlite;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckTextQuote(Action<string,Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Active != null || app.Link != null) throw new InvalidOperationException();
        bool zh = prefs.Chinese = Environment.GetEnvironmentVariable("FLOE_TEST_TEXT_QUOTE") == "zh";
        string phase = Environment.GetEnvironmentVariable("FLOE_TEXT_PHASE")!;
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
            await Wait("root", () => Loaded("Notes.md"));
        }
        string? Status() => Find<TextBlock>("workspace.status")?.Text;
        async Task<SelectableTextBlock> Preview(string file)
        {
            await Open();
            List().SelectedIndex = List().Items.IndexOf(file);
            await Wait(file, () => Btn("quote")?.IsEffectivelyVisible == true);
            return Find<ContentControl>("workspace.preview")!.GetLogicalDescendants().OfType<SelectableTextBlock>().Single();
        }
        string expected = prompt;
        const string full = "\n\nNotes.md\n\n> Line 1\n> \n> 第二行\n> Final";
        const string section = "\n\nLarge.txt\n\n> Select here";
        const string literal = "\n\n第二行";
        bool Safe() => input.Text == expected && input.SelectedText == prompt[1..3] && attachments.SequenceEqual([keep]) &&
            app.Active == null && app.Pending == null;
        if (phase == "reopen")
        {
            expected += full + section + literal;
            Check(Safe() && mode == "chat", "attributed body, excerpt and raw insertion preserved across restart");
            capture(stage+"-reopen",this);
            await Preview("Notes.md");
            var stale = Btn("quote")!;
            var second = db.New("Second",root,"chat");
            Select(second,root);
            input.Text = "Separate draft";
            stale.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await Task.Delay(300);
            Check(input.Text == "Separate draft" && attachments.Count == 0 && db.ReadDrafts().Any(d => d.Text == expected),
                "stale action cannot affect a different task");
            return;
        }
        var task = db.New(T("引用文本","Quote text"),root,"chat");
        Select(task,root);
        input.Text = prompt;
        await AddPickedFiles([keep]);
        input.SelectionStart = 1;
        input.SelectionEnd = 3;
        await Task.Delay(480);
        await PressDesktopButton(space);
        await Wait("space", () => Loaded("Notes.md"));
        List().SelectedIndex = List().Items.IndexOf("Notes.md");
        await Wait("plain preview", () => Btn("reload")?.IsEffectivelyVisible == true);
        Check(Btn("quote") == null && Btn("insert") == null && Safe(), "space cannot modify a task");
        ReturnToTask();
        await Wait("return", () => workspaceBrowser == null && selected == task);
        await Open();
        List().SelectedIndex = List().Items.IndexOf("Invalid.txt");
        await Wait("invalid encoding", () => Status() ==
            T("文件已更改、受限、损坏或过大。请刷新后重试。","Item changed, restricted, damaged or too large. Refresh and try again."));
        Check(Btn("quote") == null && Btn("insert") == null && Safe(), "malformed UTF-8 cannot be quoted");
        HideInspector();
        await Wait("closed invalid", () => workspaceBrowser == null);
        await Preview("Restricted.txt");
        await Press("quote");
        await Wait("blocked", () => Status() == T("没有可安全引用的正文。","No text available to quote safely."));
        Check(Safe(), "sensitive source not quoted");
        HideInspector();
        await Wait("closed", () => workspaceBrowser == null);
        await Preview("Notes.md");
        capture(stage+"-preview",this);
        var path = Path.Combine(root,"Notes.md");
        var original = File.ReadAllBytes(path);
        try
        {
            var replaced = original.ToArray();
            replaced[0] ^= 1;
            File.WriteAllBytes(path,replaced);
            await Press("quote");
            await Wait("version", () => Status() == T("原件已变化或不可用，请重新打开。","Source changed or unavailable. Reopen it."));
            Check(Safe(),"changed file not quoted");
        }
        finally { File.WriteAllBytes(path,original); }
        Sql("CREATE TRIGGER no_quote BEFORE INSERT ON composer_drafts BEGIN SELECT RAISE(ABORT,'fixture'); END");
        try
        {
            await Press("quote");
            await Wait("storage", () => Status() == DraftFailure);
            Check(Safe() && db.ReadDrafts().Single(d=>d.Slot==task.Id).Text == prompt, "failed storage preserves draft");
        }
        finally { Sql("DROP TRIGGER no_quote"); }
        async Task Append(string action,string addition,string label)
        {
            var button = Btn(action)!;
            await Press(action);
            await Wait(label, () => workspaceBrowser == null);
            button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await Task.Delay(180);
            expected += addition;
            Check(Safe() && selected == task && input.IsFocused && db.ReadDrafts().Single(d=>d.Slot==task.Id).Text == expected,label);
            capture(stage+"-"+label,this);
        }
        await Append("quote",full,"whole");
        var block = await Preview("Large.txt");
        await Press("quote");
        Check(Safe() && block.Text?.Length == 32767 && Status() == T("请选择不超过 32 KB 的正文。","Select up to 32 KB of text."),
            "truncated preview refused as a whole");
        await Press("insert");
        Check(Safe() && Status() == T("请先选取不超过 32,768 个字符。","Select up to 32,768 characters first."),
            "raw insertion retains its character limit");
        void SelectText(SelectableTextBlock target,string text,string action)
        {
            target.Focus();
            target.SelectionStart = target.Text!.IndexOf(text,StringComparison.Ordinal);
            target.SelectionEnd = target.SelectionStart + text.Length;
            Check(target.SelectedText == text, "explicit range for "+action);
            Btn(action)!.Focus();
            Check(target.SelectedText == text && Btn(action)!.IsFocused, "range survives focus transfer for "+action);
            capture(stage+"-selection-"+action,this);
        }
        SelectText(block,"Select here","quote");
        await Append("quote",section,"range");
        block = await Preview("Notes.md");
        SelectText(block,"第二行","insert");
        await Append("insert",literal,"literal");
        await Preview("Letters.txt");
        await Press("quote");
        Check(Safe() && Status() == T("请选择不超过 32 KB 的正文。","Select up to 32 KB of text."),
            "multibyte content just over the byte limit refused");
        HideInspector();
    }
}
#endif
