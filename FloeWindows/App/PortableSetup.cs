// SPDX-License-Identifier: MPL-2.0
#if WINDOWS
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using Floe.Windows.Updates;
using Microsoft.Win32;
using Forms = System.Windows.Forms;

namespace Floe.Windows;

// The included CMD and the in-app invitation share this exact entry point.
// Opening a ZIP alone never registers an application or installs a font.
internal static class PortableSetup
{
    internal const string FontFile = "NotoSansMonoCJKsc-Regular.otf";
    private const string FontSha = "EC04CC376B34887CEDBDF84074E2E226ED2761EEABDCB9173FC1DD7BFD153EF7";
    private const string FontName = "Noto Sans Mono CJK SC Regular (OpenType)";
    private const string Fonts = @"SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts";
    private const string Alias = @"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\FloePortable.exe";
    private static readonly bool Chinese = System.Globalization.CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "zh";
    private static string T(string zh, string en) => Chinese ? zh : en;

    // Only forward fixed startup modes. The apply/health entry points must
    // run in the exact directory selected by the signed update transaction.
    internal static int? Launch(string[] args)
    {
        if (args is not ([] or ["--tray"] or ["--portable-setup"] or ["--portable-system"])) return null;
        var options = UpdateOptions.Default;
        if (!options.Portable) return null;
        var setup = args is ["--portable-setup"] or ["--portable-system"];
        try
        {
            if (InstallLayout.PortableLaunchTarget(AppContext.BaseDirectory) is string path)
            {
                var start = new ProcessStartInfo(path) { UseShellExecute = false, WorkingDirectory = Path.GetDirectoryName(path)! };
                foreach (var arg in args) start.ArgumentList.Add(arg);
                using var next = Process.Start(start) ?? throw new IOException();
                return 0;
            }
            if (!setup) return null;
            var system = args is ["--portable-system"];
            var title = T("Floe 绿色版初始化", "Floe portable setup");
            if (!system)
            {
                Forms.Application.EnableVisualStyles();
                var user = new Forms.TaskDialogButton(T("仅当前用户", "Current user"));
                var everyone = new Forms.TaskDialogButton(T("所有用户", "All users"));
                var scope = Forms.TaskDialog.ShowDialog(new Forms.TaskDialogPage {
                    Caption = title,
                    Heading = T("为谁初始化绿色版？", "Who will use Floe portable?"),
                    Text = T("注册 FloePortable.exe 启动入口并安装 Noto Sans Mono CJK SC 字体。为所有用户设置时需要管理员权限，请确保所选目录可共享。不会更改开机启动或安装版。",
                        "Register FloePortable.exe and install Noto Sans Mono CJK SC. All users requires administrator access and a shared folder. Login startup and installed copies are unchanged."),
                    Buttons = { user, everyone, Forms.TaskDialogButton.Cancel },
                    DefaultButton = user
                });
                if (scope != user && scope != everyone) return 0;
                system = scope == everyone;
                if (system && WindowsAccess.IsAdministrator() != true)
                {
                    using var child = Process.Start(new ProcessStartInfo(Environment.ProcessPath!) {
                        UseShellExecute = true, Verb = "runas", Arguments = "--portable-system"
                    }) ?? throw new IOException();
                    return 0;
                }
            }
            if (system && (WindowsAccess.IsAdministrator() != true ||
                Forms.MessageBox.Show(T("为这台电脑的所有用户注册绿色版并安装字体？", "Register Floe portable and install the font for everyone on this PC?"),
                    title, Forms.MessageBoxButtons.OKCancel, Forms.MessageBoxIcon.Question, Forms.MessageBoxDefaultButton.Button2)
                    != Forms.DialogResult.OK)) return 0;
            Apply(options.InstallRoot, system);
            Forms.MessageBox.Show(T("已完成。按 Win + R，输入 FloePortable.exe 即可启动。重新打开应用后可使用新字体。",
                "Setup complete. Press Win + R and enter FloePortable.exe to launch. Reopen apps to use the font."), title);
            return 0;
        }
        catch (Exception e) when (e is not OutOfMemoryException)
        {
            if (e is System.ComponentModel.Win32Exception { NativeErrorCode: 1223 }) return 0;
            Forms.MessageBox.Show(setup
                ? T("初始化未完成。请检查文件、权限和已有注册项。仍可直接打开 Floe。", "Setup could not finish. Check files, permissions and existing registrations. You can still open Floe.")
                : T("绿色版更新目录不可用，将打开原始版本。", "Portable update unavailable. Opening the original version."), "Floe Agent");
            return setup ? 1 : null;
        }
    }

    [DllImport("gdi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int AddFontResourceW(string file);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern bool SendNotifyMessageW(IntPtr hwnd, uint message, UIntPtr wParam, IntPtr lParam);

    internal static void Apply(string root, bool system)
    {
        var launcher = Path.Combine(root, "FloeAgent.exe");
        if (!File.Exists(launcher)) throw new IOException();
        var source = Path.Combine(AppContext.BaseDirectory, "Fonts", FontFile);
        var bytes = File.ReadAllBytes(source);
        if (Convert.ToHexString(SHA256.HashData(bytes)) != FontSha) throw new InvalidDataException();
        var folder = system ? Environment.GetFolderPath(Environment.SpecialFolder.Fonts)
            : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"Microsoft\Windows\Fonts");
        if (!Path.IsPathFullyQualified(folder)) throw new IOException();
        var target = Path.Combine(folder, FontFile);
        var hive = system ? Registry.LocalMachine : Registry.CurrentUser;
        var value = system ? FontFile : target;
        using var alias = hive.CreateSubKey(Alias, true);
        using var fonts = hive.CreateSubKey(Fonts, true);
        if (alias.GetValue("") is string old && !string.Equals(old, launcher, StringComparison.OrdinalIgnoreCase)
            && File.Exists(old)) throw new IOException();
        if (fonts.GetValue(FontName) is object previous && !Equals(previous, value)) throw new IOException();
        Directory.CreateDirectory(folder);
        var created = false;
        var registered = false;
        try
        {
            if (!File.Exists(target))
            {
                using var file = new FileStream(target, FileMode.CreateNew, FileAccess.Write, FileShare.None);
                created = true;
                file.Write(bytes);
            }
            else if (Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(target))) != FontSha)
                throw new IOException();
            if (fonts.GetValue(FontName) == null)
            {
                fonts.SetValue(FontName, value);
                registered = true;
            }
            alias.SetValue("", launcher);
        }
        catch
        {
            if (registered && Equals(fonts.GetValue(FontName), value)) fonts.DeleteValue(FontName, false);
            if (created) File.Delete(target);
            throw;
        }
        if (registered && AddFontResourceW(target) > 0)
            SendNotifyMessageW(new IntPtr(0xffff), 0x001D, UIntPtr.Zero, IntPtr.Zero);
    }
}
#endif
