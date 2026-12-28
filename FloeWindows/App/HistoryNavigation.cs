// SPDX-License-Identifier: MPL-2.0
using Avalonia.VisualTree;
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;

namespace Floe.Windows;

internal sealed partial class Store
{
    internal void RememberSelection(Conversation? item, string root) =>
        Set("sidebar.last", item == null ? "new/" + root : item.Id);

    internal (Conversation?, string) RestoreSelection()
    {
        var last = Get("sidebar.last");
        if (last?.StartsWith("new/", StringComparison.Ordinal) == true)
        {
            var root = last[4..];
            return (null, root.Length > 0 && LocalRoots().Contains(root, WorkspaceFolder.Paths) ? root : "");
        }
        var flags = HistoryFlags();
        var list = Threads().Where(t => flags.GetValueOrDefault(t.Id) != "archived");
        var item = list.FirstOrDefault(t => t.Id == last) ?? list.FirstOrDefault();
        return (item, item?.Root ?? "");
    }

    internal Dictionary<string,string> HistoryFlags()
    {
        Dictionary<string,string> flags = [];
        using var cmd = Cmd("SELECT owner,kind FROM history_flags");
        using var rows = cmd.ExecuteReader();
        while (rows.Read()) flags[rows.GetString(0)] = rows.GetString(1);
        return flags;
    }

    internal void FlagHistory(string id, string? kind)
    {
        if (kind == null) Exec("DELETE FROM history_flags WHERE owner=@p0", id);
        else Exec("INSERT OR REPLACE INTO history_flags VALUES(@p0,@p1)", id, kind);
    }
}

// One return destination for an explicit choice from an anonymous notification.
// The existing composer owns the text, selection and attachments.
internal sealed record TrayVisit(Conversation? Source, DraftScope Scope, Conversation? Target = null)
{
    internal static TrayVisit? Capture(Store db, Conversation? source, string project, DraftScope? home)
    {
        var scope = source == null ? home : db.InspectorScope(source);
        if (scope == null || scope.Root != project || source == null && db.DraftScopeFor(project) != scope)
            return null;
        return new(source, scope);
    }

    private static bool SameTurn(Conversation? a, Conversation? b) =>
        a == null ? b == null : b != null && a.Id == b.Id && a.Run == b.Run && a.Root == b.Root;

    internal TrayVisit? Choose(Conversation? current, string project, Conversation next) =>
        Target == null && Scope.Root == project && SameTurn(Source, current) && Source?.Id != next.Id
            ? this with { Target = next } : null;

    internal bool TryRestore(Store db, Conversation? current, string project, out Conversation? original)
    {
        original = null;
        if (Target is not { } target || target.Root != project || !SameTurn(target, current)) return false;
        var live = db.Threads();
        if (!SameTurn(target, live.Find(t => t.Id == target.Id)) ||
            db.HistoryFlags().GetValueOrDefault(target.Id) == "archived") return false;
        if (Source is not { } source) return db.DraftScopeFor(Scope.Root) == Scope;
        var item = live.Find(t => t.Id == source.Id);
        if (item == null || !SameTurn(source, item) || db.InspectorScope(item) != Scope) return false;
        original = item;
        return true;
    }
}

internal sealed partial class Workbench
{
    private TrayVisit? trayVisit;
    private enum CenterPage { None, All, Remote, Resume, Archived }
    private CenterPage centerPage;
    private bool inCenter => centerPage != CenterPage.None;
    private bool remoteOnly
    {
        get => centerPage == CenterPage.Remote;
        set { centerRoot = null; centerPage = value ? CenterPage.Remote : CenterPage.None; }
    }
    private readonly HashSet<string> folded = new(WorkspaceFolder.Paths);

    private void ResetHistory()
    {
        selection=null;
        centerPage = CenterPage.None;
        centerRoot = null;
        CloseTaskSearch();
    }

    private sealed record CenterPosition(BatchScope Scope, Conversation Task, DraftScope? Owner, double Top);
    private CenterPosition? centerPosition;

