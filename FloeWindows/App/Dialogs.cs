// SPDX-License-Identifier: MPL-2.0
using Avalonia.Input;
using Avalonia.VisualTree;
using Avalonia.Automation;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    Window Dialog(string caption, Control child, int width = 485, int height = 290)
    {
        var dialog = new Window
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
        FitToScreen(dialog);
        return dialog;
    }
    Task<bool> Confirm(string caption, string description) =>
        ConfirmationWindow(caption, description, cancelFirst: true).ShowDialog<bool>(this);

    Window ConfirmationWindow(string caption, string description, bool cancelFirst = false)
    {
        var panel = new StackPanel { Spacing = 18, Children = { Text(caption, 18, true), Plain(description) } };
        var w = Dialog(caption, panel);
        var cancel = Do(T("取消", "Cancel"), () => w.Close(false));
        // Creative and update prompts already handle Escape in their own windows.
        if (cancelFirst) BindConfirmationCancel(w, cancel, focusCancel: true);
        panel.Children.Add(Row(cancel, Do(T("确认", "Confirm"), () => w.Close(true), true)));
        return w;
    }
    Task<string?> RenameDialog(string caption, string initial, int limit, Func<string, bool> tryRename)
    {
        var edit = new TextBox { Text = initial, ClearSelectionOnLostFocus = false };
        var hint = Text("", 13);
        void Hint(string? message)
        {
            hint.Text = message;
            hint.IsVisible = message != null;
        }
        var panel = new StackPanel { Spacing = 16, Children = { Text(caption, 18, true), edit, hint } };
        var w = Dialog(caption, panel);
        if (Program.Smoke && !ShowActivated) w.ShowActivated = false;
        string Name() => edit.Text?.Trim() ?? "";
        string? Problem(string name)
        {
            if (name.Length == 0) return T("请输入名称。", "Enter a name.");
            if (name.Length > limit)
                return T($"名称最多 {limit} 位，部分符号占两位。", $"Use up to {limit} characters. Some symbols count as two.");
            if (name.Any(char.IsControl) || name.Contains('\u2028') || name.Contains('\u2029'))
                return T("请输入单行名称。", "Use a single line for the name.");
            try { _ = Floe.Windows.Host.Utf8Text.Encode(name); }
            catch (System.Text.EncoderFallbackException)
            { return T("名称含有不完整的字符。", "The name contains an incomplete character."); }
            return null;
        }
        void Save()
        {
            if (!w.IsVisible || TextFlowView.Composing(edit)) return;
            var name = Name();
            if (Problem(name) is { } problem) { Hint(problem); return; }
            if (name == initial) { w.Close(null); return; }
            try
            {
                if (!tryRename(name))
                {
                    Hint(T("原名称或状态已更改。请复制新名称，关闭后重新打开。",
                        "The name or item changed. Copy your new name, then close and reopen."));
                    return;
                }
            }
            catch (Microsoft.Data.Sqlite.SqliteException)
            {
                Hint(T("未能保存名称，请重试。", "Could not save the name. Try again."));
                return;
            }
            w.Close(name);
        }
        panel.Children.Add(Row(Do(T("取消", "Cancel"), () => w.Close(null)), Do(T("保存", "Save"), Save, true)));
        edit.PropertyChanged += (_, e) =>
        {
            if (e.Property == TextBox.TextProperty) Hint(Problem(Name()));
        };
        Hint(Problem(Name()));
        w.Opened += (_, _) => { edit.Focus(); edit.SelectAll(); };
        w.KeyDown += (_, e) =>
        {
            if (e.Handled || TextFlowView.Composing(edit)) return;
            if (e.Key == Key.Escape) { e.Handled = true; w.Close(null); }
            else if (e.Key == Key.Enter) { e.Handled = true; Save(); }
        };
        return w.ShowDialog<string?>(this);
    }
    private sealed record ReviewerChoice(ModelProfile? Profile,string Label)
    {
        public override string ToString() => Label;
    }
    static Uri Endpoint(string raw) => ProviderRequests.Endpoint(raw);
    private readonly ILoginEntry? loginEntry =
        OperatingSystem.IsWindows() && !Program.Smoke ? new WindowsLoginEntry() : null;
    Task ModelSettings() => SettingsPage(true);
    Task SettingsDialog() => SettingsPage(false);
    async Task SettingsPage(bool openModels)
    {
        if (settingsOpen || closing || Exiting) return;
        settingsOpen = true;
        try { await PresentSettings(openModels); }
        finally { settingsOpen = false; }
    }
    async Task PresentSettings(bool openModels)
    {
        atmosphere.Pause();
        var form = new StackPanel { Spacing = 10 };
        var w = Dialog(T("Floe Agent 设置", "Floe Agent Settings"), new Border(), 850, 610);
        if (Program.Smoke && !ShowActivated) w.ShowActivated=false;
        string draftKey = DraftKey;
        var draftText = input.Text;
        var focusedQuery = inCenter && centerQuery.IsFocused ? CurrentScope : null;
        var folderQuery = findInFolder?.Field.IsFocused == true ? findInFolder : null;
        var folderText = folderQuery?.Field.Text;
        int start = input.SelectionStart, end = input.SelectionEnd, caret = input.CaretIndex;
        bool refreshLayout = false;
        int currentPage = 0;
        w.MinWidth = 570;
        w.MinHeight = 430;
        if (ClientSize.Width > 0) w.Width = Math.Clamp(ClientSize.Width - 48, w.MinWidth, w.Width);
        if (ClientSize.Height > 0) w.Height = Math.Clamp(ClientSize.Height - 48, w.MinHeight, w.Height);
        w.Background = Dark ? Surface : Brush.Parse("#F2F2F6");
        var name = new TextBox { Watermark = T("名称", "Name") };
        const string initialUrl = "https://api.openai.com/v1";
        var url = new TextBox { Watermark = initialUrl };
        var model = new TextBox { Watermark = T("模型 ID", "Model ID") };
        var protocol = new ComboBox { ItemsSource = new[] { "OpenAI Chat Completions", "OpenAI Responses", "Anthropic Messages" } };
        var catalog = ProviderChoices.Value;
        var preset = new ComboBox { ItemsSource = new[] { T("自定义", "Custom") }.Concat(catalog.Select(x => x.Name)).ToArray(),
            MaxDropDownHeight = 270 };
        var options = new ModelSelection(this,model);
        var parameters = new ModelParameters(this);
        void DefaultWindow() => parameters.Context.Watermark =
            ModelParameters.DefaultContext(url.Text?.Trim().TrimEnd('/') ?? "",model.Text?.Trim() ?? "").ToString();
        model.TextChanged += (_,_) => DefaultWindow();
        url.TextChanged += (_,_) => DefaultWindow();
        var providerPicker = ProviderPicker(preset,catalog);
        string[] discovered = [];
        HashSet<string> nonChat = [];
        Control optionRow = null!;
        bool binding = false;
        var key = new TextBox { PasswordChar = '●', IsUndoEnabled = false };
        var clear = Switch(false);
        var tools = Switch(true);
        var vision = Switch(false);
        var useDefault = Switch(false);
        var enabled = Switch(true);
        var hidden = Switch(false);
        AutomationProperties.SetAutomationId(enabled,"settings.modelEnabled");
        AutomationProperties.SetAutomationId(hidden,"settings.hideModel");
        var info = Text("", 13);
        var statusLine = Text("", 13);
        AutomationProperties.SetAutomationId(statusLine,"settings.providerStatus");
        var list = new StackPanel { Spacing = 6 };
        ModelProfile? existing = null;
        CancellationTokenSource? checkingModel = null;
        Button test = null!, callModel = null!, remove = null!, cancel = null!, save = null!;
        void ProbeButtons(Button? running = null)
        {
            test.Content = running == test ? T("取消测试", "Cancel test") : T("获取模型", "Fetch models");
            callModel.Content = running == callModel ? T("取消测试", "Cancel test") : T("测试模型调用", "Test model call");
            test.IsEnabled = running != callModel;
            callModel.IsEnabled = running != test;
        }
        void ResetCheck()
        {
            var old = checkingModel;
            checkingModel = null;
            old?.Cancel();
            statusLine.Text = "";
            statusLine.IsVisible = false;
            ProbeButtons();
        }
        static int ApiIndex(ModelProfile? m) => m?.Provider switch { "responses" => 1, "anthropic" => 2, _ => 0 };
        void RefreshOptions(bool reset = false)
        {
            var suggestions = preset.SelectedIndex > 0 ? catalog[preset.SelectedIndex - 1].Models : [];
            options.Update(discovered, suggestions.Where(id => !nonChat.Contains(id)).ToArray(), reset);
            optionRow.IsVisible = options.Body.IsVisible;
        }
        void RefreshSource(bool match)
        {
            ResetCheck();
            nonChat = [];
            discovered = [];
            if (match)
            {
                binding = true;
                preset.SelectedIndex = 1 + Array.FindIndex(catalog, x =>
                    x.Api == protocol.SelectedIndex && x.Address == url.Text?.Trim().TrimEnd('/'));
                binding = false;
            }
            RefreshOptions(true);
        }
        bool DefaultFor(ModelProfile? m) => m is not { Primary:false } && (prefs.Current() == null || m?.Id == prefs.Selected);
        void UpdateDefaultChoice()
        {
            bool available = enabled.IsChecked == true && hidden.IsChecked != true;
            useDefault.IsEnabled = available && !DefaultFor(existing);
            useDefault.IsChecked = available && DefaultFor(existing);
        }
        enabled.IsCheckedChanged += (_,_) => UpdateDefaultChoice();
        hidden.IsCheckedChanged += (_,_) => UpdateDefaultChoice();
        bool Edited() => enabled.IsChecked != (existing?.Enabled ?? true) ||
            hidden.IsChecked != (existing?.HiddenFromPicker ?? false) || parameters.Edited || options.Additional.Length > 0 || name.Text != (existing?.Name ?? "") || url.Text != (existing?.BaseUrl ?? initialUrl) ||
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
                Invalid(1, url, T("请使用 HTTPS，地址中不要包含密钥或查询参数。仅本机回环地址可用 HTTP。",
                    "Use HTTPS without credentials or a query. HTTP is limited to loopback addresses."));
                return null;
            }
            var entered = key.Text?.Trim() ?? "";
            if (!string.IsNullOrEmpty(key.Text) && (entered.Length == 0 || entered.Any(char.IsControl) || clear.IsChecked == true))
            { Invalid(1, key, T("请检查密钥或选择清除。", "Check the key or choose to remove it.")); return null; }
            keyChange = clear.IsChecked == true ? "" : entered.Length == 0 ? null : entered;
            if (existing != null && keyChange == null &&
                (existing.BaseUrl.TrimEnd('/') != endpoint || (existing.Provider == "anthropic") != (protocol.SelectedIndex == 2)) &&
                db.HasKey(existing.Id))
            {
                Invalid(1, key, T("地址或认证方式已改变，请重新输入或清除密钥。",
                    "The endpoint or authentication changed. Re-enter or remove the saved key."));
                return null;
            }
            int context = 128000, output = 0;
            if (!discovery && !parameters.TryRead(endpoint,id,out context,out output,out var invalid))
            {
                Invalid(1,invalid!,invalid == parameters.Context ?
                    T("上下文大小应为正整数。","Enter a positive whole number for the context window.") :
                    T("最大输出应为不超过上下文大小的整数，或留空。","Enter a whole number within the context window or leave output blank."));
                return null;
            }
            return new(existing?.Id ?? Guid.NewGuid().ToString(), string.IsNullOrWhiteSpace(name.Text) ? id : name.Text.Trim(),
                endpoint, id, protocol.SelectedIndex switch { 1 => "responses", 2 => "anthropic", _ => "chat" },
                tools.IsChecked == true, vision.IsChecked == true, context, output, parameters.Omit.IsChecked == true,
                enabled.IsChecked == true, hidden.IsChecked == true);
        }
        async Task Probe(bool invoke)
        {
            if (checkingModel != null) { ResetCheck(); return; }
            if (!w.IsVisible || currentPage != 1 || !(invoke ? callModel : test).IsEffectivelyVisible) return;
            ModelProfile? next;
            string? change;
            try { next = ReadModel(out change, discovery: !invoke); }
            catch { Invalid(1, key, T("无法读取密钥设置。", "Could not read the key settings.")); return; }
            if (next == null) return;
            using var source = new CancellationTokenSource(TimeSpan.FromSeconds(25));
            string result;
            string[]? received = null;
            HashSet<string> excluded = [];
            bool requestStarted = false;
            try
            {
                checkingModel = source;
                info.Text = "";
                ProbeButtons(invoke ? callModel : test);
                statusLine.Text = invoke ? T("正在测试模型调用…", "Testing the model…") : T("正在获取模型列表…", "Checking the model list…");
                statusLine.IsVisible = true;
                using var client = DiscoveryClient();
                string credential = change ?? "";
                if (change == null && existing != null)
                {
                    if (db.Load().Models.SingleOrDefault(m => m.Id == next.Id) != existing)
                        throw new InvalidOperationException();
                    credential = db.Key(next.Id);
                }
                requestStarted = true;
                if (invoke)
                {
                    await TemporaryChatProvider.TestModel(client, next, credential, source.Token);
                    result = T("模型已返回文字。", "The model returned text.");
                }
                else result = await CheckModel(client, next, credential, source.Token, (ids,hidden) => (received,excluded) = (ids,hidden));
                source.Token.ThrowIfCancellationRequested();
            }
            catch (Exception) when (!requestStarted) { result = T("无法读取密钥设置。", "Could not read the key settings."); }
            catch (OperationCanceledException) { result = invoke ? T("模型调用超时。", "Model call timed out.") : T("获取模型列表超时。", "Model list request timed out."); }
            catch (HttpRequestException e) when (invoke && e.StatusCode is { } code)
            {
                result = T($"模型调用返回 HTTP {(int)code}。请核对地址、接口类型、模型 ID 和权限。",
                    $"Model call returned HTTP {(int)code}. Check the endpoint, API type, model ID and access.");
            }
            catch (HttpRequestException) when (invoke) { result = T("模型调用失败，请检查网络和地址。", "Model call failed. Check the connection and endpoint."); }
            catch (Exception) when (invoke) { result = T("未取得完整的流式文字回复，请核对接口类型和模型 ID。",
                "No complete streamed text reply. Check the API type and model ID."); }
            catch (System.Text.Json.JsonException) { result = T("列表格式不符，请检查地址和接口类型。", "Unexpected model list. Check the endpoint and API type."); }
            catch (HttpRequestException) { result = T("获取模型列表失败，请检查网络和地址。", "Could not fetch models. Check the connection and endpoint."); }
            catch { result = T("无法获取模型列表，请核对地址和密钥。", "Could not fetch models. Check the endpoint and key."); }
            if (checkingModel != source) return;
            checkingModel = null;
            ProbeButtons();
            if (received != null)
            {
                nonChat = excluded;
                discovered = received;
                RefreshOptions();
            }
            if (!invoke && received == null && discovered.Length > 0)
                result += T(" 仍显示上次获取的列表。"," Showing the previous results.");
            statusLine.Text = result;
            statusLine.IsVisible = true;
            Dispatcher.UIThread.Post(() =>
            {
                if (statusLine.Text == result && statusLine.IsEffectivelyVisible)
                    (received is { Length: > 0 } ? optionRow : (Control)statusLine).BringIntoView();
            }, DispatcherPriority.Loaded);
        }
        var permissions = ApprovalPreferences(w,out var reloadReviewers);
        bool Commit(ModelProfile? before, ModelProfile? after, bool select, string? change = null, string[]? additional = null)
        {
            ResetCheck();
            try
            {
                db.CommitModel(prefs, before, after, select, change, additional,
                    saveEffort: additional != null, effort: parameters.Choice,
                    contextFor: additional != null && after != null && string.IsNullOrEmpty(parameters.Context.Text)
                        ? remote => ModelParameters.DefaultContext(after.BaseUrl,remote) : null);
                reloadReviewers();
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
        var navigation = new SettingsNavigation(this,w);
        var themes = new ThemeEdit(this,w,navigation);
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
        var pluginEditor = new ExtensionEditor(this, w, navigation);
        var extensions = pluginEditor.Name;
        var checkUpdate = ButtonOf(T("检查更新", "Check for updates"),
            async () => { w.Close(); await CheckUpdates(true); });
        var general = new StackPanel { Spacing = 13, Children = {
            Caption(T("托盘、任务通知和自动检查更新立即生效。其他修改返回后保留，点保存生效。","Tray, task notifications and update checks apply immediately. Back keeps other edits open until you save.")),
            Group(Field(T("外观", "Appearance"), theme),
                Field(T("主题", "Theme"),themes.Entry),
                Field(T("节日自动切换", "Automatic holiday themes"), holiday),
                Field(T("语言", "Language"), language),
                Field(T("新会话默认模式", "New chat mode"), defaultMode),
                Field(T("运行中发送", "During a task"), duringRun),
                Field(T("关闭窗口时保留托盘", "Close to tray"), tray),
                Field(T("任务通知", "Task notifications"), notify),
                Field(T("登录时启动", "Start at sign-in"), startup)),
            Text(T("打开 Floe 时会申请管理员权限，包括登录自启。取消系统提示后以普通权限运行。",
                "Floe requests administrator access at launch, including sign-in. Cancel the Windows prompt to run with standard permissions."),13),
            loginWarning, WebSettings(),
            Caption(T("更新", "Updates")),
            Group(Field(T("自动检查更新", "Automatically check for updates"), automatic),
                Field("Floe Agent   1.0.8 (Build 17)", checkUpdate))
        }};
        var web = SearchConfiguration(w,searchService);
        var skills = pluginEditor.Skills;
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
        optionRow = InputRow(T("可选模型", "Models"), options.Body);
        var editor = new StackPanel { Spacing = 10, IsVisible = false, Children = {
            Group(InputRow(T("名称", "Name"), name), InputRow(T("供应商", "Provider"), providerPicker.Body),
                InputRow(T("接口类型", "API type"), protocol), InputRow(T("服务地址", "Endpoint"), url),
                InputRow(T("API 密钥", "API key"), key)),
            removeKey, modelActions,
            Text(T("测试模型调用只发送一条简短消息，可能产生费用。不会发送聊天记录或调用工具。",
                "Testing sends one short message and may incur a charge. No chat history or tools are used."), 12),
            statusLine,
            Group(optionRow, InputRow(T("模型 ID", "Model ID"), model)),
            Group(Field(T("启用模型", "Enable model"), enabled),
                Field(T("从主模型列表隐藏", "Hide from main picker"), hidden),
                Field(T("设为默认模型", "Set as default"), useDefault),
                Field(T("工具调用", "Tools"), tools), Field(T("图片输入", "Images"), vision)),
            Text(T("隐藏的模型仍可用于审批。停用或隐藏默认模型后，需重新选择对话模型。",
                "Hidden models can still review actions. Choose a new chat model if you hide or disable the default."),12),
            parameters.Body
        }};
        var modelsPage = new StackPanel { Spacing = 10, Children = { list, editor }};
        var pageScroll = new ScrollViewer();
        double? modelRowTop = null;
        bool CurrentModelRow(Control row) => w.IsVisible && w.OwnedWindows.Count == 0 && currentPage == 1 &&
            row.IsEffectivelyVisible && list.IsVisualAncestorOf(row);
        void Edit(ModelProfile? item, Button? source = null)
        {
            modelRowTop = source?.TranslatePoint(default, pageScroll)?.Y;
            providerPicker.Close();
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
            parameters.Load(item,item == null ? null : db.EffortLevel(null,"agent",EffortBinding.ModelKey(item)));
            DefaultWindow();
            enabled.IsChecked = item?.Enabled ?? true;
            hidden.IsChecked = item?.HiddenFromPicker ?? false;
            UpdateDefaultChoice();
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
        void CancelModelEdit()
        {
            if (currentPage == 1 && editor.IsEffectivelyVisible && w.IsVisible && w.OwnedWindows.Count == 0)
                ShowModels(restore: true);
        }
        void ShowModels(string message = "", bool restore = false)
        {
            var previous = existing?.Id;
            var top = modelRowTop;
            Button? target = null;
            Button ModelButton(string icon, string label, ModelProfile? item)
            {
                Button button = null!;
                button = Nav(icon, label, () =>
                {
                    if (CurrentModelRow(button)) Edit(item, button);
                    return Task.CompletedTask;
                });
                if (restore && item?.Id == previous) target = button;
                return button;
            }
            providerPicker.Close();
            ResetCheck();
            existing = null;
            key.Text = "";
            editor.IsVisible = false;
            list.IsVisible = true;
            list.Children.Clear();
            foreach (var item in prefs.Models)
            {
                var row = GridOf("*,Auto");
                Place(row, ModelButton("model", item.Name + "  ·  " + item.Model, item));
                if (!item.Primary)
                    Place(row, Text(item.Enabled ? T("已隐藏","Hidden") : T("已停用","Disabled"),13),1).Foreground = Muted;
                else if (item.Id == prefs.Selected)
                    Place(row, Text(T("默认", "Default"), 13, true), 1).Foreground = Blue;
                else
                {
                    var select = Do(T("设为默认", "Set default"), () =>
                    {
                        if (CurrentModelRow(row) && Commit(item, item, true)) ShowModels(T("已切换默认模型。", "Default model changed."));
                    });
                    AutomationProperties.SetName(select, T($"将 {item.Name} 设为默认", $"Set {item.Name} as default"));
                    Place(row, select, 1);
                }
                list.Children.Add(row);
            }
            addModel = ModelButton("plus", T("添加模型", "Add model"), null);
            AutomationProperties.SetAutomationId(addModel,"settings.addModel");
            list.Children.Add(addModel);
            ShowPage(1);
            info.Text = message;
            if (target is not { } origin) return;
            // The editor and list share one viewport. Restore only after the new rows have layout.
            var focused = w.FocusManager?.GetFocusedElement();
            Dispatcher.UIThread.Post(() =>
            {
                if (!CurrentModelRow(origin) || pageScroll.Offset.Y != 0 ||
                    w.FocusManager?.GetFocusedElement() is { } now && now != focused) return;
                if (top is double saved && origin.TranslatePoint(default, pageScroll) is { } point)
                {
                    var y = Math.Clamp(saved, 0, Math.Max(0, pageScroll.Viewport.Height - origin.Bounds.Height));
                    pageScroll.Offset = new(0, Math.Clamp(point.Y - y, 0, pageScroll.ScrollBarMaximum.Y));
                }
                origin.Focus();
            }, DispatcherPriority.Loaded);
        }
        bool openArchive = false;
        var storage = new Border();
        var devices = new Border();
        var pages = new (string Icon, string Name, Control Body)[] {
            ("settings", T("通用", "General"), general), ("model", T("模型供应商", "Model providers"), modelsPage),
            ("search", T("网页搜索", "Web search"), web), ("list", T("技能", "Skills"), skills),
            ("link", T("连接器", "Connectors"), pluginEditor.Connectors),
            ("devices", T("设备", "Devices"), devices),
            ("folder", T("数据与存储", "Data and storage"), storage),
            ("review", T("审批与权限","Approvals"),permissions)
        };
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
        pageScroll.Content = detail;
        var footer = GridOf("*,Auto");
        footer.Margin = new(22, 10, 22, 18);
        Place(footer, info);
        // Model edits commit separately. Do not require a second save to leave the list.
        var initialSettings = OtherSettings();
        bool restoringSwitch=false;
        void ApplySwitches()
        {
            if (restoringSwitch || !w.IsVisible || currentPage!=0) return;
            var candidate=prefs.CopyForSettings();
            candidate.AutoCheckUpdates=automatic.IsChecked==true;
            candidate.Tray=tray.IsChecked==true;
            candidate.Notifications=notify.IsChecked==true;
            try
            {
                db.Save(candidate);
                prefs.AutoCheckUpdates=candidate.AutoCheckUpdates;
                prefs.Tray=candidate.Tray;
                prefs.Notifications=candidate.Notifications;
                info.Text="";
            }
            catch
            {
                restoringSwitch=true;
                automatic.IsChecked=prefs.AutoCheckUpdates;
                tray.IsChecked=prefs.Tray;
                notify.IsChecked=prefs.Notifications;
                restoringSwitch=false;
                info.Text=T("未能保存，请重试。","Could not save. Try again.");
            }
        }
        foreach (var control in new[] { automatic, tray, notify })
            control.IsCheckedChanged+=(_,_)=>ApplySwitches();
        (int, int, int, bool?, string?, (int, string?, string?, string?), int, bool?, string, int) OtherSettings() =>
            (theme.SelectedIndex, language.SelectedIndex, duringRun.SelectedIndex, startup.IsChecked,
                searchService.Text, pluginEditor.State, defaultMode.SelectedIndex, holiday.IsChecked,themes.Choice.Key,themes.Revision);
        bool DoneWithModels() => currentPage == 1 && !editor.IsVisible && OtherSettings() == initialSettings;
        void ShowPage(int index)
        {
            navigation.Dismiss();
            if (currentPage != index) { ResetCheck(); info.Text = ""; }
            bool changed = form.Children.Count == 0 || form.Children[0] != pages[index].Body ||
                cancel.IsVisible != (index == 1 && editor.IsVisible);
            currentPage = index;
            cancel.IsVisible = index == 1 && editor.IsVisible;
            save.Content = DoneWithModels() ? T("完成", "Done") : T("保存", "Save");
            footer.IsVisible = pages[index].Body != devices && pages[index].Body != permissions;
            if (pages[index].Body == devices) devices.Child ??= DevicesPage(w);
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
            if (changed)
            {
                form.Children.Clear();
                form.Children.Add(pages[index].Body);
                pageScroll.ScrollToHome();
            }
            navigation.Show(buttons[index],cancel.IsVisible);
            heading.Text = cancel.IsVisible ? (existing == null ? T("添加模型", "Add model") : T("编辑模型", "Edit model")) : pages[index].Name;
            for (int i = 0; i < buttons.Count; i++)
                buttons[i].Background = i == index ? navSelected : Brushes.Transparent;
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
        // Keep the first seven destinations in place at minimum height.
        void FitCategories(double height)
        {
            foreach (var button in buttons) button.MinHeight = height < 460 ? 40 : 44;
        }
        FitCategories(w.Height);
        w.SizeChanged += (_, e) => FitCategories(e.NewSize.Height);
        AutomationProperties.SetAutomationId(heading,"settings.title");
        AutomationProperties.SetAutomationId(preset,"settings.preset");
        AutomationProperties.SetAutomationId(protocol,"settings.protocol");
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
        Control? ModelTarget(Control field) => editor.IsVisible ? field :
            prefs.Models.Count==0 ? addModel : heading;
        var side = SettingsSidebar(w, buttons, [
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
            new(1,"启用模型 停用 Enable disable model",()=>ModelTarget(enabled)),
            new(1,"隐藏 主模型列表 Hide main picker",()=>ModelTarget(hidden)),
            new(1,"设为默认模型 Set as default model",()=>ModelTarget(useDefault.IsEnabled ? useDefault : name)),
            new(1,"工具调用 Tools",()=>ModelTarget(tools)),
            new(1,"上下文大小 上下文窗口 Context window tokens",()=>ModelTarget(parameters.Context)),
            new(1,"最大输出 Max output tokens",()=>ModelTarget(parameters.Output)),
            new(1,"思考强度 推理 Reasoning effort",()=>ModelTarget(parameters.Effort)),
            new(1,"省略思考参数 Omit reasoning parameters",()=>ModelTarget(parameters.Omit)),
            new(1,"图片输入 视觉 Images Vision",()=>ModelTarget(vision)),
            new(1,"获取模型 模型列表 Fetch models Model list",()=>ModelTarget(test)),
            new(1,"测试连接 测试模型调用 Test connection Test model call",()=>ModelTarget(callModel)),
            new(2,"网页搜索 搜索服务 联网搜索 Web search Search provider",()=>searchService),
            new(2,"测试搜索 Test search",()=>SettingsTarget(web,"searchTest")),
            new(7,"审批与权限 默认审批 自动审批 更改文件 Approvals Permissions File review",()=>SettingsTarget(permissions,"approvalMode")),
            new(7,"Windows 权限 管理员 提权 UAC Administrator Windows permissions",()=>SettingsTarget(permissions,"windowsAccess")),
            new(7,"审批模型 Approval model",()=>SettingsTarget(permissions,"approvalModel")),
            new(7,"审批思考 模型思考 Thinking reasoning",()=>SettingsTarget(permissions,"approvalThinking")),
            new(6,"本机诊断 数据库检查 可用空间 Local diagnostics Database Free space",()=>SettingsTarget(storage,"diagnose")),
            new(3,"技能 技能库 本地技能 添加技能 Skill Hub Skills Add local skill SKILL.md",()=>SettingsTarget(skills,"addSkill")),
            new(4,"MCP 服务器 扩展 连接器 外部工具 MCP Server Extensions Connectors tools",()=>extensions),
            new(5,"设备互联 Beta 启用设备连接 设备同步 多机 远控 Devices Device Link Sync Remote",()=>SettingsTarget(devices,"device")),
            new(5,"本机角色 跨网 中继 主备中心 中心 执行任务 转发密文 Roles Relay Directories Primary Backup Network",()=>SettingsTarget(devices,"roles")),
            new(5,"配对新设备 已配对设备 Pair new device Pairing",()=>SettingsTarget(devices,"pair")),
            new(6,"数据与存储 工作目录 缓存 依赖 迁移 Work folder cache dependencies 应用数据 会话与设置 任务与撤销记录 创意 设备与扩展 空间 Data and storage App data Chats and settings Tasks Undo history Creative Devices and extensions Disk",()=>heading),
            new(6,"查看已归档 归档 View archive Archived",()=>SettingsTarget(storage,"archive"),()=>!TemporaryChatActive),
            new(6,"显示位置 Show folder",()=>SettingsTarget(storage,"reveal"),OperatingSystem.IsWindows)
        ], ShowPage, navigation, marker, out navigate, out var refreshSearch);
        list.PropertyChanged += (_,e) => { if (e.Property == IsVisibleProperty) refreshSearch(); };
        startup.PropertyChanged += (_,e) => { if (e.Property == IsEnabledProperty) refreshSearch(); };
        string? limitError = null;
        foreach (var box in new[] { parameters.Context, parameters.Output })
            box.PropertyChanged += (_,e) =>
            {
                if (e.Property != TextBox.TextProperty || binding) return;
                if (limitError != null && info.Text == limitError) info.Text = "";
                limitError = null;
                if (checkingModel != null || statusLine.IsVisible) ResetCheck();
            };
        void Invalid(int page, TextBox field, string message)
        {
            limitError = field == parameters.Context || field == parameters.Output ? message : null;
            ShowPage(page);
            info.Text = message;
            Dispatcher.UIThread.Post(() => { field.Focus(); field.BringIntoView(); }, DispatcherPriority.Loaded);
        }
        test = ButtonOf(T("获取模型", "Fetch models"), () => Probe(false));
        callModel = ButtonOf(T("测试模型调用", "Test model call"), () => Probe(true));
        AutomationProperties.SetAutomationId(callModel, "settings.testModel");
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
        protocol.SelectionChanged += (_, e) =>
        {
            if (e.RemovedItems.Count != 0 && !string.IsNullOrEmpty(key.Text) &&
                (Equals(e.RemovedItems[0], "Anthropic Messages") != (protocol.SelectedIndex == 2)))
            {
                key.Text = "";
                info.Text = T("认证方式已改变，请重新输入密钥。", "Authentication changed. Re-enter the key.");
            }
            if (!binding) RefreshSource(match: true);
        };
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
            if (original.Id == prefs.Selected && prefs.Models.FirstOrDefault(x => x.Id != original.Id && x.Primary) is { } fallback)
                message += T($" 默认模型将改为「{fallback.Name}」。", $" The default will change to “{fallback.Name}”.");
            if (await ConfirmIn(w, message) && w.IsVisible && existing == original && Commit(original, null, false))
                ShowModels(T("已移除模型。", "Model removed."));
        });
        modelActions.Children.Add(test);
        modelActions.Children.Add(callModel);
        modelActions.Children.Add(remove);
        cancel = Do(T("取消", "Cancel"), CancelModelEdit);
        save = Do(T("保存", "Save"), () =>
        {
            if (DoneWithModels()) { w.Close(); return; }
            if (currentPage == 1 && editor.IsVisible)
            {
                try
                {
                    var item = ReadModel(out var change);
                    if (item != null && Commit(existing, item, useDefault.IsChecked == true, change, options.Additional))
                        ShowModels(T("模型已保存。", "Model saved."));
                }
                catch { info.Text = T("无法读取模型配置，请重试。", "Could not read the profile. Try again."); }
                return;
            }
            var searchUrl = searchService.Text?.Trim() ?? "";
            if (!pluginEditor.Prepare(out var config, out var paused, out var problem))
            {
                Invalid(4, extensions, problem);
                return;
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
                    theme.SelectedIndex switch { 1 => "Light", 2 => "Dark", _ => "System" }, searchUrl, config, holiday.IsChecked == true,themes.Choice.Key,themes.Ambient, paused);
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
        var discard = Do(T("取消","Cancel"),w.Close);
        AutomationProperties.SetAutomationId(discard,"settings.discard");
        Place(footer, Row(discard, cancel, save), 1);
        cancel.PropertyChanged += (_,e) =>
        {
            if (e.Property==IsVisibleProperty) discard.IsVisible=!cancel.IsVisible;
        };
        discard.IsVisible = !cancel.IsVisible;
        navigation.SectionHidden += ResetCheck;
        navigation.Mount(side, pageScroll, footer, providerPicker.Body, () =>
        {
            if (!providerPicker.Close()) return false;
            if (preset.IsEffectivelyVisible) preset.Focus();
            return true;
        }, CancelModelEdit, openModels);
        w.Closed += (_, _) =>
        {
            ResetCheck();
            key.Text = "";
            holidayPreview = null;
            dailyPreview = null;
            ambientPreview = null;
            Dispatcher.UIThread.Post(()=>welcomeMark?.RefreshDay(),DispatcherPriority.Loaded);
        };
        ShowModels();
        if (!openModels) ShowPage(0);
        else if (prefs.Models.Count == 0) Edit(null);
        var officeEditor = pendingOfficeEditor?.Invoke();
        await w.ShowDialog(this);
        if (devices.Child != null) RefreshDevicesInHistory();
        if (refreshLayout) { Program.ApplyTheme(prefs); LayoutApp(); }
        else if (!TemporaryChatActive && !closing && !Exiting && filePolicy != null) refreshComposerProject?.Invoke();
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
        var searchBox = centerQuery;
        var editorAtReturn = input;
        var selectionAtReturn = (input.CaretIndex, input.SelectionStart, input.SelectionEnd);
        Dispatcher.UIThread.Post(() =>
        {
            if (!IsVisible || OwnedWindows.Any() || DraftKey != draftKey) return;
            if (folderQuery is { } savedFilter && displayed == null)
            {
                // Resume filtering without selecting all or reclaiming a later focus.
                var box = savedFilter.Field;
                if (findInFolder?.Field == box && box.Text == folderText && box.IsEffectivelyVisible &&
                    box.IsEffectivelyEnabled && FocusManager?.GetFocusedElement() == null && savedFilter.Current())
                    box.Focus();
                return;
            }
            if (focusedQuery != null && inCenter && focusedQuery == CurrentScope &&
                searchBox == centerQuery && searchBox.IsEffectivelyVisible && !searchBox.IsFocused)
                searchBox.Focus();
            // A save may rebuild the editor before this post. Respect any later edit or selection.
            if (displayed == null && (input != editorAtReturn || input.Text != draftText ||
                selectionAtReturn != (input.CaretIndex, input.SelectionStart, input.SelectionEnd))) return;
            FocusComposer();
            if (input.Text != draftText || displayed != null) return;
            input.CaretIndex = caret;
            input.SelectionStart = start;
            input.SelectionEnd = end;
        }, DispatcherPriority.Loaded);
    }
    static void BindConfirmationCancel(Window w, Button cancel, bool focusCancel)
    {
        w.KeyDown += (_,e) =>
        {
            if (!e.Handled && e.Key == Key.Escape) { e.Handled=true; w.Close(false); }
        };
        if (focusCancel) w.Opened += (_,_) => cancel.Focus();
    }

    Task<bool> ConfirmIn(Window owner, string message, bool focusCancel = false)
    {
        var form = new StackPanel { Spacing = 18, Children = { Text(message, 16, true) } };
        var w = Dialog("Floe Agent", form);
        if (Program.Smoke) w.ShowActivated = false;
        var cancel = Do(T("取消", "Cancel"), () => w.Close(false));
        form.Children.Add(Row(cancel, Do(T("确认", "Confirm"), () => w.Close(true), true)));
        BindConfirmationCancel(w, cancel, focusCancel);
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
            if (Floe.Windows.Updates.UpdateOptions.Default.Portable) prefs.PortableLastCheck = Store.Now;
            else prefs.LastCheck = Store.Now;
            db.Save(prefs);
            if (offer == null) { if (manual) Notice(T("已是最新版本。", "Up to date.")); return; }
            if (app.Active != null) { Notice(T("任务结束后可以更新。", "Update after the current task finishes.")); return; }
            if (!await ConfirmUpdate(app.Updates, offer, limit.Token, () => app.Active != null) ||
                DocumentBlocksQuit()) return;
            app.Installing = updating = true; Refresh(); Notice(T("正在下载更新…", "Downloading update…"));
            await app.Updates.InstallAsync(limit.Token);
            Exit();
        }
        catch (Exception e) { if (manual || updating) Notice(e.Message, true); }
        finally { checking = false; app.Installing = updating = false; if (!Exiting) Refresh(); }
    }
}
