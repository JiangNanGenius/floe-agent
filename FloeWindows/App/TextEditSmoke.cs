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
    private async Task CheckTextEdit(Action<string,Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Active != null || app.Link != null) throw new InvalidOperationException();
        bool zh = prefs.Chinese = Environment.GetEnvironmentVariable("FLOE_TEST_TEXT_EDIT") == "zh";
        string phase = Environment.GetEnvironmentVariable("FLOE_TEXT_EDIT_PHASE")!;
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
        if (!Guid.TryParseExact(Environment.GetEnvironmentVariable("FLOE_TEST_DRAFT_ID"),"N",out var profile) ||
            File.ReadAllText(Path.Combine(Path.GetTempPath(),".text-edit-test")) != profile.ToString("N"))
            throw new InvalidOperationException();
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
        bool Safe() => input.Text==prompt && input.SelectedText==prompt[1..3] &&
            attachments.SequenceEqual([keep]) && app.Active==null && app.Pending==null;
        string? Name() => Find<TextBlock>("workspace.filename")?.Text;
        string? Status() => Find<TextBlock>("workspace.status")?.Text;
        TextBox? Editor() => Find<TextBox>("workspace.text.editor");
        async Task Preview(string file,bool editable=true)
        {
            // The compact Space preview takes over the listing. Go through
            // its real Back button before asking the list to select a row.
            if (inSpace && Find<ListBox>("workspace.entries") is { IsEffectivelyVisible:false } &&
                Btn("back")?.IsEffectivelyVisible == true)
            {
                await Press("back");
                await Wait("visible list after back",()=>List().IsEffectivelyVisible);
                Check(inSpace && Safe(),"compact back retained task before "+file);
            }
            await Wait("list "+file,()=>Loaded(file));
            List().SelectedIndex=List().Items.IndexOf(file);
            await Wait("preview "+file,()=>Name()==file && Btn("reload")?.IsEffectivelyVisible==true);
            Check((Btn("edit")?.IsEffectivelyVisible==true)==editable,"edit availability "+file);
        }
        async Task<TextBox> Edit()
        {
            await Press("edit");
            await Wait("editor focused",()=>Editor()?.IsFocused==true);
            Check(!Btn("text.save")!.IsEnabled && Btn("text.done")!.IsEnabled,"no edits, no write");
            return Editor()!;
        }
        string copy=zh ? "Notes 副本 2.md" : "Notes copy 2.md";
        string second=zh ? "Notes 副本 2 副本.md" : "Notes copy 2 copy.md";
        string path=Path.Combine(root,"Notes.md");
        string updated="第一行\nFinal 🌿\n";
        if (phase=="reopen")
        {
            Check(Safe() && selected?.Title=="Review","restored prompt, selection and attachment");
            await ChooseInspectorAction("files");
            await Preview(copy);
            var reopened=await Edit();
            Check(reopened.Text!.ReplaceLineEndings("\n")==updated,"edited copy reopened");
            capture(stage+"-reopen",this);
            var retired=Btn("text.save")!;
            await Press("text.done");
            HideInspector();
            foreach (string table in new[]{"device_owners","web_runs"})
            {
                var other=db.New("Other",root,"chat");
                Sql($"INSERT INTO {table}(owner,run) VALUES(@owner,'fixture')",other.Id);
                try
                {
                    Select(other,root);
                    await BrowseWorkspace(root);
                    await Preview("Notes.md",false);
                    retired.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                    await Task.Delay(130);
                    Check(!db.MaySaveDraft(other.Id) && Editor()==null && !transferringWorkspaceFile,
                        table+" no edit or stale access");
                    HideInspector();
                }
                finally { Sql($"DELETE FROM {table} WHERE owner=@owner",other.Id); }
            }
            return;
        }
        var review=db.New("Review",root,"chat");
        Select(review,root);
        input.Text=prompt;
        await AddPickedFiles([keep]);
        input.SelectionStart=1;
        input.SelectionEnd=3;
        await Task.Delay(480);
        await PressDesktopButton(space);
        await Preview("Mixed.txt",false);
        await Preview("Large.txt",false);
        await Preview("Run.cmd",false);
        await Preview("Notes.md");
        capture(stage+"-entry",this);
        var editor=await Edit();
        Check(editor.Text!.ReplaceLineEndings("\n")=="第一行\nDraft\n","editor excludes UTF-8 BOM");
        editor.Text=updated;
        editor.SelectionStart=1;
        editor.SelectionEnd=3;
        await Task.Delay(120);
        Check(Btn("text.save")!.IsEnabled && !Btn("text.done")!.IsEnabled && Safe(),"drafts separated");
        capture(stage+"-editing",this);
        var tools = this.GetLogicalDescendants().OfType<Button>()
            .First(b => AutomationProperties.GetAutomationId(b)=="space.tools");
        tools.Focus();
        await PressDesktopButton(tools);
        await Task.Delay(280);
        Check(Editor()==editor && editor.Text==updated && editor.IsFocused && Safe(),"dirty switch to tools blocked");
        if (!List().IsEffectivelyVisible)
        {
            await Press("back");
            Check(Editor()==editor && editor.Text==updated && Safe(),"dirty compact back blocked");
        }
        List().SelectedIndex=List().Items.IndexOf("Keep.txt");
        await Task.Delay(180);
        Check(Editor()==editor && editor.Text==updated && (string?)List().SelectedItem=="Notes.md",
            "dirty selection blocked");
        LayoutApp();
        await Task.Delay(320);
        Check(Editor()==editor && editor.Text==updated && editor.SelectedText==updated[1..3] && Safe(),
            "layout retains both editors");
        var fileBytes=File.ReadAllBytes(path);
        try
        {
            File.WriteAllText(path,"Another writer");
            await Press("text.save");
            await Wait("version mismatch",()=>!transferringWorkspaceFile &&
                Status()==T("原件已变更，已保留编辑。","Original changed. Your edits are still here."));
            Check(editor.Text==updated && editor.IsFocused && File.ReadAllText(path)=="Another writer" &&
                !File.Exists(Path.Combine(root,copy)) && Safe(),"conflict keeps edits and other writer");
            capture(stage+"-changed",this);
            Check(DocumentBlocksQuit() && Safe() && Editor()==editor && editor.Text==updated &&
                File.ReadAllText(path)=="Another writer", "failed text copy blocks exit");
        }
        finally { File.WriteAllBytes(path,fileBytes); }
        await Press("text.reset");
        Check(editor.Text!.ReplaceLineEndings("\n")=="第一行\nDraft\n" && !Btn("text.save")!.IsEnabled,"explicit reset");
        Check(!DocumentBlocksQuit() && Safe(), "explicit reset allows exit");
        editor.Text=updated;
        editor.SelectionStart=updated.IndexOf("Final",StringComparison.Ordinal);
        editor.SelectionEnd=editor.SelectionStart+5;
        var old=Btn("text.save")!;
        await Press("text.save");
        old.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        await Wait("verified sibling",()=>!transferringWorkspaceFile && Name()==copy &&
            Editor() is { IsEffectivelyVisible:true } next && next!=editor && (string?)List().SelectedItem==copy);
        var savedEditor=Editor()!;
        Check(savedEditor.IsFocused && savedEditor.SelectedText=="Final" &&
            !Btn("text.save")!.IsEnabled && Btn("text.done")!.IsEnabled,
            $"continue editing confirmed copy with CRLF selection (focus {FocusManager?.GetFocusedElement()?.GetType().Name}, range {savedEditor.SelectionStart}-{savedEditor.SelectionEnd})");
        Check(Safe() && File.ReadAllBytes(path).SequenceEqual(fileBytes) &&
            File.ReadAllBytes(Path.Combine(root,copy)).SequenceEqual(System.Text.Encoding.UTF8.GetBytes(
                "\uFEFF"+updated.ReplaceLineEndings("\r\n"))),"new sibling tracked, UTF-8 BOM and CRLF preserved");
        capture(stage+"-saved",this);
        string firstPath=Path.Combine(root,copy);
        var firstBytes=File.ReadAllBytes(firstPath);
        savedEditor.Text="Second\nRevision\n";
        try
        {
            File.WriteAllText(firstPath,"Changed independently");
            await Press("text.save");
            await Wait("new baseline mismatch",()=>!transferringWorkspaceFile &&
                Status()==T("原件已变更，已保留编辑。","Original changed. Your edits are still here."));
            Check(Editor()==savedEditor && savedEditor.Text=="Second\nRevision\n" &&
                !File.Exists(Path.Combine(root,second)) && File.ReadAllText(firstPath)=="Changed independently",
                "second edit verifies the copy, not the initial file");
            capture(stage+"-second-conflict",this);
        }
        finally { File.WriteAllBytes(firstPath,firstBytes); }
        savedEditor.CaretIndex=9;
        await Press("text.save");
        await Wait("second verified sibling",()=>Name()==second && !transferringWorkspaceFile &&
            Editor() is { IsEffectivelyVisible:true } next && next!=savedEditor);
        old.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        await Task.Delay(180);
        Check(Editor() is { IsFocused:true, CaretIndex:10 } last && last.Text=="Second\r\nRevision\r\n" &&
            (string?)List().SelectedItem==second && !Btn("text.save")!.IsEnabled && Safe() &&
            File.ReadAllBytes(path).SequenceEqual(fileBytes) && File.ReadAllBytes(firstPath).SequenceEqual(firstBytes),
            $"second copy tracks caret and leaves originals alone (focus {FocusManager?.GetFocusedElement()?.GetType().Name}, caret {Editor()?.CaretIndex})");
        capture(stage+"-continued",this);
        await Press("text.done");
        await Wait("done on copy",()=>Editor()==null && Btn("edit")?.IsEffectivelyVisible==true && Name()==second);
        Check((string?)List().SelectedItem==second && Safe(),"done returns to the second copy preview");
        capture(stage+"-done",this);
        ReturnToTask();
        await Wait("return",()=>workspaceBrowser==null && selected?.Id==review.Id);
        await ChooseInspectorAction("files");
        await Preview("Keep.txt");
        var field=await Edit();
        field.Text="Plain\nLine";
        field.SelectionStart=6;
        field.SelectionEnd=10;
        var key=new KeyEventArgs { RoutedEvent=KeyDownEvent, Key=Key.S,
            KeyModifiers=KeyModifiers.Control|KeyModifiers.Shift, Source=field };
        field.RaiseEvent(key);
        string plain=zh ? "Keep 副本.txt" : "Keep copy.txt";
        await Wait("shortcut",()=>Name()==plain && !transferringWorkspaceFile && Editor() is { IsEffectivelyVisible:true } next && next!=field);
        Check(Editor() is { IsFocused:true,SelectedText:"Line" } && !Btn("text.save")!.IsEnabled,
            "keyboard save follows the LF copy and preserves the range");
        Check(key.Handled && Safe() && File.ReadAllText(keep)=="Keep" &&
            File.ReadAllBytes(Path.Combine(root,plain)).SequenceEqual("Plain\nLine"u8.ToArray()),"shortcut saves LF copy only");
        capture(stage+"-shortcut",this);
        HideInspector();
        Check(Safe() && FlushDraft(),"composer and original attachment intact");
        var folder=new WorkspaceFolder(root);
        var parent=WorkspaceTransfer.Destination(folder,".");
        var doc=folder.Preview("Notes.md",CancellationToken.None);
        async Task Reject(WorkspaceTransfer.Target target,string text,Func<bool> current,string name)
        {
            try
            {
                await WorkspaceTransfer.SaveTextCopyAsync(folder,"Notes.md",doc,target,text,zh,CancellationToken.None,current);
            }
            catch (Exception e) when (e is OperationCanceledException or IOException or InvalidDataException)
            { Check(true,name); return; }
            throw new InvalidDataException(name);
        }
        int hits=0;
        await Reject(parent,updated,()=>Interlocked.Increment(ref hits)<3,"revocation before publish");
        Check(hits==3,"checked at publish");
        await Reject(parent with {Stamp=parent.Stamp-1},updated,()=>true,"wrong folder version");
        await Reject(parent,new string('文',12000),()=>true,"byte limit");
        await Reject(parent,"a\0b",()=>true,"binary not editable");
        Check(WorkspaceTextEdit.Supports(folder.Preview("Boundary.tsv",CancellationToken.None)),"32 KiB inclusive");
        string nested=Path.Combine(root,"Nested");
        string sub=Path.Combine("Nested","Data.txt");
        var nestedTarget=WorkspaceTransfer.Destination(folder,"Nested");
        var nestedDoc=folder.Preview(sub,CancellationToken.None);
        var nestedCopy=await WorkspaceTransfer.SaveTextCopyAsync(folder,sub,nestedDoc,nestedTarget,"New",zh,
            CancellationToken.None,()=>true);
        Check(Path.GetDirectoryName(nestedCopy.Relative)=="Nested" &&
            File.ReadAllText(Path.Combine(root,nestedCopy.Relative))=="New" &&
            File.ReadAllText(Path.Combine(nested,"Data.txt"))=="Old","save stays in original subfolder");
        string moved=Path.Combine(Path.GetTempPath(),profile.ToString("N"));
        Directory.Move(root,moved);
        try
        {
            Directory.CreateDirectory(root);
            File.WriteAllBytes(path,fileBytes);
            await Reject(parent,updated,()=>true,"same name replacement root blocked");
            Check(Directory.GetFiles(root).SequenceEqual([path]),"replacement untouched");
        }
        finally
        {
            File.Delete(path);
            Directory.Delete(root);
            Directory.Move(moved,root);
        }
    }
}
#endif