    private CenterPosition? RememberPosition(BatchScope scope, Conversation task, Button row)
    {
        if (row.Parent is not Control line || line.Parent != centerRows) return null;
        double top = line.Bounds.Y - centerScroll.Offset.Y;
        return top < centerScroll.Viewport.Height && top + line.Bounds.Height > 0
            ? new(scope, task, db.InspectorScope(task), top) : null;
    }

    // A body search first mounts a short placeholder. Wait for the matching row's layout.
    private void RestorePosition(CenterPosition position, Control line)
    {
        void Loaded(object? sender, RoutedEventArgs args)
        {
            line.Loaded -= Loaded;
            if (!ReferenceEquals(position, centerPosition) || line.Parent != centerRows) return;
            centerPosition = null;
            if (closing || Exiting || !inCenter || CurrentScope != position.Scope ||
                selection != null || centerScroll.Offset.Y != 0) return;
            double top = Math.Clamp(position.Top, Math.Min(0, 1 - line.Bounds.Height),
                Math.Max(0, centerScroll.Viewport.Height - line.Bounds.Height));
            centerScroll.Offset = new(0, Math.Clamp(line.Bounds.Y - top, 0, centerScroll.ScrollBarMaximum.Y));
        }
        line.Loaded += Loaded;
    }

    private void ToggleTaskCenter()
    {
        if (BlockPageChange(ToggleTaskCenter)) return;
        var back = !OnPage ? returnToResults : null;
        var position = back != null ? centerPosition : null;
        BeginPage();
        ResetHistory();
        centerQuery.Text = back?.Query ?? "";
        centerRoot = back?.Root;
        centerPage = back?.Page ?? CenterPage.All;
        centerPosition = position;
        if (position != null) centerScroll.Offset = default;
        LoadThreads();
    }

    private Dictionary<string, string> localLabels = new(WorkspaceFolder.Paths);
    private string HistoryProject(string root) => localLabels.GetValueOrDefault(root) ?? WorkspaceLabel(root);

    private void CenterCategories()
    {
        ShowCenter();
        if (centerRoot is { } scope)
        {
            var clear=Do(HistoryProject(scope)+"  ×",()=>{centerRoot=null; LoadThreads();});
            Hint(clear,T("所有项目","All projects"));
            clear.Background=Tint;
            clear.MaxWidth=144;
            centerFilters.Children.Add(clear);
        }
        void Add(CenterPage page,string title)
        {
            var button=Do(title,()=>{centerPage=page;LoadThreads();},centerPage==page);
            if (centerPage==page) {button.Background=navFill; button.Foreground=navLabel;}
            button.Margin=new(1); button.Padding=new(8,6);
            centerFilters.Children.Add(button);
        }
        Add(CenterPage.All,T("当前任务","Current"));
        Add(CenterPage.Remote,T("远程任务 Beta","Remote tasks Beta"));
        Add(CenterPage.Resume,T("需核对","Review"));
        Add(CenterPage.Archived,T("已归档","Archived"));
    }

    private string renderedSidebarFilter = "", renderedTaskFilter = "";

    // TextChanged can arrive after navigation already drew the matching rows.
    // Do not detach a live pointer or keyboard target for the same filter.
    private void FilterChanged()
    {
        if (Exiting) return;
        if (inCenter && renderedTaskFilter != (centerQuery.Text?.Trim() ?? "")) LoadThreads();
    }

