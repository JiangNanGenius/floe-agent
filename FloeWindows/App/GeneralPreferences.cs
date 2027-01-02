// SPDX-License-Identifier: MPL-2.0
using Microsoft.Win32;
using System.Runtime.Versioning;

namespace Floe.Windows;

// Take the snapshot at Save, since model and device changes commit independently.
internal sealed record GeneralChange(string Mode, bool AutoCheck, bool Queue, bool Tray,
    bool Notify, bool Chinese, string Theme, string Search, string Extensions, bool HolidayEffects, string DailyTheme, string AmbientEffects,
    string? PausedExtensions = null)
{
    private void Apply(Preferences target)
    {
        target.DefaultMode = Mode;
        target.AutoCheckUpdates = AutoCheck;
        target.QueueByDefault = Queue;
        target.Tray = Tray;
        target.Notifications = Notify;
        target.Chinese = Chinese;
        target.Theme = Theme;
        target.HolidayEffects = HolidayEffects;
        target.DailyTheme = DailyTheme;
        target.AmbientEffects = AmbientEffects;
        target.SearchEndpoint = Search;
        target.Extensions = Extensions;
        if (PausedExtensions != null) target.PausedExtensions = PausedExtensions;
    }

    internal void Commit(Preferences live, Action<Preferences> persist, ILoginEntry? startup,
        LoginCommand? before, bool enabled)
    {
        var candidate = live.CopyForSettings();
        Apply(candidate);
        if (startup != null && enabled != (before != null))
        {
            var next = enabled ? startup.Command : null;
            if (startup.Read() != before) throw new LoginChanged();
            try
            {
                startup.Write(next);
                if (startup.Read() != next) throw new IOException();
                persist(candidate);
            }
            catch
            {
                // Do not replace an entry concurrently edited by the user or installer.
                try
                {
                    if (startup.Read() == next) startup.Write(before);
                    if (startup.Read() != before) throw new IOException();
                }
                catch { throw new LoginChanged(); }
                throw;
            }
        }
        else persist(candidate);
        Apply(live);
    }

    internal static bool ShouldCheck(Preferences saved, bool manual, long now, bool busy, bool visible)
        => manual || (saved.AutoCheckUpdates && !busy && visible && now - (Floe.Windows.Updates.UpdateOptions.Default.Portable ? saved.PortableLastCheck : saved.LastCheck) >= 86_400_000);
}

internal sealed class LoginChanged : IOException;
internal sealed record LoginCommand(string Value, bool Expand = false);
internal interface ILoginEntry
{
    LoginCommand Command { get; }
    LoginCommand? Read();
    void Write(LoginCommand? command);
}

[SupportedOSPlatform("windows")]
internal sealed class WindowsLoginEntry : ILoginEntry
{
    private const string Key = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private static string Name => Floe.Windows.Updates.UpdateOptions.Default.Portable ? "FloeAgentPortable" : "FloeAgent";
    public LoginCommand Command => new("\"" + Path.Combine(Floe.Windows.Updates.UpdateOptions.Default.InstallRoot,
        Floe.Windows.Updates.UpdateOptions.Default.Portable ? "" : "current", "FloeAgent.exe") + "\" --tray");
    public LoginCommand? Read()
    {
        using var key = Registry.CurrentUser.OpenSubKey(Key);
        if (key == null) return null;
        var value = key.GetValue(Name, null, RegistryValueOptions.DoNotExpandEnvironmentNames);
        if (value == null) return null;
        if (value is not string text) throw new IOException();
        return new(text, key.GetValueKind(Name) == RegistryValueKind.ExpandString);
    }
    public void Write(LoginCommand? command)
    {
        using var key = command == null ? Registry.CurrentUser.OpenSubKey(Key, true) : Registry.CurrentUser.CreateSubKey(Key, true);
        if (key == null) return;
        if (command == null) key.DeleteValue(Name, false);
        else key.SetValue(Name, command.Value, command.Expand ? RegistryValueKind.ExpandString : RegistryValueKind.String);
    }
}
