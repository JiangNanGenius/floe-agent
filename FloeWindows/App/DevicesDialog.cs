// SPDX-License-Identifier: MPL-2.0
using Avalonia.Platform.Storage;
using Floe.Windows.Link;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    // A restored peer record may predate the current public key format.
    private static string ShortDeviceId(string id) => id.Length <= 22 ? id : id[..16] + "…" + id[^6..];

    private static string? RosterKey(string id)
    {
        try { return LinkService.NetworkId(id); }
        catch (DeviceFailure) { return null; }
    }

    private Control DevicesPage(Window w)
    {
        var form = new StackPanel { Spacing = 11 };
        var info = Text("", 13);
        var empty = Text("", 13);
        var connection = Text("", 13);
        Avalonia.Automation.AutomationProperties.SetAutomationId(connection,"settings.device.status");
        void RefreshConnection()
        {
            var service = app.Link;
            connection.Text = service == null ? (prefs.Bridge
                ? T("设备连接不可用。请检查网络并重新启用连接。","Device Link unavailable. Check the network and enable it again.")
                : T("设备连接已关闭。","Device Link is off."))
                : service.ActiveCenter is { } active
                    ? T("已连接中心 · ","Directory connected · ") + ShortDeviceId(active)
                    : prefs.Primary != null || prefs.Backup != null
                        ? T("中心未连接。请确认中心设备在线、网络可达，再刷新成员。直连仍可用。",
                            "Directory disconnected. Check its network and power, then refresh members. Direct pairing is still available.")
                        : T("设备连接已开启，未指定中心。手机无法连接时，请检查两端网络和配对状态。",
                            "Device Link is on without a directory. If your phone cannot connect, check both networks and pairing.");
        }
        var watch = new DispatcherTimer { Interval = TimeSpan.FromSeconds(3) };
        watch.Tick += (_,_) => RefreshConnection();
        connection.AttachedToVisualTree += (_,_) => { RefreshConnection(); watch.Start(); };
        connection.DetachedFromVisualTree += (_,_) => watch.Stop();
        empty.Foreground = Muted;
        var master = Switch(app.Link != null);
        Avalonia.Automation.AutomationProperties.SetAutomationId(master,"settings.device");
        var center = Switch(prefs.Center);
        var execute = Switch(prefs.Executor);
        var forward = Switch(prefs.Forwarder);
        var across = Switch(prefs.AcrossNetworks);
        var relay = new TextBox { Text = prefs.CustomRelay, Watermark = T("自选 HTTPS 中继，留空使用公共中继", "Optional HTTPS relay, blank for public relays") };
        var own = new TextBox { IsReadOnly = true, TextWrapping = TextWrapping.Wrap, MaxHeight = 85 };
        var other = new TextBox { Watermark = T("粘贴对方的配对信息", "Paste pairing info"), TextWrapping = TextWrapping.Wrap, MaxHeight = 85 };
        var devices = new StackPanel { Spacing = 9 };
        var roster = new StackPanel { Spacing = 6 };
        var primary = new ComboBox { Width = 198 };
        var backup = new ComboBox { Width = 198 };
        var ids = new List<string?>();

        void List()
        {
            var service = app.Link;
            RefreshConnection();
            devices.Children.Clear(); roster.Children.Clear();
            ids = [null, .. service?.Peers.Select(p => p.Id) ?? []];
            primary.ItemsSource = backup.ItemsSource = ids.Select(i => i == null ? T("无", "None") : ShortDeviceId(i)).ToArray();
            primary.SelectedIndex = Math.Max(0, ids.IndexOf(prefs.Primary));
            backup.SelectedIndex = Math.Max(0, ids.IndexOf(prefs.Backup));
            empty.IsVisible = service == null || service.Peers.Count == 0;
            empty.Text = service == null ? T("启用连接并保存后，可配对设备。", "Enable Device Link and save to pair a device.") :
                T("还没有配对设备。", "No paired devices yet.");
            if (service == null) return;
            var paired = service.Peers.Select(p => RosterKey(p.Id)).OfType<string>().ToHashSet();
            foreach (var member in service.Members.Where(m => !paired.Contains(m.EndpointId)))
            {
                roster.Children.Add(Plain(member.Name + " · " + member.EndpointId));
                roster.Children.Add(ButtonOf(T("核对成员并配对", "Verify and pair member"), async () =>
                {
                    if (await ConfirmIn(w, T("请与对方核对设备标识。配对后请在两端分别授权。", "Compare the ID with the other device. Grant permissions separately on each device.") + "\n" + member.EndpointId))
                    { await service.PairMemberAsync(member.EndpointId); List(); }
                }));
            }
            foreach (var peer in service.Peers)
            {
                var id = peer.Id;
                devices.Children.Add(Text(T("已配对设备", "Paired device") + " · " + ShortDeviceId(id), 16, true));
                devices.Children.Add(Plain(id));
                Control Permit(string zh, string en, HashSet<string> entries)
                {
                    var box = Switch(entries.Contains(id));
                    box.Click += async (_, _) =>
                    {
                        if (box.IsChecked == true) entries.Add(id); else entries.Remove(id);
                        try { await app.ApplyNetwork(); } catch (Exception e) { info.Text = e.Message; }
                    };
                    return Field(T(zh, en), box);
                }
                devices.Children.Add(Permit("允许入网发现", "Allow discovery", prefs.Members));
                devices.Children.Add(Permit("允许转发", "Allow forwarding", prefs.ForwardPeers));
                devices.Children.Add(Row(ButtonOf(peer.Trusted ? T("撤销全局远控", "Revoke global control") : T("授权全局远控", "Grant global control"), async () =>
                {
                    if (!peer.Trusted && !await ConfirmIn(w, T("此设备可查看全部任务、批准本机命令、追加指令和停止任务。项目创建与文件下载另行授权。",
                        "This device can view all tasks, approve local commands, steer and stop runs. Project creation and file downloads require separate grants."))) return;
                    await service.SetTrustedAsync(id, !peer.Trusted); List();
                }), ButtonOf(T("解除配对", "Unpair"), async () =>
                {
                    app.ForgetPermissions(id);
                    await service.RevokeAsync(id); await app.ApplyNetwork(); List();
                })));
                foreach (var grant in db.Grants(id))
                {
                    devices.Children.Add(Plain(grant.Root));
                    devices.Children.Add(Row(ButtonOf(grant.Files ? T("关闭文件访问", "Disable file access") : T("允许文件访问", "Allow file access"), async () =>
                    {
                        if (!grant.Files && !await ConfirmIn(w, T("允许读取和下载项目中的普通文件？每次写入仍需审批。", "Allow reading and downloading ordinary project files? Writes still require approval.") + "\n" + grant.Root)) return;
                        service.InvalidateAccess(); db.Grant(id, grant.Root, !grant.Files); await app.ApplyNetwork(); List();
                    }), ButtonOf(T("撤销项目", "Revoke project"), async () =>
                    {
                        service.InvalidateAccess(); db.Withdraw(id, grant.Project); await app.ApplyNetwork(); List();
                    })));
                }
                devices.Children.Add(ButtonOf(T("授权项目…", "Grant project…"), async () =>
                {
                    var folder = (await w.StorageProvider.OpenFolderPickerAsync(new() { AllowMultiple = false })).FirstOrDefault()?.TryGetLocalPath();
                    if (folder == null || !await ConfirmIn(w, T("允许该设备在以下项目创建任务、读取进度和回复、审批命令并停止任务？文件访问需单独授权。",
                        "Allow task creation, progress, replies, command approval and stopping in this project? File access requires separate permission.") + "\n" + folder)) return;
                    service.InvalidateAccess(); db.Grant(id, folder, false); await app.ApplyNetwork(); List();
                }));
            }
        }

        async Task RefreshDevices()
        {
            List();
            own.Text = app.Link is { } s ? await s.PairingTextAsync() : "";
        }
        async Task Save()
        {
            string? chosen = primary.SelectedIndex >= 0 ? ids[primary.SelectedIndex] : null;
            string? fallback = backup.SelectedIndex >= 0 ? ids[backup.SelectedIndex] : null;
            if (chosen != null && chosen == fallback) { info.Text = T("请选择不同的中心。", "Choose different directories."); return; }
            string? custom = string.IsNullOrWhiteSpace(relay.Text) ? null : relay.Text.Trim();
            bool cross = across.IsChecked == true;
            new RelayPolicy(cross, cross ? custom : null).Validate();
            bool rebind = app.Link != null && (prefs.AcrossNetworks != cross || prefs.CustomRelay != custom);
            if (rebind || master.IsChecked != true) await app.Bridge(false);
            prefs.AcrossNetworks = cross; prefs.CustomRelay = custom;
            prefs.Center = center.IsChecked == true; prefs.Executor = execute.IsChecked == true; prefs.Forwarder = forward.IsChecked == true;
            prefs.Primary = chosen; prefs.Backup = fallback;
            if (master.IsChecked == true && app.Link == null) await app.Bridge(true); else await app.ApplyNetwork();
            await RefreshDevices();
            info.Text = T("已保存", "Saved");
        }
        var roles = new StackPanel { Spacing = 9, Children = {
            Field(T("中心", "Directory"), center),
            Field(T("执行任务", "Execute tasks"), execute),
            Field(T("转发密文", "Forward ciphertext"), forward),
            Text(T("中心用于发现成员。任务始终留在执行电脑。只为信任的设备开放相应权限。",
                "Directories discover members. Tasks stay on the executing computer. Grant access only to trusted devices."), 13),
            Field(T("允许跨网连接", "Allow cross-network connections"), across),
            Text(T("优先直连。跨网默认尝试第三方公共中继。中继可见连接元数据，可能限流或不可用。Floe 不提供账号、信令、中继或任务存储服务。",
                "Direct paths are preferred. Cross-network mode tries third-party public relays. They see connection metadata, may rate limit traffic and can be unavailable. Floe provides no account, signaling, relay or task hosting service."), 13),
            relay,
            Field(T("主中心", "Primary"), primary), Field(T("备用中心", "Backup"), backup)
        }};
        Expander Details(string label, Control child) => new() { Header = label, Content = child,
            HorizontalAlignment = HorizontalAlignment.Stretch, Background = Brushes.Transparent };
        var network = Details(T("本机角色、跨网与主备中心", "Roles, relays and directories"), roles);
        Avalonia.Automation.AutomationProperties.SetAutomationId(network,"settings.roles");
        form.Children.Add(Group(Field(T("启用设备连接", "Enable Device Link"), master),
            connection, network,
            Row(ButtonOf(T("刷新成员", "Refresh members"), RefreshDevices),
                ButtonOf(T("保存连接设置", "Save network settings"), Save, true))));
        form.Children.Add(info);
        form.Children.Add(Caption(T("已配对设备", "Paired devices")));
        form.Children.Add(Group(new StackPanel { Spacing = 6, Children = { empty, devices } }));
        var pair = new StackPanel { Spacing = 9, Children = { own, other } };
        pair.Children.Add(Row(ButtonOf(T("复制本机信息", "Copy pairing info"), async () => { if (Clipboard != null) await Clipboard.SetTextAsync(own.Text); }),
            ButtonOf(T("添加设备", "Pair"), async () =>
            {
                if (app.Link is not { } s) { info.Text = T("请先启用设备连接并保存。", "Enable Device Link and save first."); return; }
                var id = await s.PairAsync(other.Text ?? "");
                app.ForgetPermissions(id); await app.ApplyNetwork(); other.Text = ""; List();
            })));
        var pairing = Details(T("配对新设备", "Pair new device"), pair);
        Avalonia.Automation.AutomationProperties.SetAutomationId(pairing,"settings.pair");
        pairing.Expanded += async (_, _) =>
        {
            try { own.Text = app.Link is { } service ? await service.PairingTextAsync() : ""; }
            catch { info.Text = T("无法读取本机配对信息。", "Could not load pairing info."); }
        };
        form.Children.Add(pairing);
        form.Children.Add(roster);
        List();
        return form;
    }
}