    private void LoadThreads(TaskSearch? completed = null, bool lookupOnly = false, bool keepSearchFocus = false)
    {
        // Avalonia may deliver queued TextChanged after the store is closed.
        if (Exiting) return;
        // A late search must not unmount the category or sidebar under a pointer.
        bool centerOnly = completed != null && completed == centerSearch;
        bool sidebarOnly = lookupOnly || completed != null && completed == sidebarSearch;
        if (completed == null && !lookupOnly) RefreshFailedPrompt();
        if (!centerOnly)
        {
            renderedSidebarFilter = search.Text?.Trim() ?? "";
            if (!sidebarOnly) { projects.Children.Clear(); threads.Children.Clear(); }
        }
        if (!sidebarOnly)
        {
            renderedTaskFilter = inCenter ? centerQuery.Text?.Trim() ?? "" : "";
            if (!inCenter) { selection = null; CancelSearch(ref centerSearch); }
            if (!centerOnly) centerFilters.Children.Clear();
            centerRows.Children.Clear();
            centerActions.Children.Clear();
        }
        var roots = WorkspaceRoots();
        localLabels = db.LocalLabels(roots);
        if (!sidebarOnly) LoadRemoteFilter(centerOnly);
        else origins = db.DeviceOrigins(out _);
        var flags = db.HistoryFlags();
        var web = db.WebDraftOwners();
        string? Flag(Conversation t) => flags.GetValueOrDefault(t.Id);
        var query = renderedSidebarFilter;
        Dictionary<string,long> tails = [];
        var all = db.Threads(tails: query.Length > 0 || renderedTaskFilter.Length > 0 ? tails : null);
        var items = all.Where(t=>Flag(t)!="archived")
            .OrderByDescending(t=>Flag(t)=="pinned").ToList();
        if (inCenter && !sidebarOnly)
        {
            var displayedItems = new List<Conversation>();
            foreach (var t in all.OrderByDescending(t=>t.Id==app.Active?.Id).ThenByDescending(t=>Flag(t)=="pinned"))
            {
                if ((Flag(t)=="archived") != (centerPage==CenterPage.Archived)) continue;
                if (centerRoot!=null && !WorkspaceFolder.Paths.Equals(RootOf(t),centerRoot)) continue;
                if (remoteOnly && !origins.ContainsKey(t.Id)) continue;
                if (centerPage == CenterPage.Resume)
                {
                    bool check = t.Mode == "goal" ? db.GoalFor(t)?.State is "paused" or "review" or "blocked" or "interrupted" :
                        t.Outcome is "failed" or "interrupted";
                    if (!check && HistoryPrompt(t) == null && origins.GetValueOrDefault(t.Id)?.Uncertain != true &&
                        db.Waiting(t.Id).Count == 0) continue;
                }
                displayedItems.Add(t);
            }
            bool ready = FilterByMessage(displayedItems, renderedTaskFilter, tails, ref centerSearch);
            if (selection?.Scope != CurrentScope) selection = null;
            if (centerPosition != null && (selection != null || centerPosition.Scope != CurrentScope))
                centerPosition = null;
            if (ready)
            {
                BatchButton(displayedItems, flags);
                Control? anchor = null;
                foreach (var t in displayedItems)
                {
                    var line = HistoryRow(t,Flag(t),web,tails.GetValueOrDefault(t.Id),center:true);
                    centerRows.Children.Add(line);
                    if (centerPosition is { } pos && pos.Task.Id == t.Id && pos.Task.Root == t.Root) anchor = line;
                }
                if (centerPosition is { } position && anchor != null && centerSearch?.Failed != true)
                    RestorePosition(position, anchor);
                else centerPosition = null;
                selection?.Refresh?.Invoke();
            }
            else { batchBar.IsVisible = false; batchBar.Children.Clear(); }
            centerRows.VerticalAlignment=centerRows.Children.Count==0 ? VerticalAlignment.Center : VerticalAlignment.Top;
            if (centerRows.Children.Count==0)
            {
                var blank=Caption(!ready ? T("正在搜索…","Searching…") :
                    centerSearch?.Failed == true ? T("无法搜索正文","Couldn’t search messages") :
                    renderedTaskFilter.Length == 0 ? T("暂无任务","No tasks") : T("无匹配结果","No matches"));
                blank.HorizontalAlignment=HorizontalAlignment.Center;
                blank.Margin=new(0,12);
                centerRows.Children.Add(Glyph("list",Muted,32));
                centerRows.Children.Add(blank);
                if (string.IsNullOrWhiteSpace(centerQuery.Text) && centerPage==CenterPage.All)
                {
                    var scope = CurrentScope;
                    var root = scope.Root ?? "";
                    var target = db.DraftScopeFor(root);
                    Button start = null!;
                    start = Do(T("新建任务","New task"), () =>
                    {
                        if (start.Parent != centerRows || !start.IsEffectivelyVisible || !start.IsEffectivelyEnabled ||
                            selection != null || CurrentScope != scope || DraftBusy) return;
                        if (target == null || db.DraftScopeFor(root) != target)
                        {
                            Notice(T("项目已更改或不可用，请重新选择。","Project changed or unavailable. Choose it again."), true);
                            return;
                        }
                        NewFromHome(root);
                    });
                    AutomationProperties.SetAutomationId(start, "workspace.task.empty.new");
                    start.HorizontalAlignment=HorizontalAlignment.Center;
                    start.Background=Tint;
                    centerRows.Children.Add(start);
                }
            }
        }

        static string RootOf(Conversation t) => WorkspaceFolder.LocalName(t.Root, out var path) ? path : "";
        if (centerOnly) return;
        if (dismissTaskSearch != null)
        {
            // Park focus on the list while a background refresh replaces its buttons.
            // The query box would route Enter to the first result, even if the old hit vanished.
            var matches = taskMatches;
            bool CanReturn() => matches == taskMatches && dismissTaskSearch != null &&
                IsActive && !closing && !Exiting && !updating && OwnedWindows.Count == 0 &&
                matches.IsAttachedToVisualTree() && matches.IsEffectivelyVisible && matches.IsEffectivelyEnabled &&
                query.Length != 0 && search.Text?.Trim() == query && !TextFlowView.Composing(search);
            if (!(keepSearchFocus || completed != null && completed == sidebarSearch) || !CanReturn())
                matches.Tag = null;
            else if (keepSearchFocus && FocusManager?.GetFocusedElement() is Button { Tag: { } key } source &&
                     source.Parent == matches && matches.Focus() && matches.IsFocused)
                matches.Tag = key;
            matches.Children.Clear();
            if (query.Length > 0)
            {
                var found = items.ToList();
                if (!FilterByMessage(found, query, tails, ref sidebarSearch))
                    taskMatches.Children.Add(Caption(T("正在搜索…","Searching…")));
                else
                {
                    var keyToRestore = matches.Tag;
                    matches.Tag = null;
                    Button? target = null;
                    foreach (var t in found)
                    {
                        var row = HistoryRow(t, Flag(t), web, tails[t.Id], lookup:true);
                        matches.Children.Add(row);
                        if (keyToRestore != null && Equals(keyToRestore, row.Tag)) target = row as Button;
                    }
                    if (target != null && matches.IsFocused && CanReturn() && sidebarSearch?.Failed == false)
                        target.Focus(NavigationMethod.Directional);
                    if (sidebarSearch?.Failed == true || found.Count == 0)
                        taskMatches.Children.Add(Caption(sidebarSearch?.Failed == true ?
                            T("无法搜索正文","Couldn’t search messages") : T("无匹配结果","No matches")));
                }
            }
            else CancelSearch(ref sidebarSearch);
        }
        if (sidebarOnly) return;
        var grouped = items.ToLookup(RootOf, WorkspaceFolder.Paths);
        foreach (var root in roots)
        {
            var children = grouped[root];
            var folder = HistoryProject(root);
            if (string.IsNullOrEmpty(folder)) folder = root;
            var line = GridOf("26,*,Auto,Auto");
            bool CurrentProject() => line.IsAttachedToVisualTree() && line.IsEffectivelyVisible &&
                !closing && !Exiting && WorkspaceRoots().Contains(root, WorkspaceFolder.Paths);
            if (children.Any())
            {
                bool expand = folded.Contains(root);
                var toggle = Place(line, IconAction(expand ? "right" : "down",
                    (expand ? T("展开 ", "Expand ") : T("收起 ", "Collapse ")) + folder, () =>
                    {
                        if (!CurrentProject()) return Task.CompletedTask;
                        if (expand) folded.Remove(root); else folded.Add(root);
                        LoadThreads();
                        return Task.CompletedTask;
                    }));
                toggle.Background = Brushes.Transparent;
                toggle.Padding = new(3,6);
                toggle.MinHeight = 34;
                AutomationProperties.SetAutomationId(toggle,"sidebar.disclosure");
            }
            Task StartProject()
            {
                if (CurrentProject()) NewFromHome(root);
                return Task.CompletedTask;
            }
            var start = Place(line, Nav("folder", folder, StartProject),1);
            AutomationProperties.SetAutomationId(start,"sidebar.project");
            var add = Place(line, IconAction("plus", T("新建任务 · ", "New task · ") + folder, StartProject), 2);
            AutomationProperties.SetAutomationId(add,"sidebar.projectNew");
            add.Background = Brushes.Transparent;
            if (!OnPage && !TemporaryChatActive && selected == null && WorkspaceFolder.Paths.Equals(root, project)) NavStyle(start, "folder", folder, true);
            start.MinHeight = 36;
            start.Padding = new(4,6);
            ProjectActions(start,root,StartProject);
            ToolTip.SetTip(start, root);
            var options = RowOptions(line, start, 3, T("项目操作 · ","Project actions · ")+folder, CurrentProject);
            options.Padding = add.Padding = new(5);
            options.MinHeight = add.MinHeight = 34;
            projects.Children.Add(line);
            if (!folded.Contains(root))
                foreach (var t in children) projects.Children.Add(HistoryRow(t, Flag(t), web, tails.GetValueOrDefault(t.Id), true));
        }
        var registered = roots.ToHashSet(WorkspaceFolder.Paths);
        var others = items.Where(t => !registered.Contains(RootOf(t))).ToList();
        if (others.Count != 0)
        {
            var heading = Caption(T("聊天", "Chats"));
            heading.Margin = new(8, 16, 0, 8);
            threads.Children.Add(heading);
        }
        foreach (var t in others) threads.Children.Add(HistoryRow(t, Flag(t), web, tails.GetValueOrDefault(t.Id)));
    }

