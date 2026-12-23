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
        prefs.Chinese=zh; prefs.Theme=zh?"Dark":"Light";
        Program.ApplyTheme(prefs);
        LayoutApp();
        // On the Mac test host the window manager reserves 27 points of
        // the 978-point work area. Measure the same client area on both runs.
        if (OperatingSystem.IsMacOS()) SystemDecorations = Avalonia.Controls.SystemDecorations.None;
        Width=stage.StartsWith("zh-") && !stage.StartsWith("zh-compact") ? 1150 : 740; Height=978;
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
        const string boardName="Studio board", caption="Morning notes";
        bool Loaded(string label) => inCreative && creativePane?.View.IsEnabled==true &&
            detail.GetVisualDescendants().OfType<Button>().Any(b=>b.IsEffectivelyEnabled &&
                (b.Content as string==label || AutomationProperties.GetName(b)==label));
        Border? Tile() => detail.GetVisualDescendants().OfType<Border>()
            .FirstOrDefault(b=>AutomationProperties.GetName(b)==caption && b.Parent is Canvas);
        bool LayerOrder() => Tile()?.Parent is Canvas c && c.Children.Count==2 &&
            c.Children[0] is Border { Child: Image } && c.Children[1]==Tile() &&
            Tile()?.Child is TextBlock { Text: caption };
        File.AppendAllText(output,$"CLIENT {Bounds.Width}x{Bounds.Height}\n");
        var root=Path.Combine(db.DirectoryPath,"Projects");
        string alpha=Path.Combine(root,"Alpha"), beta=Path.Combine(root,"Beta");
        if (stage.EndsWith("handoff"))
        {
            var sub=Directory.CreateDirectory(Path.Combine(alpha,"Books")).FullName;
            Directory.CreateDirectory(beta);
            var path=Path.Combine(alpha,"sample.txt");
            File.WriteAllText(path,"Original notes");
            var other=db.New("Other",beta,"agent");
            var local=db.New("Study",alpha,"agent");
            var permission=db.Grant("only-read",alpha,false);
            Select(local,alpha);
            input.Text="Original draft";
            await Task.Delay(220);
            async Task<Grid> Inspect(bool ordinary=true)
            {
                await Click(this,T("项目文件","Project files"));
                await Wait("opened",()=>workspaceBrowser!=null);
                var pane=workspaceBrowser!;
                var list=pane.GetLogicalDescendants().OfType<ListBox>().Single();
                await Wait("sample",()=>list.Items.Contains("sample.txt"));
                list.SelectedIndex=list.Items.IndexOf("sample.txt");
                await Wait("preview ready",()=>pane.GetLogicalDescendants().OfType<Button>()
                    .Any(b=>AutomationProperties.GetAutomationId(b)==(ordinary?"workspace.insert":"workspace.reload")));
                return pane;
            }
            async Task MoveToBooks(Grid pane)
            {
                await Click(pane,"workspace.move");
                await Wait("move dialog",()=>OwnedWindows.Count==1);
                var dialog=OwnedWindows.Single();
                var directories=dialog.GetLogicalDescendants().OfType<ListBox>().Single();
                await Wait("target listing",()=>directories.ItemCount==1);
                directories.SelectedIndex=0;
                await Click(dialog,T("打开","Open"));
                await Wait("selected",()=>By(dialog,T("移到这里","Move here")).IsEnabled);
                capture(stage+"-move",dialog);
                await Click(dialog,T("移到这里","Move here"));
            }
            var reader=await Inspect();
            capture(stage+"-file",this);
            await Click(reader,"workspace.trash");
            await Wait("recycle confirmation",()=>OwnedWindows.Count==1);
            await Click(OwnedWindows.Single(),T("取消","Cancel"));
            await Wait("cancelled",()=>OwnedWindows.Count==0 && !transferringWorkspaceFile);
            Expect(File.ReadAllText(path)=="Original notes","cancel recycle leaves original");
            // The fixture acts as the other editor. Shell launch stays off in smoke mode.
            await Click(reader,"workspace.open");
            await Wait("handoff",()=>By(reader,"workspace.open").IsEffectivelyEnabled);
            var otherEditor=Dialog("Editor",Text("sample.txt"));
            var opened=otherEditor.ShowDialog(this);
            await Wait("editor active",()=>otherEditor.IsActive);
            File.WriteAllText(path,"Updated notes");
            otherEditor.Close();
            await opened;
            Activate();
            await Wait("read on activation",()=>reader.GetLogicalDescendants().OfType<SelectableTextBlock>().Any(t=>t.Text=="Updated notes"));
            Expect(input.Text=="Original draft","activation reads back external edit without changing draft");
            File.WriteAllText(path,"External change");
            await Click(reader,"workspace.insert");
            Expect(input.Text=="Original draft" && app.Active==null,"changed document blocked before insert");
            await Click(reader,"workspace.reload");
            await Wait("reload preview",()=>reader.GetLogicalDescendants().OfType<SelectableTextBlock>().Any(t=>t.Text=="External change"));
            capture(stage+"-reread",this);
            await Click(reader,"workspace.insert");
            await Wait("insert",()=>workspaceBrowser==null && input.IsFocused);
            Expect(input.Text=="Original draft\n\nExternal change" && attachments.Count==0 && app.Active==null,
                "reload then insert retains draft without submitting");
            reader=await Inspect();
            File.WriteAllText(path,"New version");
            await MoveToBooks(reader);
            await Wait("version changed",()=>OwnedWindows.Count==1 && OwnedWindows.Single().GetLogicalDescendants()
                .OfType<Button>().Any(b=>b.Content as string==T("关闭","Close")));
            await Click(OwnedWindows.Single(),T("关闭","Close"));
            await Wait("version rejected",()=>!transferringWorkspaceFile);
            Expect(File.ReadAllText(path)=="New version" && !File.Exists(Path.Combine(sub,"sample.txt")),
                "move rejects changed bytes");
            await Click(reader,"workspace.reload");
            await Wait("new preview",()=>reader.GetLogicalDescendants().OfType<SelectableTextBlock>().Any(t=>t.Text=="New version"));
            var stale=By(reader,"workspace.insert");
            await Click(reader,"workspace.move");
            await Wait("move opens",()=>OwnedWindows.Count==1);
            Select(other,beta);
            await Wait("move cancelled",()=>OwnedWindows.Count==0 && !transferringWorkspaceFile);
            stale.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Expect(File.Exists(path) && string.IsNullOrEmpty(input.Text) && workspaceBrowser==null,"switch fences stale preview and move");
            Select(local,alpha);
            reader=await Inspect();
            var destination=Path.Combine(sub,"sample.txt");
            File.WriteAllText(destination,"Other copy");
            await MoveToBooks(reader);
            await Wait("conflict",()=>OwnedWindows.Count==1 && OwnedWindows.Single().GetLogicalDescendants()
                .OfType<Button>().Any(b=>b.Content as string==T("保留两份","Keep both")));
            await Click(OwnedWindows.Single(),T("保留两份","Keep both"));
            await Wait("source refreshed",()=>!transferringWorkspaceFile && !File.Exists(path) &&
                reader.GetLogicalDescendants().OfType<ListBox>().Single().ItemCount==1);
            Expect(File.ReadAllText(destination)=="Other copy" && File.ReadAllText(Path.Combine(sub,"sample (2).txt"))=="New version",
                "conflict preserves both versions");
            CloseFiles();
            File.WriteAllText(path,"Root one");
            foreach (bool peer in new[]{true,false})
            {
                var task=new Conversation(Store.Uuid(),peer?"Device":"Web",alpha,"agent",Store.Now,Store.Uuid(),"interrupted");
                db.StartRun(task,new("user",task.Title),peer?permission:null,webOperation:peer?null:Store.Uuid());
                Select(task,alpha);
                var restricted=await Inspect(false);
                Expect(!restricted.GetLogicalDescendants().OfType<Button>().Any(b=>AutomationProperties.GetAutomationId(b)
                    is "workspace.move" or "workspace.trash" or "workspace.insert"),"no new actions for "+task.Title);
                CloseFiles();
            }
            Select(local,alpha);
            var original=new WorkspaceFolder(alpha);
            var target=WorkspaceTransfer.Destination(original,"Books");
            var hash=original.Preview("sample.txt",CancellationToken.None).Hash;
            string old=alpha+"-prior";
            Directory.Move(alpha,old);
            Directory.CreateDirectory(sub);
            File.WriteAllText(path,"Root one");
            var moved=await WorkspaceTransfer.MoveAsync(original,"sample.txt",target,hash,false,CancellationToken.None,()=>true);
            Expect(moved.State!=WorkspaceTransfer.Status.Moved && File.Exists(path) && File.Exists(Path.Combine(old,"sample.txt")) &&
                !File.Exists(destination),"replaced project with identical bytes rejected");
            Expect(db.Grants(permission.Peer).SequenceEqual(new[]{permission}) && !prefs.Executor && app.Web?.Enabled!=true,
                "no new remote or web grant");
            return;
        }
        if (stage.EndsWith("reopen"))
        {
            Expect(!TemporaryChatActive && db.ReadDrafts().All(d=>d.Text!="temporary-edit-only") &&
                db.Threads("temporary-edit-only").Count==0,"temporary draft absent on process restart");
            Expect(selected?.Title=="Plan A" && project==alpha && input.Text=="Draft A","process restart restores selection and draft");
            Expect(WorkspaceLabel(beta)=="Studio B" && Directory.Exists(beta),"project label persisted without renaming folder");
            Expect(db.Threads().Any(t=>t.Title=="Plan B2" && t.Root==beta) && db.Threads().Count==2,"history edits persisted");
            Expect(db.ReadDrafts().Any(d=>d.Text=="Draft B"),"second draft restored");
            Expect(File.ReadAllText(Path.Combine(beta,"brief.txt"))=="Beta only","original intact");
            Expect(db.Load().Current()?.Model=="sample" && !db.HasKey(db.Load().Current()!.Id),"model restored without credentials");
            Expect(attachments.Count==1 && input.SelectedText=="Draft","selection and attachment after restart");
            capture(stage,this);
            await Click(this,"sidebar.creative");
            await Wait("reloaded list",()=>Loaded(boardName));
            capture(stage+"-list",this);
            await Click(detail,boardName);
            await Wait("reloaded board",LayerOrder);
            Expect(LayerOrder() && Canvas.GetLeft(Tile()!)==45,"restart reloads canvas order, text and position");
            await Click(projects,"Plan A");
            for (int n=0;n<4;n++)
            {
                await ShowSpace(alpha);
                SwitchSpace(true);
                await OpenCreative();
                ToggleTaskCenter();
                centerQuery.Text="Plan "+n;
            }
            Expect(inCenter && !conversation.IsVisible && workspaceBrowser==null,"rapid navigation releases inspectors");
            search.Text="exit while search is queued";
            centerQuery.Text="exit without yielding";
            return;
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
        LoadThreads();
        await PressDesktopButton(newTask);
        await Task.Delay(200);
        Expect(temporaryEntry.IsEffectivelyVisible && !temporaryEntry.IsEnabled && prefs.Current()==null &&
            !compose.GetLogicalDescendants().OfType<Button>().Any(btn=>AutomationProperties.GetName(btn)==T("临时聊天","Temporary chat")),
            "one disabled top bar entry without a model");
        var oldCount=db.Threads().Count;
        temporaryEntry.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Expect(!TemporaryChatActive && db.Threads().Count==oldCount,"missing model never creates temporary or saved chat");
        capture(stage+"-home",this);
        Keypress(input,Key.F,KeyModifiers.Control);
        Expect(search.IsFocused && search.IsVisible,"Ctrl F searches tasks from empty home");
        Keypress(search,Key.Escape);
        await Wait("dismiss home search",()=>!search.IsVisible);
        Keypress(this,Key.B,KeyModifiers.Control);
        await Wait("collapsed",()=>!sidebar.IsVisible);
        capture(stage+"-collapsed",this);
        await Click(this,T("显示侧栏","Show sidebar"));
        var firstRow=By(projects,"Plan B");
        await Wait("sidebar measured",()=>sidebar.IsVisible && sidebar.Bounds.Width>0 &&
            firstRow.IsAttachedToVisualTree() && firstRow.IsEffectivelyVisible && firstRow.Bounds.Width>0);
        Expect(firstRow==By(projects,"Plan B"),"sidebar target remains mounted after expansion");
        await PressDesktopButton(firstRow);
        Expect(selected?.Id==b.Id,"first click selects Plan B");
        input.Text="Draft B";
        await Task.Delay(160);
        await Click(projects,"Plan A"); input.Text="Draft A";
        input.SelectionStart=0; input.SelectionEnd=5;
        AttachFiles([Path.Combine(alpha,"brief.txt")]);
        await Task.Delay(260);
        bool Safe() => selected?.Id==a.Id && project==alpha && input.Text=="Draft A" &&
            attachments.SequenceEqual(new[]{Path.Combine(alpha,"brief.txt")}) && app.Active==null;
        capture(stage+"-main",this);
        await PressDesktopButton(remoteFilter);
        var firstFilter=By(centerFilters,T("已归档","Archived"));
        await Wait("center",()=>inCenter && !conversation.IsVisible);
        Expect(firstFilter==By(centerFilters,T("已归档","Archived")) && firstFilter.IsAttachedToVisualTree(),
            "search reset keeps task center controls mounted");
        capture(stage+"-all",this);
        await Click(centerFilters,T("远程任务 Beta","Remote tasks Beta"));
        await Wait("remote filter layout",()=>remoteOnly && By(centerFilters,T("远程任务 Beta","Remote tasks Beta")).Bounds.Width>0);
        Expect(remoteOnly && !centerRows.GetLogicalDescendants().OfType<Button>().Any(b=>AutomationProperties.GetName(b)=="Plan A"),
            "Beta filter excludes local conversations");
        capture(stage+"-remote",this);
        await Click(centerFilters,T("当前任务","Current"));
        await Click(this,"sidebar.space");
        await Wait("space",()=>inSpace && workspaceBrowser!=null);
        Expect(!conversation.IsVisible && sidebar.IsVisible && OwnedWindows.Count==0,"space replaces task within main window");
        capture(stage+"-files",this);
        await Flyout(By(this,"space.roots"),"Beta");
        await Wait("workspace",()=>workspaceBrowser!=null);
        var browser=workspaceBrowser!;
        var entries=browser.GetLogicalDescendants().OfType<ListBox>().Single();
        await Wait("listing",()=>entries.ItemCount==1);
        entries.SelectedIndex=0;
        await Wait("read",()=>browser.GetLogicalDescendants().OfType<SelectableTextBlock>().Any(t=>t.Text=="Beta only"));
        Expect(Safe() && !browser.GetLogicalDescendants().OfType<Button>().Any(b=>AutomationProperties.GetAutomationId(b)=="workspace.attach"),
            "other project preview is detached");
        capture(stage+"-preview",this);
        await Click(this,"space.tools");
        await Wait("toolbox",()=>spaceTools && workspaceBrowser==null);
        capture(stage+"-tools",this);
        string[] VisibleTools(string prefix) => detail.GetLogicalDescendants().OfType<Button>()
            .Where(b=>b.IsEffectivelyVisible).Select(b=>AutomationProperties.GetAutomationId(b)??"")
            .Where(id=>id.StartsWith(prefix,StringComparison.Ordinal)).ToArray();
        Expect(VisibleTools("quick.").SequenceEqual(new[]{"quick.calc","quick.qr","quick.json","quick.checkfile"}) &&
            VisibleTools("space.").SequenceEqual(new[]{"space.checkfile","space.json","space.codec","space.qr","space.calc"}),
            "quick and utility order");
        var toolSearch=detail.GetVisualDescendants().OfType<TextBox>().Single();
        Keypress(this,Key.F,KeyModifiers.Control);
        Expect(toolSearch.IsFocused,"Ctrl F focuses toolbox search");
        toolSearch.Text="JSON";
        await Wait("tool search",()=>!By(detail,"space.calc").IsEffectivelyVisible);
        Expect(By(detail,"space.json").IsEffectivelyVisible && VisibleTools("quick.").SequenceEqual(new[]{"quick.json"}),
            "tool search isolates JSON");
        await Click(detail,"quick.json");
        await Wait("filtered quick entry",()=>toolboxWindow?.IsVisible==true);
        Expect(toolboxWindow!.GetVisualDescendants().OfType<TextBlock>().Any(l=>l.FontSize==21 &&
            l.Text==T("JSON 格式化","JSON formatter")),"quick tool opens requested page");
        toolboxWindow!.Close();
        await Wait("close quick entry",()=>toolboxWindow==null);
        toolSearch.Focus();
        Keypress(toolSearch,Key.Escape);
        await Wait("tool search escape",()=>inSpace && spaceTools && By(detail,"space.calc").IsEffectivelyVisible);
        await Click(this,"sidebar.creative");
        await Wait("list from toolbox",()=>Loaded(T("新建画布","New canvas")));
        await Click(this,"creative.back");
        await Wait("back to toolbox",()=>inSpace && spaceTools);
        capture(stage+"-back-tools",this);
        Expect(Safe(),"creative list returns to toolbox");
        Keypress(this,Key.Tab,KeyModifiers.Control);
        await Wait("files after Ctrl+Tab",()=>!spaceTools && workspaceBrowser!=null && spaceRoot==beta);
        await Flyout(By(this,"space.roots"),"Alpha");
        await Wait("workspace A",()=>workspaceBrowser!=null);
        browser=workspaceBrowser!;
        entries=browser.GetLogicalDescendants().OfType<ListBox>().Single();
        await Wait("listing A",()=>entries.ItemCount==1);
        entries.SelectedIndex=0;
        await Wait("read A",()=>browser.GetLogicalDescendants().OfType<SelectableTextBlock>().Any(t=>t.Text=="Alpha only"));
        await Click(this,"space.tools");
        await Click(this,"sidebar.creative");
        await Wait("creative",()=>Loaded(T("新建画布","New canvas")));
        Expect(OwnedWindows.Count==0 && !conversation.IsVisible,"embedded creative");
        Keypress(this,Key.F,KeyModifiers.Control);
        Expect(detail.GetVisualDescendants().OfType<TextBox>().Any(t=>t.IsFocused &&
            AutomationProperties.GetAutomationId(t)=="creative.search"),"Ctrl F focuses canvas list search");
        capture(stage+"-creative",this);
        await Click(detail,T("新建画布","New canvas"));
        await SaveName(boardName);
        await Wait("board",()=>Loaded(T("添加文字","Add text")));
        await Click(detail,T("添加文字","Add text"));
        await SaveName(caption);
        await Wait("text",()=>Tile()!=null && Loaded(T("添加图片","Add image")));
        var picture=Path.Combine(db.DirectoryPath,"sample.png");
        using (var brand=Avalonia.Platform.AssetLoader.Open(new Uri("avares://FloeAgent/FloeBrand.png")))
        using (var file=File.Create(picture)) brand.CopyTo(file);
        await creativePane!.ImportFile(false,picture,CancellationToken.None);
        await Wait("picture",LayerOrder);
        var tile=Tile()!;
        var image=((Canvas)tile.Parent!).Children[0];
        Expect(Canvas.GetLeft(image)>=Canvas.GetLeft(tile)+tile.Width,"new picture clear of original text");
        tile.Focus();
        Keypress(tile,Key.Right);
        await Wait("moved",()=>Loaded(T("添加图片","Add image")) && Tile() is {} moved && Canvas.GetLeft(moved)==45);
        var currentTile=Tile();
        await Click(this,"sidebar.space");
        await Wait("away from editor",()=>inSpace && workspaceBrowser!=null);
        await Click(this,"sidebar.creative");
        await Wait("back in editor",LayerOrder);
        Expect(currentTile==Tile() && Safe(),"retained active layer, text and conversation");
        Expect(Tile()!.IsFocused,"restored canvas keyboard focus");
        capture(stage+"-canvas",this);
        await Click(detail,T("‹ 画布列表","‹ Canvases"));
        await Wait("saved board visible",()=>Loaded(boardName));
        capture(stage+"-creative-list",this);
        Expect(Loaded(boardName),"list populated after save");
        var filter=detail.GetVisualDescendants().OfType<TextBox>().Single();
        filter.Text="nonexistent";
        await Wait("no matching canvas",()=>!By(detail,boardName).IsEffectivelyVisible);
        filter.Text="morning";
        await Wait("match on body",()=>By(detail,boardName).IsEffectivelyVisible);
        Expect(!boardName.Contains("morning") && Loaded(boardName),"canvas body match");
        filter.Text="studio";
        await Task.Delay(170);
        Expect(By(detail,boardName).IsEffectivelyVisible,"canvas title match");
        Keypress(filter,Key.Escape);
        Expect(inCreative && string.IsNullOrEmpty(filter.Text),"escape clears canvas search");
        await Click(this,"creative.back");
        await Wait("back to files",()=>inSpace && !spaceTools && workspaceBrowser!=null);
        await Click(projects,"Plan A");
        await Wait("return to A",()=>conversation.IsVisible && !OnPage);
        Expect(Safe() && input.SelectedText=="Draft" && !prefs.Executor && !prefs.Bridge,"return keeps project draft, selection and file");
        capture(stage+"-return",this);
        Expect(db.Grants(grant.Peer).SequenceEqual(new[]{grant}),"no implicit grant or file access");
        Keypress(this,Key.D0,KeyModifiers.Control | KeyModifiers.Alt);
        await Wait("files shortcut",()=>workspaceBrowser?.IsVisible==true);
        browser=workspaceBrowser!;
        entries=browser.GetLogicalDescendants().OfType<ListBox>().Single();
        await Wait("task files",()=>entries.ItemCount==1);
        entries.SelectedIndex=0;
        await Wait("task attach available",()=>browser.GetLogicalDescendants().OfType<Button>().Any(b=>AutomationProperties.GetAutomationId(b)=="workspace.attach"));
        Expect(conversation.IsVisible==(this.stage.Bounds.Width>=760),"responsive inspector");
        capture(stage+"-inspector",this);
        await Click(browser,"workspace.back");
        if (this.stage.Bounds.Width<760) Expect(workspaceBrowser==null,"one back returns to narrow task");
        if (workspaceBrowser!=null) await Click(browser,"workspace.back");
        await Wait("files exit",()=>workspaceBrowser==null);
        Expect(Safe(),"task files shortcut retains original scope");
        async Task<Grid> OpenReader()
        {
            await Flyout(more,T("浏览网页","Browse web"));
            await Wait("browser replaces task",()=>taskBrowser!=null && !conversation.IsVisible && OwnedWindows.Count==0);
            var reader=taskBrowser!;
            reader.GetLogicalDescendants().OfType<TextBox>().Single().Text="https://example.invalid/reference";
            await Click(reader,T("前往","Go"));
            return reader;
        }
        var sheet=await OpenReader();
        await Wait("fixture page",()=>sheet.GetLogicalDescendants().OfType<TextBox>().Any(t=>t.IsReadOnly && t.Text?.Contains("Second")==true));
        capture(stage+"-reader",this);
        await Click(sheet,T("返回","Back"));
        Expect(taskBrowser==null && conversation.IsVisible && Safe(),"browser returns to task without affecting draft");
        browserBlocked=new(TaskCreationOptions.RunContinuationsAsynchronously);
        browserCancelled=new(TaskCreationOptions.RunContinuationsAsynchronously);
        await OpenReader();
        await Wait("pending read",()=>browserBlocked.Task.IsCompleted);
        await Click(this,"sidebar.space");
        await Wait("cancelled reader",()=>browserCancelled.Task.IsCompleted && taskBrowser==null);
        browserBlocked=null; browserCancelled=null;
        await Click(projects,"Plan A");
        Expect(Safe() && conversation.IsVisible,"cancelled page cannot replace task or draft");
        await Click(this,"sidebar.settings");
        await Wait("early settings",()=>OwnedWindows.Count==1);
        capture(stage+"-preferences",OwnedWindows.Single());
        Keypress(OwnedWindows.Single(),Key.Escape);
        await Wait("early close",()=>OwnedWindows.Count==0);
        Expect(Safe(),"preferences preserves task");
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
        Expect(centerRoot==beta && centerRows.GetLogicalDescendants().OfType<Button>().Any(x=>AutomationProperties.GetName(x)=="Plan B2") &&
            !centerRows.GetLogicalDescendants().OfType<Button>().Any(x=>AutomationProperties.GetName(x)=="Plan A"),"project-scoped task center");
        await Task.Delay(180);
        capture(stage+"-center",this);
        await Click(centerFilters,T("所有项目","All projects"));
        await PressDesktopButton(remoteFilter);
        Keypress(this,Key.F,KeyModifiers.Control);
        Expect(centerQuery.IsFocused, "Ctrl F focuses task center");
        Keypress(centerQuery,Key.F,KeyModifiers.Control | KeyModifiers.Shift);
        Expect(search.IsFocused, "Ctrl Shift F searches tasks from task center");
        Keypress(search,Key.Escape);
        Keypress(this,Key.F,KeyModifiers.Control);
        centerQuery.Text="blue sample";
        await Task.Delay(250);
        await Click(centerRows,"Plan B2");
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
        await Click(centerFilters,T("已归档","Archived"));
        await Click(centerRows,T("恢复 Plan B2","Restore Plan B2"));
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
        Expect(status.Text?.Contains(db.DirectoryPath)!=true && !this.GetVisualDescendants().OfType<TextBlock>()
            .Any(t=>t.Text?.Contains(db.DirectoryPath)==true),"deleting a never-run task does not expose a missing directory");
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
        Expect(!temporaryEntry.IsEffectivelyVisible, "no duplicate temporary entry on saved task");
        int beforeTemporary=db.Threads().Count;
        await PressDesktopButton(newTask);
        await Wait("temporary top button",()=>temporaryEntry.IsEffectivelyVisible && temporaryEntry.IsEnabled);
        var topButton=temporaryEntry;
        capture(stage+"-top",this);
        await PressDesktopButton(topButton);
        await Wait("temporary editor",()=>temporary?.Editor?.IsFocused==true);
        var session=temporary!;
        session.Editor!.Text="temporary-edit-only";
        await Task.Delay(230);
        capture(stage+"-temporary",this);
        await Click(this,"sidebar.space");
        await Wait("draft warning",()=>exitPrompt?.IsVisible==true);
        capture(stage+"-unsent",exitPrompt);
        await Click(exitPrompt!,T("保留编辑","Keep editing"));
        await Wait("return to edit",()=>exitPrompt==null && session.Editor?.IsFocused==true);
        Expect(!inSpace && temporary==session && session.Draft=="temporary-edit-only" &&
            db.ReadDrafts().All(d=>d.Text!="temporary-edit-only"),"cancel preserves RAM-only draft");
        await Click(session.Panel!,T("结束","End"));
        await Wait("explicit end warning",()=>exitPrompt?.IsVisible==true);
        Keypress(exitPrompt!,Key.Escape);
        await Wait("escape keeps temporary",()=>exitPrompt==null && session.Editor?.IsFocused==true);
        Expect(temporary==session && session.Draft=="temporary-edit-only","Esc preserves temporary editor");
        await Click(projects,"Plan A");
        await Wait("task switch confirmation",()=>exitPrompt?.IsVisible==true);
        await Click(exitPrompt!,T("放弃并退出","Discard & leave"));
        await Wait("discard and open",()=>exitPrompt==null && !TemporaryChatActive && Safe());
        Expect(session.Draft=="" && db.Threads().Count==beforeTemporary && db.Threads("temporary-edit-only").Count==0,
            "confirmed exit clears temporary text and restores original task and files");
        topButton.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Expect(!TemporaryChatActive && Safe(),"stale temporary action ignored");
        Expect(db.Grants(grant.Peer).SequenceEqual(new[]{grant}) && app.Web?.Enabled!=true,"original scopes unchanged");
        await PressDesktopButton(findText);
        await Wait("find in conversation",()=>this.GetVisualDescendants().OfType<TextBox>().Any(t=>t.IsFocused &&
            AutomationProperties.GetName(t)==T("会话内查找","Find in conversation")));
        var query=this.GetVisualDescendants().OfType<TextBox>().Single(t=>t.IsFocused);
        query.Text="red sample";
        await Task.Delay(200);
        capture(stage+"-find",this);
        Keypress(query,Key.Escape);
        Expect(Safe(),"find and dismiss without replacing the draft");
        async Task Flyout(Button control,string label)
        {
            await PressDesktopButton(control);
            var menu=(MenuFlyout)control.Flyout!;
            await Wait("open "+label,()=>menu.IsOpen);
            var item=menu.Items.OfType<MenuItem>().Single(x=>(string?)x.Header==label);
            menu.Hide();
            item.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
            await Task.Delay(270);
        }
        foreach (var pair in new[]{("chat",T("聊天","Chat")),("plan",T("计划","Plan")),("agent",T("智能体","Agent"))})
        {
            await Flyout(By(this,"composer.mode"),pair.Item2);
            Expect(mode==pair.Item1 && Safe(),"mode switch retains files and draft "+pair.Item1);
        }
        db.Append(a.Id,new("user","Message with hidden-payload",null,new("Visible note",["brief.txt"])));
        db.Append(a.Id,new("activity","workspace.readFile · hidden-payload"));
        db.Append(a.Id,new("assistant","Answer"));
        foreach (var (kind,label) in new[]{("Full.txt",T("完整会话（含工具活动）","Conversation with tool activity")),
            ("Text.txt",T("纯文本","Plain text")),("Markdown.md","Markdown")})
        {
            await Flyout(more,T("导出会话","Export conversation"));
            await Wait("export",()=>OwnedWindows.Count==1);
            await Click(OwnedWindows.Single(),label);
            string path=Path.Combine(db.DirectoryPath,"Floe-"+kind);
            await Wait("file "+kind,()=>File.Exists(path));
            var file=File.ReadAllText(path);
            Expect(file.Contains("Visible note") && file.Contains("Answer") && !file.Contains("Draft A") &&
                !file.Contains("hidden-payload") && file.Contains(T("读取文件","Read file"))==kind.StartsWith("Full"),"roundtrip "+kind);
        }
        var existing=Path.Combine(db.DirectoryPath,"Floe-Text.txt");
        File.WriteAllText(existing,"Prior copy");
        await Flyout(more,T("导出会话","Export conversation"));
        await Wait("second export",()=>OwnedWindows.Count==1);
        await Click(OwnedWindows.Single(),T("纯文本","Plain text"));
        await Wait("refuse overwrite",()=>status.Text==T("导出失败，请选择新的本地文件名。","Export failed. Choose a new local file name."));
        Expect(File.ReadAllText(existing)=="Prior copy","existing export preserved");
        var c=db.New("Batch 1","","agent");
        var d=db.New("Batch 2","","agent");
        Expect(!db.ChangeArchive([c,d with { Run="changed" }],false) && db.HistoryFlags().Count==0,"stale batch rejected");
        await PressDesktopButton(remoteFilter);
        Keypress(this,Key.F,KeyModifiers.Control);
        centerQuery.Text="Batch";
        await Task.Delay(260);
        foreach (bool restore in new[]{false,true})
        {
            if (restore)
            {
                await Click(centerFilters,T("已归档","Archived"));
                await Task.Delay(200);
            }
            capture(stage+(restore?"-restore-before":"-archive-before"),this);
            await Click(centerActions,"center.batch");
            await Wait("bulk chooser",()=>OwnedWindows.Count==1);
            var form=OwnedWindows.Single();
            await Click(form,T("全选","Select all"));
            Expect(form.GetLogicalDescendants().OfType<CheckBox>().Count(x=>x.IsChecked==true)==2,"only matching tasks selectable");
            await Task.Delay(140);
            capture(stage+(restore?"-restore":"-archive"),form);
            await Click(form,(restore?T("恢复","Restore"):T("归档","Archive"))+" (2)");
            await Wait("batch complete",()=>OwnedWindows.Count==0);
            var flags=db.HistoryFlags();
            Expect((restore?flags.Count==0:flags.Count==2 && flags.ContainsKey(c.Id) && flags.ContainsKey(d.Id)) && Safe(),"filtered batch "+restore);
        }
        db.Delete(c.Id); db.Delete(d.Id);
        ReturnToTask();
        Expect(Safe() && FlushDraft(),"batch leaves current task intact");
    }
}
