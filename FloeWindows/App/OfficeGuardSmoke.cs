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
            .First(b => AutomationProperties.GetName(b)==name || AutomationProperties.GetAutomationId(b)==name || b.Content as string==name);
        var other = Path.Combine(Path.GetTempPath(),"Beta");
        string copy = T("Report - 副本.docx","Report - Copy.docx");
        const string renamed = "Studio North";
        if (phase == "reopen")
        {
            Check(selected?.Title == "Plan A" && input.Text == prompt && input.SelectedText == prompt[1..3] &&
                attachments.SequenceEqual([keep]),"draft and attachment survive restart");
            Check(!db.Load().QueueByDefault && WorkspaceLabel(root) == renamed,
                "saved preference and display name survive restart");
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

        async Task ExerciseDialog(bool settings, bool commit)
        {
            string action = (settings ? "settings" : "rename") + (commit ? "-save" : "-cancel");
            if (settings) await PressDesktopButton(By(this,"sidebar.settings"));
            else
            {
                var row = By(projects,"Studio");
                await PressDesktopButton(By(projects,T("项目操作 · Studio","Project actions · Studio")));
                await Wait("open project actions", () => row.ContextMenu?.IsOpen == true);
                var menu = row.ContextMenu!;
                var item = menu.Items.OfType<MenuItem>().Single(x => (string?)x.Header == T("重命名项目","Rename project"));
                menu.Close();
                item.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
            }
            await Wait("dialog", () => OwnedWindows.Count == 1);
            var modal = OwnedWindows.Single();
            Check(!modal.ShowActivated, action+" opens without requesting foreground");
            if (settings)
            {
                var duringRun = modal.GetLogicalDescendants().OfType<ComboBox>()
                    .Single(c => c.Items.Contains(T("立即追加","Steer now")));
                duringRun.SelectedIndex = 1;
            }
            else modal.GetLogicalDescendants().OfType<TextBox>().Single().Text = renamed;
            await Task.Delay(180);
            if (commit) await PressDesktopButton(By(modal,T("保存","Save")));
            else modal.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = Key.Escape });
            await Wait("dialog dismissed", () => OwnedWindows.Count == 0);
            await Task.Delay(260);
            Check(settings ? db.Load().QueueByDefault == !commit :
                WorkspaceLabel(root) == (commit ? renamed : "Studio"), action+" respects user choice");
            capture(stage+"-"+action,this);
            if (!Safe() || !inSpace || spaceTools || spaceRoot != root || source != Find<TextBox>("document.value") ||
                source.Text != "Edited once" || Find<Button>("document.save")?.IsEffectivelyEnabled != true)
            {
                failures.Add(action);
                File.AppendAllText(Path.Combine(db.DirectoryPath,phase+".log"), $"FAIL {stage} {action} lost edits\n");
                await OpenDirty();
                source = Find<TextBox>("document.value")!;
                return;
            }
            Check(source.SelectedText == "dite", action+" preserves original document selection");
            if (!source.IsFocused)
            {
                failures.Add(action+"-focus");
                File.AppendAllText(Path.Combine(db.DirectoryPath,phase+".log"), $"FAIL {stage} {action} lost focus\n");
                source.Focus();
            }
            else Check(source.IsFocused, action+" returns focus to the same field");
            if (!settings && commit)
                Check(AutomationProperties.GetName(By(this,"space.roots")) == renamed &&
                    By(projects,renamed).IsEffectivelyVisible, "new display name on page and sidebar");
        }
        foreach (bool settings in new[] { true, false })
        {
            await ExerciseDialog(settings,false);
            await ExerciseDialog(settings,true);
        }
        if (failures.Count > 0) throw new InvalidDataException("dirty dialogs: "+string.Join(",",failures));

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
            Check(DocumentBlocksQuit() && Safe() && source.Text == "Edited once" &&
                File.ReadAllBytes(original).SequenceEqual(changed), "failed Office copy blocks exit");
        }
        finally { File.WriteAllBytes(original,bytes); }
        await PressDesktopButton(save);
        await Wait("automatic copy", () => Find<TextBox>("document.value")?.Text == "Edited once" &&
            List().SelectedItem as string == copy);
        capture(stage+"-verified",this);
        Check(Safe() && !DocumentBlocksQuit(), "copy verified in the original folder");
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

        // The same browser is also hosted in a conversation's inspector.
        RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = Key.D0,
            KeyModifiers = KeyModifiers.Control | KeyModifiers.Alt });
        await Wait("inspector files", () => Loaded("Report.docx"));
        await Preview("Report.docx");
        var inspectorField = Find<TextBox>("document.value")!;
        inspectorField.Text = "Inspector only";
        inspectorField.Focus();
        inspectorField.SelectionStart = 1;
        inspectorField.SelectionEnd = 5;
        bool InInspector() => Safe() && !OnPage && inspectorField == Find<TextBox>("document.value") &&
            inspectorField.IsFocused && inspectorField.Text == "Inspector only" && inspectorField.SelectedText == "nspe";
        foreach (bool archive in new [] {false,true})
        {
            await PressDesktopButton(By(this,"sidebar.settings"));
            await Wait("inspector settings", () => OwnedWindows.Count == 1);
            var modal = OwnedWindows.Single();
            if (archive)
            {
                await PressDesktopButton(By(modal,T("数据与存储","Data and storage")));
                await PressDesktopButton(By(modal,"settings.archive"));
            }
            else await PressDesktopButton(By(modal,T("保存","Save")));
            await Wait("close inspector settings", () => OwnedWindows.Count == 0);
            await Wait("keep inspector field", InInspector);
            Check(InInspector(), archive ? "archive navigation respects pending edits" : "inspector keeps editor on settings save");
            capture(stage + (archive ? "-archive" : "-inspector"),this);
        }
        // Rebuilding after a root disappears must never restore an old editor
        // against another project. Restore the fixture before host readback.
        var displaced = root+"-displaced";
        Directory.Move(root,displaced);
        try
        {
            LayoutApp();
            await Task.Delay(160);
            Check(workspaceBrowser == null && TopLevel.GetTopLevel(inspectorField) == null, "missing root drops the editor");
        }
        finally { Directory.Move(displaced,root); }
    }
}
#endif
