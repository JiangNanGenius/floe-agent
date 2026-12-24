// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;
using Floe.Windows.Host;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckChanges(int port,Action<string,Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Link != null || app.Active != null) throw new InvalidOperationException();
        bool reopen=Environment.GetEnvironmentVariable("FLOE_CHANGES_REOPEN")=="1";
        prefs.Chinese=!reopen;
        prefs.Notifications=false;
        prefs.Models.Add(new("fixture","Studio",$"http://127.0.0.1:{port}/v1","fixture","chat"));
        prefs.Selected="fixture";
        if (OperatingSystem.IsMacOS()) SystemDecorations=Avalonia.Controls.SystemDecorations.None;
        Width=reopen?740:1150; Height=978;
        string root=Directory.CreateDirectory(Path.Combine(db.DirectoryPath,"A","Studio")).FullName;
        string other=Directory.CreateDirectory(Path.Combine(db.DirectoryPath,"B","Studio")).FullName;
        const string name="local-auto.txt";
        string path=Path.Combine(root,name);
        void Check(bool ok,string label)
        {
            if (!ok) throw new InvalidDataException(label);
            File.AppendAllText(Path.Combine(db.DirectoryPath,"changes.log"),"PASS "+label+"\n");
        }
        async Task Wait(string label,Func<bool> ready)
        {
            for(int i=0; !ready();i++)
            {
                if(i>320) throw new TimeoutException(label);
                await Task.Delay(25);
            }
            await Task.Delay(160);
        }
        Task Press(Button b) => PressDesktopButton(b);
        TControl? Id<TControl>(string id) where TControl:Control => workspaceBrowser?.GetLogicalDescendants()
            .OfType<TControl>().FirstOrDefault(b=>AutomationProperties.GetAutomationId(b)=="workspace."+id);
        ListBox Rows() => Id<ListBox>("entries")!;
        string? Info() => Id<TextBlock>("version") is { IsVisible:true } note
            ? note.Text : Id<TextBlock>("status")?.Text;
        void CheckPosition()
        {
            var file=Id<TextBlock>("filename")!;
            var note=Id<TextBlock>("version")!;
            var content=Id<ContentControl>("preview")!;
            Check(note.IsEffectivelyVisible && note.Bounds.Height>0 &&
                file.Bounds.Bottom<=note.Bounds.Y && note.Bounds.Bottom<=content.Bounds.Y &&
                string.IsNullOrEmpty(Id<TextBlock>("status")!.Text),
                "version between name and preview, footer clear");
        }
        bool TextIs(string value) => Id<ContentControl>("preview")?.GetLogicalDescendants()
            .OfType<SelectableTextBlock>().Any(x=>x.Text==value)==true;
        async Task Open(string shot)
        {
            await ChooseInspectorAction("changes",shot);
            await Wait("journal row",()=>Rows()?.Items.Count==1);
            Check(Rows().Items[0] is WorkspaceFolder.Item {Sequence:1,Kind:"create",Relative:name,Legacy:false},
                "one committed create with sequence, filename and owner");
        }
        async Task Write(Conversation t,string text)
        {
            using var host=new ToolHost(t.Root,Path.Combine(db.DirectoryPath,"Tasks",t.Id),
                (_,_)=>Task.FromResult(false),_=>{});
            await host.ExecuteAsync("workspace.createFile",new(){["path"]=name,["content"]=text},"agent",CancellationToken.None);
        }
        LayoutApp();
        await Task.Delay(250);
        if (reopen)
        {
            Check(selected?.Root==root && input.Text=="keep this" && input.SelectedText=="keep","restart restores task and draft");
            await Open("en-menu");
            capture("en-compact-list",this);
            Rows().SelectedIndex=0;
            await Wait("reopened change",()=>TextIs("approved text"));
            Check(Info()=="Current file matches this entry." && !conversation.IsVisible,"compact original hash verified");
            File.WriteAllText(path,"later version");
            await Press(Id<Button>("reload")!);
            await Wait("live file",()=>TextIs("later version"));
            Check(Info()?.StartsWith("Changed since")==true && Id<Button>("move")==null &&
                Id<Button>("trash")==null && Id<Button>("attach")==null,"changed file clearly marked, read-only");
            CheckPosition();
            capture("en-compact-changed",this);
            File.Move(path,path+".moved");
            await Press(Id<Button>("reload")!);
            await Wait("missing",()=>Info()?.Contains("moved or deleted")==true);
            Check(!TextIs("later version") && !File.Exists(path),"missing file clears stale preview");
            CheckPosition();
            capture("en-compact-missing",this);
            await Press(Id<Button>("back")!);
            Check(workspaceBrowser==null && input.Text=="keep this" && input.SelectedText=="keep","back to original editor");
            File.Move(path+".moved",path);
            await Open("en-reopen-menu");
            Rows().SelectedIndex=0;
            await Wait("current",()=>TextIs("later version"));
            Directory.Move(root,root+".prior");
            Directory.CreateDirectory(root);
            File.WriteAllText(path,"wrong root");
            await Wait("permission loss",()=>workspaceBrowser==null);
            Check(inspector.Content==null && input.Text=="keep this" && File.ReadAllText(path)=="wrong root",
                "new root cannot inherit reference or preview");
            Check(new WorkspaceFolder(root).Changes(db.DirectoryPath,selected!.Id,CancellationToken.None).Count==0,
                "new root does not inherit old journal even after reopening");
            return;
        }

        Select(null,root);
        mode="agent";
        input.Text="local-auto";
        await Press(send);
        await Wait("created",()=>app.Active==null && File.Exists(path));
        Check(File.ReadAllText(path)=="approved text","real loopback task committed file");
        db.ChooseFileReview(selected!.Id,root,true);
        input.Text="local-deny";
        await Press(send);
        await Wait("review",()=>app.Pending?.File!=null);
        await Press(review.GetLogicalDescendants().OfType<Button>().Single(b=>b.Content as string=="拒绝"));
        await Wait("declined",()=>app.Active==null);
        Check(!File.Exists(Path.Combine(root,"local-deny.txt")),"declined write absent");
        var task=selected!;
        bool conflict=false;
        try { await Write(task,"never overwrite"); }
        catch (HostToolException) { conflict=true; }
        Check(conflict && File.ReadAllText(path)=="approved text","failed create leaves original");
        input.Text="keep this"; input.SelectionStart=0; input.SelectionEnd=4;
        await Open("zh-menu");
        capture("zh-wide-list",this);
        var box=Rows();
        var item=box.GetVisualDescendants().OfType<ListBoxItem>().Single();
        var point=item.TranslatePoint(new Rect(item.Bounds.Size).Center,this)!.Value;
        var hit=this.InputHitTest(point);
        Check(hit==item || item.GetVisualDescendants().Any(x=>x==hit),"visible change row hit");
        using (var pointer=new Pointer(Avalonia.Input.Pointer.GetNextFreeId(),PointerType.Mouse,true))
        {
            item.RaiseEvent(new PointerPressedEventArgs(item,pointer,this,point,1,
                new PointerPointProperties(RawInputModifiers.LeftMouseButton,PointerUpdateKind.LeftButtonPressed),KeyModifiers.None));
            item.RaiseEvent(new PointerReleasedEventArgs(item,pointer,this,point,2,
                new PointerPointProperties(RawInputModifiers.None,PointerUpdateKind.LeftButtonReleased),KeyModifiers.None,MouseButton.Left));
        }
        await Wait("show matching change",()=>TextIs("approved text"));
        Check(Info()=="当前文件与记录一致。" && divider.IsVisible,"wide current version matches");
        CheckPosition();
        capture("zh-wide-current",this);
        var next=db.New("Other",other,"agent");
        await Write(next,"other project");
        await Press(Id<Button>("reload")!);
        Select(next,other);
        await Open("zh-other-menu");
        Rows().SelectedIndex=0;
        await Wait("same name",()=>TextIs("other project"));
        Check(!TextIs("approved text"),"same project name and filename do not cross tasks");
        Select(task,root);
        await ChooseInspectorAction("files");
        await Wait("Office file",()=>Rows()?.Items.Contains("Report.docx")==true);
        Rows().SelectedIndex=Rows().Items.IndexOf("Report.docx");
        TextBox? Editor() => workspaceBrowser?.GetLogicalDescendants().OfType<TextBox>()
            .FirstOrDefault(t=>AutomationProperties.GetAutomationId(t)=="document.value");
        await Wait("Office editor",()=>Editor()?.Text=="Report draft");
        Editor()!.Text="pending edit";
        await Task.Delay(180);
        var original=workspaceBrowser;
        await Press(Id<Button>("changes")!);
        Check(Editor()?.Text=="pending edit" && Info()?.Contains("另存")==true,"inline switch keeps Office edits");
        await ChooseInspectorAction("changes");
        Check(Editor()?.Text=="pending edit" && original==workspaceBrowser,"inspector menu also protects Office edits");
        capture("zh-wide-unsaved",this);
        await Press(workspaceBrowser!.GetLogicalDescendants().OfType<Button>().Single(b=>b.Content as string=="还原"));
        await Open("zh-after-reset");
        await Press(Id<Button>("back")!);
        Check(selected==task && input.Text=="keep this" && input.SelectedText=="keep" && FlushDraft(),
            "back preserves task, draft and selection after explicit reset");
    }
}
