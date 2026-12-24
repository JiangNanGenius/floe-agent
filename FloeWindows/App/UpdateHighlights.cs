// SPDX-License-Identifier: MPL-2.0
using System.Text;
using Avalonia.Automation;
using Avalonia.Input;
using Floe.Windows.Updates;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    // The feed carries one plain string, sometimes already bilingual. Preserve
    // its order and language. Never pass it to a markdown or link renderer.
    private static string ReleaseText(string? notes)
    {
        if (string.IsNullOrEmpty(notes)) return "";
        const int limit = 4096;
        var text = new StringBuilder();
        int end = Math.Min(notes.Length,limit);
        if (char.IsHighSurrogate(notes[end-1])) end--;
        foreach (var rune in notes.AsSpan(0,end).EnumerateRunes())
        {
            int c = rune.Value;
            if (c == '\n' || c == '\r') text.Append((char)c);
            else if (c == '\t') text.Append(' ');
            else if (!(Rune.IsControl(rune) || c is 0x061C or 0x200E or 0x200F or
                >= 0x202A and <= 0x202E or >= 0x2066 and <= 0x2069)) text.Append(rune.ToString());
        }
        var value = text.ToString().ReplaceLineEndings("\n").Trim();
        return value.Length != 0 && notes.Length > limit ? value + "…" : value;
    }

    private Window UpdateConfirmation(string version, string? notes)
    {
        string title = T("发现新版本", "Update available");
        string prompt = T($"安装 {version} 并重启？", $"Install {version} and restart?");
        string summary = ReleaseText(notes);
        if (summary.Length == 0) return ConfirmationWindow(title, prompt);

        var layout = GridOf("*","Auto,*,Auto");
        layout.Margin = new(22);
        var window = Dialog(title, new Border(), Width < 800 ? 390 : 510, 390);
        window.MinHeight = 300;
        window.Content = layout;
        Place(layout, Text(T("更新亮点","What’s New"),19,true));
        var body = new StackPanel { Spacing = 10 };
        string[] lines = summary.Split('\n',StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries);
        if (lines.Length > 1 && lines[0].Length <= 78 && !lines[0].StartsWith('-') && !lines[0].StartsWith('•'))
        {
            body.Children.Add(Text(lines[0],16,true));
            summary = string.Join("\n",lines.Skip(1));
        }
        body.Children.Add(Plain(summary));
        var scroll = Place(layout,new ScrollViewer { Content=body, Margin=new(0,14), Focusable=true },0,1);
        AutomationProperties.SetAutomationId(scroll,"update.notes");
        var footer = Place(layout, new StackPanel { Spacing=12 },0,2);
        footer.Children.Add(Text(prompt,15,true));
        var buttons = Row(Do(T("取消","Cancel"),()=>window.Close(false)),
                          Do(T("确认","Confirm"),()=>window.Close(true),true));
        buttons.HorizontalAlignment=HorizontalAlignment.Right;
        footer.Children.Add(buttons);
        return window;
    }

    private async Task<bool> ConfirmUpdate(Updater updater, FeedRelease offer, CancellationToken limit, Func<bool> busy)
    {
        bool Current() => !limit.IsCancellationRequested && !closing && !Exiting &&
            !updating && !busy() && updater.IsPending(offer);
        if (!Current() || !updater.IsApplicable(offer)) return false;
        var window = UpdateConfirmation(offer.Version,offer.Notes);
        if (Program.Smoke) window.ShowActivated=false;
        window.KeyDown += (_,e) =>
        {
            if (e.Key == Key.Escape) { e.Handled=true; window.Close(false); }
        };
        var watch = new DispatcherTimer { Interval=TimeSpan.FromMilliseconds(250) };
        watch.Tick += (_,_) =>
        {
            if (window.IsVisible && !Current()) window.Close(false);
        };
        watch.Start();
        try
        {
            return await window.ShowDialog<bool>(this) && Current() && updater.IsApplicable(offer);
        }
        finally { watch.Stop(); }
    }
}
