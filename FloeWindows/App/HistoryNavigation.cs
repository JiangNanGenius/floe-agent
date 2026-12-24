// SPDX-License-Identifier: MPL-2.0
using Avalonia.VisualTree;
using Avalonia.Automation;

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

internal sealed partial class Workbench
{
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
        search.Text = "";
        search.IsVisible = false;
    }

    private void ToggleTaskCenter()
    {
        if (BlockPageChange(ToggleTaskCenter)) return;
        var back = !OnPage ? returnToResults : null;
        BeginPage();
        ResetHistory();
        centerQuery.Text = back?.Query ?? "";
        centerRoot = back?.Root;
        centerPage = back?.Page ?? CenterPage.All;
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
        if (renderedSidebarFilter != (search.Text?.Trim() ?? "") ||
            inCenter && renderedTaskFilter != (centerQuery.Text?.Trim() ?? "")) LoadThreads();
    }

    private void LoadThreads(TaskSearch? completed = null)
    {
        // Avalonia may deliver queued TextChanged after the store is closed.
        if (Exiting) return;
        // A late search must not unmount the category or sidebar under a pointer.
        bool centerOnly = completed != null && completed == centerSearch;
        bool sidebarOnly = completed != null && completed == sidebarSearch;
        if (completed == null) RefreshFailedPrompt();
        if (!centerOnly)
        {
            renderedSidebarFilter = search.Text?.Trim() ?? "";
            projects.Children.Clear();
            threads.Children.Clear();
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
                    if (!check && origins.GetValueOrDefault(t.Id)?.Uncertain != true && db.Waiting(t.Id).Count == 0) continue;
                }
                displayedItems.Add(t);
            }
            bool ready = FilterByMessage(displayedItems, renderedTaskFilter, tails, ref centerSearch);
            if (selection?.Scope != CurrentScope) selection = null;
            if (ready)
            {
                BatchButton(displayedItems, flags);
                foreach (var t in displayedItems)
                    centerRows.Children.Add(HistoryRow(t,Flag(t),web,tails.GetValueOrDefault(t.Id),center:true));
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
                    string root=centerRoot??"";
                    var start=Do(T("新建任务","New task"),()=>Select(null,root));
                    start.HorizontalAlignment=HorizontalAlignment.Center;
                    start.Background=Tint;
                    centerRows.Children.Add(start);
                }
            }
        }

        static string RootOf(Conversation t) => WorkspaceFolder.LocalName(t.Root, out var path) ? path : "";
        if (centerOnly) return;
        if (!FilterByMessage(items, query, tails, ref sidebarSearch))
        {
            threads.Children.Add(Caption(T("正在搜索…","Searching…")));
            return;
        }
        var grouped = items.ToLookup(RootOf, WorkspaceFolder.Paths);
        foreach (var root in roots)
        {
            var children = grouped[root];
            if (query.Length > 0 && !children.Any()) continue;
            var folder = HistoryProject(root);
            if (string.IsNullOrEmpty(folder)) folder = root;
            var line = GridOf("26,*,Auto,Auto");
            bool CurrentProject() => line.IsAttachedToVisualTree() && line.IsEffectivelyVisible &&
                !closing && !Exiting && WorkspaceRoots().Contains(root, WorkspaceFolder.Paths);
            if (query.Length == 0 && children.Any())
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
            var options = Place(line, IconAction("more",T("项目操作 · ","Project actions · ")+folder,() =>
            {
                if (start.IsAttachedToVisualTree()) start.ContextMenu!.Open(start);
                return Task.CompletedTask;
            }),3);
            options.Padding = add.Padding = new(5);
            options.MinHeight = add.MinHeight = 34;
            projects.Children.Add(line);
            if (!folded.Contains(root) || query.Length != 0)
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
        if (query.Length > 0 && items.Count == 0) threads.Children.Add(Caption(T("无匹配结果", "No matches")));
    }

    private Control HistoryRow(Conversation t, string? flag, HashSet<string> web, long tail, bool nested = false, bool center = false)
    {
        var displayTitle = TaskTitle(t.Title);
        var field = center ? centerQuery : search;
        string terms = field.Text?.Trim() ?? "";
        var origin = origins.GetValueOrDefault(t.Id);
        var result = center ? centerSearch : sidebarSearch;
        var hit = result?.Hits?.GetValueOrDefault(t.Id);
        var scope = center ? CurrentScope : null;
        bool archived = flag == "archived", pinned = flag == "pinned";
        Button row = null!;
        row = Do("", () =>
        {
            if (!archived && Latest() is { } latest) Open(latest);
        });
        Conversation? Latest()
        {
            if (closing || Exiting || updating || selection != null || !row.IsAttachedToVisualTree() ||
                !row.IsEffectivelyVisible || field != (center ? centerQuery : search) ||
                terms != (field.Text?.Trim() ?? "") || center && (!inCenter || scope != CurrentScope)) return null;
            var live = db.Threads().Find(x => x.Id == t.Id);
            if (live != t || db.HistoryFlags().GetValueOrDefault(t.Id) != flag ||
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
            if (terms != (field.Text?.Trim() ?? "")) return;
            if (BlockPageChange(() => { if (Latest() is { } live) Open(live); })) return;
            search.Text = ""; search.IsVisible = false;

            folded.Remove(current.Root);
            Select(current, current.Root);
            if (OnPage || selected != current) return;
            if (scope != null && terms.Length > 0) returnToResults = scope;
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
        var label = Single((pinned && center ? "★  " : "") + (app.Active?.Id == t.Id ? "●  " : "") + displayTitle, 13, current);
        if (current) label.Foreground = navInk;
        if (center || origin != null || terms.Length > 0)
        {
            var source = origin == null ? (t.Root == "" ? "" : selection == null ? HistoryProject(t.Root) : WorkspaceLabel(t.Root)) :
                origin.Run == t.Run ? DeviceName(origin) : T("本机接手", "Local follow-up");
            var match = terms.Length == 0 || hit != null ? StateOf(t) : T("标题", "Title");
            if (center && selection != null && origin == null && WorkspaceFolder.LocalName(t.Root, out var path))
            {
                var parent = Path.GetFileName(Path.GetDirectoryName(path));
                if (!string.IsNullOrEmpty(parent)) source = Path.Combine(parent, source);
            }
            var detail = Single(match + (source.Length == 0 ? "" : "  ·  " + source), 11);
            detail.Foreground = current ? navInk : Muted;
            var content = new StackPanel { Spacing = 2, Children = { label, detail } };
            if (center && hit != null)
            {
                var snippet = Single(hit.Snippet, 13);
                snippet.Foreground = Muted;
                AutomationProperties.SetAutomationId(snippet, "center.snippet." + t.Id);
                content.Children.Insert(1, snippet);
            }
            if (center && selection is { } s) return SelectionRow(s,t,flag,content);
            row.Content = content;
        }
        else row.Content = label;
        if (!center && row.Content is Control titleContent)
        {
            row.Content = null;
            var entry = GridOf("24,*");
            Place(entry,Glyph(pinned ? "pin" : "chat",navInk,16));
            Place(entry,titleContent,1);
            row.Content = entry;
            row.MinHeight = 40;
        }
        Hint(row, displayTitle);
        ToolTip.SetTip(row, displayTitle + "\n" + t.Root);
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
            menu.Items.Add(Item(pinned ? T("取消置顶", "Unpin") : T("置顶", "Pin"), () =>
            {
                if (Latest() != null) { db.FlagHistory(t.Id, pinned ? null : "pinned"); LoadThreads(); }
                return Task.CompletedTask;
            }));
            if (app.Active?.Id != t.Id)
                menu.Items.Add(Item(T("归档", "Archive"), () =>
                {
                    if (Latest() is not { } live || live.Outcome == "running" || app.Active?.Id == live.Id) return Task.CompletedTask;
                    db.FlagHistory(live.Id, "archived");
                    if (selected?.Id == live.Id) Select(null, project);
                    else LoadThreads();
                    return Task.CompletedTask;
                }));
            if (app.Active?.Id == t.Id)
            {
                menu.Items.Add(Item(T("停止任务", "Stop task"), () =>
                {
                    if (Latest() is { } live && app.Active?.Id == live.Id && app.Active.Run == t.Run) app.Stop();
                    return Task.CompletedTask;
                }));
            }
            else
            {
                menu.Items.Add(Item(T("重命名", "Rename"), () => Latest() is { } a ? RenameTarget(a) : Task.CompletedTask));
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
        var options = Place(line,IconAction("more",T("更多操作 · ","More actions · ")+displayTitle,() =>
        {
            if (Latest()!=null) menu.Open(row);
            return Task.CompletedTask;
        }),archived ? 2 : 1);
        options.Padding = new(6);
        AutomationProperties.SetAutomationId(options,"history.actions."+t.Id);
        return line;
    }
}
