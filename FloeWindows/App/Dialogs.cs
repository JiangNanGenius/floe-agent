// SPDX-License-Identifier: MPL-2.0
using Microsoft.Win32;
using System.Text.Json.Nodes;
using System.Net.Http.Headers;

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
    Task<bool> Confirm(string caption, string description)
    {
        var panel = new StackPanel { Spacing = 18, Children = { Text(caption, 18, true), Plain(description) } };
        var w = Dialog(caption, panel);
        panel.Children.Add(Row(Do(T("取消", "Cancel"), () => w.Close(false)), Do(T("确认", "Confirm"), () => w.Close(true), true)));
        return w.ShowDialog<bool>(this);
    }
    Task<string?> InputDialog(string caption, string initial)
    {
        var edit = new TextBox { Text = initial };
        var panel = new StackPanel { Spacing = 16, Children = { Text(caption, 18, true), edit } };
        var w = Dialog(caption, panel);
        panel.Children.Add(Do(T("保存", "Save"), () => w.Close(edit.Text), true));
        return w.ShowDialog<string?>(this);
    }
    static Uri Endpoint(string raw)
    {
        var uri = new Uri(raw.TrimEnd('/') + "/", UriKind.Absolute);
        if (uri.UserInfo != "" || uri.Query != "" || uri.Fragment != "" || uri.Scheme != "https" && !(uri.Scheme == "http" && uri.IsLoopback))
            throw new InvalidDataException("Use HTTPS or localhost.");
        return uri;
    }
    static async Task TestModel(ModelProfile model, string key)
    {
        using var http = new HttpClient(new HttpClientHandler { AllowAutoRedirect = false }) { Timeout = TimeSpan.FromSeconds(25) };
        var request = new HttpRequestMessage(HttpMethod.Get, new Uri(Endpoint(model.BaseUrl), "models"));
        if (model.Provider == "anthropic")
        {
            request.Headers.Add("anthropic-version", "2023-06-01");
            request.Headers.Add("x-api-key", key);
        }
        else if (key != "") request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
        using var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead);
        response.EnsureSuccessStatusCode();
    }
    static bool Startup(bool? set = null)
    {
        if (!OperatingSystem.IsWindows()) return false;
        using var k = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run", set != null);
        if (set == true)
        {
            var current = Path.Combine(Floe.Windows.Updates.UpdateOptions.Default.InstallRoot, "current", "FloeAgent.exe");
            k!.SetValue("FloeAgent", "\"" + current + "\" --tray");
        }
        if (set == false) k!.DeleteValue("FloeAgent", false);
        return k?.GetValue("FloeAgent") != null;
    }
    Task ModelSettings() => SettingsPage(true);
    Task SettingsDialog() => SettingsPage(false);
    async Task SettingsPage(bool openModels)
    {
        var form = new StackPanel { Spacing = 10 };
        var w = Dialog(T("Floe Agent 设置", "Floe Agent Settings"), new Border(), 850, 610);
        w.MinWidth = 710;
        w.MinHeight = 430;
        w.Background = Dark ? Surface : Brush.Parse("#F2F2F6");
        int editingIndex = -1;
        var name = new TextBox { Watermark = T("名称", "Name") };
        var url = new TextBox { Watermark = "https://api.openai.com/v1" };
        var model = new TextBox { Watermark = T("模型 ID", "Model ID") };
        var protocol = new ComboBox { ItemsSource = new[] { "OpenAI Chat Completions", "OpenAI Responses", "Anthropic Messages" } };
        var key = new TextBox { PasswordChar = '●', Watermark = T("API 密钥，留空保留原密钥", "API key, leave blank to keep existing") };
        var clear = Switch(false);
        var tools = Switch(true);
        var vision = Switch(false);
        var info = Text("", 13);
        ModelProfile? existing = null;
        void Load()
        {
            existing = prefs.Models.ElementAtOrDefault(editingIndex);
            name.Text = existing?.Name ?? ""; url.Text = existing?.BaseUrl ?? "https://api.openai.com/v1";
            model.Text = existing?.Model ?? ""; key.Text = ""; clear.IsChecked = false;
            protocol.SelectedIndex = existing?.Provider switch { "responses" => 1, "anthropic" => 2, _ => 0 };
            tools.IsChecked = existing?.Tools ?? true; vision.IsChecked = existing?.Vision ?? false; info.Text = "";
        }
        bool Edited() => editingIndex >= 0 && (
            name.Text != (existing?.Name ?? "") || url.Text != (existing?.BaseUrl ?? "https://api.openai.com/v1") ||
            model.Text != (existing?.Model ?? "") || !string.IsNullOrEmpty(key.Text) || clear.IsChecked == true ||
            tools.IsChecked != (existing?.Tools ?? true) || vision.IsChecked != (existing?.Vision ?? false) ||
            protocol.SelectedIndex != (existing?.Provider switch { "responses" => 1, "anthropic" => 2, _ => 0 }));
        ModelProfile Read()
        {
            var id = model.Text?.Trim();
            if (string.IsNullOrWhiteSpace(id)) throw new InvalidDataException(T("请输入模型 ID。", "Enter a model ID."));
            if (clear.IsChecked == true && !string.IsNullOrEmpty(key.Text))
                throw new InvalidDataException(T("请只选择清除密钥或输入新密钥。", "Either remove the key or enter a new one."));
            var endpoint = Endpoint(url.Text ?? "").AbsoluteUri.TrimEnd('/');
            return new(existing?.Id ?? Guid.NewGuid().ToString(), string.IsNullOrWhiteSpace(name.Text) ? id : name.Text.Trim(),
                endpoint, id, protocol.SelectedIndex switch { 1 => "responses", 2 => "anthropic", _ => "chat" },
                tools.IsChecked == true, vision.IsChecked == true);
        }
        string Secret(ModelProfile next)
        {
            if (clear.IsChecked == true) return "";
            if (!string.IsNullOrEmpty(key.Text)) return key.Text.Trim();
            if (existing != null && existing.BaseUrl != next.BaseUrl && db.HasKey(next.Id))
                throw new InvalidDataException(T("服务地址已改变，请重新输入或清除密钥。", "Enter a new key or clear it for the changed endpoint."));
            return db.Key(next.Id);
        }
        var test = ButtonOf(T("测试连接", "Test connection"), async () =>
        {
            try { var next = Read(); await TestModel(next, Secret(next)); info.Text = T("模型列表接口连接成功。", "Model list endpoint reachable."); }
            catch (Exception e) { info.Text = e.Message; }
        });
        var remove = ButtonOf(T("移除模型", "Remove model"), async () =>
        {
            if (existing == null) return;
            if (await ConfirmIn(w, T("移除此模型及密钥？", "Remove this model and its key?")))
            {
                db.SaveKey(existing.Id, null); prefs.Models.Remove(existing); prefs.Selected = prefs.Models.FirstOrDefault()?.Id;
                db.Save(prefs); w.Close();
            }
        });
        var theme = new ComboBox
        {
            ItemsSource = new[] { T("跟随系统", "System"), T("浅色", "Light"), T("深色", "Dark") },
            SelectedIndex = prefs.Theme switch { "Light" => 1, "Dark" => 2, _ => 0 }
        };
        var language = new ComboBox { ItemsSource = new[] { "简体中文", "English" }, SelectedIndex = prefs.Chinese ? 0 : 1 };
        var tray = Switch(prefs.Tray);
        var notify = Switch(prefs.Notifications);
        var startup = Switch(Startup());
        startup.IsEnabled = OperatingSystem.IsWindows() && !Program.Smoke;
        var searchService = new TextBox { Text = prefs.SearchEndpoint,
            Watermark = T("可选，HTTPS 搜索接口，返回 JSON", "Optional HTTPS search URL returning JSON") };
        var extensions = new TextBox { Text = prefs.Extensions, AcceptsReturn = true, MinHeight = 85, MaxHeight = 165, TextWrapping = TextWrapping.Wrap };
        var general = new StackPanel { Spacing = 13, Children = {
            Group(Field(T("外观", "Appearance"), theme), Field(T("语言", "Language"), language),
                Field(T("关闭窗口时保留托盘", "Close to tray"), tray),
                Field(T("任务通知", "Task notifications"), notify),
                Field(T("登录时启动", "Start at sign-in"), startup)),
            WebSettings(),
            Caption(T("更新", "Updates")),
            Group(Field("Floe Agent   1.0.0 Preview 1", ButtonOf(T("检查更新", "Check for updates"),
                async () => { w.Close(); await CheckUpdates(true); })))
        }};
        var web = Group(new StackPanel { Spacing = 10, Children = {
            Text(T("搜索服务", "Search provider"), 15, true), searchService } });
        var skills = Group(new StackPanel { Spacing = 10, Children = {
            Text(T("填写 SKILL.md 完整路径和 MCP 服务地址。请勿填写密钥。","Enter paths to SKILL.md and MCP endpoints. Do not include secrets."), 13),
            Plain("""{"skills":[],"mcp":[{"name":"Docs","url":"https://example.org/mcp"}]}"""), extensions } });
        Control InputRow(string label, Control field)
        {
            var row = GridOf("112,*");
            Place(row, Text(label, 14));
            Place(row, field, 1);
            Avalonia.Automation.AutomationProperties.SetName(field, label);
            return row;
        }
        var removeKey = Group(Field(T("清除已保存的密钥", "Remove saved key"), clear));
        var editor = new StackPanel { Spacing = 10, Children = {
            Group(InputRow(T("名称", "Name"), name), InputRow(T("接口类型", "API type"), protocol),
                InputRow(T("服务地址", "Endpoint"), url), InputRow(T("模型 ID", "Model ID"), model),
                InputRow(T("API 密钥", "API key"), key)),
            Group(Field(T("工具调用", "Tools"), tools), Field(T("图片输入", "Images"), vision)),
            removeKey, Row(test, remove)
        }};
        var list = new StackPanel { Spacing = 4 };
        var modelsPage = new StackPanel { Spacing = 10, Children = { list, editor }};
        var back = Do(T("返回模型列表", "Back to models"), () => { list.IsVisible = true; editor.IsVisible = false; });
        editor.Children.Insert(0, back);
        void Edit(int index)
        {
            if (editingIndex != index)
            {
                if (Edited())
                {
                    info.Text = T("请先保存正在编辑的模型。", "Save the current model before editing another.");
                    index = editingIndex;
                }
                else { editingIndex = index; Load(); }
            }
            editor.IsVisible = true;
            list.IsVisible = false;
            remove.IsVisible = existing != null;
            removeKey.IsVisible = existing != null && db.HasKey(existing.Id);
            key.Watermark = removeKey.IsVisible ? T("留空保留原密钥", "Leave blank to keep the saved key") :
                T("填写服务所需的密钥", "Enter a key if required");
        }
        for (int i = 0; i < prefs.Models.Count; ++i)
        {
            int index = i;
            var item = prefs.Models[i];
            list.Children.Add(Nav("model", item.Name + "  ·  " + item.Model, () => { Edit(index); return Task.CompletedTask; }));
        }
        list.Children.Add(Nav("plus", T("添加模型", "Add model"), () => { Edit(prefs.Models.Count); return Task.CompletedTask; }));
        editor.IsVisible = false;
        if (openModels && prefs.Models.Count == 0) Edit(0);
        var devices = new Border();
        var pages = new (string Icon, string Name, Control Body)[] {
            ("settings", T("通用", "General"), general), ("model", T("模型供应商", "Model providers"), modelsPage),
            ("search", T("网页搜索", "Web search"), web), ("list", T("技能与 MCP", "Skills and MCP"), skills),
            ("devices", T("设备", "Devices"), devices)
        };
        var nav = new StackPanel { Spacing = 4, Margin = new(10, 19) };
        var layout = GridOf("194,*", "*,Auto");
        var buttons = new List<Button>();
        var heading = Text("", 19, true);
        var content = new StackPanel { Margin = new(22, 20), Spacing = 17, Children = { heading, form } };
        var pageScroll = new ScrollViewer { Content = content };
        var footer = Place(layout, GridOf("*,Auto"), 1, 1);
        footer.Margin = new(22, 10, 22, 18);
        Place(footer, info);
        int currentPage = 0;
        void ShowPage(int index)
        {
            currentPage = index;
            footer.IsVisible = pages[index].Body != devices;
            if (!footer.IsVisible) devices.Child ??= DevicesPage(w);
            form.Children.Clear();
            heading.Text = pages[index].Name;
            form.Children.Add(pages[index].Body);
            for (int i = 0; i < buttons.Count; i++)
                buttons[i].Background = i == index ? Tint : Brushes.Transparent;
            pageScroll.ScrollToHome();
        }
        for (int i = 0; i < pages.Length; i++)
        {
            int index = i;
            var b = Nav(pages[i].Icon, pages[i].Name, () => { ShowPage(index); return Task.CompletedTask; });
            b.CornerRadius = new(9);
            buttons.Add(b);
            nav.Children.Add(b);
        }
        var side = Place(layout, Box(nav, Dark ? GroupColor : Brush.Parse("#E7EAF0"), 0, 0));
        Grid.SetRowSpan(side, 2);
        Place(layout, pageScroll, 1);
        void Invalid(int page, TextBox field, string message)
        {
            ShowPage(page);
            if (page == 1) Edit(editingIndex);
            info.Text = message;
            Dispatcher.UIThread.Post(() => { field.Focus(); field.BringIntoView(); }, DispatcherPriority.Loaded);
        }
        Place(footer, Do(T("保存", "Save"), () =>
        {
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
            ModelProfile? next = null;
            if (Edited())
            {
                if (string.IsNullOrWhiteSpace(model.Text))
                { Invalid(1, model, T("请输入模型 ID。", "Enter a model ID.")); return; }
                try { _ = Endpoint(url.Text ?? ""); }
                catch { Invalid(1, url, T("请检查模型服务地址。", "Check the model endpoint.")); return; }
                try
                {
                    next = Read();
                    if (existing != null && next.BaseUrl != existing.BaseUrl) _ = Secret(next);
                }
                catch (Exception ex) { Invalid(1, key, ex.Message); return; }
                if (currentPage != 1 || !editor.IsVisible)
                {
                    Invalid(1, name, T("请核对模型改动，再点保存。", "Review your model changes, then save."));
                    return;
                }
            }
            try
            {
                if (startup.IsEnabled && startup.IsChecked != Startup()) Startup(startup.IsChecked);
                if (next != null)
                {
                    if (clear.IsChecked == true || !string.IsNullOrWhiteSpace(key.Text))
                        db.SaveKey(next.Id, Secret(next));
                    if (existing != null) prefs.Models[editingIndex] = next;
                    else prefs.Models.Add(next);
                    prefs.Selected = next.Id;
                }
                prefs.Tray = tray.IsChecked == true; prefs.Notifications = notify.IsChecked == true;
                prefs.Chinese = language.SelectedIndex == 0;
                prefs.Theme = theme.SelectedIndex switch { 1 => "Light", 2 => "Dark", _ => "System" };
                prefs.SearchEndpoint = searchUrl;
                prefs.Extensions = config;
                db.Save(prefs);
                w.Close();
            }
            catch (Exception ex) { info.Text = ex.Message; }
        }, true), 1);
        w.Content = layout;
        ShowPage(openModels ? 1 : 0);
        await w.ShowDialog(this);
        if (devices.Child != null) RefreshDevicesInHistory();
        Program.ApplyTheme(prefs); LayoutApp();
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
        if (!manual && (Store.Now - prefs.LastCheck < 86400000 || app.Active != null || !IsVisible)) return;
        checking = true;
        try
        {
            using var limit = new CancellationTokenSource(TimeSpan.FromMinutes(12));
            string? version = await app.Updates.CheckAsync(limit.Token);
            if (Exiting) return;
            prefs.LastCheck = Store.Now; db.Save(prefs);
            if (version == null) { if (manual) Notice(T("已是最新版本。", "Up to date.")); return; }
            if (app.Active != null) { Notice(T("任务结束后可以更新。", "Update after the current task finishes.")); return; }
            if (!await Confirm(T("发现新版本", "Update available"), T($"安装 {version} 并重启？", $"Install {version} and restart?")) || app.Active != null) return;
            app.Installing = updating = true; Refresh(); Notice(T("正在下载更新…", "Downloading update…"));
            await app.Updates.InstallAsync(limit.Token);
            Exit();
        }
        catch (Exception e) { if (manual || updating) Notice(e.Message, true); }
        finally { checking = false; app.Installing = updating = false; if (!Exiting) Refresh(); }
    }
}
