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
    async Task SettingsDialog()
    {
        var form = new StackPanel { Spacing = 10 };
        var w = Dialog(T("设置", "Settings"), form, 600, 745);
        var profile = new ComboBox { MinWidth = 210, ItemsSource = prefs.Models.Select(m => m.Name).Append(T("＋ 添加模型", "＋ Add model")).ToArray() };
        var name = new TextBox { Watermark = T("名称", "Name") };
        var url = new TextBox { Watermark = "https://api.openai.com/v1" };
        var model = new TextBox { Watermark = T("模型 ID", "Model ID") };
        var protocol = new ComboBox { ItemsSource = new[] { "OpenAI Chat Completions", "OpenAI Responses", "Anthropic Messages" } };
        var key = new TextBox { PasswordChar = '●', Watermark = T("API 密钥，留空保留原密钥", "API key, leave blank to keep existing") };
        var clear = new CheckBox { Content = T("清除密钥", "Remove key") };
        var tools = new CheckBox { Content = T("工具调用", "Tools") };
        var vision = new CheckBox { Content = T("图片输入", "Images") };
        var info = Text("", 13);
        ModelProfile? existing = null;
        void Load()
        {
            existing = prefs.Models.ElementAtOrDefault(profile.SelectedIndex);
            name.Text = existing?.Name ?? ""; url.Text = existing?.BaseUrl ?? "https://api.openai.com/v1";
            model.Text = existing?.Model ?? ""; key.Text = ""; clear.IsChecked = false;
            protocol.SelectedIndex = existing?.Provider switch { "responses" => 1, "anthropic" => 2, _ => 0 };
            tools.IsChecked = existing?.Tools ?? true; vision.IsChecked = existing?.Vision ?? false; info.Text = "";
        }
        profile.SelectedIndex = prefs.Models.FindIndex(m => m.Id == prefs.Selected) is >= 0 and var index ? index : prefs.Models.Count;
        Load(); profile.SelectionChanged += (_, _) => Load();
        ModelProfile Read()
        {
            var id = model.Text?.Trim();
            if (string.IsNullOrWhiteSpace(id)) throw new InvalidDataException(T("请输入模型 ID。", "Enter a model ID."));
            var endpoint = Endpoint(url.Text ?? "").AbsoluteUri.TrimEnd('/');
            return new(existing?.Id ?? Guid.NewGuid().ToString(), string.IsNullOrWhiteSpace(name.Text) ? id : name.Text.Trim(),
                endpoint, id, protocol.SelectedIndex switch { 1 => "responses", 2 => "anthropic", _ => "chat" },
                tools.IsChecked == true, vision.IsChecked == true);
        }
        string Secret(ModelProfile next)
        {
            if (clear.IsChecked == true) return "";
            if (!string.IsNullOrEmpty(key.Text)) return key.Text.Trim();
            if (existing != null && existing.BaseUrl != next.BaseUrl && db.Key(next.Id) != "")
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
        var tray = new CheckBox { Content = T("关闭窗口时保留托盘", "Close to tray"), IsChecked = prefs.Tray };
        var notify = new CheckBox { Content = T("任务通知", "Task alerts"), IsChecked = prefs.Notifications };
        var startup = new CheckBox { Content = T("登录时启动", "Start at sign-in"), IsChecked = Startup() };
        var searchService = new TextBox { Text = prefs.SearchEndpoint,
            Watermark = T("可选，HTTPS 搜索接口，返回 JSON", "Optional HTTPS search URL returning JSON") };
        var extensions = new TextBox { Text = prefs.Extensions, AcceptsReturn = true, MinHeight = 85, MaxHeight = 165, TextWrapping = TextWrapping.Wrap };
        var save = Do(T("保存", "Save"), () =>
        {
            try
            {
                var config = JsonNode.Parse(extensions.Text ?? "")!.AsObject();
                if (config["skills"] is not JsonArray || config["mcp"] is not JsonArray) throw new InvalidDataException("Expected skills and mcp arrays.");
                ValidateConfig(config);
                var searchUrl = searchService.Text?.Trim() ?? "";
                if (searchUrl.Length > 0 && Endpoint(searchUrl).Scheme != Uri.UriSchemeHttps)
                    throw new InvalidDataException(T("搜索服务需要 HTTPS。", "Search requires HTTPS."));
                if (existing != null || !string.IsNullOrWhiteSpace(model.Text))
                {
                    var next = Read();
                    var secret = Secret(next); db.SaveKey(next.Id, secret);
                    if (existing != null) prefs.Models[profile.SelectedIndex] = next; else prefs.Models.Add(next);
                    prefs.Selected = next.Id;
                }
                if (startup.IsChecked != Startup()) Startup(startup.IsChecked);
                prefs.Tray = tray.IsChecked == true; prefs.Notifications = notify.IsChecked == true;
                prefs.Chinese = language.SelectedIndex == 0; prefs.Theme = theme.SelectedIndex switch { 1 => "Light", 2 => "Dark", _ => "System" };
                prefs.SearchEndpoint = searchUrl;
                prefs.Extensions = config.ToJsonString();
                db.Save(prefs); w.Close();
            }
            catch (Exception e) { info.Text = e.Message; }
        }, true);
        foreach (var c in new Control[]{Text(T("模型","Models"),18,true),Row(profile,remove),name,protocol,url,model,key,
            Row(tools,vision,clear),Row(test,save),info,new Separator(),Text(T("常规","General"),17,true),
            Row(theme,language),Row(tray,notify,startup),
            Text(T("网页搜索","Web search"),14,true), searchService, new Expander{Header="Skills  /  MCP",Content=new StackPanel{Spacing=6,Children={
                Text(T("填写 SKILL.md 完整路径和 MCP 服务地址。请勿填写密钥。","Enter paths to SKILL.md and MCP endpoints. Do not include secrets."),12),
                Plain("""{"skills":[],"mcp":[{"name":"Docs","url":"https://example.org/mcp"}]}"""),extensions}}},
            Row(Text("Floe Agent   1.0.0 Preview 1",13),ButtonOf(T("检查更新","Check for updates"),async()=>{w.Close();await CheckUpdates(true);})),
            Do(T("保存设置","Save settings"),()=>save.RaiseEvent(new Avalonia.Interactivity.RoutedEventArgs(Button.ClickEvent)),true)})
            form.Children.Add(c);
        await w.ShowDialog(this);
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
    async Task DevicesDialog()
    {
        var form = new StackPanel { Spacing = 14 };
        var w = Dialog(T("设备", "Devices"), form, 580, 580);
        var info = Text("", 13);
        var devices = new StackPanel { Spacing = 8 };
        void List()
        {
            devices.Children.Clear();
            if (app.Link is not { } service) return;
            foreach (var peer in service.Peers)
            {
                devices.Children.Add(Text(string.IsNullOrWhiteSpace(peer.Name) ? T("已配对设备", "Paired device") : peer.Name, 15, true));
                devices.Children.Add(Plain(peer.Id));
                devices.Children.Add(Row(ButtonOf(peer.Trusted ? T("取消远程控制", "Disable control") : T("允许远程控制", "Allow control"), async () =>
                {
                    if (peer.Trusted || await ConfirmIn(w, T("该设备可查看任务内容、批准本机命令、发送指令并停止任务。仅允许可信设备。", "This device can view tasks, approve host commands, steer and stop runs. Allow only trusted devices.")))
                    {
                        await service.SetTrustedAsync(peer.Id, !peer.Trusted); List();
                    }
                }), ButtonOf(T("解除配对", "Unpair"), async () => { await service.RevokeAsync(peer.Id); List(); })));
            }
        }
        var own = new TextBox { IsReadOnly = true, TextWrapping = TextWrapping.Wrap, MaxHeight = 100 };
        var other = new TextBox { Watermark = T("粘贴对方的配对信息", "Paste peer pairing information"), TextWrapping = TextWrapping.Wrap, MaxHeight = 100 };
        var toggle = new CheckBox { Content = T("启用 Bridge", "Enable Bridge"), IsChecked = app.Link != null };
        async Task Sync()
        {
            try
            {
                toggle.IsEnabled = false;
                await app.Bridge(toggle.IsChecked == true); List();
                own.Text = app.Link == null ? "" : await app.Link.PairingTextAsync();
                info.Text = "";
            }
            catch (Exception ex) { info.Text = ex.Message; toggle.IsChecked = app.Link != null; }
            finally { toggle.IsEnabled = true; }
        }
        toggle.Click += async (_, _) => await Sync();
        form.Children.Add(Text(T("连接其他设备", "Connect devices"), 20, true)); form.Children.Add(toggle);
        form.Children.Add(Text(T("互换配对信息，核对指纹后再授权。", "Exchange pairing information and verify fingerprints before granting control.")));
        form.Children.Add(own); form.Children.Add(other);
        form.Children.Add(Row(ButtonOf(T("复制本机信息", "Copy pairing info"), async () => { if (Clipboard != null) await Clipboard.SetTextAsync(own.Text); }),
            ButtonOf(T("添加设备", "Pair"), async () =>
            {
                try { if (app.Link != null) { info.Text = await app.Link.PairAsync(other.Text ?? ""); List(); } }
                catch (Exception ex) { info.Text = ex.Message; }
            }, true)));
        form.Children.Add(info); form.Children.Add(devices);
        if (app.Link != null) await Sync();
        await w.ShowDialog(this);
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
            updating = true; Refresh(); Notice(T("正在下载更新…", "Downloading update…"));
            await app.Updates.InstallAsync(limit.Token);
            Exit();
        }
        catch (Exception e) { if (manual || updating) Notice(e.Message, true); }
        finally { checking = false; updating = false; if (!Exiting) Refresh(); }
    }
}
