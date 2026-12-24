// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Interactivity;
using Avalonia.Input;
using Avalonia.LogicalTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckOfficeGuard(Action<string,Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Active != null || app.Link != null) throw new InvalidOperationException();
        bool zh = prefs.Chinese = Environment.GetEnvironmentVariable("FLOE_TEST_OFFICE_GUARD") == "zh";
        string phase = Environment.GetEnvironmentVariable("FLOE_GUARD_PHASE")!;
        string stage = zh ? "zh-wide" : "en-compact";
        prefs.Notifications = false;
        prefs.Theme = zh ? "Light" : "Dark";
        Program.ApplyTheme(prefs);
        LayoutApp();
        if (OperatingSystem.IsMacOS()) SystemDecorations = Avalonia.Controls.SystemDecorations.None;
        Width = zh ? 1150 : 740;
        Height = 978;
        await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
        await Task.Delay(300);
        string root = Path.Combine(Path.GetTempPath(), "Studio");
        string keep = Path.Combine(root,"Keep.txt");
        string prompt = T("对照两份资料", "Compare the drafts");
        void Check(bool ok, string label)
        {
            if (!ok) throw new InvalidDataException(label);
            File.AppendAllText(Path.Combine(db.DirectoryPath,phase+".log"), $"PASS {stage} {label}\n");
        }
        async Task Wait(string name, Func<bool> ready)
        {
            for (int i=0; !ready(); i++)
            {
                if (i > 220) throw new TimeoutException(name);
                await Task.Delay(25);
            }
            await Task.Delay(140);
        }
        TControl? Find<TControl>(string name) where TControl : Control => workspaceBrowser?.GetLogicalDescendants()
            .OfType<TControl>().FirstOrDefault(t => AutomationProperties.GetAutomationId(t) == name);
        ListBox List() => Find<ListBox>("workspace.entries")!;
        bool Loaded(string name) => Find<ListBox>("workspace.entries") is { IsEffectivelyVisible:true } list && list.Items.Contains(name);
        async Task Preview(string file)
        {
            List().SelectedIndex = List().Items.IndexOf(file);
            await Wait(file, () => Find<TextBox>("document.value")?.IsEffectivelyVisible == true);
        }
        Button By(Control parent,string name) => parent.GetLogicalDescendants().OfType<Button>()
            .First(b => AutomationProperties.GetName(b)==name || AutomationProperties.GetAutomationId(b)==name);
        var other = Path.Combine(Path.GetTempPath(),"Beta");
        string copy = T("Report - 副本.docx","Report - Copy.docx");
        if (phase == "reopen")
        {
            Check(selected?.Title == "Plan A" && input.Text == prompt && input.SelectedText == prompt[1..3] &&
                attachments.SequenceEqual([keep]),"draft and attachment survive restart");
            capture(stage+"-reopened",this);
            await ShowSpace(root);
            await Wait("reopen folder", () => Loaded(copy));
            await Preview(copy);
            Check(Find<TextBox>("document.value")?.Text == "Edited once" &&
                Find<Button>("document.save")?.IsEnabled == false, "reopened copy has only the saved edit");
            capture(stage+"-reopened-copy",this);
            return;
        }
        var b = db.New("Plan B",other,"chat");
        var a = db.New("Plan A",root,"chat");
        Select(b,other);
        Select(a,root);
        folded.Remove(other);
        LoadThreads();
        input.Text = prompt;
        await AddPickedFiles([keep]);
        input.SelectionStart = 1;
        input.SelectionEnd = 3;
        await Task.Delay(420);
        bool Safe() => selected?.Id == a.Id && project == root && input.Text == prompt &&
            input.SelectedText == prompt[1..3] && attachments.SequenceEqual([keep]) && app.Active == null;
        async Task OpenDirty()
        {
            if (!inSpace || spaceTools || spaceRoot != root)
                await ShowSpace(root);
            await Wait("space files", () => Loaded("Report.docx"));
            await Preview("Report.docx");
            var editor = Find<TextBox>("document.value")!;
            Check(editor.Text == "Report draft" && Safe(),"original and chat intact");
            editor.Text = "Edited once";
            editor.Focus();
            editor.SelectionStart = 1;
            editor.SelectionEnd = 5;
            await Wait("dirty", () => Find<Button>("document.save")?.IsEffectivelyEnabled == true);
        }
        async Task SwitchProject()
        {
            var button = By(this,"space.roots");
            await PressDesktopButton(button);
            var menu = (MenuFlyout)button.Flyout!;
            await Wait("open roots",()=>menu.IsOpen);
            var item = menu.Items.OfType<MenuItem>().Single(x=>(string?)x.Header=="Beta");
            menu.Hide();
            item.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        }
        async Task TryLeave(string scenario)
        {
            switch (scenario)
            {
                case "tools":
                    var tools = By(this,"space.tools");
                    tools.Focus();
                    await PressDesktopButton(tools);
                    break;
                case "shortcut": RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = Key.Tab,
                    KeyModifiers = KeyModifiers.Control }); break;
                case "project": await SwitchProject(); break;
                case "task": await PressDesktopButton(By(projects,"Plan B")); break;
                default: throw new InvalidOperationException();
            }
            await Task.Delay(280);
        }
        string original = Path.Combine(root,"Report.docx");
        var bytes = File.ReadAllBytes(original);
        await OpenDirty();
        var source = Find<TextBox>("document.value")!;
        var failures = new List<string>();
        foreach (var action in new [] { "tools","shortcut","project","task" })
        {
            await TryLeave(action);
            bool retained = Safe() && inSpace && !spaceTools && spaceRoot == root && source == Find<TextBox>("document.value")
                && source.Text == "Edited once" && Find<Button>("document.save")?.IsEffectivelyEnabled == true;
            capture(stage+"-"+action,this);
            if (!retained)
            {
                failures.Add(action);
                File.AppendAllText(Path.Combine(db.DirectoryPath,phase+".log"), $"FAIL {stage} {action} lost edits\n");
                if (selected?.Id != a.Id) Select(a,root);
                await OpenDirty();
                source = Find<TextBox>("document.value")!;
            }
            else
            {
                Check(retained, action+" keeps dirty document and draft");
                Check(source.IsFocused && source.SelectedText == "dite",action+" returns to the edited selection");
            }
        }
        Check(failures.Count == 0, failures.Count == 0 ? "all four navigation paths protected" :
            "dirty navigation: "+string.Join(",",failures));

        foreach (var nav in new[] { remoteFilter, space, creative, By(projects,"Beta") })
        {
            nav.Focus();
            await PressDesktopButton(nav);
            await Task.Delay(160);
            Check(Safe() && source.IsFocused && source.SelectedText == "dite" && source.Text == "Edited once" && spaceRoot == root,
                "sidebar retains edit: "+AutomationProperties.GetName(nav));
        }
        RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = Key.Escape });
        await Task.Delay(180);
        Check(Safe() && source.IsFocused && source.SelectedText == "dite" && source.Text == "Edited once" && spaceRoot == root,
            "Escape leaves the edit recoverable");
        Check(File.ReadAllBytes(original).SequenceEqual(bytes), "navigation did not write to original");
        var save = Find<Button>("document.save")!;
        try
        {
            var changed = bytes.ToArray();
            changed[^1] ^= 1;
            File.WriteAllBytes(original,changed);
            await PressDesktopButton(save);
            await Wait("failed save", () => save.IsEffectivelyEnabled &&
                Find<TextBlock>("document.status")?.Text == T("原件已变化，请重新打开。","Source changed. Reopen it."));
            await TryLeave("tools");
            Check(Safe() && source.Text == "Edited once" && source.IsFocused && !File.Exists(Path.Combine(root,copy)) &&
                File.ReadAllBytes(original).SequenceEqual(changed),
                "conflict keeps editor and draft, no copy created");
            capture(stage+"-conflict",this);
        }
        finally { File.WriteAllBytes(original,bytes); }
        await PressDesktopButton(save);
        await Wait("automatic copy", () => Find<TextBox>("document.value")?.Text == "Edited once" &&
            List().SelectedItem as string == copy);
        capture(stage+"-verified",this);
        Check(Safe(), "copy verified in the original folder");
        await TryLeave("tools");
        Check(spaceTools && Safe(),"tools usable after save");
        await TryLeave("shortcut");
        await Wait("back to files",()=>Loaded(copy));
        List().SelectedIndex = List().Items.IndexOf(copy);
        await Wait("read verified", () => Find<TextBox>("document.value")?.Text == "Edited once");
        Check(Safe(), "copy content reappears after switching back");
        var copyField = Find<TextBox>("document.value")!;
        copyField.Text = "Never save";
        await TryLeave("project");
        Check(spaceRoot == root && copyField.Text == "Never save" && Safe(),"modified copy also protected");
        var reset = workspaceBrowser!.GetLogicalDescendants().OfType<Button>()
            .Single(button=>button.Content as string == T("还原","Reset"));
        await PressDesktopButton(reset);
        await Wait("reset copy", () => copyField.Text == "Edited once");
        await TryLeave("project");
        await Wait("other project",()=>spaceRoot == other && Loaded("Report.docx"));
        Check(Safe(),"project change usable after save");
        await TryLeave("task");
        Check(selected?.Id == b.Id && string.IsNullOrEmpty(input.Text) && attachments.Count == 0,"task change stays isolated");
        await PressDesktopButton(By(projects,"Plan A"));
        await Wait("draft restored",Safe);
        Check(Safe() && FlushDraft(),"return keeps original selection and attachment");
    }
}
#endif
