// SPDX-License-Identifier: MPL-2.0
using System.Diagnostics;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Control WebSettings()
    {
        var toggle = Switch(app.Web?.Enabled == true);
        Avalonia.Automation.AutomationProperties.SetName(toggle, "WebUI");
        Avalonia.Automation.AutomationProperties.SetAutomationId(toggle,"settings.webui");
        ToolTip.SetTip(toggle, T("仅限本机浏览器。关闭后任务继续。", "Local browser only. Turning this off keeps tasks running."));
        var info = Text("", 12);
        info.IsVisible = false;
        void Error(string message) { info.Text = message; info.IsVisible = true; }
        var projects = new StackPanel { Spacing = 6, Margin = new(0, 6, 0, 4) };
        int revision = 0;
        void RefreshProjects()
        {
            var current = ++revision;
            projects.Children.Clear();
            projects.IsVisible = false;
            if (app.Web is not { Enabled: true } server) return;
            try
            {
                var labels = db.RegisteredLabels();
                var shared = server.Tasks.PublicNames();
                if (labels.Count == 0) return;
                projects.Children.Add(Text(T("项目", "Projects"), 13, true));
                foreach (var (root, name) in labels)
                {
                    var access = server.Tasks.Access(root);
                    var stamp = db.WebStamp(root);
                    if (stamp == null) continue;
                    var label = Text(shared.TryGetValue(root, out var browserName) && browserName != db.WorkspaceName(root)
                        ? browserName + "  ·  " + name : name);
                    label.TextWrapping = TextWrapping.NoWrap;
                    label.TextTrimming = TextTrimming.CharacterEllipsis;
                    var allow = new CheckBox { Content = label, IsChecked = access != null, Background = Brushes.Transparent,
                        HorizontalContentAlignment = HorizontalAlignment.Stretch, HorizontalAlignment = HorizontalAlignment.Stretch };
                    Avalonia.Automation.AutomationProperties.SetName(allow, name);
                    ToolTip.SetTip(allow, root);
                    var files = Switch(access?.Files == true);
                    Avalonia.Automation.AutomationProperties.SetName(files, name + T(" 文件", " files"));
                    ToolTip.SetTip(files, T("允许读取项目文本。写入逐次在桌面确认。",
                        "Allow project text reads. Confirm each write on the desktop."));
                    var row = GridOf("*,Auto");
                    Place(row, allow);
                    var fileRow = Place(row, Row(Text(T("文件", "Files"), 13), files), 1);
                    fileRow.IsVisible = access != null;
                    void Change(bool enabled, bool read)
                    {
                        if (current != revision || app.Web != server || !projects.IsAttachedToVisualTree()) return;
                        try
                        {
                            if (!server.Tasks.Change(root, stamp, access, enabled, read))
                                Error(T("项目已变化，请重新选择。", "Project changed. Select it again."));
                            else info.IsVisible = false;
                        }
                        catch (Exception e) when (e is IOException or UnauthorizedAccessException or Microsoft.Data.Sqlite.SqliteException)
                        { Error(T("无法更改项目访问。", "Could not change project access.")); }
                        RefreshProjects();
                    }
                    allow.Click += (_, _) => Change(allow.IsChecked == true, false);
                    files.Click += (_, _) => Change(true, files.IsChecked == true);
                    projects.Children.Add(row);
                }
                projects.IsVisible = projects.Children.Count > 1;
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or Microsoft.Data.Sqlite.SqliteException)
            { Error(T("无法读取项目列表。", "Could not load projects.")); }
        }
        RefreshProjects();
        var open = Do(T("打开网页", "Open in Browser"), () =>
        {
            if (app.Web is not { Enabled: true } server) return;
            try
            {
                var link = server.Origin + "/#" + server.NewTicket();
                // Shell errors can contain the complete URL. Never forward
                // the original exception to notifications or diagnostics.
                using var browser = Process.Start(new ProcessStartInfo(link) { UseShellExecute = true });
            }
            catch { Error(T("无法打开浏览器，请检查默认浏览器设置。", "Check your default browser and try again.")); }
        });
        open.IsVisible = open.IsEnabled = toggle.IsChecked == true;
        toggle.Click += async (_, _) =>
        {
            info.IsVisible = false;
            toggle.IsEnabled = open.IsEnabled = false;
            try { await app.SetWeb(toggle.IsChecked == true); }
            catch { Error(T("无法更改网页连接，请重试。", "Could not change WebUI settings. Try again.")); }
            finally
            {
                RefreshProjects();
                toggle.IsEnabled = true;
                toggle.IsChecked = app.Web?.Enabled == true;
                open.IsVisible = open.IsEnabled = toggle.IsChecked == true;
            }
        };
        return Group(new StackPanel { Children = { Field("WebUI", Row(open, toggle)), projects, info } });
    }
}