    private Prompt? HistoryPrompt(Conversation task) =>
        task.Outcome == "running" && app.Pending is { Answer.Task.IsCompleted: false } prompt &&
        app.Active is { } active && active.Id == task.Id && active.Run == task.Run && active.Root == task.Root &&
        app.CanRevealRun(active) ? prompt : null;

    private Control HistoryRow(Conversation t, string? flag, HashSet<string> web, long tail, bool nested = false, bool center = false, bool lookup = false)
    {
        var displayTitle = TaskTitle(t.Title);
        var field = center ? centerQuery : search;
        string terms = center || lookup ? field.Text?.Trim() ?? "" : "";
        var origin = origins.GetValueOrDefault(t.Id);
        // Flat lists lack the sidebar's enclosing project label. Keep this local to the desktop.
        var deviceProject = origin != null && (center || lookup) ? localLabels.GetValueOrDefault(t.Root) : null;
        var result = center ? centerSearch : lookup ? sidebarSearch : null;
        var hit = result?.Hits?.GetValueOrDefault(t.Id);
        var scope = center ? CurrentScope : null;
        bool archived = flag == "archived", pinned = flag == "pinned";
        var pending = archived ? null : HistoryPrompt(t);
        Button row = null!;
        row = Do("", () =>
        {
            if (!archived && Latest() is { } latest) Open(latest);
        });
        Conversation? Latest()
        {
            if (closing || Exiting || updating || selection != null || !row.IsAttachedToVisualTree() ||
                !row.IsEffectivelyVisible || !row.IsEffectivelyEnabled ||
                (center || lookup) && (field != (center ? centerQuery : search) || terms != (field.Text?.Trim() ?? "")) ||
                center && (!inCenter || scope != CurrentScope)) return null;
            var live = db.Threads().Find(x => x.Id == t.Id);
            if (live != t || db.HistoryFlags().GetValueOrDefault(t.Id) != flag ||
                (pending != null || app.Active?.Id == t.Id && app.Pending != null) &&
                (pending == null || !ReferenceEquals(pending, HistoryPrompt(t))) ||
                result != null && (result != (center ? centerSearch : sidebarSearch) ||
                db.ExternalRevision() != result.Revision || db.BatchSnapshot(t, flag).LastMessage != tail ||
                db.DeviceOrigins(out _).GetValueOrDefault(t.Id) != origin || db.WebDraftOwners().Contains(t.Id) != web.Contains(t.Id)))
            {
                LoadThreads();
                return null;
            }
            return live;
        }
        void Open(Conversation current)
        {
            if ((center || lookup) && terms != (field.Text?.Trim() ?? "")) return;
            if (lookup && blockDocumentExit?.Invoke() == true) { CloseTaskSearch(true); return; }
            if (BlockPageChange(() => { if (Latest() is { } live) Open(live); })) return;
            CloseTaskSearch();

            var visit = center && centerPage == CenterPage.All && centerRoot == null && terms.Length == 0
                ? trayVisit?.Choose(selected, project, current) : null;
            var back = scope;
            var position = scope == null ? null : RememberPosition(scope, current, row);
            // A second message jump in the same local run keeps the original list destination.
            if (lookup && hit != null && current == selected &&
                centerPosition is { Owner: { } owner } previous && previous.Scope == returnToResults &&
                InspectorCurrent(previous.Task, owner))
            {
                back = previous.Scope;
                position = previous;
            }
            folded.Remove(current.Root);
            // Reveal the message without tearing down a valid side-by-side preview.
            if (lookup && hit != null && current == selected && back == returnToResults &&
                stage.Bounds.Width >= 760 && (readerExpanded || (divider.IsVisible && conversation.IsEffectivelyVisible)) &&
                ((taskBrowser?.IsEffectivelyVisible == true && readerLifetime is { } reader && reader.CanKeep()) ||
                 (!readerExpanded && inspector.IsEffectivelyVisible && canKeepSidePanel?.Invoke() == true)))
            {
                if (readerExpanded)
                {
                    readerExpanded = false;
                    ResizeStage();
                }
                LoadThreads();
            }
            else Select(current, current.Root);
            if (OnPage || selected != current) return;
            if (back != null)
            {
                trayVisit = visit;
                returnToResults = back;
                centerPosition = position;
            }
            if (hit != null) textFlow?.Find(terms, hit);
        }
        var archivedEntry = archived && selection == null ? db.BatchSnapshot(t, flag) : null;
        bool restorable = archived && t.Outcome != "running" && app.Active?.Id != t.Id;
        void Restore()
        {
            if (!restorable || archivedEntry == null || Latest() == null || app.Active?.Id == t.Id) return;
            try
            {
                if (!db.ChangeBatch([archivedEntry], true, false))
                    Notice(T("任务已变化，请重新选择。","Tasks changed. Select again."),true);
            }
            catch (Microsoft.Data.Sqlite.SqliteException)
            { Notice(T("未保存，请检查本地存储。","Not saved. Check local storage."),true); }
            LoadThreads();
        }
        bool current = !TemporaryChatActive && !OnPage && selected?.Id == t.Id;
        bool runningHere = app.Active is { } active && active.Id == t.Id && active.Run == t.Run;
        var label = Single((pinned && center ? "★  " : "") + (!archived && runningHere && pending == null ? "●  " : "") + displayTitle, 13, current);
        if (current) label.Foreground = navInk;
        if (center || origin != null || terms.Length > 0)
        {
            var source = origin == null ? (t.Root == "" ? "" : HistoryProject(t.Root)) :
                origin.Run == t.Run ? DeviceName(origin) : T("本机接手", "Local follow-up");
            if (deviceProject is { Length: > 0 }) source = deviceProject + "  ·  " + source;
            var match = StateOf(t);
            if (runningHere && app.Pending != null && pending == null && !app.Stopping) match = T("正在运行", "Running");
            var detail = Single(match + (source.Length == 0 ? "" : "  ·  " + source), 11);
            detail.Foreground = pending != null ? PendingInk : current ? navInk : Muted;
            var content = new StackPanel { Spacing = 2, Children = { label, detail } };
            if ((center || lookup) && hit != null)
            {
                var snippet = Single(hit.Snippet, 13);
                snippet.Foreground = Muted;
                AutomationProperties.SetAutomationId(snippet, (lookup ? "taskSearch.snippet." : "center.snippet.") + t.Id);
                content.Children.Insert(1, snippet);
            }
            if (center && selection is { } s) return SelectionRow(s,t,flag,content);
            row.Content = content;
        }
        else row.Content = label;
        if (!center && !lookup && row.Content is Control titleContent)
        {
            row.Content = null;
            var entry = GridOf(pending == null ? "24,*" : "24,*,20");
            Place(entry,Glyph(pinned ? "pin" : "chat",navInk,16));
            Place(entry,titleContent,1);
            if (pending != null) Place(entry, Glyph(pending.Question ? "question" : "review", PendingInk, 16), 2);
            row.Content = entry;
            row.MinHeight = 40;
        }
        Hint(row, deviceProject is { Length: > 0 } ? displayTitle + "  ·  " + deviceProject : displayTitle);
        if (pending != null) AutomationProperties.SetHelpText(row, StateOf(t));
        if (lookup)
        {
            row.HorizontalAlignment = row.HorizontalContentAlignment = HorizontalAlignment.Stretch;
            row.Padding = new(12,9);
            row.Background = current ? navSelected : Brushes.Transparent;
            // Identity only. Latest still validates a fresh click against the store and prompt.
            if (origin?.Revoked != true && result?.Failed == false)
                row.Tag = (terms, t.Id, t.Root, t.Run, origin?.Device, origin?.Run, web.Contains(t.Id),
                    hit?.Sequence, hit?.Block, hit?.Offset);
            AutomationProperties.SetAutomationId(row,"taskSearch.match." + t.Id);
            return row;
        }
        ToolTip.SetTip(row, displayTitle + (pending == null ? "" : "\n" + StateOf(t)) + "\n" + t.Root);
        row.HorizontalAlignment = row.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        row.CornerRadius = new(22); row.Padding = new(13, 8);
        AutomationProperties.SetAutomationId(row,"history." + t.Id);
        if (current)
        {
            row.Background=navSelected;
            FollowChrome(row,()=>
            {
                row.CornerRadius=new(visibleTheme.Compact ? 8:22);
                row.BorderBrush=visibleTheme.Outline ? navInk:Brushes.Transparent;
                row.BorderThickness=new(visibleTheme.Outline ? 1:0);
                row.Padding=visibleTheme.Outline ? new Thickness(12,7) : new Thickness(13,8);
            });
        }
        if (center)
        {
            row.Background=selected?.Id == t.Id ? navSelected : Brushes.Transparent;
            row.CornerRadius=new(6); row.Padding=new(16,9);
        }

        if (selection != null)
        {
            if (nested) row.Margin = new(16,0,0,0);
            return row;
        }
        var menu = new ContextMenu();
        if (archived)
        {
            var command = Item(T("恢复", "Restore"), () => { Restore(); return Task.CompletedTask; });
            command.IsEnabled = restorable;
            menu.Items.Add(command);
        }
        else
        {
            var run = app.Active?.Id == t.Id ? app.Active : null;
            bool CanOrganize() => run == null && app.Active?.Id != t.Id && t.Outcome != "running";
            if (run != null)
            {
                var stop = Item(T("停止任务", "Stop task"), () =>
                {
                    if (menu.IsOpen && Latest() is { } live && live.Run == run.Run &&
                        app.CanRevealRun(run)) app.Stop();
                    return Task.CompletedTask;
                });
                stop.IsEnabled = t.Run == run.Run && app.CanRevealRun(run);
                menu.Items.Add(stop);
            }
            var pin = Item(pinned ? T("取消置顶", "Unpin") : T("置顶", "Pin"), () =>
            {
                if (CanOrganize() && Latest() != null) { db.FlagHistory(t.Id, pinned ? null : "pinned"); LoadThreads(); }
                return Task.CompletedTask;
            });
            var rename = Item(T("重命名", "Rename"), () =>
                CanOrganize() && Latest() is { } a ? RenameTarget(a) : Task.CompletedTask);
            pin.IsEnabled = rename.IsEnabled = CanOrganize();
            menu.Items.Add(pin);
            if (CanOrganize())
            {
                menu.Items.Add(Item(T("归档", "Archive"), () =>
                {
                    if (Latest() is not { } live || live.Outcome == "running" || app.Active?.Id == live.Id ||
                        DocumentBlocksTaskChange(live)) return Task.CompletedTask;
                    var back = inCenter ? CurrentScope : returnToResults ?? new BatchScope(CenterPage.All, null, "");
                    CommitTaskChanges([db.BatchSnapshot(live, flag)], back, restore: false, delete: false);
                    return Task.CompletedTask;
                }));
            }
            menu.Items.Add(rename);
            if (CanOrganize())
            {
                if (t.Mode is "chat" or "agent" && t.Outcome is null or "completed" or "cancelled" &&
                    !origins.ContainsKey(t.Id) && !web.Contains(t.Id))
                    menu.Items.Add(Item(T("移到工作区…", "Move to Workspace…"), () =>
                        MoveConversation(t, () => row.IsAttachedToVisualTree() && row.IsEffectivelyVisible &&
                            terms == (field.Text?.Trim() ?? "") && selection == null)));
                menu.Items.Add(Item(T("删除会话", "Delete conversation"), () => Latest() is { } a ? DeleteTarget(a) : Task.CompletedTask));
            }
        }
        row.ContextMenu = menu;
        var line = GridOf(archived ? "*,Auto,Auto" : "*,Auto");
        if (archived)
        {
            var restore = Place(line, Do(T("恢复", "Restore"), Restore), 1);
            restore.IsEnabled = restorable;
            Hint(restore,T("恢复 ", "Restore ") + displayTitle);
            AutomationProperties.SetAutomationId(restore,"center.restore." + t.Id);
        }
        if (nested) line.Margin = new(16,0,0,0);
        Place(line,row);
        var options = RowOptions(line, row, archived ? 2 : 1,
            T("更多操作 · ","More actions · ")+displayTitle, () => Latest() != null);
        options.Padding = new(6);
        AutomationProperties.SetAutomationId(options,"history.actions."+t.Id);
        return line;
    }

