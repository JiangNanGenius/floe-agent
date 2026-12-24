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
    private async Task CheckNewFolder(Action<string,Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Active != null || app.Link != null) throw new InvalidOperationException();
        bool zh = prefs.Chinese = Environment.GetEnvironmentVariable("FLOE_TEST_NEW_FOLDER") == "zh";
        string phase = Environment.GetEnvironmentVariable("FLOE_NEW_FOLDER_PHASE")!;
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
        string root = Path.Combine(Path.GetTempPath(),"Alpha","Studio");
        string otherRoot = Path.Combine(Path.GetTempPath(),"Beta","Studio");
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
        string leaf = T("新资料","Research");
        bool Safe() => input.Text == prompt && input.SelectedText == prompt[1..3] &&
            attachments.SequenceEqual([keep]) && app.Active == null && app.Pending == null;
        string? Trail() => Find<TextBlock>("workspace.relative")?.Text;
        TextBox Filter() => Find<TextBox>("workspace.files.filter")!;
        TControl InDialog<TControl>(string id) where TControl : Control => OwnedWindows.Single()
            .GetLogicalDescendants().OfType<TControl>().Single(c =>
                AutomationProperties.GetAutomationId(c) == "workspace.newFolder."+id);
        TextBox Entry() => InDialog<TextBox>("name");
        Button Create() => InDialog<Button>("create");
        string? Message() => InDialog<TextBlock>("message").Text;
        static void Keypress(Control sender,Key key,KeyModifiers mods=KeyModifiers.None) =>
            sender.RaiseEvent(new KeyEventArgs { RoutedEvent=KeyDownEvent,Key=key,KeyModifiers=mods });
        async Task Start(bool keyboard=false)
        {
            if (keyboard)
            {
                Filter().Focus();
                Keypress(Filter(),Key.N,KeyModifiers.Control|KeyModifiers.Shift);
            }
            else await Press("newFolder");
            await Wait("new folder picker",()=>OwnedWindows.Count==1);
            Check(!OwnedWindows.Single().ShowActivated && !Create().IsEnabled && Entry().IsFocused &&
                InDialog<TextBlock>("location").Text!.Contains("Alpha/Studio") && Safe(),"scoped blank dialog");
        }
        async Task Enter(string value)
        {
            Entry().Text = value;
            await Wait("valid name",()=>Create().IsEnabled);
            await PressDesktopButton(Create());
        }
        async Task ClosedDialog() => await Wait("dialog closed",()=>OwnedWindows.Count==0 && !transferringWorkspaceFile);
        if (phase == "reopen")
        {
            Check(Safe() && selected?.Title == "Review","draft and selection survive restart");
            await ChooseInspectorAction("files");
            await Wait("new folder persisted",()=>Loaded(leaf+"/"));
            Check(Loaded("Folder/") && Btn("newFolder")?.IsEffectivelyVisible==true,"created folders listed after restart");
            capture(stage+"-reopen",this);
            var old = Btn("newFolder")!;
            HideInspector();
            foreach (string table in new[]{"device_owners","web_runs"})
            {
                var task = db.New("Other",root,"chat");
                Sql($"INSERT INTO {table}(owner,run) VALUES(@owner,'fixture')",task.Id);
                try
                {
                    Select(task,root);
                    await BrowseWorkspace(root);
                    await Wait("restricted list",()=>Loaded("Folder/"));
                    old.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                    await Task.Delay(160);
                    Check(!db.MaySaveDraft(task.Id) && Btn("newFolder")?.IsEffectivelyVisible!=true &&
                        !OwnedWindows.Any() && !transferringWorkspaceFile,table+" no create or stale access");
                    HideInspector();
                }
                finally { Sql($"DELETE FROM {table} WHERE owner=@owner",task.Id); }
            }
            return;
        }
        RememberWorkspace(otherRoot);
        var review = db.New("Review",root,"chat");
        Select(review,root);
        LoadThreads();
        input.Text=prompt;
        await AddPickedFiles([keep]);
        input.SelectionStart=1;
        input.SelectionEnd=3;
        await Task.Delay(500);
        await PressDesktopButton(space);
        await Wait("files",()=>Loaded("Keep.txt") && Btn("newFolder")?.IsEffectivelyVisible==true);
        Check(HistoryProject(root)=="Alpha/Studio" && HistoryProject(otherRoot)=="Beta/Studio" && Safe(),
            "same project leaf distinguished without changing draft");
        capture(stage+"-entry",this);
        var rootPicker=this.GetLogicalDescendants().OfType<Button>()
            .Single(b => AutomationProperties.GetAutomationId(b)=="space.roots");
        await PressDesktopButton(rootPicker);
        var menu=(MenuFlyout)rootPicker.Flyout!;
        await Wait("roots",()=>menu.IsOpen);
        Check(menu.Items.OfType<MenuItem>().Select(i=>i.Header as string).Order().SequenceEqual(
            new[]{"Alpha/Studio","Beta/Studio"}),"local picker labels are distinct");
        menu.Hide();
        await Task.Delay(140);
        List().SelectedIndex=List().Items.IndexOf("Report.docx");
        await Wait("edit",()=>Find<TextBox>("document.value")?.Text=="Report draft");
        var editor=Find<TextBox>("document.value")!;
        editor.Text="Pending";
        editor.Focus();
        Keypress(editor,Key.N,KeyModifiers.Control|KeyModifiers.Shift);
        await Task.Delay(150);
        if (Btn("newFolder")?.IsEffectivelyVisible == true) await Press("newFolder");
        Check(editor.IsFocused && editor.Text=="Pending" && Safe() && !OwnedWindows.Any() &&
            !transferringWorkspaceFile,"dirty Office editor retained");
        capture(stage+"-protected",this);
        await PressDesktopButton(workspaceBrowser!.GetLogicalDescendants().OfType<Button>()
            .First(b => b.Content as string == T("还原","Reset")));
        if (!List().IsEffectivelyVisible) await Press("back");
        await Wait("files after reset",()=>Loaded("Folder/"));
        Filter().Text="Keep";
        await Wait("filter",()=>List().ItemCount==1);
        await Start();
        Entry().Text="Cancelled";
        await Wait("cancel ready",()=>Create().IsEnabled);
        var retired=Create();
        Keypress(Entry(),Key.Escape);
        await ClosedDialog();
        retired.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Check(Loaded("Keep.txt") && Filter().Text=="Keep" && !Directory.Exists(Path.Combine(root,"Cancelled")) &&
            Safe(),"Escape preserves filter and stale submission blocked");
        Filter().Clear();
        await Wait("all files",()=>Loaded("Folder/"));
        await Start();
        Entry().Text="../bad";
        await Task.Delay(150);
        Check(!Create().IsEnabled && Message()?.Length>0,"invalid input remains editable");
        foreach (string collision in new[]{"Keep.txt","Folder"})
        {
            await Enter(collision);
            await Wait("collision",()=>Entry().IsEnabled && Message()==T("该名称已被使用。","Name already in use."));
            Check(Entry().IsFocused && Entry().SelectedText==collision && !Create().IsEnabled,"retry without overwrite "+collision);
        }
        capture(stage+"-conflict",OwnedWindows.Single());
        await Enter(leaf);
        await ClosedDialog();
        await Wait("new directory",()=>Trail()==leaf && Filter().IsEffectivelyVisible);
        Check(Directory.Exists(Path.Combine(root,leaf)) && !Directory.Exists(Path.Combine(otherRoot,leaf)) &&
            List().ItemCount==0 && Safe(),"opens empty child in exact project");
        capture(stage+"-created",this);
        await Start();
        var dir=Path.Combine(root,leaf);
        Directory.Move(dir,dir+"-held");
        try
        {
            await Enter("Wrong");
            await Wait("missing parent",()=>InDialog<Button>("cancel").IsEnabled && !Entry().IsEnabled);
            Check(Message()!.Contains(T("无法创建","Cannot create")) && !Directory.Exists(dir),
                "removed parent never recreated");
            capture(stage+"-unavailable",OwnedWindows.Single());
            await PressDesktopButton(InDialog<Button>("cancel"));
            await ClosedDialog();
            Check(Trail()==leaf && Safe(),"failed submission returns to original directory");
        }
        finally { Directory.Move(dir+"-held",dir); }
        ReturnToTask();
        await Wait("back",()=>workspaceBrowser==null && selected?.Id==review.Id);
        await ChooseInspectorAction("files");
        await Wait("inspector",()=>Loaded("Folder/"));
        List().SelectedIndex=List().Items.IndexOf("Folder/");
        Button? Open() => workspaceBrowser!.GetLogicalDescendants().OfType<Button>()
            .FirstOrDefault(b=>b.Content as string == T("打开文件夹","Open Folder"));
        await Wait("folder",()=>Open()!=null);
        await PressDesktopButton(Open()!);
        await Wait("inside",()=>Trail()=="Folder" && Filter().IsEffectivelyVisible);
        await Start(true);
        Check(InDialog<TextBlock>("location").Text!.EndsWith("/Folder"),"shortcut scoped to opened folder");
        Entry().Text=leaf;
        await Wait("enter",()=>Create().IsEnabled);
        Keypress(Entry(),Key.Enter);
        await ClosedDialog();
        await Wait("nested",()=>Trail()==Path.Combine("Folder",leaf) && Filter().IsEffectivelyVisible);
        Check(Directory.Exists(Path.Combine(root,"Folder",leaf)) && Safe(),"nested Ctrl+Shift+N and Enter");
        capture(stage+"-nested",this);
        await Press("root");
        await Wait("back to root",()=>Loaded("Folder/"));
        HideInspector();
        Check(Safe() && FlushDraft(),"return to original conversation");
        var folder = new WorkspaceFolder(root);
        var parent = WorkspaceTransfer.FolderIdentity(folder,"Folder")!;
        Check(new[]{""," ",".hidden","..","../escape","C:temp","a/b",@"a\b","NUL.txt","CON","LPT1","a.",
            "x ","\t",new string('稿',86)}.All(n=>!WorkspaceTransfer.FolderName(n)),"reject unsafe and reserved names");
        int calls=0;
        var late=await WorkspaceTransfer.CreateFolderAsync(folder,parent,"Late",CancellationToken.None,
            ()=>Interlocked.Increment(ref calls)<3);
        Check(calls==3 && late.State==WorkspaceTransfer.Status.Cancelled,"late revocation before create");
        var oldParent=Path.Combine(root,"Folder");
        Directory.Move(oldParent,oldParent+"-held");
        try
        {
            var missing=await WorkspaceTransfer.CreateFolderAsync(folder,parent,"Missing",CancellationToken.None,()=>true);
            Check(missing.State!=WorkspaceTransfer.Status.Created && !Directory.Exists(oldParent),"missing parent not recreated");
            Directory.CreateDirectory(oldParent);
            var changed=await WorkspaceTransfer.CreateFolderAsync(folder,parent,"Wrong",CancellationToken.None,()=>true);
            Check(changed.State==WorkspaceTransfer.Status.Changed && !Directory.EnumerateFileSystemEntries(oldParent).Any(),
                "replaced parent rejected");
            Directory.Delete(oldParent);
        }
        finally { Directory.Move(oldParent+"-held",oldParent); }
        Check(WorkspaceTransfer.FolderIdentity(folder,"Alias")==null && Safe(),"linked directory denied");
    }
}
#endif
