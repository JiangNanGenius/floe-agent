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
    internal static string DataPath => Smoke ? Path.Combine(Path.GetTempPath(), "FloeSmoke-" + Environment.ProcessId) :
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "FloeAgent", "Data");
    internal static int Result;
    [STAThread]
    public static int Main(string[] args)
    {
        if (OperatingSystem.IsWindows() && !Smoke)
        {
            int apply = Array.IndexOf(args, "--floe-update-apply");
            if (apply >= 0)
            {
                var allowed = new InstallLayout(UpdateOptions.Default.InstallRoot).StateFilePath;
                if (args.Length != 2 || apply != 0 || !string.Equals(args[1], allowed, StringComparison.OrdinalIgnoreCase))
                    return 3;
                return UpdateApplyMode.TryHandleApply(args, out var code) ? code : 3;
            }
            StartupHealth.RegisterPendingFromCommandLine(args);
        }
        using var guard = new Mutex(true, @"Local\FloeAgent.Desktop." + (Smoke ? Environment.ProcessId.ToString() : "main"), out var first);
        if (!first) return 2;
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
            var open = new NativeMenuItem(settings.T("打开 Floe", "Open Floe"));
            var quit = new NativeMenuItem(settings.T("退出", "Quit"));
            var tray = new TrayIcon
            {
                Icon = window.Icon,
                ToolTipText = "Floe Agent",
                Menu = new NativeMenu { Items = { open, new NativeMenuItemSeparator(), quit } },
                IsVisible = !Smoke
            };
            TrayIcon.SetIcons(this, new TrayIcons { tray });
            open.Click += (_, _) => window.Reveal();
            tray.Clicked += (_, _) => window.Reveal();
            quit.Click += (_, _) => window.Exit();
            desktop.ShutdownRequested += (_, e) => { if (!window.Exiting) { e.Cancel = true; window.Exit(); } };
            desktop.Exit += (_, _) => tray.Dispose();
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