    // Use the same menu and owner for the row, its trailing button and keyboard.
    private Button RowOptions(Grid line, Button row, int column, string label, Func<bool> current)
    {
        var menu = row.ContextMenu!;
        menu.Placement = PlacementMode.BottomEdgeAlignedRight;
        Control? returnFocus = null;
        bool Available() => selection == null && !closing && !Exiting && !updating &&
            row.IsEffectivelyEnabled && row.IsEffectivelyVisible && row.IsAttachedToVisualTree() && current();
        void Remember() => returnFocus = FocusManager?.GetFocusedElement() as Control;
        void Open()
        {
            if (menu.IsOpen || !Available()) return;
            Remember();
            menu.Open(row);
        }
        var more = Place(line, IconAction("more", label, () => { Open(); return Task.CompletedTask; }), column);
        more.IsEnabled = selection == null;
        menu.Opening += (_, e) =>
        {
            if (!Available()) { e.Cancel = true; return; }
            Remember();
        };
        line.ContextRequested += (_, e) =>
        {
            if (e.Handled) return;
            e.Handled = true;
            Open();
        };
        line.AddHandler(KeyDownEvent, (_, e) =>
        {
            if (e.Handled || menu.IsOpen || !(e.Key == Key.Apps && e.KeyModifiers == KeyModifiers.None ||
                e.Key == Key.F10 && e.KeyModifiers == KeyModifiers.Shift)) return;
            e.Handled = true;
            Open();
        }, RoutingStrategies.Tunnel);
        menu.AddHandler(KeyDownEvent, (_, e) =>
        {
            if (e.Key != Key.Escape || !menu.IsOpen) return;
            e.Handled = true;
            var target = returnFocus;
            menu.Close();
            if (target is { IsEffectivelyVisible: true, IsEffectivelyEnabled: true } &&
                TopLevel.GetTopLevel(target) == this && !closing && !Exiting) target.Focus();
        }, RoutingStrategies.Tunnel);
        menu.Closed += (_, _) => returnFocus = null;
        row.DetachedFromVisualTree += (_, _) => { if (menu.IsOpen) menu.Close(); };
        return more;
    }
}
