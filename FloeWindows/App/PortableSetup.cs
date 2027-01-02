// SPDX-License-Identifier: MPL-2.0
#if WINDOWS
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Principal;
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

    internal static bool Registered(string root)
    {
        try
        {
            foreach (var hive in new[] { Registry.CurrentUser, Registry.LocalMachine })
            {
                using var alias = hive.OpenSubKey(Alias);
                using var fonts = hive.OpenSubKey(Fonts);
                if (alias?.GetValue("") is string path &&
                    string.Equals(path, Path.Combine(root, "FloeAgent.exe"), StringComparison.OrdinalIgnoreCase)
                    && fonts?.GetValue(FontName) is string font &&
                    File.Exists(Path.IsPathFullyQualified(font) ? font :
                        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Fonts), font))) return true;
            }
        }
        catch (SystemException) { }
        return false;
    }

    internal static Forms.TaskDialogPage Prompt(bool invitation)
    {
        var user = new Forms.TaskDialogCommandLinkButton(T("安装到当前用户", "Install for me"),
            T("仅为我的 Windows 账户注册", "Only my Windows account")) { ShowShieldIcon = true };
        var all = new Forms.TaskDialogCommandLinkButton(T("为所有用户安装", "Install for everyone"),
            T("请确保所有用户都能访问此文件夹", "Choose this for a shared folder")) { ShowShieldIcon = true };
        var skip = new Forms.TaskDialogCommandLinkButton(T("暂时跳过", "Skip for now"),
            T("不影响基本功能和更新", "Basic features and updates still work"));
        var page = new Forms.TaskDialogPage {
            Caption = T("Floe 绿色版", "Floe portable"),
            Heading = T("建议安装启动入口和中文等宽字体", "Set up the launch shortcut and font"),
            Text = T("注册 Win + R 可用的 FloePortable.exe 并安装 Noto Sans Mono CJK SC。安装需要管理员权限。也可稍后运行 Floe-Portable-Setup.cmd。",
                "Register FloePortable.exe for Win + R and install Noto Sans Mono CJK SC. Installation requires administrator access. You can also run Floe-Portable-Setup.cmd later."),
            Buttons = { user, all, skip },
            AllowCancel = true,
            DefaultButton = skip
        };
        if (invitation) page.Verification = new Forms.TaskDialogVerificationCheckBox(T("不再提醒", "Don’t ask again"), false);
        return page;
    }

    internal static ProcessStartInfo Elevation(bool system, string sid)
    {
        var start = new ProcessStartInfo(Environment.ProcessPath!) {
            UseShellExecute = true, Verb = "runas", WorkingDirectory = AppContext.BaseDirectory
        };
        start.ArgumentList.Add(system ? "--portable-system" : "--portable-user");
        start.ArgumentList.Add(sid);
        return start;
    }

    // Only forward fixed startup modes. Apply and health must run in the
    // exact directory selected by the signed update transaction.
    internal static int? Launch(string[] args, IntPtr owner = default, Action? dismiss = null)
    {
        var child = args is ["--portable-system" or "--portable-user", _];
        if (!child && args is not ([] or ["--tray"] or ["--portable-setup"])) return null;
        var options = UpdateOptions.Default;
        if (!options.Portable) return child ? 1 : null;
        var setup = child || args is ["--portable-setup"];
        try
        {
            if (!child && InstallLayout.PortableLaunchTarget(AppContext.BaseDirectory) is string path)
            {
                var start = new ProcessStartInfo(path) { UseShellExecute = false, WorkingDirectory = Path.GetDirectoryName(path)! };
                foreach (var arg in args) start.ArgumentList.Add(arg);
                using var next = Process.Start(start) ?? throw new IOException();
                return 0;
            }
            if (!setup) return null;
            var title = T("Floe 绿色版初始化", "Floe portable setup");
            using var identity = WindowsIdentity.GetCurrent();
            var sid = identity.User?.Value ?? throw new UnauthorizedAccessException();
            bool system;
            if (child)
            {
                system = args[0] == "--portable-system";
                if (WindowsAccess.IsAdministrator() != true || (!system && sid != args[1]))
                    throw new UnauthorizedAccessException();
                // A command line alone is not an interactive choice.
                if (Forms.MessageBox.Show(system ?
                    T("为这台电脑的所有用户注册绿色版并安装字体？", "Set up Floe portable and install the font for all users?") :
                    T("仅为当前用户注册绿色版并安装字体？", "Set up Floe portable and install the font for this user?"),
                    title, Forms.MessageBoxButtons.OKCancel, Forms.MessageBoxIcon.Question, Forms.MessageBoxDefaultButton.Button2)
                    != Forms.DialogResult.OK) return 0;
            }
            else
            {
                Forms.Application.EnableVisualStyles();
                var page = Prompt(dismiss != null);
                var scope = owner == IntPtr.Zero ? Forms.TaskDialog.ShowDialog(page) : Forms.TaskDialog.ShowDialog(owner, page);
                if (page.Verification?.Checked == true) dismiss?.Invoke();
                if (scope != page.Buttons[0] && scope != page.Buttons[1]) return 0;
                system = scope == page.Buttons[1];
                if (WindowsAccess.IsAdministrator() != true)
                {
                    using var elevated = Process.Start(Elevation(system, sid)) ?? throw new IOException();
                    return 0;
                }
            }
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
