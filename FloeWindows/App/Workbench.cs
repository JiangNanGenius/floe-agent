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
    private TextBlock status = new(), files = new(), title = new();
    private SelectableTextBlock live = new();
    private Border review = new();
    private ComboBox models = new();
    private Button send = new(), rename = new(), delete = new(), retry = new();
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
    private IBrush Surface => Brush.Parse(Dark ? "#191D25" : "#FFFFFF");
    private IBrush PanelColor => Brush.Parse(Dark ? "#14171D" : "#F3F5F8");
    private IBrush Ink => Brush.Parse(Dark ? "#ECF0F6" : "#202638");
    private IBrush Muted => Brush.Parse(Dark ? "#ACB7C8" : "#59677A");
    private IBrush Edge => Brush.Parse(Dark ? "#333A48" : "#DEE4EC");
    private IBrush Tint => Brush.Parse(Dark ? "#24364B" : "#E1EDFC");
    private static IBrush Blue => Brush.Parse("#2366CB");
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
        status.Text = RuntimeText(text, 160);
        notifications?.Show(new Notification("Floe Agent", RuntimeText(text, 360), error ? NotificationType.Error : NotificationType.Information));
    }
    static string RuntimeText(string s, int limit) => s.Length > limit ? s[..limit] + "…" : s;

    public Workbench(Runtime runtime)
    {
        app = runtime;
        Title = "Floe Agent"; Width = 1180; Height = 800; MinWidth = 930; MinHeight = 600;
        Icon = new WindowIcon(AssetLoader.Open(new Uri("avares://FloeAgent/Floe.ico")));
        selected = db.Threads().FirstOrDefault(); project = selected?.Root ?? ""; mode = selected?.Mode ?? "agent";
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
            if (prefs.Notifications && !closing)
            {
                var message = result switch
            {
                "completed" => T("任务完成", "Task completed"),
                "cancelled" => T("已停止", "Stopped"),
                    _ => T("任务未完成", "Task failed")
                };
                message += "  ·  " + lastRunTitle;
                status.Text = message;
#if WINDOWS
                if (!IsActive) Program.Notify(message);
#endif
            }
            if (closing) Exit();
        };
        Closing += (_, e) =>
        {
            if (Exiting) return;
            e.Cancel = true;
            if (prefs.Tray && OperatingSystem.IsWindows()) Hide(); else Dispatcher.UIThread.Post(Exit);
        };
        ActualThemeVariantChanged += (_, _) => Dispatcher.UIThread.Post(LayoutApp);
        periodic.Tick += async (_, _) => await CheckUpdates(false);
        bool initialized = false;
        Opened += async (_, _) =>
        {
            if (initialized) return;
            initialized = true;
            notifications = new WindowNotificationManager(this) { MaxItems = 2, Position = NotificationPosition.TopRight };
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
            periodic.Start();
            await CheckUpdates(false);
        };
    }
    public void Reveal() { Show(); WindowState = WindowState.Normal; Activate(); }
    public async void Exit()
    {
        if (Exiting) return;
        if (app.Active != null)
        {
            Reveal();
            if (!closing && !await Confirm(T("退出 Floe", "Quit Floe"), T("停止正在运行的任务并退出？", "Stop the running task and quit?"))) return;
            closing = true;
            if (app.Active != null) { app.Stop(); return; }
        }
        Exiting = true; periodic.Stop();
        try { await app.DisposeAsync(); }
        finally { ((IClassicDesktopStyleApplicationLifetime)Application.Current!.ApplicationLifetime!).Shutdown(Program.Result); }
    }
    void LayoutApp()
    {
        var draft = input.Text; var query = search.Text;
        Background = Surface; Foreground = Ink;
        var main = GridOf("252,*");
        var side = GridOf("*", "Auto,Auto,Auto,Auto,Auto,*,Auto");
        var brand = Text("Floe Agent", 20, true);
        var logo = new Image { Source = LoadLogo(), Width = 34, Height = 34 };
        Place(side, Row(logo, brand)).Margin = new(6, 6, 0, 24);
        var create = Place(side, Do(T("＋  新建会话", "＋  New conversation"), () => { remoteOnly = false; Select(null, project); }, true), 0, 1);
        create.HorizontalAlignment = HorizontalAlignment.Stretch;
        remoteFilter = Place(side, Do("", ToggleRemote), 0, 2);
        remoteFilter.HorizontalAlignment = HorizontalAlignment.Stretch;
        remoteFilter.Margin = new(0, 6, 0, 0);
        search = Place(side, new TextBox { Watermark = T("搜索会话", "Search conversations"), Text = query, Margin = new(0, 10, 0, 14) }, 0, 3);
        search.TextChanged += (_, _) => LoadThreads();
        Place(side, Text(T("项目与会话", "Projects & chats"), 12, true), 0, 4).Foreground = Muted;
        threads = new StackPanel { Spacing = 4 };
        Place(side, new ScrollViewer { Content = threads, Margin = new(0, 12, 0, 12) }, 0, 5);
        Place(side, Row(ButtonOf(T("设置", "Settings"), SettingsDialog), ButtonOf(T("设备", "Devices"), DevicesDialog)), 0, 6);
        Place(main, Box(side, PanelColor, 16, 0));
        var body = GridOf("*", "Auto,*,Auto,Auto,Auto"); body.Margin = new(24, 14, 24, 16);
        Place(main, body, 1);
        var header = Place(body, new StackPanel { Spacing = 4 });
        var top = GridOf("*,Auto,Auto,Auto");
        header.Children.Add(top);
        taskContext = Text("", 13);
        taskContext.Foreground = Muted;
        header.Children.Add(taskContext);
        title = Place(top, Text("", 17, true));
        title.TextWrapping = TextWrapping.NoWrap; title.TextTrimming = TextTrimming.CharacterEllipsis;
        Place(top, ButtonOf(T("项目文件夹", "Project folder"), ChooseFolder), 1);
        rename = Place(top, ButtonOf(T("重命名", "Rename"), Rename), 2);
        delete = Place(top, ButtonOf(T("删除", "Delete"), Delete), 3);
        transcript = new StackPanel { Spacing = 17, MaxWidth = 880, Margin = new(6, 20) };
        scroll = Place(body, new ScrollViewer { Content = transcript }, 0, 1);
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
        status = Text("", 12); status.Foreground = Muted;
        files = Text("", 12); files.Foreground = Muted;
        ToolTip.SetTip(files, T("点击清除附件", "Click to remove attachments"));
        files.PointerPressed += (_, _) => { attachments.Clear(); Refresh(); };
        input = new TextBox
        {
            AcceptsReturn = true,
            MinHeight = 60,
            MaxHeight = 178,
            TextWrapping = TextWrapping.Wrap,
            Text = draft,
            Watermark = T("输入任务，Shift + Enter 换行", "Describe a task. Shift + Enter for a new line"),
            BorderThickness = new(0),
            Background = Surface,
            FontSize = 15
        };
        input.KeyDown += async (_, e) =>
        {
            if (e.Key == Key.Enter && e.KeyModifiers == KeyModifiers.None)
            {
                e.Handled = true;
                if (!compose.IsVisible) return;
                try { await Submit(); } catch (Exception ex) { Notice(ex.Message, true); }
            }
        };
        var modes = new ComboBox
        {
            ItemsSource = new[] { T("聊天", "Chat"), T("计划", "Plan"), T("执行", "Agent") },
            SelectedIndex = mode == "agent" ? 2 : mode == "plan" ? 1 : 0,
            MinWidth = 94
        };
        modes.SelectionChanged += (_, _) => { mode = modes.SelectedIndex switch { 2 => "agent", 1 => "plan", _ => "chat" }; };
        models = new ComboBox
        {
            MaxWidth = 210,
            MinWidth = 128,
            PlaceholderText = T("选择模型", "Select model"),
            ItemsSource = prefs.Models.Select(x => x.Name).ToArray(),
            SelectedIndex = prefs.Models.FindIndex(m => m.Id == prefs.Selected)
        };
        models.SelectionChanged += (_, _) =>
        {
            if (models.SelectedIndex >= 0 && models.SelectedIndex < prefs.Models.Count)
            {
                prefs.Selected = prefs.Models[models.SelectedIndex].Id; db.Save(prefs);
            }
        };
        var actions = GridOf("Auto,*,Auto,Auto");
        Place(actions, Row(ButtonOf(T("附件", "Attach"), Attach), modes, models));
        retry = Place(actions, ButtonOf(T("重试", "Retry"), Retry), 2);
        send = Place(actions, new Button(), 3);
        compose = Box(new StackPanel { Spacing = 5, Children = { files, input, actions } }, Surface);
        compose.BorderThickness = new(1); compose.BorderBrush = Edge; compose.CornerRadius = new(16);
        bottom.Children.Add(compose); bottom.Children.Add(status);
        Place(body, bottom, 0, 4);
        Content = main; displayed = null; running = false;
        LoadThreads(); ReadHistory(); Refresh();
    }
    static Avalonia.Media.Imaging.Bitmap LoadLogo()
    {
        using var stream = AssetLoader.Open(new Uri("avares://FloeAgent/Floe.ico"));
        using var reader = new BinaryReader(stream);
        stream.Position = 4; int count = reader.ReadUInt16();
        stream.Position = 6 + 16 * (count - 1) + 8; var size = reader.ReadInt32(); var offset = reader.ReadInt32();
        stream.Position = offset;
        return new Avalonia.Media.Imaging.Bitmap(new MemoryStream(reader.ReadBytes(size)));
    }
    void LoadThreads()
    {
        threads.Children.Clear();
        LoadRemoteFilter();
        var items = db.Threads(search.Text ?? "").Where(t => !remoteOnly || origins.ContainsKey(t.Id)).ToList();
        if (remoteOnly && items.Count == 0)
            threads.Children.Add(Text(T("没有匹配的远程任务", "No matching remote tasks"), 13));
        foreach (var group in items.GroupBy(t => t.Root))
        {
            var folder = Text(RuntimeText(group.Key == "" ? T("独立会话", "Chats") : Path.GetFileName(group.Key), 25), 12, true);
            folder.Foreground = Muted; folder.Margin = new(6, 10, 0, 4); ToolTip.SetTip(folder, group.Key); threads.Children.Add(folder);
            foreach (var t in group)
            {
                var b = Do("", () => Select(t, t.Root));
                var label = Text((app.Active?.Id == t.Id ? "●  " : "") + RuntimeText(t.Title, 24), 13);
                if (origins.TryGetValue(t.Id, out var origin))
                {
                    var detail = Text(StateOf(t) + "  ·  " +
                        (origin.Run == t.Run ? DeviceName(origin) : T("本机接手", "Local follow-up")), 11);
                    detail.Foreground = Muted;
                    b.Content = new StackPanel { Spacing = 4, Children = { label, detail } };
                    ToolTip.SetTip(b, t.Title + "\n" + t.Root);
                }
                else b.Content = label;
                b.HorizontalAlignment = HorizontalAlignment.Stretch; b.HorizontalContentAlignment = HorizontalAlignment.Left;
                if (selected?.Id == t.Id) b.Background = Tint;
                threads.Children.Add(b);
            }
        }
    }
    void Select(Conversation? next, string root)
    {
        if (next != null && next.Id == selected?.Id && next.Run == selected.Run)
        {
            LoadThreads(); FocusComposer(); return;
        }
        if (!string.IsNullOrEmpty(input.Text) || attachments.Count > 0)
            drafts[DraftKey] = (input.Text ?? "", attachments.ToArray());
        else drafts.Remove(DraftKey);
        selected = next; project = root; mode = next?.Mode ?? "agent";
        attachments.Clear();
        if (drafts.Remove(DraftKey, out var saved))
        {
            input.Text = saved.Text; attachments.AddRange(saved.Files);
        }
        else input.Text = "";
        console.Text = ""; LayoutApp(); FocusComposer();
    }
    async Task ChooseFolder()
    {
        if(project.Length>0) {
            var panel=new StackPanel{Spacing=14,Children={Text(T("当前项目","Current project"),18,true),Plain(project)}};
            var dialog=Dialog(T("项目文件夹","Project folder"),panel,540,290);
            panel.Children.Add(ButtonOf(T("在文件管理器中打开","Open in File Explorer"),()=>{
                if(!Directory.Exists(project))throw new DirectoryNotFoundException(project);
                Process.Start(new ProcessStartInfo(project){UseShellExecute=true});
                dialog.Close(false);return Task.CompletedTask;
            }));
            panel.Children.Add(Row(Do(T("新建独立会话","New chat without project"),()=>{dialog.Close(false);Select(null,"");}),
                Do(T("切换文件夹","Change folder"),()=>dialog.Close(true),true)));
            if(!await dialog.ShowDialog<bool>(this))return;
        }
        var folders = await StorageProvider.OpenFolderPickerAsync(new() { AllowMultiple = false });
        if (folders.FirstOrDefault()?.TryGetLocalPath() is { } path) Select(null, path);
    }
    async Task Rename()
    {
        if (selected == null || app.Active != null) return;
        var value = await InputDialog(T("重命名会话", "Rename conversation"), selected.Title);
        if (!string.IsNullOrWhiteSpace(value)) { selected = selected with { Title = RuntimeText(value.Trim(), 150) }; db.Put(selected); LoadThreads(); Refresh(); }
    }
    async Task Delete()
    {
        if (selected == null || app.Active != null || !await Confirm(T("删除会话", "Delete conversation"),
            T("永久删除此会话的历史记录？项目文件会保留。", "Delete this history permanently? Project files are kept."))) return;
        var id = selected.Id; db.Delete(id); input.Text = ""; attachments.Clear(); drafts.Remove(id);
        Select(null, project);
        // Remove only our engine database, never workspace or file recovery copies.
        foreach (var suffix in new[] { "", "-wal", "-shm" }) File.Delete(Path.Combine(db.DirectoryPath, "Tasks", Guid.Parse(id).ToString(), "engine.sqlite" + suffix));
    }
    async Task Attach()
    {
        var result = await StorageProvider.OpenFilePickerAsync(new() { AllowMultiple = true });
        foreach (var file in result) if (file.TryGetLocalPath() is { } path && !attachments.Contains(path)) attachments.Add(path);
        Refresh();
    }
    private bool preparing;
    async Task Submit()
    {
        if (preparing || !compose.IsVisible) return;
        preparing=true;
        try {await PrepareInput();}
        finally {preparing=false;}
    }
    async Task PrepareInput()
    {
        var text = input.Text?.Trim() ?? "";
        if (updating || closing || text == "" && attachments.Count == 0) return;
        if (app.Active != null)
        {
            if (ViewingRun && app.Pending == null && attachments.Count == 0 && text.Length > 0)
            {
                var box = input;
                await app.Steer(text);
                if (input == box && box.Text?.Trim() == text) box.Text = "";
            }
            else Notice(T("请先完成当前任务。", "Finish the active task first."));
            return;
        }
        if (prefs.Current() == null) { await SettingsDialog(); return; }
        var owner=selected;
        if (owner != null && origins.TryGetValue(owner.Id, out var from) && from.Run == owner.Run)
        {
            if (!await Confirm(T("在本机接手？", "Continue locally?"),
                T("新一轮将使用本机权限。先核对上轮操作和文件，避免重复执行。原项目授权不能访问新一轮。",
                  "The next run uses local permissions. Check previous actions and files to avoid duplicates. The project grant cannot access this run."))) return;
            if (selected != owner || app.Active != null) return;
        }
        var originalProject=project;
        var chosen=prefs.Current();
        var originalFiles=attachments.ToArray();
        var content = new StringBuilder(text); List<string> images = [];
        long total = 0;
        foreach (var path in originalFiles)
        {
            var file = new FileInfo(path);
            await using var stream=new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.Read,4096,true);
            var size=stream.Length;
            if ((total += size) > 8 * 1024 * 1024) throw new IOException(T("附件合计最多 8 MB。", "Attachments may total up to 8 MB."));
            var dataBytes=new byte[(int)size];
            await stream.ReadExactlyAsync(dataBytes);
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
        if (owner!=selected || project!=originalProject || prefs.Current()!=chosen || text!=(input.Text?.Trim()??"") ||
            !originalFiles.SequenceEqual(attachments) || Exiting || updating || app.Active!=null) return;
        await Launch(new("user", content.ToString(), images.Count > 0 ? images.ToArray() : null));
    }
    async Task Retry()
    {
        if (app.Active != null || selected == null || updating || (origins.TryGetValue(selected.Id, out var origin) && origin.Run == selected.Run) || selected.Outcome == "interrupted") return;
        if (db.History(selected.Id, true).LastOrDefault(m => m.Role == "user") is { } message)
            await Launch(message);
    }
    async Task Launch(Message message)
    {
        selected ??= db.New(RuntimeText(message.Content.Trim().Split('\n')[0], 56), project, mode);
        selected = selected with { Mode = mode };
        var run=app.Run(selected,message);
        if(!run.IsFaulted) { input.Text=""; attachments.Clear();console.Text="";terminal.IsVisible=false; Refresh(); }
        await run;
    }
    void Refresh()
    {
        bool busy = app.Active != null;
        bool promptChanged = lastPrompt != app.Pending;
        if (running != busy)
        {
            running = busy;
            if (selected != null) selected = db.Threads().Find(t => t.Id == selected.Id);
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
        title.Text = selected?.Title ?? T("新建会话", "New conversation");
        rename.IsVisible = delete.IsVisible = selected != null && !busy;
        UpdateRunAction();
        status.Text = busy && !ViewingRun ? StateOf(app.Active!) + "  ·  " + app.Active!.Title :
            (busy ? StateOf(app.Active!) + "  ·  " : "") +
            (project == "" ? T("选择项目文件夹以启用本机文件和命令", "Select a project folder for files and commands") : project);
        files.Text = string.Join("   ·   ", attachments.Select(Path.GetFileName)); files.IsVisible = attachments.Count > 0;
        if (ViewingRun)
        {
            live.Text = app.Answer.Length > 0 ? app.Answer :
                app.Pending != null || app.Stopping ? "" : T("正在处理…", "Working…");
            if (scroll.ScrollBarMaximum.Y - scroll.Offset.Y < 120) scroll.ScrollToEnd();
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
            displayed = visiblePrompt;
            review.Child = visiblePrompt == null ? null : ReviewPanel(visiblePrompt);
            if (visiblePrompt != null) FocusComposer();
        }
    }
}
