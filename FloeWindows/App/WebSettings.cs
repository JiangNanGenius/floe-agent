// SPDX-License-Identifier: MPL-2.0
using System.Diagnostics;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Control WebSettings()
    {
        var toggle = Switch(app.Web?.Enabled == true);
        Avalonia.Automation.AutomationProperties.SetName(toggle, "WebUI");
        ToolTip.SetTip(toggle, T("仅限本机浏览器。关闭后任务继续。", "Local browser only. Turning this off keeps tasks running."));
        var info = Text("", 12);
        info.IsVisible = false;
        void Error(string message) { info.Text = message; info.IsVisible = true; }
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
                toggle.IsEnabled = true;
                toggle.IsChecked = app.Web?.Enabled == true;
                open.IsVisible = open.IsEnabled = toggle.IsChecked == true;
            }
        };
        return Group(new StackPanel { Children = { Field("WebUI", Row(open, toggle)), info } });
    }
}
