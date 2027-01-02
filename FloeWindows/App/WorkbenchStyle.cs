// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.VisualTree;
using Avalonia.Platform;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private IBrush Accent => Brush.Parse(Dark ? "#619AFF" : "#1468D9");
    private IBrush PendingInk => Brush.Parse(Dark ? "#FFB35B" : "#935000");
    private IBrush PendingSurface => Brush.Parse(Dark ? "#352A22" : "#FFF4E3");
    private IBrush GroupColor => Dark ? Brush.Parse("#29292C") : Brushes.White;
    private static readonly Lazy<Avalonia.Media.Imaging.Bitmap> Mark = new(() =>
        new(AssetLoader.Open(new Uri("avares://FloeAgent/FloeBrand.png"))));
    private bool collapsed;
    private Grid shell = new();
    private Button newTask = new(), more = new();
    private StackPanel projects = new();
    private Border sidebar = new();
    private ScrollViewer? sidebarScroll;

    // One 24-unit line grid across the Windows desktop. No symbol font dependency.
    private Control Glyph(string name, IBrush? color = null, int size = 20)
    {
        string lines = name switch
        {
            "hub" => "M12 2L22 7L12 12L2 7Z M2 12L12 17L22 12 M2 17L12 22L22 17",
            "creative" => "M15 4H4V20H20V12 M9 15L10 11L19 2L22 5L13 14Z",
            "space" => "M3 3H10V10H3Z M14 3H21V10H14Z M3 14H10V21H3Z M14 14H21V21H14Z",
            "calc" => "M5 2H19V22H5Z M8 6H16V9H8Z M8 13H9 M12 13H13 M16 13H17 M8 17H9 M12 17H13 M16 17H17",
            "units" => "M3 7H21L16 2 M21 17H3L8 22",
            "json" => "M9 3H8Q5 3 5 6V9L2 12L5 15V18Q5 21 8 21H9 M15 3H16Q19 3 19 6V9L22 12L19 15V18Q19 21 16 21H15",
            "codec" => "M7 7L2 12L7 17 M17 7L22 12L17 17 M14 4L10 20",
            "qr" => "M3 3H9V9H3Z M15 3H21V9H15Z M3 15H9V21H3Z M14 14H17V17H21 M21 13V14 M14 18V21H17 M20 21H21",
            "question" => "M4 3H20Q22 3 22 5V15Q22 17 20 17H11L5 22V17H4Q2 17 2 15V5Q2 3 4 3Z M9.6 8Q10 5.8 12 5.8C15.3 5.8 15.3 9 13.1 10Q12 10.5 12 11.3 M12 14V14.2",
            "review" => "M12 2L21 6V11Q21 18 12 22Q3 18 3 11V6Z M8 12L11 15L16 9",
            "checkfile" => "M5 2H14L20 8V22H5Z M14 2V8H20 M8 14L11 17L17 11",
            "expand" => "M4 10V4H10 M14 4H20V10 M20 14V20H14 M10 20H4V14",
            "schedule" => "M21 12A9 9 0 1 1 3 12A9 9 0 1 1 21 12 M12 6V12L16 14",
            "right" => "M9 5L16 12L9 19",
            "down" => "M5 9L12 16L19 9",
            "new" => "M11 4H5Q3 4 3 6V19Q3 21 5 21H18Q20 21 20 19V13 M9 15L10 11L19 2L22 5L13 14Z",
            "list" => "M3 5L4.5 6.5L7 3 M11 5H21 M3 12L4.5 13.5L7 10 M11 12H21 M4 19H6 M11 19H21",
            "folder" => "M2 7Q2 5 4 5H10L12 8H20Q22 8 22 10V18Q22 20 20 20H4Q2 20 2 18Z M2 10H22",
            "folderPlus" => "M2 7Q2 5 4 5H10L12 8H20Q22 8 22 10V18Q22 20 20 20H4Q2 20 2 18Z M9 14H15 M12 11V17",
            "plus" => "M5 12H19 M12 5V19",
            "settings" => "M9 3L10 1H14L15 4L18 5L21 5L23 9L20 12L22 15L20 19L16 19L14 22H10L8 19L4 19L2 15L4 12L1 9L3 5L7 5Z M16 12A4 4 0 1 1 8 12A4 4 0 1 1 16 12",
            "devices" => "M11 17H3Q2 17 2 15V5Q2 4 3 4H19V7 M8 17V21 M5 21H11 M14 9H22V21H14Z M17 18H19",
            "inspector" => "M5 4H19Q22 4 22 7V17Q22 20 19 20H5Q2 20 2 17V7Q2 4 5 4Z M15 4V20",
            "side" => "M5 4H19Q22 4 22 7V17Q22 20 19 20H5Q2 20 2 17V7Q2 4 5 4Z M9 4V20",
            "search" => "M17 10A7 7 0 1 1 3 10A7 7 0 1 1 17 10 M15 15L21 21",
            "more" => "M4 12H5 M11.5 12H12.5 M19 12H20",
            "attach" => "M21 11L12 20C6 26 -2 17 4 11L12 3C17 -2 24 5 19 10L11 18C8 21 4 17 7 14L15 6",
            "reasoning" => "M9 18H15 M10 21H14 M9 15C9 12 5 12 5 8A7 7 0 0 1 19 8C19 12 15 12 15 15Z M12 15V10L10 8 M12 10L14 8",
            "model" => "M5 5H19V19H5Z M9 9H15V15H9Z M9 2V5 M15 2V5 M9 19V22 M15 19V22 M2 9H5 M2 15H5 M19 9H22 M19 15H22",
            "mode" => "M4 21L17 8L14 5L1 18Z M10 9L13 12 M19 13V19 M16 16H22 M6 2V6 M4 4H8",
            "queue" => "M3 5H20 M3 11H13 M3 17H10 M18 13V21 M14 17H22",
            "steer" => "M4 19V13Q4 8 9 8H21 M15 2L21 8L15 14",
            "remove" => "M6 6L18 18 M6 18L18 6",
            "stop" => "M6 6H18V18H6Z",
            "retry" => "M4 4V10H10 M4 10A8 8 0 1 1 5 17",
            "up" => "M12 20V4 M5 11L12 4L19 11",
            "pin" => "M15 3L21 9L18 10L14 14L14 19L5 10L10 10L14 6Z M9 15L3 21",
            "chat" => "M3 6Q3 4 5 4H19Q21 4 21 6V15Q21 17 19 17H10L5 21V17H3Z",
            "link" => "M6 4Q-2 12 6 20 M18 4Q26 12 18 20 M9 8Q5 12 9 16 M15 8Q19 12 15 16 M12 12V21",
            _ => throw new ArgumentOutOfRangeException(nameof(name))
        };
        return new Viewbox { Width = size, Height = size, Child = new Avalonia.Controls.Shapes.Path {
            Width = 24, Height = 24, Data = Geometry.Parse(lines), Stroke = color ?? Accent,
            StrokeThickness = name == "more" ? 3.5 : 2.0, StrokeLineCap = PenLineCap.Round, StrokeJoin = PenLineJoin.Round
        }};
    }

    private static void Hint(Button b, string caption)
    {
        AutomationProperties.SetName(b, caption);
        ToolTip.SetTip(b, caption);
    }

    private Button IconAction(string icon, string caption, Func<Task> action)
    {
        var b = ButtonOf("", action);
        b.Content = Glyph(icon,icon is "search" or "side" or "more" or "folder" or "attach" or "expand"
            or "chat" or "plus" or "inspector" or "clock" ? navInk : null);
        b.Padding = new(8);
        Hint(b, caption);
        return b;
    }

    private TextBlock Caption(string text)
    {
        var label = Text(text, 12, true);
        label.Foreground = Muted;
        return label;
    }

    private TextBlock Single(string name, double size = 14, bool strong = false)
    {
        var label = Text(name, size, strong);
        label.TextWrapping = TextWrapping.NoWrap;
        label.TextTrimming = TextTrimming.CharacterEllipsis;
        return label;
    }

    private void NavStyle(Button b, string icon, string label, bool highlight = false)
    {
        var content = GridOf("30,*");
        var text = Place(content, Single(label, 15, highlight), 1);
        if (highlight) text.Foreground = navLabel;
        Place(content, Glyph(icon, highlight ? navLabel : navInk));
        b.Content = content;
        b.HorizontalAlignment = b.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        b.Padding = new(12, 8);
        b.MinHeight = 44;
        b.CornerRadius = new(22);
        b.Background = highlight ? navFill : Brushes.Transparent;
        Hint(b, label);
    }

    private Button Nav(string icon, string label, Func<Task> action)
    {
        var b = ButtonOf("", action);
        NavStyle(b, icon, label);
        return b;
    }

    private Button Chip(string icon, string label, Func<Task> action, double width = 156)
    {
        var b = ButtonOf("", action);
        SetChip(b, icon, label, width);
        return b;
    }

    private void SetChip(Button b, string icon, string label, double width)
    {
        var content = GridOf("25,*");
        Place(content, Glyph(icon, Muted, 18));
        Place(content, Single(label, 14), 1).Foreground = Muted;
        b.Padding = new(8, 6);
        b.Content = content;
        b.MaxWidth = width;
        b.CornerRadius = new(12);
        Hint(b, label);
    }

    private MenuItem Item(string label, Func<Task> action)
    {
        var item = new MenuItem { Header = label };
        item.Click += async (_, _) => { try { await action(); } catch (Exception e) { Notice(e.Message, true); } };
        return item;
    }

    private static Button Menu(Button button, params MenuItem[] items)
    {
        var menu = new MenuFlyout();
        foreach (var item in items) menu.Items.Add(item);
        button.Flyout = menu;
        return button;
    }

    private double sidebarWidth = 220;
    private GridSplitter sidebarDivider = null!;

    private void SetSidebar(bool hide)
    {
        collapsed = hide;
        sidebar.IsVisible = sidebarDivider.IsVisible = !hide;
        pageExpand.IsVisible = hide;
        var column = shell.ColumnDefinitions[0];
        column.MinWidth = hide ? 0 : 190;
        column.Width = new GridLength(hide ? 0 : sidebarWidth);
    }

    private void AddSidebarDivider()
    {
        var host = shell;
        var column = host.ColumnDefinitions[0];
        // Keep the 540-unit detail area available at the minimum window size.
        // A temporary layout cap must not overwrite the user's preferred width.
        host.SizeChanged += (_, e) =>
        {
            column.MaxWidth = Math.Clamp(e.NewSize.Width - 540, 190, 320);
            if (host==shell && e.NewSize.Width is >0 and <730 && e.PreviousSize.Width is <=0 or >=730 && !collapsed)
                SetSidebar(true);
        };
        column.PropertyChanged += (_, e) =>
        {
            if (shell == host && !collapsed && e.Property == ColumnDefinition.WidthProperty && column.Width.IsAbsolute)
                sidebarWidth = Math.Clamp(column.Width.Value, 190, 320);
        };
        sidebarDivider = Place(host, new GridSplitter
        {
            Width = 6, HorizontalAlignment = HorizontalAlignment.Right,
            Background = Brushes.Transparent, Focusable = true, KeyboardIncrement = 10,
            ResizeDirection = GridResizeDirection.Columns, ResizeBehavior = GridResizeBehavior.CurrentAndNext
        });
        AutomationProperties.SetName(sidebarDivider, T("调整侧栏宽度", "Resize sidebar"));
        AutomationProperties.SetAutomationId(sidebarDivider, "sidebar.resize");
    }

    private void Shortcuts(object? sender, KeyEventArgs e)
    {
        if (e.Handled || closing || Exiting || OwnedWindows.Count != 0) return;
        if (dismissTaskSearch != null)
        {
            if (e.Key == Key.F && e.KeyModifiers.HasFlag(KeyModifiers.Control) && !TextFlowView.Composing(search))
            { search.Focus(); search.SelectAll(); e.Handled = true; }
            return;
        }
        if (e.Key == Key.F && (e.KeyModifiers == KeyModifiers.Control ||
            e.KeyModifiers == (KeyModifiers.Control | KeyModifiers.Shift)))
        {
            e.Handled = true;
            if (textFlow?.BlocksFind == true ||
                FocusManager?.GetFocusedElement() is TextBox active && TextFlowView.Composing(active)) return;
            if (e.KeyModifiers.HasFlag(KeyModifiers.Shift)) { FindTask(); return; }
            if (TemporaryChatActive) return;
            if (taskBrowser != null && (!conversation.IsVisible || taskBrowser.IsKeyboardFocusWithin))
            { findInReader?.Invoke(); return; }
            if (findInFolder is { } folderSearch && workspaceBrowser is { } files &&
                (inSpace || !conversation.IsVisible || files.IsKeyboardFocusWithin))
            { folderSearch.Focus(); return; }
            if (inCenter) { centerQuery.Focus(); centerQuery.SelectAll(); return; }
            if (!OnPage && selected != null && conversation.IsEffectivelyVisible && textFlow != null)
            { textFlow.Find(); return; }
            if ((inCreative || inSpace && spaceTools) &&
                detail.GetVisualDescendants().OfType<TextBox>().FirstOrDefault(t => t.IsEffectivelyVisible &&
                    AutomationProperties.GetAutomationId(t) is "tools.search" or "creative.search") is { } field)
            { field.Focus(); field.SelectAll(); return; }
            FindTask();
            return;
        }
        if (e.Key == Key.Escape && e.Source is TextBox composing && TextFlowView.Composing(composing)) return;
        if (inCreative || inSpace && spaceTools)
        {
            var query = detail.GetVisualDescendants().OfType<TextBox>().FirstOrDefault(t =>
                AutomationProperties.GetAutomationId(t) is "tools.search" or "creative.search");
            if (query!=null && e.Key == Key.Escape && !search.IsFocused && !string.IsNullOrEmpty(query.Text))
            { query.Clear(); query.Focus(); e.Handled=true; return; }
        }
        if (e.Key == Key.Escape && progressPane != null && !search.IsFocused)
        { e.Handled = true; HideInspector(); return; }
        if (e.Key == Key.Escape && (OnPage || workspaceBrowser != null) && !search.IsFocused)
        {
            if (inCenter && selection != null) { EndSelection(); e.Handled=true; return; }
            if (workspaceBrowser != null && fileBack?.Invoke() == true) { e.Handled=true; return; }
            if (!OnPage) HideInspector();
            else if (inCreative) ReturnFromCreative();
            else ReturnToTask();
            e.Handled=true; return;
        }
        if (e.Key == Key.Escape && e.KeyModifiers == KeyModifiers.None && !search.IsFocused &&
            !OnPage && taskBrowser == null && !TemporaryChatActive && !DraftBusy &&
            trayVisit is { Target: not null } visit)
        {
            e.Handled = true;
            if (blockDocumentExit?.Invoke() == true) return;
            Conversation? original;
            try
            {
                if (!visit.TryRestore(db, selected, project, out original))
                {
                    trayVisit = null;
                    Notice(T("任务或项目已变化，请从列表重新选择。", "The task or project changed. Choose it again from the list."), true);
                    return;
                }
            }
            catch (Microsoft.Data.Sqlite.SqliteException) { Notice(T("无法读取任务位置，请检查本地存储。", "Could not read the task location. Check local storage."), true); return; }
            Select(original, visit.Scope.Root);
            return;
        }
        if (inSpace && e.Key == Key.Tab && e.KeyModifiers == KeyModifiers.Control)
        {
            e.Handled=true; SwitchSpace(!spaceTools); return;
        }
        if (!OnPage && e.KeyModifiers == (KeyModifiers.Control | KeyModifiers.Alt) && e.Key == Key.D0 && !TemporaryChatActive)
        {
            e.Handled = true;
            _ = ProjectFilesShortcut();
            return;
        }
        if (!OnPage && !TemporaryChatActive && conversation.IsEffectivelyVisible &&
            !(FocusManager?.GetFocusedElement() is TextBox box && TextFlowView.Composing(box)))
        {
            if (e.KeyModifiers == (KeyModifiers.Control | KeyModifiers.Shift) &&
                compose.IsEffectivelyVisible && input.IsEffectivelyEnabled && !input.IsReadOnly && !preparing)
            {
                if (e.Key == Key.A) { e.Handled = true; _ = Attach(); return; }
                if (e.Key == Key.E) { e.Handled = true; _ = ExpandComposer(); return; }
            }
        }
        if (e.KeyModifiers != KeyModifiers.Control) return;
        switch (e.Key)
        {
            case Key.Z when inCreative && e.Source is not TextBox && FocusManager?.GetFocusedElement() is not TextBox &&
                creativePane is { CanUndo: true } pane: _ = pane.Undo(); break;
            case Key.N: StartHome(); break;
            case Key.OemComma: _ = SettingsDialog(); break;
            case Key.B: SetSidebar(!collapsed); break;
            case Key.OemPeriod when !OnPage && !TemporaryChatActive && ViewingRun && !app.Stopping: app.Stop(); break;
            default: return;
        }
        e.Handled = true;
    }

    private async Task ProjectFilesShortcut()
    {
        try
        {
            if (selected != null && db.MaySaveDraft(selected.Id) && db.InspectorScope(selected) == null) return;
            await BrowseWorkspace(project);
        }
        catch { Notice(T("无法打开项目文件。", "Could not open project files."), true); }
    }

    private void StartHome() => NewFromHome("");

    private void SidePanel()
    {
        var side = GridOf("*", "52,Auto,*,Auto");
        // Keep the search controls and gear fixed. Everything in between scrolls
        // together, so the workspace list can use the full height on short windows.
        var navigation = new StackPanel();
        var find = IconAction("search", T("搜索任务", "Search tasks") + "  Ctrl+Shift+F", () => { FindTask(); return Task.CompletedTask; });
        AutomationProperties.SetAutomationId(find,"workspace.taskSearch.open");
        var tools = Place(side, Row(find,
            IconAction("side", T("收起侧栏", "Hide sidebar") + "  Ctrl+B", () => { SetSidebar(true); return Task.CompletedTask; })));
        tools.HorizontalAlignment = HorizontalAlignment.Right;
        tools.Margin = new(0, 0, 8, 0);
        Button create = null!;
        create = Do("", () => { if (newTask == create && create.IsEffectivelyVisible) StartHome(); });
        newTask = create;
        navigation.Children.Add(create);
        newTask.Margin = new(8, 7, 8, 2);
        var destinations = new StackPanel { Margin = new(8, 1, 8, 6), Spacing = 2 };
        navigation.Children.Add(destinations);
        remoteFilter = Do("", ToggleTaskCenter);
        destinations.Children.Add(remoteFilter);
        space = Nav("space", T("空间", "Space"), () => ShowSpace());
        AutomationProperties.SetAutomationId(space, "sidebar.space");
        destinations.Children.Add(space);
        creative=Nav("creative",T("创意模式","Creative"),OpenCreative);
        AutomationProperties.SetAutomationId(creative,"sidebar.creative");
        destinations.Children.Add(creative);
        var hub = Nav("hub","Skill Hub",SkillHubDialog);
        AutomationProperties.SetAutomationId(hub,"sidebar.skillhub");
        destinations.Children.Add(hub);
        var group = GridOf("*,Auto");
        navigation.Children.Add(group);
        group.Margin = new(16, 8, 10, 0);
        Place(group, new Border { Height = 1, VerticalAlignment = VerticalAlignment.Top, Background = Edge }).Margin = new(0,0,-6,0);
        var spaces = Place(group, ButtonOf("", () => ShowSpace()));
        spaces.Content = Caption(T("工作区", "Workspaces"));
        spaces.Padding = new(0, 6); spaces.Margin = new(0,10,0,0);
        Hint(spaces, T("浏览工作区", "Browse workspaces"));
        Place(group, IconAction("plus", T("选择项目文件夹", "Choose project folder"), PickProject), 1).Margin = new(0,10,0,0);
        projects = new StackPanel { Spacing = 2 };
        threads = new StackPanel { Spacing = 2 };
        navigation.Children.Add(new StackPanel { Margin=new(8,0,8,6), Children={ projects,threads } });
        var priorOffset=sidebarScroll?.Offset ?? default;
        var scroll=sidebarScroll=Place(side,new ScrollViewer { Content=navigation, AllowAutoHide=false },0,2);
        AutomationProperties.SetAutomationId(scroll,"sidebar.navigation");
        if (priorOffset.Y>0)
            Dispatcher.UIThread.Post(() =>
            {
                if (!Exiting && scroll==sidebarScroll && scroll.Offset.Y==0) scroll.Offset=priorOffset;
            },DispatcherPriority.Loaded);
        var footer = Place(side, GridOf("*", "1,44"), 0, 3);
        Place(footer, new Border { Background = Edge });
        var settings = Place(footer, IconAction("settings", T("设置", "Settings"), SettingsDialog), 0, 1);
        settings.Width = settings.Height = 44;
        settings.Content = Glyph("settings", Ink, 21);
        settings.Margin = new(16, 0);
        settings.HorizontalAlignment = HorizontalAlignment.Left;
        AutomationProperties.SetAutomationId(settings, "sidebar.settings");
        settings.FocusAdorner = null;
        settings.BorderThickness = new(2);
        settings.BorderBrush = Brushes.Transparent;
        settings.GotFocus += (_, e) =>
        {
            if (e.NavigationMethod != NavigationMethod.Pointer) settings.BorderBrush = Accent;
        };
        settings.LostFocus += (_, _) => settings.BorderBrush = Brushes.Transparent;
        sidebar = Place(shell, Box(side, navSurface, 0, 0));
        sidebar.BorderThickness = new(0, 0, 1, 0);
        sidebar.BorderBrush = Edge;
        scroll.Margin = new(0, 0, 5, 0); // Keep the scrollbar clear of the resize target.
        AddSidebarDivider();
        SetSidebar(collapsed);
    }

    private Action refreshComposerProject = () => { };

    private void Composer(StackPanel bottom)
    {
        var actions = GridOf("Auto,*,Auto,Auto,Auto,Auto","Auto,Auto");
        var attach = Place(actions, IconAction("attach", T("附件", "Attach"), Attach));
        ToolTip.SetTip(attach,T("附件","Attach") + "  Ctrl+Shift+A");
        Place(actions, input, 1);
        var expand = Place(actions, IconAction("expand", T("展开输入", "Expand composer"), ExpandComposer), 2);
        ToolTip.SetTip(expand,T("展开输入","Expand composer") + "  Ctrl+Shift+E");
        send = Place(actions, new Button(), 3);
        stopRun = Place(actions, new Button { IsVisible = false }, 4);
        input.TextChanged += (sender, _) => { if (sender == input) UpdateRunAction(); };
        var composer = input;
        actions.SizeChanged += (_,_) =>
        {
            bool narrow = actions.Bounds.Width < 510;
            Grid.SetColumn(composer,narrow ? 0 : 1);
            Grid.SetColumnSpan(composer,narrow ? 6 : 1);
            foreach (var action in actions.Children.OfType<Button>())
                Grid.SetRow(action,narrow ? 1 : 0);
        };
        bool SameComposer() => input == composer && !TemporaryChatActive && !Exiting && !closing && !updating;
        string ModeTitle(string id) => id switch { "goal" => T("目标", "Goal"), "agent" => T("智能体", "Agent"), "plan" => T("计划", "Plan"), _ => T("聊天", "Chat") };
        var optionsForTask = selected?.Mode == "goal" ? new[] { "goal" } :
            selected == null ? new[] { "chat", "plan", "agent", "goal" } : new[] { "chat", "plan", "agent" };
        var modes = Menu(Chip("mode", ModeTitle(mode), () => Task.CompletedTask, 93),
            optionsForTask.Select(id => Item(ModeTitle(id), () => { if (!SameComposer()) return Task.CompletedTask; mode = id; LayoutApp(); FocusComposer(); return Task.CompletedTask; })).ToArray());
        modes.IsEnabled = optionsForTask.Length > 1;
        AutomationProperties.SetAutomationId(modes, "composer.mode");
        var model = Chip("model", prefs.Current()?.Name ?? T("未配置模型", "Set up model"), () => Task.CompletedTask, 170);
        Menu(model, prefs.Models.Where(m => m.Primary).Select(m => Item(RuntimeText(m.Name, 48), () =>
        {
            if (!SameComposer() || !prefs.Models.Contains(m)) return Task.CompletedTask;
            prefs.Selected = m.Id;
            db.Save(prefs);
            LayoutApp();
            FocusComposer();
            return Task.CompletedTask;
        })).Append(Item(T("配置模型", "Configure models"), ModelSettings)).ToArray());
        var folder = ButtonOf("", ChooseFolder);
        folder.IsVisible = mode != "chat";
        // The auto-hiding horizontal thumb can intercept clicks on the chips in narrow windows.
        var options = new WrapPanel { ItemSpacing = 8, LineSpacing = 2, Children = { model } };
        AddReasoning(options);
        options.Children.Add(folder);
        options.Children.Add(modes);
        refreshComposerProject = () =>
        {
            SetChip(folder, "folder", project == "" ? T("会话文件夹", "Project folder") : WorkspaceLabel(project), 156);
            if (project != "") ToolTip.SetTip(folder, project);
            if (filePolicy != null) options.Children.Remove(filePolicy);
            AddFilePolicy(options);
        };
        refreshComposerProject();
        delivery = PlaceDelivery(options);
        if (selected == null && prefs.Current() != null)
        {
            var examples = new[] { T("整理一份工作计划", "Make a work plan"), T("梳理项目的目录结构", "Explore this project's structure"),
                T("检查最近的代码改动", "Review recent code changes") };
            options.Children.Add(Menu(Chip("chat", T("示例", "Examples"), () => Task.CompletedTask, 102),
                examples.Select(example => Item(example, () =>
                {
                    if (!SameComposer() || selected != null) return Task.CompletedTask;
                    input.Text = string.IsNullOrEmpty(input.Text) ? example : input.Text + "\n" + example;
                    input.CaretIndex = input.Text.Length;
                    input.Focus();
                    return Task.CompletedTask;
                })).ToArray()));
        }
        queuePanel = new StackPanel { Spacing = 4 };
        bottom.Children.Add(new ScrollViewer { MaxHeight = 106, Content = queuePanel });
        var attached = new ScrollViewer { MaxHeight = 96, Content = files };
        compose = Box(new StackPanel { Spacing = 6, Children = { attached, actions, options } }, Surface);
        compose.BorderThickness = new(1); compose.BorderBrush = composerEdge; compose.CornerRadius = new(19);
        StyleComposer(compose,input,19);
        if (prefs.Current() == null)
        {
            var hint = GridOf("30,*,Auto");
            Place(hint, Glyph("link", PendingInk));
            Place(hint, Text(T("添加模型提供商后即可开始对话。", "Add a model provider to start chatting."), 13), 1);
            Place(hint, ButtonOf(T("配置模型", "Set up model"), ModelSettings), 2).Background = GroupColor;
            bottom.Children.Add(Box(hint, PendingSurface, 10));
        }
        failedPrompt = new Border { IsVisible = false, HorizontalAlignment = HorizontalAlignment.Left };
        recoverySlot = new Border();
        fileResults = ButtonOf(T("查看文件变更","View file changes"), OpenFileResults);
        fileResults.IsVisible = false;
        AutomationProperties.SetAutomationId(fileResults,"workspace.results");
        bottom.Children.Add(new WrapPanel { Children = { recoverySlot,failedPrompt,fileResults } });
        bottom.Children.Add(compose);
        bottom.Children.Add(status);
    }

    private Border Group(params Control[] controls)
    {
        var rows = new StackPanel();
        foreach (var control in controls)
        {
            if (rows.Children.Count > 0) rows.Children.Add(new Border { Height = 1, Background = Edge });
            rows.Children.Add(new Border { Padding = new(0, 7), Child = control });
        }
        return new Border { Child = rows, Padding = new(14, 3), Background = GroupColor, CornerRadius = new(13) };
    }

    private Control Field(string label, Control control)
    {
        var row = GridOf("*,Auto");
        row.MinHeight = 32;
        Place(row, Text(label, 14)).Margin = new(0, 0, 10, 0);
        Place(row, control, 1);
        AutomationProperties.SetName(control, label);
        return row;
    }

    private static ToggleSwitch Switch(bool value) => new() { IsChecked = value, OnContent = "", OffContent = "", MinWidth = 44 };

    private void FirstRun(Grid body)
    {
        var greet = new StackPanel { Spacing = 11, VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = HorizontalAlignment.Center };
        greet.Children.Add(welcomeMark!);
        greet.Children.Add(Text(T("今天想让 Floe 完成什么？", "What would you like Floe to do today?"), 17, true));
        greeting=Place(body, greet, 0, 1);
    }
}
