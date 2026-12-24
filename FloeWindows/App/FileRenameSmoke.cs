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
    private async Task CheckFileRename(Action<string,Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Active != null || app.Link != null) throw new InvalidOperationException();
        bool zh = prefs.Chinese = Environment.GetEnvironmentVariable("FLOE_TEST_RENAME") == "zh";
        string phase = Environment.GetEnvironmentVariable("FLOE_RENAME_PHASE")!;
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
        string report=T("报价.docx","Quote.docx");
        bool Safe() => input.Text==prompt && input.SelectedText==prompt[1..3] &&
            attachments.SequenceEqual([keep]) && app.Active==null && app.Pending==null;
        string? Title() => Find<TextBlock>("workspace.filename")?.Text;
        string? NoticeText() => Find<TextBlock>("workspace.status")?.Text;
        async Task Preview(string file,bool canRename=true)
        {
            await Wait(file+" listed",()=>Loaded(file));
            List().SelectedIndex=List().Items.IndexOf(file);
            await Wait(file+" loaded",()=>Title()==file && Btn("reload")?.IsEffectivelyVisible==true);
            Check((Btn("rename")?.IsEffectivelyVisible==true)==canRename,"rename availability "+file);
        }
        TControl InDialog<TControl>(string id) where TControl : Control => OwnedWindows.Single()
            .GetLogicalDescendants().OfType<TControl>().Single(c =>
                AutomationProperties.GetAutomationId(c) == "workspace.rename."+id);
        TextBox Entry() => InDialog<TextBox>("name");
        Button Save() => InDialog<Button>("create");
        async Task SubmitName(string name)
        {
            Entry().Text=name;
            await Wait("legal name",()=>Save().IsEnabled);
            await PressDesktopButton(Save());
        }
        async Task CloseDialog() => await Wait("closed",()=>!OwnedWindows.Any() && !transferringWorkspaceFile);
        async Task ChangedTo(string name)
        {
            await CloseDialog();
            await Wait("verified "+name,()=>Title()==name && List().SelectedItem as string==name &&
                Btn("rename")?.IsEffectivelyVisible==true);
            Check(Safe() && (List().IsEffectivelyVisible ?
                List().ContainerFromIndex(List().SelectedIndex)?.IsFocused==true : Btn("rename")!.IsFocused),
                "focus and selection track verified file");
        }
        if (phase=="reopen")
        {
            Check(Safe() && selected?.Title=="Review","restored draft, caret and attachment");
            await ChooseInspectorAction("files");
            await Preview(report);
            Check(Find<TextBox>("document.value")?.Text=="Report draft","renamed Office file reopens");
            capture(stage+"-reopen",this);
            var retired=Btn("rename")!;
            HideInspector();
            foreach (string table in new[]{"device_owners","web_runs"})
            {
                var task=db.New("Other",root,"chat");
                Sql($"INSERT INTO {table}(owner,run) VALUES(@owner,'fixture')",task.Id);
                try
                {
                    Select(task,root);
                    await BrowseWorkspace(root);
                    await Preview(report,false);
                    retired.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                    await Task.Delay(160);
                    Check(!db.MaySaveDraft(task.Id) && !OwnedWindows.Any() && !transferringWorkspaceFile,
                        table+" no stale access");
                    HideInspector();
                }
                finally { Sql($"DELETE FROM {table} WHERE owner=@owner",task.Id); }
            }
            return;
        }
        Select(null,root);
        input.Text="Saved separately";
        await AddPickedFiles([Path.Combine(root,"Saved.txt")]);
        NewFromHome(root);
        Check(db.UnsentChoices(db.DraftScopeFor(root)!).Count==1 && attachments.Count==0,
            "unsent draft independent from active editor");
        var previous=db.New("Earlier",root,"chat");
        Select(previous,root);
        await AddPickedFiles([Path.Combine(root,"Earlier.txt")]);
        input.Text="Earlier draft";
        Check(FlushDraft(),"previous draft saved");
        var review=db.New("Review",root,"chat");
        Select(review,root);
        input.Text=prompt;
        await AddPickedFiles([keep]);
        input.SelectionStart=1;
        input.SelectionEnd=3;
        await Task.Delay(480);
        await PressDesktopButton(space);
        foreach (var file in new[]{"Keep.txt","Earlier.txt","Saved.txt"})
        {
            await Preview(file);
            await Press("rename");
            var expected=file=="Saved.txt"
                ? T("未发送的草稿仍在使用此附件。","An unsent draft still uses this attachment.")
                : T("请先检查草稿并移除此附件。","Check drafts and remove this attachment first.");
            Check(!OwnedWindows.Any() && Safe() && NoticeText()==expected,"protect "+file);
            if (!List().IsEffectivelyVisible) await Press("back");
        }
        await Preview("Report.docx");
        var editor=Find<TextBox>("document.value")!;
        editor.Text="Pending";
        await Press("rename");
        Check(editor.IsFocused && editor.Text=="Pending" && !OwnedWindows.Any() && Safe(),"Office edits protected");
        editor.Text="Report draft";
        await Press("rename");
        await Wait("name",()=>OwnedWindows.Any());
        Check(Entry().SelectedText=="Report" && Entry().Text=="Report.docx" && !Save().IsEnabled,
            "select only stem");
        capture(stage+"-entry",OwnedWindows.Single());
        Entry().Text="Other.exe";
        await Task.Delay(160);
        Check(!Save().IsEnabled,"extension change refused");
        await SubmitName("Other.docx");
        await Wait("conflict",()=>Entry().IsEnabled);
        Check(Entry().SelectedText=="Other.docx" && !Save().IsEnabled,"collision does not overwrite");
        capture(stage+"-conflict",OwnedWindows.Single());
        await SubmitName(report);
        await ChangedTo(report);
        Check(Find<TextBox>("document.value")?.Text=="Report draft","verified document");
        capture(stage+"-renamed",this);
        ReturnToTask();
        await Wait("back",()=>workspaceBrowser==null && selected?.Id==review.Id);
        await ChooseInspectorAction("files");
        await Preview("Notes.md");
        async Task F2()
        {
            var button=Btn("rename")!;
            button.Focus();
            button.RaiseEvent(new KeyEventArgs { RoutedEvent=KeyDownEvent, Key=Key.F2 });
            await Wait("F2",()=>OwnedWindows.Any());
        }
        await F2();
        var oldButton=Save();
        await PressDesktopButton(InDialog<Button>("cancel"));
        await CloseDialog();
        oldButton.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Check(!OwnedWindows.Any() && Safe(),"cancel and stale click");
        var path=Path.Combine(root,"Notes.md");
        var before=File.ReadAllBytes(path);
        await F2();
        try
        {
            File.WriteAllText(path,"different");
            await SubmitName("Wrong.md");
            await Wait("stale source",()=>InDialog<Button>("cancel").IsEnabled);
            Check(!File.Exists(Path.Combine(root,"Wrong.md")) && File.ReadAllText(path)=="different",
                "replaced input not renamed");
            capture(stage+"-stale",OwnedWindows.Single());
            await PressDesktopButton(InDialog<Button>("cancel"));
            await CloseDialog();
        }
        finally { File.WriteAllBytes(path,before); }
        await Press("reload");
        await Wait("reload",()=>Btn("rename")?.IsEffectivelyVisible==true);
        await F2();
        await SubmitName("Updated.md");
        await ChangedTo("Updated.md");
        capture(stage+"-shortcut",this);
        HideInspector();
        Check(Safe() && FlushDraft(),"return retains original task");
        var folder=new WorkspaceFolder(root);
        var parent=WorkspaceTransfer.Destination(folder,".");
        var hash=folder.Preview("Updated.md",CancellationToken.None).Hash;
        int checks=0;
        var cancelled=await WorkspaceTransfer.RenameAsync(folder,"Updated.md",parent,hash,"Wrong.md",
            CancellationToken.None,()=>Interlocked.Increment(ref checks)<2);
        Check(checks==2 && cancelled.State==WorkspaceTransfer.Status.Cancelled,"late revocation blocked");
        var stale=await WorkspaceTransfer.RenameAsync(folder,"Updated.md",parent with { Stamp=parent.Stamp-1 },
            hash,"Wrong.md",CancellationToken.None,()=>true);
        Check(stale.State==WorkspaceTransfer.Status.Changed,"obsolete directory rejected");
        Check(new[]{"Updated.md","../Wrong.md","NUL.md","Changed.exe","x:Wrong.md"}
            .All(n=>!WorkspaceTransfer.ValidRename("Updated.md",n)),"unsafe names refused");
    }
}
#endif
