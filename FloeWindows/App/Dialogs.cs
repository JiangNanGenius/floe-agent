// SPDX-License-Identifier: MPL-2.0
using System.Text.Json.Nodes;
using Avalonia.Input;
using Avalonia.Automation;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    Window Dialog(string caption, Control child, int width = 485, int height = 290) => new()
    {
        Title = caption,
        Icon = Icon,
        Width = width,
        Height = height,
        MinWidth = 365,
        MinHeight = 210,
        WindowStartupLocation = WindowStartupLocation.CenterOwner,
        Background = Surface,
        Foreground = Ink,
        Content = new ScrollViewer { Content = new Border { Padding = new(24), Child = child } }
    };
    Task<bool> Confirm(string caption, string description) =>
        ConfirmationWindow(caption, description).ShowDialog<bool>(this);

    Window ConfirmationWindow(string caption, string description)
    {
        var panel = new StackPanel { Spacing = 18, Children = { Text(caption, 18, true), Plain(description) } };
        var w = Dialog(caption, panel);
        panel.Children.Add(Row(Do(T("取消", "Cancel"), () => w.Close(false)), Do(T("确认", "Confirm"), () => w.Close(true), true)));
        return w;
    }
    Task<string?> InputDialog(string caption, string initial)
    {
        var edit = new TextBox { Text = initial };
        var panel = new StackPanel { Spacing = 16, Children = { Text(caption, 18, true), edit } };
        var w = Dialog(caption, panel);
        if (Program.Smoke && !ShowActivated) w.ShowActivated = false;
        void Save() { if (!string.IsNullOrWhiteSpace(edit.Text)) w.Close(edit.Text); }
        panel.Children.Add(Row(Do(T("取消", "Cancel"), () => w.Close(null)), Do(T("保存", "Save"), Save, true)));
        w.Opened += (_, _) => { edit.Focus(); edit.SelectAll(); };
        w.KeyDown += (_, e) =>
        {
            if (e.Handled) return;
            if (e.Key == Key.Escape) { e.Handled = true; w.Close(null); }
            else if (e.Key == Key.Enter) { e.Handled = true; Save(); }
        };
        return w.ShowDialog<string?>(this);
    }
    static Uri Endpoint(string raw)
    {
        var uri = new Uri(raw.TrimEnd('/') + "/", UriKind.Absolute);
        if (uri.UserInfo != "" || uri.Query != "" || uri.Fragment != "" || uri.Scheme != "https" && !(uri.Scheme == "http" && uri.IsLoopback))
            throw new InvalidDataException("Use HTTPS or localhost.");
        return uri;
    }
    private readonly ILoginEntry? loginEntry =
        OperatingSystem.IsWindows() && !Program.Smoke ? new WindowsLoginEntry() : null;
    Task ModelSettings() => SettingsPage(true);
    Task SettingsDialog() => SettingsPage(false);
    async Task SettingsPage(bool openModels)
    {
        atmosphere.Pause();
        var form = new StackPanel { Spacing = 10 };
        var w = Dialog(T("Floe Agent 设置", "Floe Agent Settings"), new Border(), 850, 610);
        if (Program.Smoke && !ShowActivated) w.ShowActivated=false;
        string draftKey = DraftKey;
        var draftText = input.Text;
        int start = input.SelectionStart, end = input.SelectionEnd, caret = input.CaretIndex;
        bool refreshLayout = false;
        int currentPage = 0;
        w.MinWidth = 570;
        w.MinHeight = 430;
        w.Background = Dark ? Surface : Brush.Parse("#F2F2F6");
        var name = new TextBox { Watermark = T("名称", "Name") };
        const string initialUrl = "https://api.openai.com/v1";
        var url = new TextBox { Watermark = initialUrl };
        var model = new TextBox { Watermark = T("模型 ID", "Model ID") };
        var protocol = new ComboBox { ItemsSource = new[] { "OpenAI Chat Completions", "OpenAI Responses", "Anthropic Messages" } };
        var catalog = ProviderChoices.Value;
        var preset = new ComboBox { ItemsSource = new[] { T("自定义", "Custom") }.Concat(catalog.Select(x => x.Name)).ToArray(),
            MaxDropDownHeight = 270 };
        var options = new ComboBox { PlaceholderText = T("选择模型", "Choose model"), MaxDropDownHeight = 270 };
        string[] offered = [], discovered = [];
        Control optionRow = null!;
        bool binding = false;
        var key = new TextBox { PasswordChar = '●', IsUndoEnabled = false };
        var clear = Switch(false);
        var tools = Switch(true);
        var vision = Switch(false);
        var useDefault = Switch(false);
        var info = Text("", 13);
        var statusLine = Text("", 13);
        var list = new StackPanel { Spacing = 6 };
        ModelProfile? existing = null;
        CancellationTokenSource? checkingModel = null;
        Button test = null!, remove = null!, cancel = null!, save = null!;
        string ProbeLabel() => string.IsNullOrWhiteSpace(model.Text)
            ? T("获取模型", "Fetch models") : T("测试连接", "Test connection");
        void ResetCheck()
        {
            var old = checkingModel;
            checkingModel = null;
            old?.Cancel();
            statusLine.Text = "";
            statusLine.IsVisible = false;
            test.Content = ProbeLabel();
        }
        static int ApiIndex(ModelProfile? m) => m?.Provider switch { "responses" => 1, "anthropic" => 2, _ => 0 };
        void RefreshOptions()
        {
            var suggestions = preset.SelectedIndex > 0 ? catalog[preset.SelectedIndex - 1].Models : [];
            offered = discovered.Concat(suggestions).Distinct(StringComparer.Ordinal).ToArray();
            optionRow.IsVisible = offered.Length > 0;
            options.IsDropDownOpen = false;
            options.SelectedIndex = -1;
            options.ItemsSource = offered.Select((id, index) =>
                (index < discovered.Length ? T("服务", "Service") : T("目录", "Catalog")) + " · " + id).ToArray();
        }
        void RefreshSource(bool match)
        {
            ResetCheck();
            discovered = [];
            if (match)
            {
                binding = true;
                preset.SelectedIndex = 1 + Array.FindIndex(catalog, x =>
                    x.Api == protocol.SelectedIndex && x.Address == url.Text?.Trim().TrimEnd('/'));
                binding = false;
            }
            RefreshOptions();
        }
        bool DefaultFor(ModelProfile? m) => prefs.Current() == null || m?.Id == prefs.Selected;
        bool Edited() => name.Text != (existing?.Name ?? "") || url.Text != (existing?.BaseUrl ?? initialUrl) ||
            model.Text != (existing?.Model ?? "") || !string.IsNullOrEmpty(key.Text) || clear.IsChecked == true ||
            tools.IsChecked != (existing?.Tools ?? true) || vision.IsChecked != (existing?.Vision ?? false) ||
            protocol.SelectedIndex != ApiIndex(existing) || useDefault.IsChecked != DefaultFor(existing);

        ModelProfile? ReadModel(out string? keyChange, bool discovery = false)
        {
            keyChange = null;
            var id = model.Text?.Trim() ?? "";
            if ((!discovery && id.Length == 0) || id.Any(char.IsControl))
            { Invalid(1, model, T("请输入模型 ID。", "Enter a model ID.")); return null; }
            string endpoint;
            try { endpoint = Endpoint(url.Text?.Trim() ?? "").AbsoluteUri.TrimEnd('/'); }
            catch
            {
                Invalid(1, url, T("请填写 HTTPS 或本机地址，不含密钥和查询参数。",
                    "Use HTTPS or localhost without credentials or a query."));
                return null;
            }
            var entered = key.Text?.Trim() ?? "";
            if (!string.IsNullOrEmpty(key.Text) && (entered.Length == 0 || entered.Any(char.IsControl) || clear.IsChecked == true))
            { Invalid(1, key, T("请检查密钥或选择清除。", "Check the key or choose to remove it.")); return null; }
            keyChange = clear.IsChecked == true ? "" : entered.Length == 0 ? null : entered;
            if (existing != null && keyChange == null && existing.BaseUrl.TrimEnd('/') != endpoint && db.HasKey(existing.Id))
            {
                Invalid(1, key, T("服务地址已改变，请重新输入或清除密钥。",
                    "Enter a new key or remove the saved key for the changed endpoint."));
                return null;
            }
            return new(existing?.Id ?? Guid.NewGuid().ToString(), string.IsNullOrWhiteSpace(name.Text) ? id : name.Text.Trim(),
                endpoint, id, protocol.SelectedIndex switch { 1 => "responses", 2 => "anthropic", _ => "chat" },
                tools.IsChecked == true, vision.IsChecked == true);
        }
        async Task Probe()
        {
            if (checkingModel != null) { ResetCheck(); return; }
            ModelProfile? next;
            string? change;
            try { next = ReadModel(out change, discovery: true); }
            catch { Invalid(1, key, T("无法读取密钥设置。", "Could not read the key settings.")); return; }
            if (next == null) return;
            using var source = new CancellationTokenSource(TimeSpan.FromSeconds(25));
            string result;
            string[] received = [];
            discovered = [];
            RefreshOptions();
            try
            {
                checkingModel = source;
                info.Text = "";
                test.Content = T("取消测试", "Cancel test");
                statusLine.Text = T("正在获取模型列表…", "Checking the model list…");
                statusLine.IsVisible = true;
                using var client = DiscoveryClient();
                string credential = change ?? "";
                if (change == null && existing != null)
                {
                    if (db.Load().Models.SingleOrDefault(m => m.Id == next.Id) != existing)
                        throw new InvalidOperationException();
                    credential = db.Key(next.Id);
                }
                result = await CheckModel(client, next, credential, source.Token, ids => received = ids);
            }
            catch (OperationCanceledException) { result = T("连接超时，请重试。", "Connection timed out. Try again."); }
            catch (System.Text.Json.JsonException) { result = T("列表格式不符，请检查地址和接口类型。", "Unexpected model list. Check the endpoint and API type."); }
            catch (HttpRequestException) { result = T("连接失败，请检查网络和地址后重试。", "Check your connection and endpoint, then retry."); }
            catch { result = T("无法检查连接，请核对地址和密钥。", "Could not check the connection. Check the endpoint and key."); }
            if (checkingModel != source) return;
            checkingModel = null;
            test.Content = ProbeLabel();
            if (received.Length != 0)
            {
                discovered = received;
                RefreshOptions();
            }
            statusLine.Text = result;
            statusLine.IsVisible = true;
            Dispatcher.UIThread.Post(() => statusLine.BringIntoView(), DispatcherPriority.Loaded);
        }
        bool Commit(ModelProfile? before, ModelProfile? after, bool select, string? change = null)
        {
            ResetCheck();
            try
            {
                db.CommitModel(prefs, before, after, select, change);
                refreshLayout = true;
                return true;
            }
            catch
            {
                info.Text = T("未保存。请检查密钥和本地存储后重试。", "Not saved. Check your key and local storage, then retry.");
                return false;
            }
        }
        var theme = new ComboBox
        {
            ItemsSource = new[] { T("跟随系统", "System"), T("浅色", "Light"), T("深色", "Dark") },
            SelectedIndex = prefs.Theme switch { "Light" => 1, "Dark" => 2, _ => 0 }
        };
        var language = new ComboBox { ItemsSource = new[] { "简体中文", "English" }, SelectedIndex = prefs.Chinese ? 0 : 1 };
        var themes = new ThemeEdit(this,w);
        themes.Bind();
        var holiday = themes.Automatic;
        var tray = Switch(prefs.Tray);
        var duringRun = new ComboBox { ItemsSource = new[] { T("排队", "Queue"), T("立即追加", "Steer now") },
            SelectedIndex = prefs.QueueByDefault ? 0 : 1 };
        var notify = Switch(prefs.Notifications);
        var defaultMode = new ComboBox {
            ItemsSource = new[] { T("智能体", "Agent"), T("计划", "Plan"), T("聊天", "Chat") },
            SelectedIndex = prefs.DefaultMode switch { "plan" => 1, "chat" => 2, _ => 0 }
        };
        var automatic = Switch(prefs.AutoCheckUpdates);
        LoginCommand? original = null;
        var startup = Switch(false);
        startup.IsEnabled = loginEntry != null;
        try { original = loginEntry?.Read(); startup.IsChecked = original != null; }
        catch { startup.IsEnabled = false; }
        var loginWarning = Text(T("无法读取登录启动项。", "Cannot read the sign-in setting."), 13);
        loginWarning.IsVisible = loginEntry != null && !startup.IsEnabled;
        var searchService = new TextBox { Text = prefs.SearchEndpoint,
            Watermark = T("可选，HTTPS 搜索接口，返回 JSON", "Optional HTTPS search URL returning JSON") };
        var extensions = new TextBox { Text = prefs.Extensions, AcceptsReturn = true, MinHeight = 85, MaxHeight = 165, TextWrapping = TextWrapping.Wrap };
        var checkUpdate = ButtonOf(T("检查更新", "Check for updates"),
            async () => { w.Close(); await CheckUpdates(true); });
        var general = new StackPanel { Spacing = 13, Children = {
            Group(Field(T("外观", "Appearance"), theme),
                Field(T("主题", "Theme"),themes.Entry),
                Field(T("节日自动切换", "Automatic holiday themes"), holiday),
                Field(T("语言", "Language"), language),
                Field(T("新会话默认模式", "New chat mode"), defaultMode),
                Field(T("运行中发送", "During a task"), duringRun),
                Field(T("关闭窗口时保留托盘", "Close to tray"), tray),
                Field(T("任务通知", "Task notifications"), notify),
                Field(T("登录时启动", "Start at sign-in"), startup)),
            loginWarning, WebSettings(),
            Caption(T("更新", "Updates")),
            Group(Field(T("自动检查更新", "Automatically check for updates"), automatic),
                Field("Floe Agent   1.0.0 Preview 1", checkUpdate))
        }};
        var web = Group(new StackPanel { Spacing = 10, Children = {
            Text(T("搜索服务", "Search provider"), 15, true), searchService } });
        var skills = Group(new StackPanel { Spacing = 10, Children = {
            Text(T("填写 SKILL.md 完整路径和 MCP 服务地址。请勿填写密钥。","Enter paths to SKILL.md and MCP endpoints. Do not include secrets."), 13),
            Plain("""{"skills":[],"mcp":[{"name":"Docs","url":"https://example.org/mcp"}]}"""), extensions } });
        Control InputRow(string label, Control field)
        {
            var row = GridOf("84,*");
            Place(row, Text(label, 14));
            Place(row, field, 1).HorizontalAlignment = HorizontalAlignment.Stretch;
            AutomationProperties.SetName(field, label);
            return row;
        }
        var removeKey = Field(T("清除已保存的密钥", "Remove saved key"), clear);
        var modelActions = new WrapPanel();
        optionRow = InputRow(T("可选模型", "Models"), options);
        var editor = new StackPanel { Spacing = 10, IsVisible = false, Children = {
            Group(InputRow(T("名称", "Name"), name), InputRow(T("供应商", "Provider"), preset),
                InputRow(T("接口类型", "API type"), protocol), InputRow(T("服务地址", "Endpoint"), url),
                InputRow(T("API 密钥", "API key"), key), optionRow, InputRow(T("模型 ID", "Model ID"), model)),
            removeKey, modelActions, statusLine,
            Group(Field(T("设为默认模型", "Set as default"), useDefault),
                Field(T("工具调用", "Tools"), tools), Field(T("图片输入", "Images"), vision))
        }};
        var modelsPage = new StackPanel { Spacing = 10, Children = { list, editor }};
        void Edit(ModelProfile? item)
        {
            existing = item;
            binding = true;
            ResetCheck();
            info.Text = "";
            name.Text = item?.Name ?? "";
            url.Text = item?.BaseUrl ?? initialUrl;
            model.Text = item?.Model ?? "";
            key.Text = "";
            clear.IsChecked = false;
            protocol.SelectedIndex = ApiIndex(item);
            tools.IsChecked = item?.Tools ?? true;
            vision.IsChecked = item?.Vision ?? false;
            useDefault.IsChecked = DefaultFor(item);
            useDefault.IsEnabled = !DefaultFor(item);
            remove.IsVisible = item != null;
            removeKey.IsVisible = item != null && db.HasKey(item.Id);
            key.Watermark = removeKey.IsVisible ? T("留空保留原密钥", "Leave blank to keep the saved key") :
                T("填写服务所需的密钥", "Enter a key if required");
            binding = false;
            RefreshSource(match: true);
            editor.IsVisible = true;
            list.IsVisible = false;
            ShowPage(1);
            Dispatcher.UIThread.Post(() => { if (editor.IsVisible && currentPage == 1) name.Focus(); }, DispatcherPriority.Loaded);
        }
        Button? addModel = null;
        void ShowModels(string message = "")
        {
            ResetCheck();
            existing = null;
            key.Text = "";
            editor.IsVisible = false;
            list.IsVisible = true;
            list.Children.Clear();
            foreach (var item in prefs.Models)
            {
                var row = GridOf("*,Auto");
                Place(row, Nav("model", item.Name + "  ·  " + item.Model, () => { Edit(item); return Task.CompletedTask; }));
                if (item.Id == prefs.Selected)
                    Place(row, Text(T("默认", "Default"), 13, true), 1).Foreground = Blue;
                else
                {
                    var select = Do(T("设为默认", "Set default"), () =>
                    {
                        if (Commit(item, item, true)) ShowModels(T("已切换默认模型。", "Default model changed."));
                    });
                    AutomationProperties.SetName(select, T($"将 {item.Name} 设为默认", $"Set {item.Name} as default"));
                    Place(row, select, 1);
                }
                list.Children.Add(row);
            }
            addModel = Nav("plus", T("添加模型", "Add model"), () => { Edit(null); return Task.CompletedTask; });
            AutomationProperties.SetAutomationId(addModel,"settings.addModel");
            list.Children.Add(addModel);
            ShowPage(1);
            info.Text = message;
        }
        bool openArchive = false;
        var storage = new Border();
        var devices = new Border();
        var pages = new (string Icon, string Name, Control Body)[] {
            ("settings", T("通用", "General"), general), ("model", T("模型供应商", "Model providers"), modelsPage),
            ("search", T("网页搜索", "Web search"), web), ("list", T("技能与 MCP", "Skills and MCP"), skills),
            ("devices", T("设备", "Devices"), devices),
            ("folder", T("数据与存储", "Data and storage"), storage)
        };
        var layout = GridOf("184,*", "*,Auto");
        var buttons = new List<Button>();
        var heading = Text("", 19, true);
        var content = new StackPanel { Margin = new(22, 20), Spacing = 17, Children = { heading, form } };
        var detail = GridOf("*");
        var trim=Place(detail,GridOf("*"));
        trim.VerticalAlignment=VerticalAlignment.Top;
        trim.Height=54;
        AddWash(trim);
        AddRibbon(trim,0,heading,160);
        trim.Children[^1].Margin=new Thickness(0,0,20,0);
        Place(detail,content);
        var marker = Place(detail,new Border {
            IsVisible=false, IsHitTestVisible=false, Width=3, Height=22, Background=Accent, CornerRadius=new(2),
            HorizontalAlignment=HorizontalAlignment.Left, VerticalAlignment=VerticalAlignment.Top
        });
        var pageScroll = new ScrollViewer { Content = detail };
        var footer = Place(layout, GridOf("*,Auto"), 1, 1);
        footer.Margin = new(22, 10, 22, 18);
        Place(footer, info);
        // Model edits commit separately. Do not require a second save to leave the list.
        var initialSettings = OtherSettings();
        (int, int, int, bool?, bool?, bool?, string?, string?, int, bool?, bool?, string, int) OtherSettings() =>
            (theme.SelectedIndex, language.SelectedIndex, duringRun.SelectedIndex, tray.IsChecked, notify.IsChecked, startup.IsChecked,
                searchService.Text, extensions.Text, defaultMode.SelectedIndex, automatic.IsChecked, holiday.IsChecked,themes.Choice.Key,themes.Revision);
        bool DoneWithModels() => currentPage == 1 && !editor.IsVisible && OtherSettings() == initialSettings;
        void ShowPage(int index)
        {
            if (currentPage != index) { ResetCheck(); info.Text = ""; }
            currentPage = index;
            cancel.IsVisible = index == 1 && editor.IsVisible;
            save.Content = DoneWithModels() ? T("完成", "Done") : T("保存", "Save");
            footer.IsVisible = pages[index].Body != devices;
            if (!footer.IsVisible) devices.Child ??= DevicesPage(w);
            if (pages[index].Body == storage)
                storage.Child ??= StoragePanel(w, () =>
                {
                    if (TemporaryChatActive || closing || Exiting) return;
                    if (OtherSettings() != initialSettings || editor.IsVisible && Edited())
                    {
                        info.Text = T("请先保存设置更改。", "Save settings changes first.");
                        return;
                    }
                    openArchive = true;
                    w.Close();
                });
            form.Children.Clear();
            heading.Text = cancel.IsVisible ? (existing == null ? T("添加模型", "Add model") : T("编辑模型", "Edit model")) : pages[index].Name;
            form.Children.Add(pages[index].Body);
            for (int i = 0; i < buttons.Count; i++)
                buttons[i].Background = i == index ? navSelected : Brushes.Transparent;
            pageScroll.ScrollToHome();
        }
        Action<int> navigate = ShowPage;
        for (int i = 0; i < pages.Length; i++)
        {
            int index = i;
            var title = pages[i].Body == devices ? pages[i].Name + " Beta" : pages[i].Name;
            var b = Nav(pages[i].Icon, title, () => { navigate(index); return Task.CompletedTask; });
            b.CornerRadius = new(9);
            buttons.Add(b);
        }
        AutomationProperties.SetAutomationId(heading,"settings.title");
        AutomationProperties.SetAutomationId(preset,"settings.preset");
        AutomationProperties.SetAutomationId(protocol,"settings.protocol");
        AutomationProperties.SetAutomationId(options,"settings.suggestions");
        AutomationProperties.SetAutomationId(clear,"settings.clearKey");
        AutomationProperties.SetAutomationId(model,"settings.modelID");
        AutomationProperties.SetAutomationId(url,"settings.endpoint");
        AutomationProperties.SetAutomationId(key,"settings.key");
        AutomationProperties.SetAutomationId(searchService,"settings.provider");
        AutomationProperties.SetAutomationId(extensions,"settings.extensions");
        AutomationProperties.SetAutomationId(automatic,"settings.auto");
        AutomationProperties.SetAutomationId(theme,"settings.theme");
        AutomationProperties.SetAutomationId(name,"settings.modelName");
        heading.Focusable = true;
        bool Dropdown() => preset.IsDropDownOpen || options.IsDropDownOpen || protocol.IsDropDownOpen || theme.IsDropDownOpen || language.IsDropDownOpen ||
            duringRun.IsDropDownOpen || defaultMode.IsDropDownOpen;
        Control? ModelTarget(Control field) => editor.IsVisible ? field :
            prefs.Models.Count==0 ? addModel : heading;
        var side = Place(layout, SettingsSidebar(w, buttons, [
            new(0,"主题 导入 配色 自定义 Theme Import Colors GitHub",()=>themes.Entry),
            new(0,"节日自动切换 节日彩蛋 动效 Automatic holiday themes effects animation",()=>holiday),
            new(0,"通用 外观 主题 颜色 浅色 深色 跟随系统 General Appearance Theme Light Dark System",()=>theme),
            new(0,"语言 中文 英文 简体中文 Language English Chinese",()=>language),
            new(0,"新会话默认模式 默认模式 智能体 聊天 计划 New chat mode Default mode Agent Plan",()=>defaultMode),
            new(0,"运行中发送 排队 立即追加 引导 During a task Queue Steer now",()=>duringRun),
            new(0,"关闭窗口时保留托盘 后台 Close to tray Background",()=>tray),
            new(0,"任务通知 提醒 Task notifications Alerts",()=>notify),
            new(0,"登录时启动 开机启动 自启 Start at sign-in Startup Login",()=>startup,()=>startup.IsEnabled),
            new(0,"WebUI Web UI 本机浏览器 网页界面 打开网页 Local browser Open in browser",()=>SettingsTarget(general,"webui")),
            new(0,"检查更新 手动更新 Check for updates Manual update",()=>checkUpdate,OperatingSystem.IsWindows),
            new(0,"自动检查更新 版本 升级 OTA Automatically check for updates Auto update Version",()=>automatic),
            new(1,"模型供应商 模型配置 服务商 模板 预设 Model providers Provider Preset",()=>ModelTarget(preset)),
            new(1,"名称 Model name",()=>ModelTarget(name)),
            new(1,"添加模型 Add model",()=>addModel,()=>list.IsVisible),
            new(1,"模型 ID Model ID",()=>ModelTarget(model)),
            new(1,"API 密钥 Key Credentials",()=>ModelTarget(key.IsEnabled ? key : name)),
            new(1,"接口类型 协议 API type Protocol",()=>ModelTarget(protocol)),
            new(1,"服务地址 模型地址 Endpoint URL",()=>ModelTarget(url)),
            new(1,"设为默认模型 Set as default model",()=>ModelTarget(useDefault.IsEnabled ? useDefault : name)),
            new(1,"工具调用 Tools",()=>ModelTarget(tools)),
            new(1,"图片输入 视觉 Images Vision",()=>ModelTarget(vision)),
            new(1,"测试连接 获取模型 模型列表 Test connection Fetch models Model list",()=>ModelTarget(test)),
            new(2,"网页搜索 搜索服务 联网搜索 Web search Search provider",()=>searchService),
            new(3,"技能与 MCP 扩展 连接器 SKILL.md Skills and MCP Extensions Connectors",()=>extensions),
            new(4,"设备互联 Beta 启用设备连接 设备同步 多机 远控 Devices Device Link Sync Remote",()=>SettingsTarget(devices,"device")),
            new(4,"本机角色 跨网 中继 主备中心 中心 执行任务 转发密文 Roles Relay Directories Primary Backup Network",()=>SettingsTarget(devices,"roles")),
            new(4,"配对新设备 已配对设备 Pair new device Pairing",()=>SettingsTarget(devices,"pair")),
            new(5,"数据与存储 应用数据 会话与设置 任务与撤销记录 创意 设备与扩展 空间 Data and storage App data Chats and settings Tasks Undo history Creative Devices and extensions Disk",()=>heading),
            new(5,"查看已归档 归档 View archive Archived",()=>SettingsTarget(storage,"archive"),()=>!TemporaryChatActive),
            new(5,"显示位置 Show folder",()=>SettingsTarget(storage,"reveal"),OperatingSystem.IsWindows)
        ], ShowPage, Dropdown, marker, out navigate, out var refreshSearch));
        list.PropertyChanged += (_,e) => { if (e.Property == IsVisibleProperty) refreshSearch(); };
        startup.PropertyChanged += (_,e) => { if (e.Property == IsEnabledProperty) refreshSearch(); };
        Grid.SetRowSpan(side, 2);
        Place(layout, pageScroll, 1);
        void Invalid(int page, TextBox field, string message)
        {
            ShowPage(page);
            info.Text = message;
            Dispatcher.UIThread.Post(() => { field.Focus(); field.BringIntoView(); }, DispatcherPriority.Loaded);
        }
        test = ButtonOf(T("测试连接", "Test connection"), Probe);
        test.Background = GroupColor;
        AutomationProperties.SetAutomationId(test, "settings.probe");
        preset.SelectionChanged += (_, _) =>
        {
            if (binding || preset.SelectedIndex < 0) return;
            if (preset.SelectedIndex > 0)
            {
                var item = catalog[preset.SelectedIndex - 1];
                binding = true;
                protocol.SelectedIndex = item.Api;
                url.Text = item.Address;
                binding = false;
            }
            RefreshSource(match: false);
        };
        options.SelectionChanged += (_, _) =>
        {
            int index = options.SelectedIndex;
            if (index < 0 || index >= offered.Length) return;
            model.Text = offered[index];
            options.SelectedIndex = -1;
        };
        url.PropertyChanged += (_, e) =>
        {
            if (e.Property != TextBox.TextProperty) return;
            // Typed credentials belong only to the address where they were entered.
            if (!string.IsNullOrEmpty(key.Text))
            {
                key.Text = "";
                info.Text = T("地址已改变，请重新输入密钥。", "Endpoint changed. Re-enter the key.");
            }
            if (!binding) RefreshSource(match: true);
        };
        protocol.SelectionChanged += (_, _) => { if (!binding) RefreshSource(match: true); };
        key.PropertyChanged += (_, e) =>
        {
            if (!binding && e.Property == TextBox.TextProperty) RefreshSource(match: false);
        };
        model.PropertyChanged += (_, e) =>
        {
            if (!binding && e.Property == TextBox.TextProperty) ResetCheck();
        };
        clear.IsCheckedChanged += (_, _) =>
        {
            key.IsEnabled = clear.IsChecked != true;
            if (!key.IsEnabled) key.Text = "";
            if (!binding) RefreshSource(match: false);
        };
        remove = ButtonOf(T("移除模型", "Remove model"), async () =>
        {
            if (existing is not { } original) return;
            ResetCheck();
            var message = T($"移除「{original.Name}」及其密钥？", $"Remove “{original.Name}” and its key?");
            if (original.Id == prefs.Selected && prefs.Models.FirstOrDefault(x => x.Id != original.Id) is { } fallback)
                message += T($" 默认模型将改为「{fallback.Name}」。", $" The default will change to “{fallback.Name}”.");
            if (await ConfirmIn(w, message) && w.IsVisible && existing == original && Commit(original, null, false))
                ShowModels(T("已移除模型。", "Model removed."));
        });
        modelActions.Children.Add(test);
        modelActions.Children.Add(remove);
        cancel = Do(T("取消", "Cancel"), () => ShowModels());
        save = Do(T("保存", "Save"), () =>
        {
            if (DoneWithModels()) { w.Close(); return; }
            if (currentPage == 1 && editor.IsVisible)
            {
                try
                {
                    var item = ReadModel(out var change);
                    if (item != null && Commit(existing, item, useDefault.IsChecked == true, change))
                        ShowModels(T("模型已保存。", "Model saved."));
                }
                catch { info.Text = T("无法读取模型配置，请重试。", "Could not read the profile. Try again."); }
                return;
            }
            var config = prefs.Extensions;
            var searchUrl = searchService.Text?.Trim() ?? "";
            if (config != extensions.Text)
            {
                try
                {
                    var json = JsonNode.Parse(extensions.Text ?? "")!.AsObject();
                    if (json["skills"] is not JsonArray || json["mcp"] is not JsonArray) throw new InvalidDataException();
                    ValidateConfig(json);
                    config = json.ToJsonString();
                }
                catch { Invalid(3, extensions, T("请检查技能路径和 MCP 服务配置。", "Check skill paths and MCP settings.")); return; }
            }
            if (searchUrl != prefs.SearchEndpoint && searchUrl.Length > 0)
            {
                try { if (Endpoint(searchUrl).Scheme != Uri.UriSchemeHttps) throw new InvalidDataException(); }
                catch { Invalid(2, searchService, T("请输入有效的 HTTPS 搜索地址。", "Enter a valid HTTPS search URL.")); return; }
            }
            if (editor.IsVisible && Edited())
            {
                try
                {
                    if (ReadModel(out _) != null)
                        Invalid(1, name, T("请核对模型改动，再点保存。", "Review your model changes, then save."));
                }
                catch { Invalid(1, key, T("请检查密钥设置。", "Check the key settings.")); }
                return;
            }
            try
            {
                var previousMode = prefs.DefaultMode;
                var change = new GeneralChange(
                    defaultMode.SelectedIndex switch { 1 => "plan", 2 => "chat", _ => "agent" },
                    automatic.IsChecked == true, duringRun.SelectedIndex == 0, tray.IsChecked == true,
                    notify.IsChecked == true, language.SelectedIndex == 0,
                    theme.SelectedIndex switch { 1 => "Light", 2 => "Dark", _ => "System" }, searchUrl, config, holiday.IsChecked == true,themes.Choice.Key,themes.Ambient);
                change.Commit(prefs, themes.Save, startup.IsEnabled ? loginEntry : null, original, startup.IsChecked == true);
                if (mode == previousMode && selected == null && !TemporaryChatActive && !DraftUnavailable &&
                    string.IsNullOrEmpty(input.Text) && attachments.Count == 0)
                    mode = prefs.DefaultMode;
                refreshLayout = true;
                w.Close();
            }
            catch (LoginChanged)
            {
                startup.IsEnabled = false;
                loginWarning.IsVisible = true;
                loginWarning.Text = info.Text = T("登录启动项已变更，请重新打开设置核对。", "Reopen settings to check the sign-in entry.");
            }
            catch { info.Text = T("设置未保存，请检查系统权限和可用空间。", "Settings not saved. Check permissions and free space."); }
        }, true);
        Place(footer, Row(cancel, save), 1);
        w.KeyDown += (_, args) =>
        {
            if (args.Key != Key.Escape || args.Handled || Dropdown() ||
                args.Source is TextBox field && TextFlowView.Composing(field)) return;
            args.Handled = true;
            if (editor.IsVisible && currentPage == 1) ShowModels();
            else w.Close();
        };
        w.Closed += (_, _) =>
        {
            ResetCheck();
            key.Text = "";
            holidayPreview = null;
            dailyPreview = null;
            ambientPreview = null;
            Dispatcher.UIThread.Post(()=>welcomeMark?.RefreshDay(),DispatcherPriority.Loaded);
        };
        w.Content = layout;
        ShowModels();
        if (!openModels) ShowPage(0);
        else if (prefs.Models.Count == 0) Edit(null);
        var officeEditor = pendingOfficeEditor?.Invoke();
        await w.ShowDialog(this);
        if (devices.Child != null) RefreshDevicesInHistory();
        if (refreshLayout) { Program.ApplyTheme(prefs); LayoutApp(); }
        if (openArchive && !TemporaryChatActive && !closing && !Exiting)
        {
            if (blockDocumentExit?.Invoke() == true) return;
            BeginPage();
            ResetHistory();
            centerQuery.Text = "";
            centerPage = CenterPage.Archived;
            LoadThreads();
            return;
        }
        if (officeEditor != null)
        {
            if (!refreshLayout) RefocusDocument(officeEditor);
            return;
        }
        Dispatcher.UIThread.Post(() =>
        {
            if (!IsVisible || OwnedWindows.Any() || DraftKey != draftKey) return;
            FocusComposer();
            if (input.Text != draftText || displayed != null) return;
            input.CaretIndex = caret;
            input.SelectionStart = start;
            input.SelectionEnd = end;
        }, DispatcherPriority.Loaded);
    }
    static void ValidateConfig(JsonObject obj)
    {
        if (obj.Count != 2) throw new InvalidDataException("Only skills and mcp are supported.");
        foreach (var path in obj["skills"]!.AsArray()) if (!Path.IsPathFullyQualified((string)path!) ||
            !string.Equals(Path.GetFileName((string)path!), "SKILL.md", StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("Expected path to SKILL.md");
        foreach (var node in obj["mcp"]!.AsArray())
        {
            var item = node!.AsObject();
            if (item.Count != 2 || string.IsNullOrWhiteSpace((string?)item["name"]) || Endpoint((string)item["url"]!).Scheme != "https")
                throw new InvalidDataException("Expected MCP name and HTTPS URL.");
        }
    }
    Task<bool> ConfirmIn(Window owner, string message)
    {
        var form = new StackPanel { Spacing = 18, Children = { Text(message, 16, true) } };
        var w = Dialog("Floe Agent", form);
        form.Children.Add(Row(Do(T("取消", "Cancel"), () => w.Close(false)), Do(T("确认", "Confirm"), () => w.Close(true), true)));
        return w.ShowDialog<bool>(owner);
    }
    private bool checking;
    async Task CheckUpdates(bool manual)
    {
        if (checking || updating || closing || !OperatingSystem.IsWindows() || Program.Smoke) return;
        if (!GeneralChange.ShouldCheck(prefs, manual, Store.Now, app.Active != null, IsVisible)) return;
        checking = true;
        try
        {
            using var limit = new CancellationTokenSource(TimeSpan.FromMinutes(12));
            var offer = await app.Updates.CheckReleaseAsync(limit.Token);
            if (Exiting) return;
            if (!manual && !prefs.AutoCheckUpdates) return;
            prefs.LastCheck = Store.Now; db.Save(prefs);
            if (offer == null) { if (manual) Notice(T("已是最新版本。", "Up to date.")); return; }
            if (app.Active != null) { Notice(T("任务结束后可以更新。", "Update after the current task finishes.")); return; }
            if (!await ConfirmUpdate(app.Updates, offer, limit.Token, () => app.Active != null)) return;
            app.Installing = updating = true; Refresh(); Notice(T("正在下载更新…", "Downloading update…"));
            await app.Updates.InstallAsync(limit.Token);
            Exit();
        }
        catch (Exception e) { if (manual || updating) Notice(e.Message, true); }
        finally { checking = false; app.Installing = updating = false; if (!Exiting) Refresh(); }
    }
}
