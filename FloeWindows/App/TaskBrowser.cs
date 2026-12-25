// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.VisualTree;
using Floe.Windows.Host;
using Page = Floe.Windows.TaskBrowserReader.Page;
using ReadFailure = Floe.Windows.TaskBrowserReader.ReadFailure;
using Failure = Floe.Windows.TaskBrowserReader.Failure;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Grid? taskBrowser;
    private (Action Close, Func<bool> CanKeep)? readerLifetime;
    private bool readerExpanded;
    private Action<bool>? updateReaderExpansion;
    private Func<Uri,DraftScope,Task>? followTaskLink;
    private void CloseTaskBrowser()
    {
        if (taskBrowser == null) return;
        taskBrowser = null;
        readerExpanded = false;
        updateReaderExpansion = null;
        followTaskLink = null;
        if (readerLifetime is { } reader) reader.Close();
        readerLifetime = null;
        inspector.Content = null;
        ResizeStage();
    }

    private Task OpenTaskBrowser() => OpenTaskBrowser(null);

    private Task OpenTaskBrowser(Uri? initial)
    {
        if (OnPage || TemporaryChatActive || closing || updating || Exiting || !compose.IsVisible) return Task.CompletedTask;
        if (taskBrowser != null || blockDocumentExit?.Invoke() == true) return Task.CompletedTask;
        var newDraft = selected == null ? homeScope : null;
        if (selected == null && (initial != null || newDraft == null || DraftBusy || !HomeInspectorCurrent(newDraft)))
            return Task.CompletedTask;
        CloseFiles();
        var reader = new TaskBrowserReader();
        var originalTask = selected;
        DraftScope? originalScope;
        try { originalScope = originalTask == null ? null : db.InspectorScope(originalTask); }
        catch (Exception e) when (e is not OutOfMemoryException) { return Task.CompletedTask; }
        if (initial != null && originalScope == null) return Task.CompletedTask;
        var owner = (DraftKey, project, selected?.Run, input);
        var originalOffset = scroll.Offset;
        int originalPage = pageVersion;
        var originalReading = textFlow?.ReadingVersion;
        var window = GridOf("*","52,*");
        void Return()
        {
            if (taskBrowser != window) return;
            bool current = Current();
            bool split = current && conversation.IsEffectivelyVisible;
            bool keepFocus = split && (conversation.IsKeyboardFocusWithin || sidebar.IsKeyboardFocusWithin);
            bool moved = textFlow?.ReadingVersion != originalReading;
            if (split && moved) textFlow?.KeepReadingAnchor();
            CloseTaskBrowser();
            if (!current) return;
            if (!keepFocus && (!split || textFlow?.RefocusFind() != true)) FocusComposer();
            if (moved) return;
            Dispatcher.UIThread.Post(() =>
            {
                if (originalReading == textFlow?.ReadingVersion && owner == (DraftKey, project, selected?.Run, input) && pageVersion == originalPage &&
                    !OnPage && taskBrowser == null && conversation.IsEffectivelyVisible) scroll.Offset = originalOffset;
            },DispatcherPriority.Background);
        }
        var header = Place(window, GridOf("*,Auto,Auto"));
        var leave = Do(T("返回","Back"), Return);
        AutomationProperties.SetAutomationId(leave,"reader.return");
        var caption = Place(header, GridOf("Auto,*"));
        Place(caption, leave);
        var title = Place(caption, Single(T("只读网页","Read-only web"),15,true),1);
        title.Margin = new(6,0,2,0);
        header.Margin = new(10,0);
        AttachInspectorReturn(header, Return);
        bool Current()
        {
            if (taskBrowser != window || OnPage || TemporaryChatActive || Exiting || closing || updating ||
                owner != (DraftKey, project, selected?.Run, input) || !input.IsAttachedToVisualTree()) return false;
            if (newDraft != null) return HomeInspectorCurrent(newDraft);
            try { return originalScope == null || originalTask != null && InspectorCurrent(originalTask,originalScope); }
            catch { return false; }
        }
        var pages = new List<Page>();
        var positions = new Dictionary<Page,ReadingPosition>(ReferenceEqualityComparer.Instance);
        int index = -1;
        CancellationTokenSource? pending = null;
        var layout = GridOf("*", "Auto,Auto,Auto,*,Auto");
        layout.Margin = new(14);
        Place(window, layout, 0, 1);
        var tools = Place(layout, GridOf("Auto,*","Auto,Auto"));
        var controls = Place(tools, GridOf("Auto,*"));
        var location = Place(tools, GridOf("*,Auto"),1);
        Button Nav(string path, string label)
        {
            var control = new Button { Background = Brushes.Transparent, BorderThickness = new(0) };
            control.Padding = new(8);
            control.Content = new Avalonia.Controls.Shapes.Path {
                Data = Geometry.Parse(path), Stroke = Ink, StrokeThickness = 1.7,
                StrokeLineCap = PenLineCap.Round, StrokeJoin = PenLineJoin.Round, Width = 16, Height = 16
            };
            Hint(control, label);
            return control;
        }
        var back = Nav("M11 2 L5 8 11 14", T("后退", "Back"));
        var next = Nav("M5 2 L11 8 5 14", T("前进", "Forward"));
        var refresh = Nav("M14 7 A6 6 0 1 0 13 12 M14 2 V7 H9", T("重新加载", "Reload"));
        var cancel = Nav("M3 3 L13 13 M3 13 L13 3", T("停止加载", "Stop loading"));
        var nav = Row(back, next, refresh, cancel);
        nav.Spacing = 0;
        Place(controls, nav);
        var kind = Place(controls, new ComboBox {
            HorizontalAlignment = HorizontalAlignment.Left,
            ItemsSource = new[] { T("网址", "URL"), T("搜索", "Search") }, SelectedIndex = 0,
            VerticalAlignment = VerticalAlignment.Center, Margin = new(4, 0, 6, 0)
        }, 1);
        AutomationProperties.SetName(kind, T("浏览方式", "Browse by"));
        var address = Place(location, new TextBox {
            Watermark = "https://", MaxLength = 4096, VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = HorizontalAlignment.Stretch
        });
        AutomationProperties.SetName(address, T("网址或搜索词", "Address or search terms"));
        var go = Place(location, new Button {
            Content = T("前往", "Go"), Background = Blue, Foreground = Brushes.White,
            Padding = new(12, 8), CornerRadius = new(8), BorderThickness = new(0), VerticalAlignment = VerticalAlignment.Center
        }, 1);
        go.Margin = new(6, 0, 0, 0);
        // The adjustable inspector may be as narrow as 280. Reflow the existing
        // address field in place so focus, selection and requests survive resizing.
        void Reflow(double width)
        {
            bool wrap = width < 510;
            Grid.SetColumnSpan(controls, wrap ? 2 : 1);
            Grid.SetColumn(location, wrap ? 0 : 1);
            Grid.SetColumnSpan(location, wrap ? 2 : 1);
            Grid.SetRow(location, wrap ? 1 : 0);
            location.Margin = new(0,wrap ? 6 : 0,0,0);
        }
        window.SizeChanged += (_, e) => Reflow(e.NewSize.Width);
        Reflow(0);
        var heading = Place(layout, Single("", 18, true), 0, 2);
        heading.Margin = new(6, 14, 6, 8);
        var contents = new StackPanel { Spacing = 12, Margin = new(8, 4, 14, 8) };
        var scrollPage = Place(layout, new ScrollViewer { Content = contents }, 0, 3);
        var find = new ReaderFind(this,layout,header,scrollPage);
        findInReader = find.Find;
        const string expand = "M2 6V2H6 M10 2H14V6 M14 10V14H10 M6 14H2V10";
        const string reduce = "M6 2V6H2 M10 2V6H14 M14 10H10V14 M2 10H6V14";
        var resize = Place(header, Nav(expand,T("展开浏览器","Expand Browser")),2);
        AutomationProperties.SetAutomationId(resize,"reader.expand");
        var resizeIcon = (Avalonia.Controls.Shapes.Path)resize.Content!;
        var large = resizeIcon.Data;
        var small = Geometry.Parse(reduce);
        updateReaderExpansion = available =>
        {
            resize.IsVisible = available;
            var icon = readerExpanded ? small : large;
            if (resizeIcon.Data == icon) return;
            resizeIcon.Data = icon;
            Hint(resize, readerExpanded ? T("收起浏览器","Collapse Browser") : T("展开浏览器","Expand Browser"));
        };
        resize.Click += (_, _) =>
        {
            if (!Current() || stage.Bounds.Width < 760 || !resize.IsEffectivelyVisible || !resize.IsEffectivelyEnabled) return;
            readerExpanded = !readerExpanded;
            ResizeStage();
        };
        var footer = Place(layout, GridOf("*,Auto,Auto"), 0, 4);
        footer.Margin = new(4, 10, 0, 0);
        var note = Place(footer, Text("", 13));
        note.Foreground = Muted;
        var retryPage = Place(footer, new Button {
            Content = T("重试", "Retry"), IsVisible = false, Foreground = Accent, Background = Brushes.Transparent
        }, 1);
        (string Value, bool Search, bool Replace)? retryRead = null;
        var cite = Place(footer, new Button {
            Content = T("引用选文", "Quote selection"), CornerRadius = new(8), Padding = new(12, 8),
            Background = Tint, Foreground = Accent, BorderThickness = new(0)
        }, 2);
        TextBox? article = null;
        bool displaying = false;

        AutomationProperties.SetAutomationId(back,"reader.back");
        AutomationProperties.SetAutomationId(next,"reader.forward");
        AutomationProperties.SetAutomationId(cite,"reader.quote");
        AutomationProperties.SetAutomationId(scrollPage,"reader.scroll");
        back.Click += (_, _) => Move(-1);
        next.Click += (_, _) => Move(1);
        refresh.Click += async (_, _) =>
        {
            if (index >= 0) await Load(pages[index].Address, pages[index].Search, true);
        };
        cancel.Click += (_, _) => StopLoading();
        go.Click += async (_, _) => await Load(address.Text ?? "", kind.SelectedIndex == 1);
        bool quoting = false;
        cite.Click += async (_, _) => await Quote();
        retryPage.Click += async (_, _) =>
        {
            if (retryRead is { } last) await Load(last.Value, last.Search, last.Replace);
        };

        void ForgetRetry()
        {
            retryPage.IsVisible = false;
            retryRead = null;
        }

        void StopLoading()
        {
            CancelRead();
            ShowPage();
        }

        void CancelRead()
        {
            var active = pending;
            pending = null;
            active?.Cancel();
        }

        void Move(int change)
        {
            if (!Current() || index + change < 0 || index + change >= pages.Count) return;
            SavePosition();
            CancelRead();
            index += change;
            ShowPage();
        }

        void SavePosition()
        {
            if (index >= 0) positions[pages[index]] = find.Save();
        }

        void UpdateButtons()
        {
            scrollPage.IsEnabled = pending == null;
            find.Busy(pending!=null);
            address.IsReadOnly = pending != null;
            kind.IsEnabled = pending == null;
            back.IsEnabled = index > 0;
            next.IsEnabled = index + 1 < pages.Count;
            refresh.IsEnabled = index >= 0;
            refresh.IsVisible = pending == null;
            cancel.IsVisible = !refresh.IsVisible;
            go.IsEnabled = pending == null && !string.IsNullOrWhiteSpace(address.Text);
        }

        void ShowPage()
        {
            ForgetRetry();
            article = null;
            cite.IsVisible = false;
            contents.Children.Clear();
            scrollPage.Offset = default;
            note.Text = "";
            var page = index >= 0 ? pages[index] : null;
            displaying = true;
            kind.SelectedIndex = page?.Search == true ? 1 : 0;
            address.Text = page?.Address ?? "";
            address.CaretIndex = 0;
            displaying = false;
            UpdateButtons();
            heading.Text = page?.Title ?? "";
            if (page == null) { find.Bind(null,null); address.Focus(); return; }
            if (page.Text.Length != 0)
            {
                // One native selection can span paragraphs. No HTML, rich links or embedded resources.
                var text = new TextBox {
                    ClearSelectionOnLostFocus=false, IsInactiveSelectionHighlightEnabled=true,
                    Text = page.Text, TextWrapping = TextWrapping.Wrap, AcceptsReturn = true, IsReadOnly = true,
                    Background = Brushes.Transparent, BorderThickness = new(0), Padding = new(10),
                    FontSize = 16, LineHeight = 25, Foreground = Ink
                };
                AutomationProperties.SetName(text, T("网页正文", "Page text"));
                article = text;
                contents.Children.Add(text);
                cite.IsVisible = true;
                cite.IsEnabled = false;
                text.PropertyChanged += (_, change) =>
                {
                    if (article == text && (change.Property == TextBox.SelectionStartProperty ||
                        change.Property == TextBox.SelectionEndProperty))
                        cite.IsEnabled = text.SelectionStart != text.SelectionEnd && pending == null;
                };
            }
            find.Bind(article,positions.GetValueOrDefault(page));
            find.Busy(pending!=null);
            if (page.Partial) note.Text = T("页面较长，仅显示部分内容。", "Only part of the page is shown.");
            if (page.Search && page.Links.Count == 0) note.Text = T("没有可打开的结果。", "No readable results.");
            if (!page.Search && page.Links.Count > 0) contents.Children.Add(Caption(T("链接", "Links")));
            foreach (var link in page.Links)
            {
                var url = link.Target.AbsoluteUri;
                var open = ButtonOf("", () => Current() && index >= 0 && ReferenceEquals(page, pages[index])
                    ? Load(url, false) : Task.CompletedTask);
                var destination = Single(url, 13);
                destination.Foreground = Accent;
                var lines = new StackPanel { Spacing = 4 };
                if (link.Title.Length > 0) lines.Children.Add(Single(link.Title, 15, true));
                lines.Children.Add(destination);
                open.Content = lines;
                open.HorizontalAlignment = open.HorizontalContentAlignment = HorizontalAlignment.Stretch;
                open.Background = PanelColor;
                Hint(open, url);
                contents.Children.Add(open);
            }
        }

        async Task Load(string value, bool search, bool replace = false)
        {
            if (!Current() || pending != null || string.IsNullOrWhiteSpace(value)) return;
            SavePosition();
            var endpoint = prefs.SearchEndpoint;
            var taskMode = mode;
            using var request = new CancellationTokenSource(TimeSpan.FromSeconds(35));
            ForgetRetry();
            pending = request;
            UpdateButtons();
            note.Text = T("正在加载…", "Loading…");
            cite.IsEnabled = false;
            bool OwnsRequest() => Current() && pending == request;
            try
            {
                var page = Program.Smoke
                    ? await ReadBrowserFixture(value, request.Token)
                    : await Task.Run(() => reader.Read(value, search, endpoint, taskMode, request.Token), request.Token);
                if (!OwnsRequest()) return;
                request.Token.ThrowIfCancellationRequested();
                if (search && endpoint != prefs.SearchEndpoint) { ShowPage(); return; }
                if (replace && index >= 0) pages[index] = page;
                else
                {
                    pages.RemoveRange(index + 1, pages.Count - index - 1);
                    pages.Add(page);
                    if (pages.Count > 12) pages.RemoveAt(0);
                    index = pages.Count - 1;
                }
                foreach (var old in positions.Keys.Where(key=>!pages.Any(item=>ReferenceEquals(item,key))).ToArray())
                    positions.Remove(old);
                ShowPage();
            }
            catch (Exception ex)
            {
                if (!OwnsRequest()) return;
                if (index >= 0) ShowPage();
                note.Text = BrowserFailure(ex);
                if (ex is OperationCanceledException or HttpRequestException or
                    ReadFailure { Kind: Failure.Status, Status: >= 500 or 429 } or
                    HostToolException { Code: HostErrorCode.NetworkBlocked or HostErrorCode.ExternalFailure })
                {
                    retryRead = (value, search, replace);
                    retryPage.IsVisible = true;
                }
            }
            finally
            {
                if (pending == request)
                {
                    pending = null;
                    if (Current())
                    {
                        UpdateButtons();
                        cite.IsEnabled = article != null && article.SelectionStart != article.SelectionEnd;
                    }
                    else if (taskBrowser == window) CloseTaskBrowser();
                }
            }
        }

        async Task Quote()
        {
            if (quoting || DraftUnavailable || DraftBusy || input.IsReadOnly || !input.IsEnabled ||
                originalTask != null && originalScope == null) return;
            if (!Current() || !compose.IsVisible || preparing || pending != null || index < 0 || article == null || pages[index].Search) return;
            var chosen = article.SelectedText?.Trim();
            if (string.IsNullOrEmpty(chosen)) return;
            if (chosen.Length > 8000)
            {
                note.Text = T("请缩短选文至 8,000 字以内。", "Select up to 8,000 characters.");
                return;
            }
            if (preparing || app.Pending != null || !compose.IsVisible || app.Active != null)
            {
                note.Text = T("请在任务空闲后引用。", "Quote when the task is idle.");
                return;
            }
            var page = pages[index];
            var text = article;
            var range = (text.SelectionStart,text.SelectionEnd);
            var before = Snapshot();
            long version = draftMenuVersion;
            int attempt = submission;
            bool Live() => Current() && pending == null && article == text &&
                range == (text.SelectionStart,text.SelectionEnd) && submission == attempt &&
                !DraftBusy && !DraftUnavailable && compose.IsVisible && input.IsEnabled && !input.IsReadOnly &&
                app.Active == null && app.Pending == null && !app.Stopping;
            if (!Live()) return;
            quoting = true;
            try
            {
                // Revalidate only this composer's references. No attachment bytes,
                // names or draft content enter the reader request.
                long remaining = WorkspaceFolder.MaxBytes;
                foreach (var path in attachments.ToArray())
                {
                    if (!before.Files.Any(f => f.Path == path && f.Project == project && f.Digest != null))
                        throw new IOException();
                    remaining -= (await ReadAttachmentBytes(path,remaining)).Length;
                    if (!Live() || draftMenuVersion != version) return;
                }
                var source = new Uri(page.Address).GetLeftPart(UriPartial.Path);
                var quote = "> " + chosen.ReplaceLineEndings("\n> ") + "\n" + T("来源", "Source") + " · " + source;
                if (!TryAppendQuote(before,version,quote,note)) return;
            }
            catch (Exception e) when (e is not OutOfMemoryException)
            {
                if (Live()) note.Text = T("请检查附件后重试。","Check attachments and try again.");
                return;
            }
            finally { quoting = false; }
            Return();
            if (!Program.Smoke) Activate();
            FocusComposer();
        }

        kind.SelectionChanged += (_, _) =>
        {
            address.Watermark = kind.SelectedIndex == 1 ? T("搜索词", "Search terms") : "https://";
            if (!displaying) { address.Text = ""; address.Focus(); }
        };
        address.TextChanged += (_, _) =>
        {
            ToolTip.SetTip(address, string.IsNullOrWhiteSpace(address.Text) ? null : address.Text);
            UpdateButtons();
        };
        address.TextChanging += (_, _) =>
        {
            if (!displaying && pending == null && retryRead != null)
            {
                ForgetRetry();
                note.Text = "";
            }
        };
        address.KeyDown += async (_, e) =>
        {
            if (e.Key != Key.Enter) return;
            e.Handled = true;
            await Load(address.Text ?? "", kind.SelectedIndex == 1);
        };
        window.KeyDown += (_, e) =>
        {
            if (e.Handled || taskBrowser != window) return;
            if (e.Key == Key.Escape)
            {
                e.Handled = true;
                if (pending != null) StopLoading();
                else if (!find.Close()) Return();
            }
            if (e.Key == Key.F3 && e.KeyModifiers is KeyModifiers.None or KeyModifiers.Shift)
            {
                e.Handled = true;
                find.Step(e.KeyModifiers == KeyModifiers.Shift ? -1 : 1);
            }
            if (e.Key == Key.L && (e.KeyModifiers & (KeyModifiers.Control | KeyModifiers.Meta)) != 0)
            {
                e.Handled = true; address.Focus(); address.SelectAll();
            }
        };
        DispatcherTimer? watch = null;
        if (newDraft is { Root.Length: >0 })
        {
            watch = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(500) };
            watch.Tick += (_,_) => { if (taskBrowser == window && !Current()) CloseTaskBrowser(); };
        }
        var editor = input;
        void Detached(object? sender, VisualTreeAttachmentEventArgs args) { if (taskBrowser == window) CloseTaskBrowser(); }
        void DisposeReader()
        {
            watch?.Stop();
            editor.DetachedFromVisualTree -= Detached;
            CancelRead();
            ForgetRetry();
            positions.Clear();
            findInReader = null;
            pages.Clear();
            contents.Children.Clear();
            article = null;
        }
        readerLifetime = (DisposeReader, () => originalTask != null && originalScope != null && Current());
        taskBrowser = window;
        followTaskLink = (url,scope) =>
        {
            if (!Current() || !conversation.IsVisible || originalTask == null || !InspectorCurrent(originalTask,scope))
                return Task.CompletedTask;
            originalScope ??= scope;
            if (originalScope != scope) return Task.CompletedTask;
            CancelRead();
            return Load(url.AbsoluteUri,false);
        };
        watch?.Start();
        editor.DetachedFromVisualTree += Detached;
        ShowPage();
        inspector.Content = window;
        ResizeStage();
        address.Focus();
        if (initial != null)
        {
            address.Text = initial.AbsoluteUri;
            return Load(initial.AbsoluteUri,false);
        }
        return Task.CompletedTask;
    }

    private string BrowserFailure(Exception error) => error switch
    {
        ReadFailure { Kind: Failure.Address } => T("请输入公开的 HTTPS 网址。", "Enter a public HTTPS address."),
        ReadFailure { Kind: Failure.Search } => T("请检查搜索词和设置中的搜索服务。", "Check the search terms and search service in Settings."),
        ReadFailure { Kind: Failure.Empty } => T("没有可读取的正文，页面可能需要脚本。", "No readable text. This page may require scripts."),
        ReadFailure { Kind: Failure.Status } status => T($"网页返回 HTTP {status.Status}。", $"Page returned HTTP {status.Status}."),
        ReadFailure { Kind: Failure.Unsupported } => T("不支持此内容类型。", "Unsupported content type."),
        HostToolException { Code: HostErrorCode.NetworkBlocked } => T("无法访问，请检查公网地址。", "Check that the address is public and reachable."),
        HostToolException { Code: HostErrorCode.TooLarge } => T("页面过大。", "Page too large."),
        OperationCanceledException => T("加载超时，请重试。", "Loading timed out. Try again."),
        _ => T("无法读取网页，请重试。", "Couldn’t read the page. Try again.")
    };
}
