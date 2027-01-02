// SPDX-License-Identifier: MPL-2.0
global using Avalonia;
global using Avalonia.Controls;
global using Avalonia.Layout;
global using Avalonia.Media;
global using Avalonia.Threading;
using Avalonia.Controls.ApplicationLifetimes;
using Avalonia.Styling;
using Floe.Windows.Updates;
using Avalonia.Themes.Fluent;

namespace Floe.Windows;

internal sealed class Program : Application
{
    internal static readonly bool Smoke = Environment.GetCommandLineArgs().Contains("--smoke-test");
    internal static readonly WorkDirectory Storage = new(Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "FloeAgent"));
    private static string? openedDirectory = null;
    internal static string DataPath => Smoke ? Path.Combine(Path.GetTempPath(), "FloeSmoke-" +
        (Guid.TryParseExact(Environment.GetEnvironmentVariable("FLOE_TEST_DRAFT_ID"), "N", out var profile)
            ? profile.ToString("N") : Environment.ProcessId.ToString())) :
        openedDirectory ?? Storage.Default;
    internal static int Result;
#if WINDOWS
    private static System.Windows.Forms.NotifyIcon? notificationIcon;
    internal static void Notify(string message) =>
        notificationIcon?.ShowBalloonTip(5000, "Floe Agent", message, System.Windows.Forms.ToolTipIcon.Info);
    private static EventWaitHandle? activate;
#endif
    [STAThread]
    public static int Main(string[] args)
    {
        if (OperatingSystem.IsWindows() && !Smoke)
        {
            if (args is ["--verify-install", var destination, var index, var previous])
                return SetupVerification.Check(destination, index, previous);
            int apply = Array.IndexOf(args, "--floe-update-apply");
            if (apply >= 0)
            {
                var allowed = new InstallLayout(UpdateOptions.Default.InstallRoot, UpdateOptions.Default.Portable).StateFilePath;
                if (args.Length != 2 || apply != 0 || !string.Equals(args[1], allowed, StringComparison.OrdinalIgnoreCase))
                    return 3;
                return UpdateApplyMode.TryHandleApply(args, out var code) ? code : 3;
            }
#if WINDOWS
            if (PortableSetup.Launch(args) is int launched) return launched;
#endif
            if (WindowsAccess.Prepare(args) is int result) return result;
            StartupHealth.RegisterPendingFromCommandLine(args);
        }
        using var guard = new Mutex(true, @"Local\FloeAgent.Desktop." + (Smoke ? Environment.ProcessId.ToString() : "main"), out var first);
#if WINDOWS
        using var signal = new EventWaitHandle(false, EventResetMode.AutoReset,
            Smoke ? @"Local\FloeAgent.Reveal."+Environment.ProcessId : WindowsAccess.RevealEvent);
        if (!first) { if (!args.Contains("--tray")) signal.Set(); return 0; }
        activate = signal;
        if (!Smoke)
        {
            bool zh = System.Globalization.CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "zh";
            try { openedDirectory = Storage.Open(!args.Contains("--floe-update-health")); }
            catch (Exception e) when (e is not OutOfMemoryException)
            {
                System.Windows.Forms.MessageBox.Show(zh ? "工作目录不可用。请检查磁盘连接和访问权限后重新启动。" :
                    "Work folder unavailable. Check the drive and permissions, then restart.", "Floe Agent");
                return 1;
            }
            if (Storage.MoveFailed || Storage.CleanupPending)
                System.Windows.Forms.MessageBox.Show(Storage.MoveFailed ?
                    (zh ? "迁移失败，继续使用原工作目录。请检查可用空间和目录权限。" :
                        "Move failed. Using the original folder. Check free space and permissions.") :
                    (zh ? "已启用新目录，部分旧文件未能清理。" : "Using the new folder. Some old files could not be removed."), "Floe Agent");
        }
#else
        if (!first) return 2;
#endif
        AppBuilder.Configure<Program>().UsePlatformDetect().StartWithClassicDesktopLifetime(args, ShutdownMode.OnExplicitShutdown);
        return Result;
    }
    public override void Initialize() => Styles.Add(new FluentTheme());
    public override void OnFrameworkInitializationCompleted()
    {
        if (ApplicationLifetime is IClassicDesktopStyleApplicationLifetime desktop)
        {
            var store = new Store(DataPath);
            var settings = store.Load();
            ApplyTheme(settings);
            var runtime = new Runtime(store, settings);
            var window = new Workbench(runtime);
            desktop.MainWindow = window;
#if WINDOWS
            var registration = ThreadPool.RegisterWaitForSingleObject(activate!, (_, _) =>
                Dispatcher.UIThread.Post(window.Reveal), null, Timeout.Infinite, false);
            if (!Smoke)
            {
                var menu = new System.Windows.Forms.ContextMenuStrip();
                menu.Items.Add(settings.T("打开 Floe", "Open Floe"), null, (_, _) => window.Reveal());
                menu.Items.Add(settings.T("远程任务 Beta", "Remote tasks Beta"), null, (_, _) => window.ShowRemoteTasks());
                menu.Opening += (_, _) =>
                {
                    menu.Items[0].Text = settings.T("打开 Floe", "Open Floe");
                    menu.Items[1].Text = settings.T("远程任务 Beta", "Remote tasks Beta");
                    menu.Items[2].Text = settings.T("退出", "Quit");
                };
                menu.Items.Add(settings.T("退出", "Quit"), null, (_, _) => window.Exit());
                notificationIcon = new System.Windows.Forms.NotifyIcon
                {
                    Icon = System.Drawing.Icon.ExtractAssociatedIcon(Environment.ProcessPath!),
                    Text = "Floe Agent",
                    ContextMenuStrip = menu,
                    Visible = true
                };
                notificationIcon.MouseClick += (_, e) =>
                {
                    if (e.Button == System.Windows.Forms.MouseButtons.Left) window.Reveal();
                };
                notificationIcon.BalloonTipClicked += (_, _) => window.ShowNotifiedTask();
                desktop.Exit += (_, _) =>
                {
                    notificationIcon.Dispose();
                    menu.Dispose();
                };
            }
            desktop.Exit += (_, _) => registration.Unregister(null);
#endif
            desktop.ShutdownRequested += (_, e) => { if (!window.Exiting) { e.Cancel = true; window.Exit(); } };
        }
        base.OnFrameworkInitializationCompleted();
    }
    internal static void ApplyTheme(Preferences prefs) => Current!.RequestedThemeVariant = prefs.Theme switch
    {
        "Dark" => ThemeVariant.Dark,
        "Light" => ThemeVariant.Light,
        _ => ThemeVariant.Default
    };
}
