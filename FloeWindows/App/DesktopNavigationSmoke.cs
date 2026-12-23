// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task DesktopNavigation(string stage, Action<string,Window?> capture)
    {
        if (!Program.Smoke) throw new InvalidOperationException();
        bool zh=stage.StartsWith("zh");
        prefs.Chinese=zh; prefs.Theme=zh?"Light":"Dark";
        Program.ApplyTheme(prefs);
        LayoutApp();
        if (!zh) { Width=MinWidth; Height=MinHeight; }
        await Task.Delay(350);
        var output=Path.Combine(db.DirectoryPath,stage+".log");
        void Expect(bool ok,string test)
        {
            if (!ok) throw new Exception(test);
            File.AppendAllText(output,"PASS "+test+"\n");
        }
        async Task Wait(string name,Func<bool> condition)
        {
            for (int i=0;!condition();i++)
            {
                if (i>200) throw new TimeoutException(name);
                await Task.Delay(25);
            }
            await Task.Delay(140);
        }
        Button By(Control root,string key) => root.GetLogicalDescendants().OfType<Button>().First(b=>
            AutomationProperties.GetAutomationId(b)==key || AutomationProperties.GetName(b)==key || b.Content as string==key);
        Task Click(Control root,string key) => PressDesktopButton(By(root,key));
        void Keypress(Control root,Key key,KeyModifiers mods=KeyModifiers.None) =>
            root.RaiseEvent(new KeyEventArgs { RoutedEvent=KeyDownEvent,Key=key,KeyModifiers=mods });
        void MenuClick(Button row,string label)
        {
            var menu=row.ContextMenu!;
            var item=menu.Items.OfType<MenuItem>().Single(x=>(string?)x.Header==label);
            menu.Close();
            item.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        }
        async Task SaveName(string value)
        {
            await Wait("rename",()=>OwnedWindows.Count==1);
            var form=OwnedWindows.Single();
            form.GetLogicalDescendants().OfType<TextBox>().Single().Text=value;
            await Click(form,T("保存","Save"));
            await Wait("saved",()=>OwnedWindows.Count==0);
        }
        var root=Path.Combine(db.DirectoryPath,"Projects");
        string alpha=Path.Combine(root,"Alpha"), beta=Path.Combine(root,"Beta");
        if (stage.EndsWith("reopen"))
        {
            Expect(selected?.Title=="Plan A" && project==alpha && input.Text=="Draft A","process restart restores selection and draft");
            Expect(WorkspaceLabel(beta)=="Studio B" && Directory.Exists(beta),"project label persisted without renaming folder");
            Expect(db.Threads().Any(t=>t.Title=="Plan B2" && t.Root==beta) && db.Threads().Count==2,"history edits persisted");
            Expect(db.ReadDrafts().Any(d=>d.Text=="Draft B"),"second draft restored");
            Expect(File.ReadAllText(Path.Combine(beta,"brief.txt"))=="Beta only","original intact");
            Expect(db.Load().Current()?.Model=="sample" && !db.HasKey(db.Load().Current()!.Id),"model restored without credentials");
            Expect(attachments.Count==1 && input.SelectedText=="Draft","selection and attachment after restart");
            capture(stage,this); return;
        }
        Directory.CreateDirectory(alpha); Directory.CreateDirectory(beta);
        File.WriteAllText(Path.Combine(alpha,"brief.txt"),"Alpha only");
        File.WriteAllText(Path.Combine(beta,"brief.txt"),"Beta only");
        var grant = db.Grant("test-device", alpha, false);
        var a=db.New("Plan A",alpha,"agent");
        var b=db.New("Plan B",beta,"agent");
        var personal=db.New("Personal","","chat");
        db.Append(a.Id,new("user","Review the red sample"));
        db.Append(b.Id,new("user","Review the blue sample"));
        Select(b,beta); input.Text="Draft B";
        Select(a,alpha); input.Text="Draft A";
        input.SelectionStart=0; input.SelectionEnd=5;
        AttachFiles([Path.Combine(alpha,"brief.txt")]);
        await Task.Delay(260);
        bool Safe() => selected?.Id==a.Id && project==alpha && input.Text=="Draft A" &&
            attachments.SequenceEqual(new[]{Path.Combine(alpha,"brief.txt")}) && app.Active==null;
        capture(stage+"-main",this);
        await Click(this,"sidebar.space");
        await Wait("space",()=>toolboxWindow?.IsVisible==true);
        var space=toolboxWindow!;
        if (!zh) { space.Width=space.MinWidth; space.Height=space.MinHeight; await Task.Delay(240); }
        capture(stage+"-files",space);
        await Click(space,"Beta");
        await Wait("workspace",()=>workspaceBrowser?.IsVisible==true);
        var browser=workspaceBrowser!;
        var entries=browser.GetLogicalDescendants().OfType<ListBox>().Single();
        await Wait("listing",()=>entries.ItemCount==1);
        entries.SelectedIndex=0;
        await Wait("read",()=>browser.GetLogicalDescendants().OfType<SelectableTextBlock>().Any(t=>t.Text=="Beta only"));
        Expect(Safe() && !browser.GetLogicalDescendants().OfType<Button>().Any(b=>AutomationProperties.GetAutomationId(b)=="workspace.attach"),
            "other project preview is detached");
        capture(stage+"-preview",browser);
        await Click(browser,"workspace.done");
        await Wait("back",()=>workspaceBrowser==null);
        await Click(space,"tool.space-tools");
        await Click(space,"tool.units");
        await Task.Delay(170);
        capture(stage+"-tools",space);
        Keypress(space,Key.Tab,KeyModifiers.Control);
        await Wait("files after Ctrl+Tab",()=>space.GetLogicalDescendants().OfType<Button>().Any(b=>AutomationProperties.GetName(b)=="Alpha"));
        await Click(space,"Alpha");
        await Wait("workspace A",()=>workspaceBrowser?.IsVisible==true);
        browser=workspaceBrowser!;
        entries=browser.GetLogicalDescendants().OfType<ListBox>().Single();
        await Wait("listing A",()=>entries.ItemCount==1);
        entries.SelectedIndex=0;
        await Wait("read A",()=>browser.GetLogicalDescendants().OfType<SelectableTextBlock>().Any(t=>t.Text=="Alpha only"));
        Keypress(browser,Key.Escape);
        await Wait("return",()=>workspaceBrowser==null);
        await Click(space,"tool.space-back");
        await Wait("return to A",()=>toolboxWindow==null);
        Expect(Safe() && input.SelectedText=="Draft" && !prefs.Executor && !prefs.Bridge,"return keeps project draft, selection and file");
        Expect(db.Grants(grant.Peer).SequenceEqual(new[]{grant}),"no implicit grant or file access");
        Keypress(this,Key.D0,KeyModifiers.Control | KeyModifiers.Alt);
        await Wait("files shortcut",()=>workspaceBrowser?.IsVisible==true);
        browser=workspaceBrowser!;
        entries=browser.GetLogicalDescendants().OfType<ListBox>().Single();
        await Wait("task files",()=>entries.ItemCount==1);
        entries.SelectedIndex=0;
        await Wait("task attach available",()=>browser.GetLogicalDescendants().OfType<Button>().Any(b=>AutomationProperties.GetAutomationId(b)=="workspace.attach"));
        Keypress(browser,Key.Escape);
        await Wait("files exit",()=>workspaceBrowser==null);
        Expect(Safe(),"task files shortcut retains original scope");
        await Click(this,"history.actions."+b.Id);
        await Wait("row actions",()=>By(projects,"Plan B").ContextMenu?.IsOpen==true);
        MenuClick(By(projects,"Plan B"),T("重命名","Rename"));
        await SaveName("Plan B2");
        Expect(Safe() && db.Threads().Any(x=>x.Id==b.Id && x.Title=="Plan B2"),"rename B without selecting it");
        await Click(projects,T("项目操作 · Beta","Project actions · Beta"));
        await Wait("project menu",()=>By(projects,"Beta").ContextMenu?.IsOpen==true);
        MenuClick(By(projects,"Beta"),T("重命名项目","Rename project"));
        await SaveName("Studio B");
        Expect(Safe() && WorkspaceLabel(beta)=="Studio B" && db.Grants(grant.Peer).SequenceEqual(new[]{grant}),"project display name only");
        MenuClick(By(projects,"Studio B"),T("项目任务","Project tasks"));
        Expect(centerRoot==beta && threads.GetLogicalDescendants().OfType<Button>().Any(x=>AutomationProperties.GetName(x)=="Plan B2") &&
            !threads.GetLogicalDescendants().OfType<Button>().Any(x=>AutomationProperties.GetName(x)=="Plan A"),"project-scoped task center");
        await Task.Delay(180);
        capture(stage+"-center",this);
        await Click(projects,T("所有项目","All projects"));
        await PressDesktopButton(remoteFilter);
        Keypress(this,Key.F,KeyModifiers.Control);
        search.Text="blue sample";
        await Task.Delay(250);
        await Click(projects,"Plan B2");
        Expect(selected?.Id==b.Id && input.Text=="Draft B" && attachments.Count==0,"search body and switch without leaking files");
        await Task.Delay(230);
        await Click(projects,"Plan A");
        Expect(Safe(),"switch back to A");
        await Wait("B remounted",()=>By(projects,"Plan B2").IsAttachedToVisualTree());
        await Click(this,"history.actions."+b.Id);
        await Wait("B archive menu",()=>By(projects,"Plan B2").ContextMenu?.IsOpen==true);
        MenuClick(By(projects,"Plan B2"),T("归档","Archive"));
        Expect(db.HistoryFlags().GetValueOrDefault(b.Id)=="archived" && Safe(),"archive B from A");
        await PressDesktopButton(remoteFilter);
        await Task.Delay(150);
        await Click(projects,T("归档","Archived"));
        await Click(threads,T("恢复 Plan B2","Restore Plan B2"));
        Expect(selected?.Id==b.Id && input.Text=="Draft B","restore B with its draft");
        await Task.Delay(230);
        await Click(projects,"Plan A");
        await Wait("personal remounted",()=>By(threads,"Personal").IsAttachedToVisualTree());
        await Click(this,"history.actions."+personal.Id);
        await Wait("delete menu",()=>By(threads,"Personal").ContextMenu?.IsOpen==true);
        MenuClick(By(threads,"Personal"),T("删除会话","Delete conversation"));
        await Wait("delete prompt",()=>OwnedWindows.Count==1);
        await Click(OwnedWindows.Single(),T("取消","Cancel"));
        await Wait("cancel",()=>OwnedWindows.Count==0);
        Expect(Safe() && db.Threads().Count==3,"cancel delete leaves selection");
        await Wait("personal remounted",()=>By(threads,"Personal").IsAttachedToVisualTree());
        await Click(this,"history.actions."+personal.Id);
        await Wait("delete menu",()=>By(threads,"Personal").ContextMenu?.IsOpen==true);
        MenuClick(By(threads,"Personal"),T("删除会话","Delete conversation"));
        await Wait("confirm delete",()=>OwnedWindows.Count==1);
        await Click(OwnedWindows.Single(),T("确认","Confirm"));
        await Wait("deleted",()=>db.Threads().Count==2);
        Expect(Safe() && db.Threads().All(t=>t.Id!=personal.Id),"delete only intended conversation");
        await Task.Delay(200);
        Keypress(this,Key.B,KeyModifiers.Control);
        Expect(collapsed,"collapse sidebar");
        await Click(this,T("显示侧栏","Show sidebar"));
        Expect(!collapsed && Safe(),"restore sidebar");
        await Click(this,"sidebar.settings");
        await Wait("settings",()=>OwnedWindows.Count==1);
        var settings=OwnedWindows.Single();
        capture(stage+"-settings",settings);
        Expect(settings.GetVisualDescendants().OfType<TextBlock>().Any(t=>t.Text=="WebUI"),"gear opens general");
        await Click(settings,T("模型供应商","Model providers"));
        await Task.Delay(180);
        await Click(settings,T("添加模型","Add model"));
        var fields=settings.GetLogicalDescendants().OfType<TextBox>().ToArray();
        fields[0].Text="Offline example";
        fields[1].Text="bad address";
        fields[2].Text="sample";
        await Click(settings,T("保存","Save"));
        Expect(db.Load().Models.Count==0 && fields[1].Text=="bad address","invalid endpoint cannot overwrite settings");
        fields[1].Text="https://example.invalid/v1";
        await Click(settings,T("保存","Save"));
        Expect(db.Load().Current()?.Model=="sample","model saved locally");
        await Task.Delay(170);
        capture(stage+"-models",settings);
        Keypress(settings,Key.Escape);
        await Wait("settings closed",()=>OwnedWindows.Count==0);
        Expect(Safe() && FlushDraft(),"draft survives settings and saves");
        Expect(db.Grants(grant.Peer).SequenceEqual(new[]{grant}) && app.Web?.Enabled!=true,"original scopes unchanged");
    }
}
