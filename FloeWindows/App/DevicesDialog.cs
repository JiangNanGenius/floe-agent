// SPDX-License-Identifier: MPL-2.0
using Avalonia.Platform.Storage;
using Floe.Windows.Link;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    async Task DevicesDialog()
    {
        var form = new StackPanel { Spacing = 11 };
        var w = Dialog(T("设备网络", "Device network"), form, 680, 760);
        var info = Text("", 13);
        CheckBox Check(string zh, string en, bool value) => new() { Content = T(zh, en), IsChecked = value };
        var master = Check("启用设备连接", "Enable Device Link", app.Link != null);
        var center = Check("中心", "Directory", prefs.Center);
        var execute = Check("执行任务", "Execute tasks", prefs.Executor);
        var forward = Check("转发密文", "Forward ciphertext", prefs.Forwarder);
        var across = Check("允许跨网连接", "Allow cross-network connections", prefs.AcrossNetworks);
        var relay = new TextBox { Text = prefs.CustomRelay, Watermark = T("自选 HTTPS 中继，留空使用公共中继", "Optional HTTPS relay, blank for public relays") };
        var own = new TextBox { IsReadOnly = true, TextWrapping = TextWrapping.Wrap, MaxHeight = 85 };
        var other = new TextBox { Watermark = T("粘贴对方的配对信息", "Paste pairing info"), TextWrapping = TextWrapping.Wrap, MaxHeight = 85 };
        var devices = new StackPanel { Spacing = 9 };
        var roster = new StackPanel { Spacing = 6 };
        var primary = new ComboBox { Width = 226 };
        var backup = new ComboBox { Width = 226 };
        var ids = new List<string?>();

        void List()
        {
            var service = app.Link;
            devices.Children.Clear(); roster.Children.Clear();
            ids = [null, .. service?.Peers.Select(p => p.Id) ?? []];
            string Short(string id) => id[..Math.Min(16, id.Length)] + "…" + id[^6..];
            primary.ItemsSource = backup.ItemsSource = ids.Select(i => i == null ? T("无", "None") : Short(i)).ToArray();
            primary.SelectedIndex = Math.Max(0, ids.IndexOf(prefs.Primary));
            backup.SelectedIndex = Math.Max(0, ids.IndexOf(prefs.Backup));
            if (service == null) return;
            roster.Children.Add(Plain(service.ActiveCenter is { } active ?
                T("当前中心  ", "Current directory  ") + Short(active) : T("未连接中心，可直接配对。", "No directory connected. Direct pairing is available.")));
            foreach (var member in service.Members.Where(m => !service.Peers.Any(p => LinkService.NetworkId(p.Id) == m.EndpointId)))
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
                devices.Children.Add(Text(T("已配对设备", "Paired device") + " · " + Short(id), 16, true));
                devices.Children.Add(Plain(id));
                CheckBox Permit(string zh, string en, HashSet<string> entries)
                {
                    var box = Check(zh, en, entries.Contains(id));
                    box.Click += async (_, _) =>
                    {
                        if (box.IsChecked == true) entries.Add(id); else entries.Remove(id);
                        try { await app.ApplyNetwork(); } catch (Exception e) { info.Text = e.Message; }
                    };
                    return box;
                }
                devices.Children.Add(Row(Permit("允许入网发现", "Allow discovery", prefs.Members),
                    Permit("允许转发", "Allow forwarding", prefs.ForwardPeers)));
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
        form.Children.Add(Text(T("这台电脑", "This computer"), 19, true));
        form.Children.Add(master);
        form.Children.Add(Row(center, execute, forward));
        form.Children.Add(Plain(T("中心用于发现成员。任务始终留在执行电脑。只为信任的设备开放相应权限。",
            "Directories help discover members. Tasks stay on the executing computer. Grant access only to trusted devices.")));
        form.Children.Add(across);
        form.Children.Add(Plain(T("优先直连。跨网默认尝试第三方公共中继。中继可见连接元数据，可能限流或不可用。Floe 不提供账号、信令、中继或任务存储服务。",
            "Direct paths are preferred. Cross-network mode tries third-party public relays. They see connection metadata, may rate limit traffic and can be unavailable. Floe provides no account, signaling, relay or task hosting service.")));
        form.Children.Add(relay);
        form.Children.Add(Row(new StackPanel { Children = { Text(T("主中心", "Primary"), 13), primary } }, new StackPanel { Children = { Text(T("备用中心", "Backup"), 13), backup } }));
        form.Children.Add(Row(ButtonOf(T("保存连接设置", "Save network settings"), Save, true), ButtonOf(T("刷新成员", "Refresh members"), RefreshDevices)));
        form.Children.Add(info); form.Children.Add(roster);
        form.Children.Add(Text(T("直接配对", "Direct pairing"), 17, true));
        form.Children.Add(own); form.Children.Add(other);
        form.Children.Add(Row(ButtonOf(T("复制本机信息", "Copy pairing info"), async () => { if (Clipboard != null) await Clipboard.SetTextAsync(own.Text); }),
            ButtonOf(T("添加设备", "Pair"), async () =>
            {
                if (app.Link is not { } s) { info.Text = T("请先启用设备连接并保存。", "Enable Device Link and save first."); return; }
                var id = await s.PairAsync(other.Text ?? "");
                app.ForgetPermissions(id); await app.ApplyNetwork(); other.Text = ""; List();
            })));
        form.Children.Add(devices);
        await RefreshDevices();
        await w.ShowDialog(this);
        RefreshDevicesInHistory();
    }
}
