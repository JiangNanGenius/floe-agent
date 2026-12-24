// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Microsoft.Data.Sqlite;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckFileDuplicate(Action<string,Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Active != null || app.Link != null) throw new InvalidOperationException();
        bool zh = prefs.Chinese = Environment.GetEnvironmentVariable("FLOE_TEST_DUPLICATE") == "zh";
        string phase = Environment.GetEnvironmentVariable("FLOE_DUPLICATE_PHASE")!;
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
        void Sql(string statement,string owner)
        {
            using var dbFile = new SqliteConnection(new SqliteConnectionStringBuilder
                { DataSource = Path.Combine(db.DirectoryPath,"desktop.sqlite"), Pooling = false }.ToString());
            dbFile.Open();
            using var cmd = dbFile.CreateCommand();
            cmd.CommandText = statement;
            cmd.Parameters.AddWithValue("@owner", owner);
            cmd.ExecuteNonQuery();
        }
        string suffix = T(" 副本"," copy");
        string duplicate = "Report"+suffix+" 3.docx";
        string notes = "Notes"+suffix+".md";
        string? Name() => Find<TextBlock>("workspace.filename")?.Text;
        string? Status() => Find<TextBlock>("workspace.status")?.Text;
        bool Safe() => input.Text == prompt && input.SelectedText == prompt[1..3] &&
            attachments.SequenceEqual([keep]) && app.Active == null && app.Pending == null;
        async Task Preview(string name)
        {
            await Wait("list "+name, () => Loaded(name));
            List().SelectedIndex = List().Items.IndexOf(name);
            await Wait("preview "+name, () => Name() == name && Btn("reload")?.IsEffectivelyVisible == true);
        }
        bool OnCopy(string name) => Name() == name && List().SelectedItem as string == name &&
            Btn("duplicate")?.IsEffectivelyVisible == true && !transferringWorkspaceFile;
        void ClickAgain(Button old) => old.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        if (phase == "reopen")
        {
            Check(Safe() && selected?.Title == "Review","selection and attachment survive restart");
            await ChooseInspectorAction("files");
            await Preview(duplicate);
            Check(Find<TextBox>("document.value")?.Text=="Report draft","reopened copy is readable");
            capture(stage+"-reopen",this);
            var retired = Btn("duplicate")!;
            HideInspector();
            foreach (var table in new[]{"device_owners","web_runs"})
            {
                var other = db.New("Other",root,"chat");
                Sql($"INSERT INTO {table}(owner,run) VALUES(@owner,'fixture')",other.Id);
                try
                {
                    Select(other,root);
                    await BrowseWorkspace(root);
                    await Preview("Report.docx");
                    ClickAgain(retired);
                    await Task.Delay(200);
                    Check(!db.MaySaveDraft(other.Id) && Btn("duplicate")==null && !transferringWorkspaceFile,
                        table+" no duplicate or stale navigation");
                    HideInspector();
                }
                finally { Sql($"DELETE FROM {table} WHERE owner=@owner",other.Id); }
            }
            return;
        }
        var task = db.New("Review",root,"chat");
        Select(task,root);
        input.Text = prompt;
        await AddPickedFiles([keep]);
        input.SelectionStart = 1;
        input.SelectionEnd = 3;
        await Task.Delay(480);
        await PressDesktopButton(space);
        await Wait("space files", () => Loaded("Report.docx"));
        var filter = Find<TextBox>("workspace.files.filter")!;
        filter.Text = "Report.docx";
        await Wait("one matching source", () => List().ItemCount == 1);
        await Preview("Report.docx");
        var field = Find<TextBox>("document.value")!;
        Check(field.Text == "Report draft" && Btn("duplicate")?.IsEffectivelyEnabled == true &&
            Find<Button>("document.save")?.IsEnabled == false && Safe(), "duplicate available without editing");
        capture(stage+"-entry",this);
        field.Text = "Pending";
        await Press("duplicate");
        Check(field.Text == "Pending" && field.IsFocused && !File.Exists(Path.Combine(root,duplicate)) &&
            !transferringWorkspaceFile, "do not discard unsaved edits or copy stale bytes");
        field.Text = "Report draft";
        var stale = Btn("duplicate")!;
        await Press("duplicate");
        ClickAgain(stale);
        await Wait("verified sibling", () => OnCopy(duplicate));
        capture(stage+"-copy",this);
        Check(Find<TextBox>("document.value")?.Text == "Report draft" && filter.Text == "" &&
            (List().IsEffectivelyVisible
                ? List().ContainerFromIndex(List().SelectedIndex)?.IsFocused == true
                : Btn("duplicate")!.IsFocused) && Safe(), $"new sibling selected and focused (focus {FocusManager?.GetFocusedElement()?.GetType().Name}, list {List().IsFocused}, action {Btn("duplicate")?.IsFocused}, filter {filter.Text?.Length??-1}, safe {Safe()})");
        ClickAgain(stale);
        await Task.Delay(240);
        Check(OnCopy(duplicate) && Safe(),"retired action ignored after refresh");
        ReturnToTask();
        await Wait("return",()=>workspaceBrowser == null && selected?.Id==task.Id);
        await ChooseInspectorAction("files");
        await Preview("Notes.md");
        var source = Path.Combine(root,"Notes.md");
        var bytes = File.ReadAllBytes(source);
        try
        {
            File.WriteAllBytes(source,"changed"u8.ToArray());
            await Press("duplicate");
            await Wait("changed",()=>Status()==T("文件已变更，请重新读取。","File changed. Reload before using it."));
            Check(!File.Exists(Path.Combine(root,notes)) && Safe() && Name()=="Notes.md","changed source rejected");
            capture(stage+"-changed",this);
        }
        finally { File.WriteAllBytes(source,bytes); }
        await Press("reload");
        await Wait("reloaded",()=>Btn("duplicate")?.IsEffectivelyVisible==true);
        var keyButton = Btn("duplicate")!;
        keyButton.Focus();
        var key = new KeyEventArgs { RoutedEvent=KeyDownEvent,Key=Key.D,KeyModifiers=KeyModifiers.Control };
        keyButton.RaiseEvent(key);
        await Wait("Ctrl+D",()=>OnCopy(notes));
        Check(key.Handled && File.ReadAllBytes(Path.Combine(root,notes)).SequenceEqual(bytes) &&
            Safe() && selected?.Id==task.Id,"Ctrl+D copies all bytes including truncated tail");
        capture(stage+"-shortcut",this);
        HideInspector();
        Check(Safe() && FlushDraft(),"return to unchanged local draft");
        var folder = new WorkspaceFolder(root);
        var version = folder.Preview("Keep.txt",CancellationToken.None).Hash;
        async Task Reject(string name,string relative,Func<bool> current)
        {
            try { await WorkspaceTransfer.DuplicateAsync(folder,relative,version,zh,CancellationToken.None,current); }
            catch (Exception e) when (e is IOException or OperationCanceledException or UnauthorizedAccessException
                or Link.DeviceFailure or InvalidDataException)
            {
                Check(Safe(),name);
                return;
            }
            throw new InvalidDataException(name);
        }
        int checks = 0;
        await Reject("late revocation rejects staged copy","Keep.txt",()=>Interlocked.Increment(ref checks)<3);
        Check(checks>=3,"scope rechecked before publishing");
        await Reject("parent traversal denied","../Keep.txt",()=>true);
        await Reject("symlink denied","Alias.txt",()=>true);
        await Reject("directory denied","Folder",()=>true);
        await Reject("oversized source denied","Large.bin",()=>true);
        var displaced = root+"-displaced";
        Directory.Move(root,displaced);
        try { await Reject("missing root denied","Keep.txt",()=>true); }
        finally { Directory.Move(displaced,root); }
    }
}
#endif
