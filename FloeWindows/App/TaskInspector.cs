// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using System.Globalization;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Button? inspectorButton;
    private MenuFlyout? inspectorMenu;
    private Grid? progressPane;
    private Action? refreshProgress;
    private DispatcherTimer? progressClock;
    private long inspectorRevision;

    private Button InspectorButton()
    {
        Button button = null!;
        button = IconAction("inspector", T("任务检查器","Task Inspector"), () =>
        {
            if (button == inspectorButton && button.IsEffectivelyVisible && !OnPage && !TemporaryChatActive &&
                !Exiting && !closing && !updating && button.IsEffectivelyEnabled)
            {
                try
                {
                    if (selected is { } task && project == task.Root && db.InspectorScope(task) is { } scope)
                        ShowInspectorMenu(button,task,scope);
                    else if (HomeVisible && !DraftBusy && homeScope is { } home && HomeInspectorCurrent(home))
                        ShowInspectorMenu(button,null,home);
                    else Notice(T("任务不可用","Task unavailable"),true);
                }
                catch (Exception e) when (e is not OutOfMemoryException)
                { Notice(T("无法打开任务检查器","Cannot open Task Inspector"),true); }
            }
            return Task.CompletedTask;
        });
        button.Width = button.Height = 44;
        AutomationProperties.SetAutomationId(button,"workspace.task.inspector");
        return button;
    }

    private bool InspectorCurrent(Conversation task, DraftScope scope) =>
        !OnPage && !TemporaryChatActive && !closing && !Exiting && !updating &&
        selected?.Id == task.Id && selected.Run == task.Run && project == task.Root &&
        selected.Root == task.Root && db.InspectorScope(task) == scope;

    private bool HomeInspectorCurrent(DraftScope scope)
    {
        if (selected != null || TemporaryChatActive || OnPage || Exiting || closing || updating ||
            scope != homeScope || scope.Root != project) return false;
        try { return db.DraftScopeFor(project) == scope; }
        catch (Exception e) when (e is not OutOfMemoryException) { return false; }
    }

    private void ShowInspectorMenu(Button button, Conversation? task, DraftScope scope)
    {
        inspectorMenu?.Hide();
        var menu = inspectorMenu = new MenuFlyout();
        long revision = ++inspectorRevision;
        var editor = input;
        bool Current() => editor == input && button.IsEffectivelyEnabled &&
            (task == null ? !DraftBusy && HomeInspectorCurrent(scope) : InspectorCurrent(task,scope));
        menu.Closed += (_,_) => Dispatcher.UIThread.Post(() =>
        {
            if (inspectorMenu == menu && !menu.IsOpen) inspectorMenu = null;
        });
        void Add(string id, string title, Func<Task> action)
        {
            var entry = Item(title, async () =>
            {
                if (inspectorMenu != menu || revision != inspectorRevision || inspectorButton != button ||
                    !button.IsEffectivelyVisible || !Current()) return;
                inspectorRevision++;
                await action();
            });
            AutomationProperties.SetAutomationId(entry,"workspace.task."+id);
            menu.Items.Add(entry);
        }
        async Task Files(bool changes)
        {
            if (blockDocumentExit?.Invoke() == true) return;
            CloseFiles();
            await BrowseWorkspace(scope.Root,showChanges:changes);
        }
        if (task == null)
            Add("files",T("文件","Files"), () => Files(false));
        else if (task.Root.Length != 0)
        {
            Add("changes",T("变更","Changes"),() => Files(true));
            Add("files",T("文件","Files"),() => Files(false));
        }
        if (compose.IsVisible) Add("browser",T("浏览器","Browser"),OpenTaskBrowser);
        if (task != null)
        {
            if (HasDelegations(task)) Add("children",T("子代理","Subagents"),ShowDelegations);
            Add("progress",T("进度","Progress"),() =>
            {
                if (progressPane == null && blockDocumentExit?.Invoke() != true) ShowProgress(task,scope);
                return Task.CompletedTask;
            });
            Add("schedules",T("定时任务","Scheduled Tasks"),ScheduleDialog);
        }
        if (inspector.IsVisible)
        {
            menu.Items.Add(new Separator());
            Add("hide",T("隐藏检查器","Hide Inspector"),() => { HideInspector(); return Task.CompletedTask; });
        }
        menu.ShowAt(button);
    }

    private void EmptyHomeFiles(DraftScope scope)
    {
        CloseFiles();
        var editor = input;
        var pane = workspaceBrowser = GridOf("*", "Auto,*");
        var head = Place(pane, GridOf("Auto,*"));
        var back = Place(head, Do(T("返回", "Back"), () => { if (workspaceBrowser == pane) HideInspector(); }));
        AutomationProperties.SetAutomationId(back,"workspace.back");
        Place(head, Single(T("文件","Files"),15,true),1);
        head.Margin = new(12,8);
        AttachInspectorReturn(head,HideInspector);
        var empty = Place(pane, new StackPanel { Spacing=12, HorizontalAlignment=HorizontalAlignment.Center,
            VerticalAlignment=VerticalAlignment.Center },0,1);
        empty.Children.Add(Glyph("folder",Muted,32));
        empty.Children.Add(Single(T("尚未选择项目","No project selected"),15,true));
        bool picking = false;
        bool Current() => workspaceBrowser == pane && editor == input && !DraftBusy &&
            HomeInspectorCurrent(scope) && !preparing;
        var pick = ButtonOf(T("选择项目…","Choose Project…"),async () =>
        {
            if (picking || !Current()) return;
            picking = true;
            try
            {
                await PickFolder(browse: false, currentInspector: Current);
            }
            finally { picking=false; }
        });
        AutomationProperties.SetAutomationId(pick,"workspace.chooseProject");
        pick.HorizontalAlignment=HorizontalAlignment.Center;
        empty.Children.Add(pick);
        inspector.Content = pane;
        ResizeStage();
    }

    // A registered folder can still deny enumeration. Keep the personal draft until the list is ready.
    private async Task InspectPickedProject(DraftScope target, Func<bool> current)
    {
        using var loading = new CancellationTokenSource();
        var token = loading.Token;
        Action cancel = loading.Cancel;
        disposeBrowser = cancel;
        FolderListing first;
        try
        {
            first = await Task.Run(() =>
            {
                var folder = new WorkspaceFolder(target.Root);
                if (folder.Version != target.Stamp) throw new IOException();
                return ReadFolderListing(folder, ".", token);
            }, token);
            if (token.IsCancellationRequested || !current()) return;
            if (db.DraftScopeFor(target.Root) != target) throw new IOException();
            if (DraftUnavailable) { Notice(DraftFailure,true); return; }
            if (!FlushDraft()) return;
            // A historical conversation can keep a removed folder in LocalRoots.
            if (!db.RegisteredLabels().ContainsKey(target.Root) || db.DraftScopeFor(target.Root) != target)
                throw new IOException();
        }
        catch (Exception e) when (e is not OutOfMemoryException)
        {
            if (!token.IsCancellationRequested && current())
                Notice(T("无法读取项目文件，请重新选择文件夹。", "Could not read project files. Choose a folder again."), true);
            return;
        }
        finally
        {
            if (disposeBrowser == cancel) disposeBrowser = null;
        }

        // Don't register a second time after the read or revive a removed project.
        SelectAfterDraftSaved(null, target.Root, registeredHome: target);
        if (HomeInspectorCurrent(target)) await BrowseWorkspace(target.Root, initial: first);
    }

    private void HideInspector()
    {
        if (blockDocumentExit?.Invoke() == true) return;
        if (taskBrowser != null && leaveInspector != null) { leaveInspector(); return; }
        // A split inspector leaves the conversation interactive while it is open.
        bool split = (progressPane != null || workspaceBrowser != null) && conversation.IsEffectivelyVisible;
        bool keepFocus = split && (sidebar.IsKeyboardFocusWithin ||
            conversation.IsKeyboardFocusWithin && inspectorButton?.IsKeyboardFocusWithin != true);
        if (split) textFlow?.KeepReadingAnchor();
        CloseTaskBrowser();
        CloseFiles();
        if (!keepFocus && (!split || textFlow?.RefocusFind() != true)) FocusComposer();
    }

    private void CloseProgress()
    {
        inspectorRevision++;
        inspectorMenu?.Hide();
        inspectorMenu = null;
        progressClock?.Stop();
        progressClock = null;
        refreshProgress = null;
        if (progressPane != null && inspector.Content == progressPane) inspector.Content = null;
        progressPane = null;
    }

    private void RefreshInspector() => refreshProgress?.Invoke();

    private void ShowProgress(Conversation task, DraftScope scope)
    {
        CloseTaskBrowser();
        CloseFiles();
        var pane = progressPane = GridOf("*","52,*");
        AutomationProperties.SetAutomationId(pane,"inspector.progress");
        var head = GridOf("Auto,*,Auto");
        var back = Place(head,Do(T("返回","Back"),() => { if (progressPane == pane) HideInspector(); }));
        AutomationProperties.SetAutomationId(back,"progress.back");
        var title = Place(head,Single(T("进度","Progress"),15,true),1);
        var close = Place(head,IconAction("remove",T("隐藏检查器","Hide Inspector"),() =>
        {
            if (progressPane == pane) HideInspector();
            return Task.CompletedTask;
        }),2);
        AutomationProperties.SetAutomationId(close,"progress.close");
        AttachInspectorReturn(head, HideInspector);
        void Adapt()
        {
            bool compact = stage.Bounds.Width < 760;
            back.IsVisible = compact;
            close.IsVisible = !compact;
            title.Margin = new(compact ? 6 : 12,0,0,0);
        }
        pane.SizeChanged += (_,_) => Adapt();
        Adapt();
        Place(pane,new Border { Child=head, Padding=new(6,0), BorderBrush=Edge,BorderThickness=new(0,0,0,1) });
        var list = new StackPanel { Spacing=18, Margin=new(16,16,16,24) };
        Place(pane,new ScrollViewer { Content=list },0,1);
        inspector.Content = pane;
        canKeepSidePanel = () => progressPane == pane && pane.IsEffectivelyVisible &&
            inspector.Content == pane && InspectorCurrent(task,scope);
        ResizeStage();
        var timer = progressClock = new DispatcherTimer { Interval=TimeSpan.FromMilliseconds(500) };
        ((long,long), long, string?, Prompt?, bool)? previous = null;
        var pages = new Dictionary<string,Stack<long>>();
        void RefreshPanel(string? locate = null)
        {
            if (pane != progressPane) return;
            try
            {
                if (!InspectorCurrent(task,scope)) { CloseFiles(); return; }
                var key = (db.InspectorRevision(),selected!.Updated,selected.Outcome,app.Pending,app.Stopping);
                if (previous == key) return;
                previous = key;
                var through = pages.ToDictionary(pair => pair.Key,pair => pair.Value.Peek());
                var (count,runs,earlier) = db.InspectorHistory(task,scope,through);
                list.Children.Clear();
                if (runs.Count == 0)
                {
                    list.Children.Add(Text(task.Run == null ? T("尚未运行","No runs yet") : StateOf(selected),15,true));
                    return;
                }
                foreach (var run in runs)
                {
                    if (list.Children.Count > 0) list.Children.Add(new Border { Background=Edge, Height=1 });
                    bool hasEarlier = earlier.TryGetValue(run.Id,out var edge);
                    bool hasNewer = pages.TryGetValue(run.Id,out var history);
                    var navigation = hasEarlier || hasNewer ? new WrapPanel() : null;
                    var entry = ProgressRun(selected,run,count--,navigation);
                    list.Children.Add(entry);
                    if (navigation == null) continue;
                    void Turn(bool back)
                    {
                        if (pane != progressPane || !list.Children.Contains(entry)) return;
                        if (back)
                        {
                            var stack = history ?? (pages[run.Id] = new Stack<long>());
                            stack.Push(edge);
                        }
                        else if (history != null)
                        {
                            history.Pop();
                            if (history.Count == 0) pages.Remove(run.Id);
                        }
                        // RefreshPanel rechecks owner, run and scope before reading.
                        previous = null;
                        RefreshPanel(run.Id);
                    }
                    if (hasEarlier) navigation.Children.Add(Do(T("更早操作","Earlier actions"),() => Turn(true)));
                    if (hasNewer) navigation.Children.Add(Do(T("较新操作","Newer actions"),() => Turn(false)));
                    if (locate == run.Id) Dispatcher.UIThread.Post(() =>
                    {
                        if (pane == progressPane && list.Children.Contains(entry)) navigation.BringIntoView();
                    },DispatcherPriority.Loaded);
                }
                if (count > 0) list.Children.Add(Caption(T("显示最近 30 轮","Showing the last 30 runs")));
            }
            catch (Exception e) when (e is not OutOfMemoryException)
            {
                CloseFiles();
                if (!Exiting && !closing) Notice(T("无法读取进度","Progress unavailable"),true);
            }
        }
        timer.Tick += (_,_) => RefreshPanel();
        // No database or filesystem reads for individual streaming tokens.
        refreshProgress = () =>
        {
            if (selected?.Run != task.Run || selected?.Id != task.Id || project != task.Root ||
                previous?.Item3 != selected?.Outcome || previous?.Item4 != app.Pending || previous?.Item5 != app.Stopping)
                RefreshPanel();
        };
        timer.Start();
        RefreshPanel();
    }

    private Control ProgressRun(Conversation task, InspectorRun run, long number, WrapPanel? navigation)
    {
        bool current = task.Run == run.Id;
        bool live = current && ViewingRun;
        string outcome = current ? task.Outcome ?? "" : run.Outcome ?? "";
        string state = current && (live || task.Mode == "goal") ? StateOf(task) :
            outcome is "completed" or "failed" or "cancelled" or "interrupted" ? StateOf(task with
                { Run=run.Id, Mode="agent", Outcome=outcome }) :
            outcome == "blocked" ? T("受限","Blocked") : T("状态未记录","Status unavailable");
        var rows = new StackPanel { Spacing=8 };
        if (current && !live && task.Mode == "plan" && task.Outcome == "completed")
            state = db.InspectorPlanState(task) switch
            {
                "pending" => T("待确认计划","Review plan"),
                "confirmed" => T("已确认，尚未开始","Confirmed, not started"),
                _ => state
            };
        var header = GridOf("*,Auto");
        Place(header,Single(T($"第 {number} 轮",$"Run {number}"),15,true));
        var label = Place(header,Single(state,13,true),1);
        label.Foreground = live && app.Pending != null || outcome is "failed" or "interrupted" ? PendingInk :
            live || outcome == "completed" ? Accent : Muted;
        rows.Children.Add(header);
        static string? Time(long? value) => value is >0 and <=253402300799999 ?
            DateTimeOffset.FromUnixTimeMilliseconds(value.Value).ToLocalTime()
                .ToString("yyyy-MM-dd HH:mm:ss",CultureInfo.InvariantCulture) : null;
        if (Time(run.Start) is { } start) rows.Children.Add(Caption(T("开始  ","Started  ")+start));
        if (Time(run.End) is { } end) rows.Children.Add(Caption(T("结束  ","Ended  ")+end));
        if (navigation != null) rows.Children.Add(navigation);
        if (run.Actions.Count > 0)
        {
            var actions = new StackPanel { Spacing=10 };
            foreach (var action in run.Actions)
            {
                var row = GridOf("*,Auto");
                // Only local guidance uses the empty tool name. Never display its preview.
                bool guidance = action.Tool.Length == 0;
                var title = guidance ? T("追加指引","Guidance") : app.ToolLabel(action.Tool);
                var detail = guidance ? app.Delivery(action.State,live) : app.StepState(action.State,live);
                Place(row,Text(title,13)).Margin = new(0,0,6,0);
                var status = Place(row,Text(detail,12),1);
                status.MaxWidth = 110;
                status.Foreground = Muted;
                actions.Children.Add(row);
            }
            rows.Children.Add(Box(actions,PanelColor));
        }
        return rows;
    }
}
