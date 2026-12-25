// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task<MenuItem> ChooseInspectorAction(string id, string? screenshot = null)
    {
        if (!Program.Smoke || inspectorButton == null) throw new InvalidOperationException();
        await PressDesktopButton(inspectorButton);
        await Task.Delay(200);
        var menu = inspectorMenu ?? throw new InvalidDataException("No menu");
        var items = menu.Items.OfType<MenuItem>().ToArray();
        if (selected == null && !items.Select(i=>AutomationProperties.GetAutomationId(i)).SequenceEqual(
                inspector.IsVisible ? new[]{"workspace.task.files","workspace.task.browser","workspace.task.hide"} :
                new[]{"workspace.task.files","workspace.task.browser"}))
            throw new InvalidDataException("Home inspector must contain only available actions");
        var row = items.Single(b => AutomationProperties.GetAutomationId(b) == "workspace.task."+id);
        var popup = TopLevel.GetTopLevel(row) ?? throw new InvalidDataException("Missing popup");
        if (screenshot != null && Environment.GetEnvironmentVariable("FLOE_TEST_IMAGES") is { } folder)
        {
            using var bitmap = new Avalonia.Media.Imaging.RenderTargetBitmap(
                new PixelSize((int)Math.Ceiling(popup.Bounds.Width),(int)Math.Ceiling(popup.Bounds.Height)));
            bitmap.Render(popup);
            bitmap.Save(Path.Combine(folder,screenshot+".png"));
            File.AppendAllLines(Path.Combine(db.DirectoryPath,"inspector.log"),
                ["MENU "+string.Join(" / ",items.Select(i=>i.Header))]);
            if ((selected?.Root == "" && items.Any(x=>AutomationProperties.GetAutomationId(x) == "workspace.task.files")) ||
                items.Any(x=>AutomationProperties.GetAutomationId(x) == "workspace.task.terminal")) throw new InvalidDataException();
        }
        var center = row.TranslatePoint(new Rect(row.Bounds.Size).Center,popup)!.Value;
        var hit = popup.InputHitTest(center);
        if (hit != row && row.GetVisualDescendants().All(x => x != hit)) throw new InvalidDataException("Menu hit");
        using var pointer = new Pointer(Avalonia.Input.Pointer.GetNextFreeId(),PointerType.Mouse,true);
        row.RaiseEvent(new PointerPressedEventArgs(row,pointer,popup,center,1,
            new PointerPointProperties(RawInputModifiers.LeftMouseButton,PointerUpdateKind.LeftButtonPressed),KeyModifiers.None));
        row.RaiseEvent(new PointerReleasedEventArgs(row,pointer,popup,center,2,
            new PointerPointProperties(RawInputModifiers.None,PointerUpdateKind.LeftButtonReleased),KeyModifiers.None,MouseButton.Left));
        await Task.Delay(230);
        if (menu.IsOpen) throw new InvalidDataException("Menu still open");
        return row;
    }

    private async Task CheckInspector(int port, Action<string,Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Link != null || app.Active != null) throw new InvalidOperationException();
        bool reopen = Environment.GetEnvironmentVariable("FLOE_INSPECTOR_REOPEN") == "1";
        prefs.Chinese = !reopen;
        prefs.Notifications = false;
        prefs.Models.Add(new("fixture","Studio",$"http://127.0.0.1:{port}/v1","fixture","chat"));
        prefs.Selected = "fixture";
        if (OperatingSystem.IsMacOS()) SystemDecorations = Avalonia.Controls.SystemDecorations.None;
        Width=1150; Height=978;
        string root=Directory.CreateDirectory(Path.Combine(db.DirectoryPath,"Studio")).FullName;
        void Check(bool ok,string message)
        {
            if (!ok) throw new InvalidDataException(message);
            File.AppendAllText(Path.Combine(db.DirectoryPath,"inspector.log"),"PASS "+message+"\n");
        }
        async Task Wait(string name,Func<bool> ready)
        {
            for (int i=0; !ready(); i++)
            {
                if (i>320) throw new TimeoutException(name);
                await Task.Delay(25);
            }
            await Task.Delay(160);
        }
        Button Named(Control parent,string name) => parent.GetLogicalDescendants().OfType<Button>().First(b =>
            b.IsEffectivelyVisible && (b.Content as string == name || AutomationProperties.GetName(b) == name || AutomationProperties.GetAutomationId(b)==name));
        Task Press(Button b) => PressDesktopButton(b);
        string ContentOfPanel() => string.Join(" ",progressPane!.GetLogicalDescendants().OfType<TextBlock>().Select(t=>t.Text));
        void SafePanel()
        {
            string text=ContentOfPanel();
            Check(!new[]{"local-deny","approved text","review complete","Format?","choices","secret-fixture","OTHER","workspace.",root}
                .Any(s=>text.Contains(s,StringComparison.OrdinalIgnoreCase)), "panel excludes private text, tools, paths and other tasks");
        }
        async Task VerifyHome()
        {
            var count=db.Threads().Count;
            var tag = reopen ? "en-compact" : "zh-wide";
            Select(null,"");
            await Wait("personal home",()=>inspectorButton?.IsEffectivelyVisible==true);
            input.Text="Draft"; input.SelectionStart=1; input.SelectionEnd=4;
            var stale=await ChooseInspectorAction("files",tag+"-home-menu");
            await Wait("project prompt",()=>workspaceBrowser?.GetLogicalDescendants().OfType<Button>().Any(x=>
                AutomationProperties.GetAutomationId(x)=="workspace.chooseProject")==true);
            Check(project=="" && !OnPage && selected==null && !OwnedWindows.Any() && input.SelectedText=="raf",
                "personal inspector stays in place without opening another project or native picker");
            capture(tag+"-choose-project",this);
            await Press(Named(inspector,"workspace.back"));
            Select(null,root);
            await Wait("project home",()=>inspectorButton?.IsEffectivelyVisible==true);
            stale.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
            Check(input.Text=="Draft" && workspaceBrowser==null && taskBrowser==null && project==root,"old menu cannot operate another home");
            await ChooseInspectorAction("files");
            await Wait("project files",()=>workspaceBrowser!=null && inspector.IsVisible);
            Check(conversation.IsVisible==!reopen && !OnPage && project==root,"files follow remaining width and project");
            capture(tag+"-home-files",this);
            await Press(Named(inspector,"workspace.back"));
            await Wait("back to composer",()=>workspaceBrowser==null && conversation.IsVisible);
            input.SelectionStart=1; input.SelectionEnd=4;
            await ChooseInspectorAction("browser");
            var browser=taskBrowser ?? throw new InvalidDataException("Home reader missing");
            var address=browser.GetLogicalDescendants().OfType<TextBox>().Single(x=>AutomationProperties.GetName(x)==
                T("网址或搜索词","Address or search terms"));
            address.Text="https://example.invalid/reference";
            var go=Named(browser,T("前往","Go"));
            await Wait("go",()=>go.IsEnabled);
            await Press(go);
            await Wait("home article",()=>browser.GetLogicalDescendants().OfType<TextBox>().Any(t=>t.IsReadOnly &&
                t.Text?.Contains("Second section")==true));
            var expand = browser.GetLogicalDescendants().OfType<Button>().Single(b=>
                AutomationProperties.GetAutomationId(b)=="reader.expand");
            Check(divider.IsVisible == !reopen && conversation.IsVisible == !reopen &&
                expand.IsEffectivelyVisible == !reopen && address.Bounds.Width > 100,
                "home browser follows remaining width with an editable address");
            capture(tag+"-home-reader",this);
            if (reopen)
            {
                Width=960;
                await Wait("still narrow with sidebar",()=>stage.Bounds.Width is >=730 and <760);
                Check(!conversation.IsVisible && !expand.IsEffectivelyVisible, "sidebar counts towards compact threshold");
                void ToggleSidebar() => RaiseEvent(new KeyEventArgs {
                    RoutedEvent=KeyDownEvent, Key=Key.B, KeyModifiers=KeyModifiers.Control });
                ToggleSidebar();
                await Wait("wide after sidebar collapse",()=>!sidebar.IsVisible && divider.IsVisible && conversation.IsVisible);
                Check(expand.IsEffectivelyVisible && taskBrowser==browser && input.SelectedText=="raf",
                    "collapsed sidebar reveals same browser and selection");
                capture(tag+"-sidebar-hidden",this);
                ToggleSidebar();
                Width=740;
                await Wait("back to one pane",()=>sidebar.IsVisible && !conversation.IsVisible && !expand.IsEffectivelyVisible);
            }
            else
            {
                string? loadedAddress=address.Text;
                double originalWidth = inspectorWidth;
                SetSidebar(true);
                await Wait("room for max reader",()=>stage.Bounds.Width>=956);
                foreach (double width in new double[] { 280, 520 })
                {
                    inspectorWidth=width;
                    ResizeStage();
                    await Wait("resize reader",()=>Math.Abs(browser.Bounds.Width-width)<1);
                    var field=address.TranslatePoint(default,browser)!.Value;
                    var browse=browser.GetLogicalDescendants().OfType<ComboBox>().Single();
                    var kind=browse.TranslatePoint(default,browser)!.Value;
                    Check((width==280 ? field.Y >= kind.Y+browse.Bounds.Height : Math.Abs(field.Y-kind.Y)<12)
                        && address.Bounds.Width>100 && address.Text==loadedAddress,
                        "address and navigation reflow at "+width);
                    capture(tag+"-reader-"+width,this);
                }
                inspectorWidth=originalWidth;
                SetSidebar(false);
                ResizeStage();
                await Wait("original columns",()=>sidebar.IsVisible && stage.Bounds.Width<956);
                await Press(expand);
                await Wait("expanded reader",()=>readerExpanded && !conversation.IsVisible && !divider.IsVisible);
                Check(taskBrowser==browser && sidebar.IsVisible && !string.IsNullOrEmpty(loadedAddress) && address.Text==loadedAddress,
                    "expansion keeps site and sidebar");
                capture(tag+"-expanded-reader",this);
                await Press(expand);
                await Wait("reader split again",()=>!readerExpanded && divider.IsVisible && conversation.IsVisible);
                Check(taskBrowser==browser && selected==null && input.SelectedText=="raf","same home draft on collapse");
            }
            await Press(Named(inspector,"reader.return"));
            Check(input.SelectedText=="raf" && !readerExpanded && conversation.IsVisible,
                "browser closes to selected home text");
            Check(taskBrowser==null && selected==null && project==root && input.Text=="Draft" &&
                db.Threads().Count==count && app.Active==null,"home reader does not start or save a conversation");
            input.Clear();
        }
        LayoutApp();
        await Task.Delay(260);
        if (reopen)
        {
            Check(selected?.Title=="local-deny" && input.Text=="saved draft","restart preserves current task and draft");
            await ChooseInspectorAction("progress","en-menu");
            string text=ContentOfPanel();
            Check(text.Contains("Run 1") && text.Contains("Run 2") && text.Contains("Declined") && text.Contains("Completed") &&
                text.Contains("Ended") && text.Contains("Started") && text.Contains("Failed"),"two turns and real dates survive restart");
            SafePanel();
            capture("en-wide-history",this);
            var stale=refreshProgress!;
            var personal=db.Threads().Single(t=>t.Title=="OTHER");
            Select(personal,"");
            stale();
            Check(progressPane==null && inspector.Content==null,"switch clears prior panel and ignores late callback");
            Width=740;
            await ChooseInspectorAction("progress","en-personal-menu");
            Check(ContentOfPanel().Contains("Interrupted") && ContentOfPanel().Contains("Task action") &&
                  !ContentOfPanel().Contains("Declined"),"personal interrupted run without project is isolated");
            SafePanel();
            capture("en-compact-personal",this);
            await Press(Named(inspector,"progress.back"));
            var plan = db.New("Review","","plan") with {Run=Store.Uuid(),Outcome="running"};
            db.StartRun(plan,new("user","secret-fixture"),null);
            db.SaveProposal(plan.Id,"secret-fixture",plan.Run,0);
            plan=plan with {Outcome="completed"};
            db.Put(plan);
            Select(plan,"");
            await ChooseInspectorAction("progress");
            Check(ContentOfPanel().Contains("Review plan") && db.ReviewFor(plan)?.State=="pending" && app.Active==null,
                "reading a pending plan cannot confirm or launch it");
            SafePanel();
            await Press(Named(inspector,"progress.back"));
            db.Delete(plan.Id);
            var legacy=db.New("Legacy","","chat") with { Run=Store.Uuid(),Outcome="completed" };
            db.Put(legacy);
            for (int i=0; i<24; i++) db.Append(legacy.Id,new("assistant","Note "+i+"\n\nLine two\n\nLine three"));
            Select(legacy,"");
            await Wait("long conversation",()=>scroll.ScrollBarMaximum.Y>700);
            scroll.Offset=new(0,320);
            await Task.Delay(220);
            var offset=scroll.Offset.Y;
            await ChooseInspectorAction("progress");
            Check(ContentOfPanel().Contains("Completed") && !ContentOfPanel().Contains("Started"),
                "old task with no boundaries shows known state without invented times");
            await Press(Named(inspector,"progress.back"));
            await Task.Delay(210);
            Check(offset>0 && Math.Abs(scroll.Offset.Y-offset)<2,"narrow return preserves reading position");
            await ChooseInspectorAction("progress");
            db.FlagHistory(legacy.Id,"archived");
            await Wait("archive",()=>progressPane==null);
            Check(inspector.Content==null,"archive clears activity");
            db.FlagHistory(legacy.Id,null);
            Width=740;
            await VerifyHome();
            var previous=db.Threads().Single(t=>t.Title=="local-deny");
            Select(previous,root);
            db.Delete(legacy.Id);
            await ChooseInspectorAction("progress");
            Directory.Move(root,root+".old");
            Directory.CreateDirectory(root);
            await Wait("changed root",()=>progressPane == null);
            Check(inspector.Content==null && selected==previous && input.Text=="saved draft","root replacement clears previous data");
            return;
        }
        await VerifyHome();
        Check(inspectorButton!=null && project==root,"new task retains file access through inspector");
        mode="chat"; input.Text="choices";
        await Press(send);
        await Wait("question",()=>app.Pending?.Card!=null);
        var question=app.Pending!;
        await Press(Named(review,"PDF"));
        var staleMenu=await ChooseInspectorAction("progress","zh-question-menu");
        Check(divider.IsVisible && conversation.IsVisible && inspector.IsVisible && inspector.Bounds.Width>=280 &&
            ContentOfPanel().Contains("待回答") && ContentOfPanel().Contains("询问用户"),"wide split shows real pending question");
        SafePanel();
        capture("zh-wide-question",this);
        Width=740;
        await Wait("narrow",()=>!conversation.IsVisible);
        capture("zh-compact-question",this);
        await Press(Named(inspector,"progress.back"));
        Check(question==app.Pending && !question.Answer.Task.IsCompleted && question.Card!.Selection.SetEquals(["a"]),
            "narrow return keeps pending question and selected choice");
        await ChooseInspectorAction("progress");
        app.Stop();
        await Wait("stopped",()=>app.Active==null);
        Check(ContentOfPanel().Contains("已停止"),"live stop becomes stopped in open inspector");
        await Press(Named(inspector,"progress.back"));
        prefs.Chinese=false;
        Select(null,root);
        db.ChooseFileReview(null,root,true);
        mode="agent";input.Text="local-deny";
        await Press(send);
        await Wait("approval",()=>app.Pending?.File!=null);
        var approval=app.Pending!;
        staleMenu.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Check(progressPane==null,"stale menu cannot open another task");
        await ChooseInspectorAction("progress","en-approval-menu");
        Check(ContentOfPanel().Contains("Needs approval") && ContentOfPanel().Contains("Create file") &&
            !approval.Answer.Task.IsCompleted && !conversation.IsVisible,"compact approval still pending");
        SafePanel();
        capture("en-compact-approval",this);
        Width=1150;
        await Wait("wide",()=>conversation.IsVisible && divider.IsVisible);
        Check(approval==app.Pending && !approval.Answer.Task.IsCompleted,"resizing does not approve");
        await Press(Named(review,"Decline"));
        await Wait("finished",()=>app.Active==null && progressPane!=null && ContentOfPanel().Contains("Completed"));
        Check(ContentOfPanel().Contains("Declined") && !File.Exists(Path.Combine(root,"local-deny.txt")),
            "terminal state and declined step without writing");
        SafePanel();
        capture("en-wide-complete",this);
        await ChooseInspectorAction("hide","en-hide-menu");
        Check(!inspector.IsVisible,"menu hides inspector");
        var file=Path.Combine(root,"fixture.txt");
        File.WriteAllText(file,"secret-fixture");
        input.Text="saved draft"; input.SelectionStart=1; input.SelectionEnd=5;
        await AddPickedFiles([file]);
        var editor=input;
        var current=selected!;
        await ChooseInspectorAction("files");
        await Wait("files",()=>workspaceBrowser!=null);
        await ChooseInspectorAction("changes");
        await Wait("changes",()=>workspaceBrowser!=null && workspaceBrowser.GetLogicalDescendants().OfType<TextBlock>()
            .Any(b=>b.Text=="No file changes in this conversation"));
        await ChooseInspectorAction("progress");
        await Press(Named(inspector,"progress.close"));
        Check(editor==input && input.SelectedText=="aved" && attachments.SequenceEqual([file]) && selected==current,
            "files changes progress and close preserve selection, draft, task and attachment");
        RaiseEvent(new KeyEventArgs {RoutedEvent=KeyDownEvent,Key=Key.D0,KeyModifiers=KeyModifiers.Control|KeyModifiers.Alt});
        await Wait("shortcut",()=>workspaceBrowser!=null);
        Check(workspaceBrowser!=null,"Ctrl+Alt+0 still opens files");
        CloseFiles();
        await ChooseInspectorAction("browser");
        Check(taskBrowser!=null,"read only browser opens without navigation");
        CloseTaskBrowser();
        await ChooseInspectorAction("progress");
        var refresh=refreshProgress!;
        await Press(remoteFilter);
        refresh();
        Check(inCenter && progressPane==null && inspector.Content==null,"page switch clears activity");
        ReturnToTask();
        var other = db.New("OTHER","","chat") with {Run=Store.Uuid(),Outcome="running"};
        db.StartRun(other,new("user","secret-fixture"),null);
        db.BeginStep(other,"secret-fixture");
        var next=current with {Run=Store.Uuid(),Updated=Store.Now,Outcome="running"};
        db.StartRun(next,new("user","secret-fixture"),null);
        db.EndStep(next,db.BeginStep(next,"secret-fixture"),"failed");
        db.Put(next with {Outcome="failed",Updated=Store.Now});
        Check(FlushDraft(),"working draft persisted before restart");
    }
}
