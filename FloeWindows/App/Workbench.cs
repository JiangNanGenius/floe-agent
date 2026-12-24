// SPDX-License-Identifier: MPL-2.0
using Avalonia.Controls.ApplicationLifetimes;
using Avalonia.Controls.Notifications;
using Avalonia.Input;
using Avalonia.Platform;
using Avalonia.Platform.Storage;
using Avalonia.Styling;
using System.Text;
using System.Text.Json.Nodes;
using System.Diagnostics;

namespace Floe.Windows;

internal sealed partial class Workbench : Window
{
    private readonly Runtime app;
    private Preferences prefs => app.Settings;
    private Store db => app.Db;
    private string T(string zh, string en) => prefs.T(zh, en);
    private Conversation? selected;
    private string project = "";
    private string mode = "agent";
    private TextBox search = new(), input = new();
    private StackPanel transcript = new(), threads = new();
    private ScrollViewer scroll = new();
    private TextBlock status = new(), title = new();
    private WrapPanel files = new();
    private SelectableTextBlock live = new();
    private Border review = new();
    private Button send = new(), retry = new();
    private Expander terminal = new();
    private TextBox console = new();
    private Prompt? displayed;
    private bool running;
    private bool closing;
    private bool updating;
    private readonly List<string> attachments = [];
    private WindowNotificationManager? notifications;
    private readonly DispatcherTimer periodic = new() { Interval = TimeSpan.FromHours(1) };
    public bool Exiting { get; private set; }
    private bool Dark => ActualThemeVariant == ThemeVariant.Dark;
    private IBrush Surface => Brush.Parse(Dark ? "#1F1F20" : "#FFFFFF");
    private IBrush PanelColor => Brush.Parse(Dark ? "#202021" : "#F5F5F7");
    private IBrush Ink => Brush.Parse(Dark ? "#ECF0F6" : "#202638");
    private IBrush Muted => Brush.Parse(Dark ? "#ACB7C8" : "#59677A");
    private IBrush Edge => Brush.Parse(Dark ? "#38383B" : "#DEE4EC");
    private IBrush Tint => Brush.Parse(Dark ? "#24364B" : "#E1EDFC");
    private static IBrush Blue => Brush.Parse("#3675EF");
    static TControl Place<TControl>(Grid grid, TControl item, int col = 0, int row = 0) where TControl : Control
    {
        Grid.SetColumn(item, col); Grid.SetRow(item, row); grid.Children.Add(item); return item;
    }
    static Grid GridOf(string cols, string rows = "*") => new() { ColumnDefinitions = new(cols), RowDefinitions = new(rows) };
    TextBlock Text(string label, double size = 14, bool strong = false) => new()
    {
        Text = label,
        FontSize = size,
        FontWeight = strong ? FontWeight.SemiBold : FontWeight.Normal,
        VerticalAlignment = VerticalAlignment.Center,
        TextWrapping = TextWrapping.Wrap,
        Foreground = Ink
    };
    static StackPanel Row(params Control[] items)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        foreach (var item in items) row.Children.Add(item);
        return row;
    }
    Border Box(Control child, IBrush color, double pad = 12, double radius = 10) => new()
    {
        Background = color,
        Padding = new(pad),
        CornerRadius = new(radius),
        Child = child
    };
    Button ButtonOf(string label, Func<Task> action, bool primary = false)
    {
        var b = new Button
        {
            Content = label,
            Padding = new(12, 8),
            Background = primary ? Blue : Brushes.Transparent,
            Foreground = primary ? Brushes.White : Ink,
            CornerRadius = new(8),
            BorderThickness = new(0),
            VerticalAlignment = VerticalAlignment.Center,
            HorizontalContentAlignment = HorizontalAlignment.Center
        };
        b.Click += async (_, _) => { try { await action(); } catch (Exception e) { Notice(e.Message, true); } };
        return b;
    }
    Button Do(string label, Action action, bool primary = false) => ButtonOf(label, () => { action(); return Task.CompletedTask; }, primary);
    void Notice(string text, bool error = false)
    {
        status.IsVisible = true;
        status.Text = RuntimeText(text, 160);
        notifications?.Show(new Notification("Floe Agent", RuntimeText(text, 360), error ? NotificationType.Error : NotificationType.Information));
    }
    static string RuntimeText(string s, int limit) => s.Length > limit ? s[..limit] + "…" : s;

    public Workbench(Runtime runtime)
    {
        if (Program.Smoke && (Environment.GetEnvironmentVariable("FLOE_TEST_RETURN_PORT") != null ||
            Environment.GetEnvironmentVariable("FLOE_TEST_DRAFT_ID") != null))
            ShowActivated = false;
        app = runtime;
        db.PrepareQueue();
        queuePreference = db.InputPolicies();
        KeyDown += Shortcuts;
        AddHandler(KeyDownEvent, (_,e) =>
        {
            if (e.Key == Key.F || inSpace && e.Key == Key.Tab && e.KeyModifiers==KeyModifiers.Control)
                Shortcuts(this,e);
        }, Avalonia.Interactivity.RoutingStrategies.Tunnel);
        Title = "Floe Agent"; Width = 1180; Height = 800; MinWidth = 740; MinHeight = 600;
        Icon = new WindowIcon(AssetLoader.Open(new Uri("avares://FloeAgent/Floe.ico")));
        (selected, project) = db.RestoreSelection();
        foreach (var root in WorkspaceRoots())
            if (!WorkspaceFolder.Paths.Equals(root,project)) folded.Add(root);
        mode = selected?.Mode ?? prefs.DefaultMode;
        InitializeDrafts();
        BindHomeScope();
        LayoutApp();
        app.Changed += Refresh;
        app.Output += text =>
        {
            if (!ViewingRun) return;
            terminal.IsVisible = true;
            var log = console.Text + text + "\n"; console.Text = log.Length > 32768 ? log[^32768..] : log;
            console.CaretIndex = console.Text.Length;
        };
        app.Finished += result =>
        {
            if (prefs.Notifications && !closing && !runningGoal)
            {
                var message = result switch
            {
                "completed" => T("任务完成", "Task completed"),
                "cancelled" => T("已停止", "Stopped"),
                    _ => T("任务未完成", "Task failed")
                };
                message += "  ·  " + lastRunTitle;
                status.IsVisible = true;
                status.Text = message;
#if WINDOWS
                if (!IsActive) Program.Notify(message);
#endif
            }
            if (closing) Exit();
        };
        Closing += (_, e) =>
        {
            CloseTextFlow();
            CloseTaskBrowser();
            if (Exiting) return;
            e.Cancel = true;
            FlushDraft();
            if (prefs.Tray && OperatingSystem.IsWindows()) Hide(); else Dispatcher.UIThread.Post(Exit);
        };
        ActualThemeVariantChanged += (_, _) => Dispatcher.UIThread.Post(LayoutApp);
        periodic.Tick += async (_, _) => await CheckUpdates(false);
        bool initialized = false;
        Opened += async (_, _) =>
        {
            if (initialized) return;
            initialized = true;
            notifications = new WindowNotificationManager(this) { MaxItems = 2, Position = NotificationPosition.TopRight, Margin = new(0, 52, 0, 0) };
            if (Program.Smoke) { await SmokeTest(); return; }
            if (OperatingSystem.IsWindows())
            {
                await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
                if (Environment.GetCommandLineArgs().Contains("--floe-update-health"))
                {
                    if (IsVisible && input.Bounds.Width > 0 && File.Exists(Path.Combine(AppContext.BaseDirectory, "Core", "FloeCoreHost.exe")))
                        Floe.Windows.Updates.StartupHealth.NotifyReady();
                }
                else
                {
                    try { await app.Updates.RunStartupRecoveryAsync(CancellationToken.None); }
                    catch (Exception ex) { Notice(ex.Message, true); }
                }
            }
            if (Environment.GetCommandLineArgs().Contains("--tray") && prefs.Tray) Hide();
            try { if (prefs.Bridge) await app.Bridge(true); }
            catch (Exception e) { Notice(e.Message, true); }
            StartSchedules();
            periodic.Start();
            await CheckUpdates(false);
        };
    }
    public void Reveal() { Show(); WindowState = WindowState.Normal; Activate(); }
    public async void Exit()
    {
        if (Exiting) return;
        CloseTaskBrowser();
        if (app.Active != null)
        {
            Reveal();
            if (!closing && !await Confirm(T("退出 Floe", "Quit Floe"), T("停止正在运行的任务并退出？", "Stop the running task and quit?"))) return;
            closing = true;
            if (app.Active != null) { app.Stop(); return; }
        }
        if ((!FlushDraft() || DraftUnavailable && !TemporaryChatActive &&
            (!string.IsNullOrEmpty(input.Text) || attachments.Count != 0)) && !Program.Smoke &&
            !await Confirm(T("草稿未保存", "Unsaved draft"), T("仍要退出？", "Quit anyway?")))
        {
            closing = false;
            Reveal();
            return;
        }
        draftClock.Stop();
        DiscardTemporaryChat();
        CloseTextFlow();
        CloseFiles();
        CloseCreativePanel();
        Exiting = true; periodic.Stop(); StopSchedules();
        CancelSearch(ref sidebarSearch);
        CancelSearch(ref centerSearch);
        try { await app.DisposeAsync(); }
        finally { ((IClassicDesktopStyleApplicationLifetime)Application.Current!.ApplicationLifetime!).Shutdown(Program.Result); }
    }
    private Button subagents = new(), findText = new();
    private (string?, string?, int)? delegationView;
    void LayoutApp()
    {
        if (Exiting) return;
        CloseTextFlow();
        CloseTaskBrowser();
        var draft = input.Text; var query = search.Text;
        Background = Surface; Foreground = Ink;
        // Layout changes are not navigation. Retain the exact live Office pane,
        // including its revision, pending edits, selection and access checks.
        var retainedEditor = pendingOfficeEditor?.Invoke();
        if (retainedEditor == null) CloseFiles();
        else inspector.Content = null;
        detail.Content=null;
        shell = GridOf("220,*");
        welcomeMark = new HolidayMark(this);
        PaintChrome(DesktopTheme.Floe);
        SidePanel(query);
        BuildStage();
        var column = conversation;
        var top = GridOf("Auto,*,Auto,Auto,Auto,Auto,Auto");
        top.MaxWidth = 800;
        var openSide = Place(top, IconAction("side", T("显示侧栏", "Show sidebar"), () => { SetSidebar(false); return Task.CompletedTask; }));
        sidebar.PropertyChanged += (_, e) => { if (e.Property == IsVisibleProperty) openSide.IsVisible = collapsed; };
        openSide.IsVisible = collapsed;
        title = Place(top, Single("", 15, true), 1);
        title.FontWeight = FontWeight.Bold;
        AddWash(column);
        AddRibbon(top,1,title,132);
        delegationView = null;
        subagents = Place(top, ButtonOf(T("子代理", "Subagents"), ShowDelegations), 2);
        subagents.Foreground = Accent;
        findText = Place(top, IconAction("search", T("会话内查找", "Find in conversation") + "  Ctrl+F", FindInConversation),3);
        Button enter = null!;
        enter = IconAction("chat", T("临时聊天", "Temporary chat"), () =>
            enter == temporaryEntry && selected == null && !OnPage && !TemporaryChatActive &&
            prefs.Current() != null ? OpenTemporaryChat() : Task.CompletedTask);
        enter.Width = enter.Height = 44;
        Avalonia.Automation.AutomationProperties.SetAutomationId(enter, "home.temporary.toggle");
        temporaryEntry = Place(top, enter, 3);
        // Keep keyboard traversal in visual order on both the home and conversation headers.
        bool home = selected == null;
        taskReturn = new Border();
        if (home) Place(top, taskReturn, 4);
        BuildRecoveryMenu(top);
        inspectorButton = null;
        if (selected != null && db.MaySaveDraft(selected.Id))
            inspectorButton = Place(top, InspectorButton(), 4);
        else
            Place(top, IconAction("folder", T("项目文件", "Project files"), () => BrowseWorkspace(project)), home ? 6 : 4);
        more = Place(top, Menu(IconAction("more", T("更多操作", "More actions"), () => Task.CompletedTask),
            Item(T("会话内查找", "Find in conversation") + "  Ctrl+F", FindInConversation),
            Item(T("移动草稿", "Move draft"), MoveComposerDraft),
            Item(T("浏览网页", "Browse web"), OpenTaskBrowser),
            Item(T("定时任务", "Schedules"), ScheduleDialog),
            Item(T("导出会话", "Export conversation"), ChooseExport),
            Item(T("重命名", "Rename"), Rename), Item(T("删除会话", "Delete conversation"), Delete)), 5);
        if (!home) Place(top, taskReturn, 6);
        Place(column, new Border { Child = top, Padding = new(24, 0), BorderBrush = Edge, BorderThickness = new(0, 0, 0, 1) });
        var body = GridOf("*", "Auto,*,Auto,Auto,Auto");
        body.MaxWidth = 800;
        body.Margin = new(24, 0, 24, 12);
        column.SizeChanged += (_,_) =>
        {
            double inset = column.Bounds.Width < 560 ? 10 : 24;
            body.Margin = new(inset,0,inset,12);
        };
        atmosphere = Place(column,new Atmosphere(),0,1);
        Place(column, body, 0, 1);
        var beforeHistory = Place(body, new StackPanel());
        taskContext = Text("", 13);
        beforeHistory.Children.Add(taskContext);
        planPanel = new Border { IsVisible = false, Margin = new(0, 8, 0, 0) };
        beforeHistory.Children.Add(planPanel);
        taskContext.Margin = new(0, 12, 0, 0);
        taskContext.Foreground = Muted;
        transcript = new StackPanel { Spacing = 17, Margin = new(0, 20) };
        scroll = Place(body, new ScrollViewer { Content = transcript, IsVisible = selected != null }, 0, 1);
        greeting=null;
        if (selected == null) FirstRun(body);
        console = new TextBox { IsReadOnly = true, Text = console.Text, TextWrapping = TextWrapping.Wrap, FontFamily = FontFamily.Parse("Cascadia Mono,Consolas,Menlo"), FontSize = 12, Height = 124 };
        terminal = Place(body, new Expander
        {
            Header = T("任务活动", "Activity"),
            Content = console,
            IsVisible = !string.IsNullOrEmpty(console.Text),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            MaxHeight = 188
        }, 0, 2);
        review = Place(body, new Border { Background = Tint, CornerRadius = new(10), Margin = new(0, 4) }, 0, 3);
        var bottom = new StackPanel { Spacing = 5 };
        goalPanel = new Border { IsVisible = false };
        bottom.Children.Add(goalPanel);
        status = Text("", 12); status.Foreground = Muted;
        files = new WrapPanel();
        input = new TextBox
        {
            AcceptsReturn = true,
            MinHeight = 42,
            MaxHeight = 178,
            TextWrapping = TextWrapping.Wrap,
            Text = draft,
            ClearSelectionOnLostFocus = false,
            Watermark = T("发消息给 Floe", "Message Floe"),
            BorderThickness = new(0),
            Background = Surface,
            FontSize = 15
        };
        foreach (var key in new[] { "TextControlBorderBrushFocused", "TextControlBorderBrushPointerOver",
            "TextControlBackgroundFocused", "TextControlBackgroundPointerOver" }) input.Resources[key] = Brushes.Transparent;
        input.Resources["TextControlBorderThemeThicknessFocused"] = new Thickness(0);
        input.PropertyChanged += (sender, e) =>
        {
            if (sender == input && (e.Property == TextBox.TextProperty || e.Property == TextBox.SelectionStartProperty ||
                e.Property == TextBox.SelectionEndProperty))
            {
                draftMenuVersion++;
                ScheduleDraft();
            }
        };
        input.AddHandler(KeyDownEvent, async (sender, e) =>
        {
            if (e.Key != Key.Enter || e.KeyModifiers != KeyModifiers.Control || sender != input || OnPage || !conversation.IsVisible) return;
            e.Handled = true;
            if (!compose.IsVisible || prefs.Current() == null || app.Active != null && !ViewingRun) return;
            try { await Submit(); } catch (Exception ex) { Notice(ex.Message, true); }
        }, Avalonia.Interactivity.RoutingStrategies.Tunnel);
        Composer(bottom);
        Place(body, bottom, 0, 4);
        atmosphere.Avoid(scroll,transcript,beforeHistory,bottom,review,terminal,greeting);
        BindTextFlow(body);
        Content = shell; RestorePage(); displayed = null; running = false;
        LoadThreads(); ReadHistory(); Refresh();
        RestoreTemporaryChat();
        RefocusDocument(retainedEditor);
    }
    void Select(Conversation? next, string root)
    {
        if (CheckTemporaryExit(() =>
        {
            if (next == null) Select(null, root);
            else if (db.Threads().FirstOrDefault(t => t.Id == next.Id) is { } live) Select(live, live.Root);
        })) return;
        // The ordinary slot was already flushed on entry to temporary chat.
        bool leavingTemporary = TemporaryChatActive;
        DiscardTemporaryChat();
        if (next != null && next.Id == selected?.Id && next.Run == selected.Run && next.Root == selected.Root)
        {
            LeavePage(); LoadThreads(); FocusComposer(); return;
        }
        if (!leavingTemporary && !FlushDraft()) return;
        LeavePage();
        CloseTextFlow();
        if (selected == null)
        {
            if (attachments.Count == 0) homeFiles.Remove(project);
            else homeFiles[project] = attachments.ToArray();
        }
        if (!string.IsNullOrEmpty(input.Text) || attachments.Count > 0 || mode != (selected?.Mode ?? prefs.DefaultMode))
            drafts[DraftTextKey] = (input.Text ?? "", selected == null ? [] : attachments.ToArray(), mode);
        else drafts.Remove(DraftTextKey);
        selected = next; project = next?.Root ?? root;
        RememberWorkspace(project);
        BindHomeScope();
        try { db.RememberSelection(selected, project); }
        catch (Microsoft.Data.Sqlite.SqliteException) { Notice(T("无法保存侧栏位置。", "Could not save sidebar selection."), true); }
        mode = next?.Mode ?? prefs.DefaultMode;
        RestoreEditor();
        console.Text = ""; LayoutApp(); FocusComposer();
    }
    async Task ChooseFolder()
    {
        if(project.Length>0) {
            var panel = new StackPanel { Spacing = 14, Children = {
                Row(Glyph("folder"), Text(WorkspaceLabel(project), 18, true)), Plain(project) } };
            var dialog=Dialog(T("项目文件夹","Project folder"),panel,540,290);
            panel.Children.Add(ButtonOf(T("浏览文件", "Browse files"), () => { dialog.Close(false); return BrowseWorkspace(project); }));
            panel.Children.Add(ButtonOf(T("在文件管理器中打开","Open in File Explorer"),()=>{
                if(!Directory.Exists(project))throw new DirectoryNotFoundException(project);
                Process.Start(new ProcessStartInfo(project){UseShellExecute=true});
                dialog.Close(false);return Task.CompletedTask;
            }));
            panel.Children.Add(Row(Do(T("新建独立会话","New chat without project"),()=>{dialog.Close(false);Select(null,"");}),
                Do(T("切换文件夹","Change folder"),()=>dialog.Close(true),true)));
            if(!await dialog.ShowDialog<bool>(this))return;
        }
        await PickProject();
    }
    async Task PickProject()
    {
        var folders = await StorageProvider.OpenFolderPickerAsync(new() { AllowMultiple = false });
        if (folders.FirstOrDefault()?.TryGetLocalPath() is { } path) Select(null, path);
    }
    Task Rename() => selected is { } item ? RenameTarget(item) : Task.CompletedTask;
    Task Delete() => selected is { } item ? DeleteTarget(item) : Task.CompletedTask;

    private bool CanEditHistory(Conversation item) => !closing && !Exiting && app.Active?.Id != item.Id &&
        item.Outcome != "running" && db.Threads().Any(t => t.Id == item.Id && t.Title == item.Title && t.Run == item.Run);

    private async Task RenameTarget(Conversation item)
    {
        if (!CanEditHistory(item)) return;
        var value = (await InputDialog(T("重命名会话", "Rename conversation"), item.Title))?.Trim();
        if (string.IsNullOrEmpty(value) || !CanEditHistory(item)) return;
        var name = RuntimeText(value,150);
        if (!db.RenameHistory(item,name)) return;
        if (selected?.Id == item.Id) selected = selected with { Title = name };
        LoadThreads(); Refresh();
    }

    private async Task DeleteTarget(Conversation item)
    {
        if (!CanEditHistory(item) || !await Confirm(T("删除会话", "Delete conversation"),
            T($"永久删除「{item.Title}」的历史记录？项目文件会保留。", $"Permanently delete “{item.Title}”? Project files are kept.")) ||
            !CanEditHistory(item) || !db.DeleteHistory(item)) return;
        var id = item.Id;
        ClearDeletedTask(id);
        if (selected?.Id == id)
        {
            input.Text = ""; attachments.Clear();
            Select(null,project);
        }
        else LoadThreads();
    }
    private void ClearDeletedTask(string id, HashSet<string>? protectedRoots = null)
    {
        draftSelections.Remove(id); readingOffsets.Remove(id); queuePreference.Remove(id);
        ForgetWorkspaceAttachments(id); drafts.Remove(id);
        try
        {
            var tasks = new DirectoryInfo(Path.Combine(db.DirectoryPath,"Tasks"));
            if (!Store.ExactCacheName(tasks.FullName, id) || !db.CacheIsUnowned(id)) return;
            var folder = new DirectoryInfo(Path.Combine(tasks.FullName, id));
            if (!tasks.Exists || !folder.Exists) return;
            // A workspace rooted in app storage must not be treated as disposable cache.
            if (protectedRoots != null)
                for (var ancestor = folder; ancestor != null; ancestor = ancestor.Parent)
                    if (protectedRoots.Contains(ancestor.FullName)) return;
            if (((tasks.Attributes | folder.Attributes) & FileAttributes.ReparsePoint) != 0)
                throw new IOException();
            foreach (var suffix in new[] { "", "-wal", "-shm" })
                File.Delete(Path.Combine(folder.FullName,"engine.sqlite"+suffix));
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or Microsoft.Data.Sqlite.SqliteException)
        {
            Notice(T("会话已删除，部分运行缓存未能清理。","Conversation deleted. Some cached data could not be removed."),true);
        }
    }
    async Task Attach()
    {
        if (TemporaryChatActive) return;
        var owner = (DraftKey, project, input);
        var result = await StorageProvider.OpenFilePickerAsync(new() { AllowMultiple = true });
        if (owner != (DraftKey, project, input) || Exiting) return;
        await AddPickedFiles(result.Select(f => f.TryGetLocalPath()).OfType<string>().ToArray());
    }
    private int submission;
    private bool preparing;
    async Task Submit()
    {
        if (TemporaryChatActive || preparing || !compose.IsVisible) return;
        int attempt = ++submission;
        preparing = true;
        try { await PrepareInput(); }
        finally { if (submission == attempt) preparing = false; }
    }
    async Task PrepareInput()
    {
        var original = input.Text;
        var text = original?.Trim() ?? "";
        if (app.Recovering || updating || closing || text == "" && attachments.Count == 0) return;
        var active = app.Active;
        if (active != null && (!ViewingRun || app.Pending != null || app.Stopping)) return;
        if (active?.Mode == "goal" && db.GoalFor(active)?.State != "working") return;
        if (active != null && !QueueMode)
        {
            if (attachments.Count > 0)
            {
                Notice(T("请将带附件的消息加入队列。", "Queue messages with attachments."));
                return;
            }
            await app.Steer(text);
            if (selected?.Id == active.Id && input.Text == original) { input.Text = ""; FlushDraft(); }
            else if (selected?.Id != active.Id && drafts.TryGetValue(active.Id, out var saved) && saved.Text == original && saved.Files.Length == 0)
            {
                if (!draftReadError && !unavailableDrafts.Contains(active.Id))
                    db.WriteDraft(new(active.Id, "", saved.Mode, 0, 0, []));
                drafts.Remove(active.Id);
                draftSelections.Remove(active.Id);
            }
            if (ViewingRun && app.Active == active) { ReadHistory(); Refresh(); }
            return;
        }
        if (prefs.Current() == null) { await ModelSettings(); return; }
        var owner=selected;
        if (active == null && owner != null && origins.TryGetValue(owner.Id, out var from) && from.Run == owner.Run)
        {
            if (!await Confirm(T("在本机接手？", "Continue locally?"),
                T("新一轮将使用本机权限。先核对上轮操作和文件，避免重复执行。原项目授权不能访问新一轮。",
                  "The next run uses local permissions. Check previous actions and files to avoid duplicates. The project grant cannot access this run."))) return;
            if (selected != owner || app.Active != null) return;
        }
        var originalProject=project;
        var originalMode=mode;
        var chosen=prefs.Current();
        var originalFiles=attachments.ToArray();
        GoalTurn? turn = null;
        if (mode == "goal")
        {
            if (active != null || TemporaryChatActive || OnPage) return;
            if (owner != null)
            {
                if (db.GoalFor(owner) is not { State: "paused" or "blocked" or "review" } g ||
                    Store.PlanStamp(project) != g.Stamp) return;
                turn = new(g.Spec, g.Stamp, g);
                text += "\n\n" + GoalInstruction(g.Spec, false);
            }
            else
            {
                var stamp = Store.PlanStamp(project);
                if (stamp == null) { Notice(T("项目不可用。", "Project unavailable."), true); return; }
                if (text.Length is 0 or > 4096)
                { Notice(T("请填写目标，最多 4096 字。", "Enter a goal of up to 4,096 characters."), true); return; }
                var spec = await GoalEditor(new(text, ""), true);
                if (spec == null || TemporaryChatActive || OnPage || closing || Exiting || originalProject != project ||
                    selected != null || input.Text != original || mode != originalMode || app.Active != null) return;
                turn = new(spec, stamp.Value, null);
                text = GoalInstruction(spec, false);
            }
        }
        var content = new StringBuilder(text); List<string> images = [];
        long total = 0;
        var sources = new List<HistoryFile?>();
        var rootVersion = originalFiles.Length is > 0 and <= 64 && originalProject.Length > 0 &&
            (owner == null || db.MaySaveDraft(owner.Id)) ? Store.PlanStamp(originalProject) : null;
        foreach (var path in originalFiles)
        {
            var file = new FileInfo(path);
            var dataBytes = await ReadAttachmentBytes(path, 8L * 1024 * 1024 - total);
            total += dataBytes.Length;
            if (rootVersion is long stamp)
                sources.Add(await Task.Run(() => WorkspaceFolder.IndexFile(originalProject,stamp,path,dataBytes)));
            var mime = file.Extension.ToLowerInvariant() switch { ".png" => "png", ".jpg" or ".jpeg" => "jpeg", ".webp" => "webp", _ => null };
            if (mime != null)
            {
                if (!prefs.Current()!.Vision) throw new InvalidOperationException(T("请启用模型的图片能力。", "Enable image support for this model."));
                images.Add("data:image/" + mime + ";base64," + Convert.ToBase64String(dataBytes));
                content.Append("\n[").Append(file.Name).Append(']');
            }
            else
            {
                string data = new UTF8Encoding(false, true).GetString(dataBytes);
                if (data.Contains('\0')) throw new InvalidDataException(T("请选择文本或图片。", "Select text or images."));
                content.Append("\n\n--- ").Append(file.Name).Append(" ---\n").Append(data);
            }
        }
        if (owner!=selected || project!=originalProject || prefs.Current()!=chosen || original!=input.Text ||
            !originalFiles.SequenceEqual(attachments) || TemporaryChatActive || OnPage || closing || Exiting || updating || app.Active != active || originalMode != mode) return;
        var message = new Message("user", content.ToString(), images.Count > 0 ? images.ToArray() : null,
            originalFiles.Length == 0 ? null : new AttachmentSummary(text, originalFiles.Select(f => Path.GetFileName(f)).ToArray()))
            { LocalFiles=sources.Any(f=>f!=null) ? sources.ToArray() : null };
        if (active != null)
        {
            if (!QueueMode || !ViewingRun || app.Stopping || app.Pending != null) return;
            Enqueue(active, message);
            ForgetWorkspaceAttachments(DraftKey);
            input.Text = ""; attachments.Clear(); Refresh(); FocusComposer();
            return;
        }
        await Launch(message, goal: turn);
    }
    async Task Launch(Message message, bool consumeDraft = true, GoalTurn? goal = null)
    {
        var before = selected;
        var oldDraft = DraftKey;
        var consumed = consumeDraft ? AfterAdmission() : null;
        CloseTextFlow();
        CloseTaskBrowser();
        selected = before == null
            ? new Conversation(Store.Uuid(), RuntimeText((goal?.Spec.Objective ?? message.Content).Trim().Split('\n')[0], 56), project, mode, Store.Now)
            : before with { Mode = mode };
        // StartRun atomically inserts the first message and conversation.
        var run = goal == null ? RunLocal(selected, message, consumedDraft: consumed) :
            RunGoal(selected, message, goal, consumed);
        if (run.IsFaulted)
        {
            selected = before;
            await run;
            return;
        }
        try { db.RememberSelection(selected, project); }
        catch (Microsoft.Data.Sqlite.SqliteException) { Notice(T("无法保存侧栏位置。", "Could not save sidebar selection."), true); }
        if (consumeDraft)
        {
            ForgetWorkspaceAttachments(oldDraft);
            draftSelections.Remove(before?.Id ?? "new/");
            input.Text = ""; attachments.Clear();
        }
        console.Text = ""; terminal.IsVisible = false;
        if (before == null) LayoutApp(); else Refresh();
        preparing = false;
        FocusComposer();
        await run;
    }
    void Refresh()
    {
        bool busy = app.Active != null;
        if (filePolicy != null) filePolicy.IsEnabled = !busy;
        bool promptChanged = lastPrompt != app.Pending;
        if (running != busy)
        {
            running = busy;
            if (selected != null) selected = db.Threads().Find(t => t.Id == selected.Id);
            if (effortButton is { } button) _ = BindReasoning(button);
            LoadThreads(); ReadHistory();
        }
        else if (promptChanged || stopping != app.Stopping) LoadThreads();
        stopping = app.Stopping;
        if (app.Active is { } active)
        {
            lastRunTitle = active.Title;
            lastFinishedRemote = origins.GetValueOrDefault(active.Id)?.Run == active.Run ? active.Id : null;
        }
        lastPrompt = app.Pending;
        UpdateTaskContext();
        var caption = selected?.Title ?? T("新建任务", "New task");
        title.Text = project == "" ? caption : caption + "  ·  " + WorkspaceLabel(project);
        ToolTip.SetTip(title,title.Text);
        temporaryEntry.IsVisible = selected == null;
        temporaryEntry.IsEnabled = !busy && !updating && !closing && prefs.Current() != null;
        findText.IsVisible = selected != null && !TemporaryChatActive;
        more.IsVisible = selected != null && !busy;
        var key = (selected?.Id, selected?.Run, app.DelegationRevision);
        if (delegationView != key)
        {
            delegationView = key;
            subagents.IsVisible = HasDelegations(selected);
        }
        UpdateRunAction();
        UpdateActiveReturn();
        RefreshInspector();
        status.Text = ViewingRun && origins.GetValueOrDefault(app.Active!.Id) == null ? StateOf(app.Active!) : "";
        if (DraftUnavailable) status.Text = T("草稿无法恢复，自动保存已暂停。", "Could not restore drafts. Autosave paused.");
        else if (draftWriteFailed) status.Text = DraftFailure;
        status.IsVisible = status.Text.Length > 0;
        RenderAttachments();
        if (ViewingRun)
        {
            live.Text = app.Answer.Length > 0 ? app.Answer :
                app.Pending != null || app.Stopping ? "" : T("正在处理…", "Working…");
            TextFlowStreamChanged();
        }
        var visiblePrompt = ViewingRun && !app.Stopping ? app.Pending : null;
#if WINDOWS
        if (promptChanged && app.Pending != null && !closing && !IsActive && prefs.Notifications)
            Program.Notify(StateOf(app.Active!) + "  ·  " + lastRunTitle);
#endif
        if (promptChanged) answerDraft = "";
        compose.IsVisible = visiblePrompt == null;
        if (displayed != visiblePrompt)
        {
            if (visiblePrompt != null) CloseTextFlow();
            displayed = visiblePrompt;
            review.Child = visiblePrompt == null ? null : ReviewPanel(visiblePrompt);
            if (visiblePrompt != null) FocusComposer();
        }
    }
}
