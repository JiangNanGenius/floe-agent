// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckOfficeCopy(Action<string,Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Active != null || app.Link != null) throw new InvalidOperationException();
        bool zh = prefs.Chinese = Environment.GetEnvironmentVariable("FLOE_TEST_OFFICE_COPY") == "zh";
        string phase = Environment.GetEnvironmentVariable("FLOE_COPY_PHASE")!;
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
        Button? Btn(string name) => Find<Button>("workspace."+name);
        Task Press(string name) => PressDesktopButton(Btn(name)!);
        bool Loaded(string name) => Find<ListBox>("workspace.entries") is { IsEffectivelyVisible:true } list && list.Items.Contains(name);
        async Task Open()
        {
            await ChooseInspectorAction("files");
            await Wait("root", () => Loaded("Report.docx"));
        }
        string? Status() => Find<TextBlock>("workspace.status")?.Text;
        async Task Preview(string file)
        {
            List().SelectedIndex = List().Items.IndexOf(file);
            await Wait(file, () => Find<TextBox>("document.value")?.IsEffectivelyVisible == true);
        }
        string suffix = T("副本","Copy");
        var examples = new[] { ("Report.docx","Report draft","Report - "+suffix+" 2.docx"),
            ("Costs.xlsx","Cost draft","Costs - "+suffix+".xlsx"),
            ("Plan.pptx","Plan draft","Plan - "+suffix+".pptx") };
        string expected = prompt;
        string Value() => Find<TextBox>("document.value")?.Text ?? "";
        string Name() => Find<TextBlock>("workspace.filename")?.Text ?? "";
        bool Safe() => input.Text == expected && input.SelectedText == prompt[1..3] && attachments.SequenceEqual([keep]) &&
            app.Active == null && app.Pending == null;
        if (phase == "stage")
        {
            var task = db.New(T("核对文档","Review documents"),root,"chat");
            Select(task,root);
            input.Text = prompt;
            await AddPickedFiles([keep]);
            input.SelectionStart = 1;
            input.SelectionEnd = 3;
            await Task.Delay(450);
        }
        foreach (var (file,original,copy) in examples)
        {
            var updated = "Reviewed " + Path.GetFileNameWithoutExtension(file);
            string extra = "\n\n" + copy + "\n\n> " + updated;
            if (phase == "reopen") { expected += extra; continue; }
            await Open();
            var filter = Find<TextBox>("workspace.files.filter")!;
            filter.Text = file == "Report.docx" ? file : Path.GetFileNameWithoutExtension(file);
            await Wait("filtered", () => List().ItemCount == 1 && Loaded(file));
            await Preview(file);
            var field = Find<TextBox>("document.value")!;
            Check(field.Text == original && Safe(),file+" starts on original");
            field.Text = updated;
            var save = Find<Button>("document.save")!;
            await Wait("edit", () => save.IsEffectivelyEnabled);
            if (file == "Report.docx")
            {
                await Press("refresh");
                Check(Value() == updated && Name() == file && Safe(),"dirty edit survives refresh");
                string path = Path.Combine(root,file);
                var bytes = File.ReadAllBytes(path);
                try
                {
                    var different = bytes.ToArray();
                    different[^1] ^= 1;
                    File.WriteAllBytes(path,different);
                    await PressDesktopButton(save);
                    await Wait("conflict", () => save.IsEffectivelyEnabled &&
                        Find<TextBlock>("document.status")?.Text == T("原件已变化，请重新打开。","Source changed. Reopen it."));
                    Check(Value() == updated && Safe() && !File.Exists(Path.Combine(root,copy)),
                        "conflicting source leaves edits retryable");
                    capture(stage+"-conflict",this);
                }
                finally { File.WriteAllBytes(path,bytes); }
            }
            await PressDesktopButton(save);
            await Wait("follow "+copy, () => Name() == copy && Value() == updated && List().SelectedItem as string == copy);
            save.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Check(Find<Button>("document.save")?.IsEnabled == false && Safe() &&
                Status()?.StartsWith(T("已另存并核对","Saved and verified")) == true,
                copy+" verified and selected without touching draft");
            Check((filter.Text ?? "") == (file == "Report.docx" ? "" : Path.GetFileNameWithoutExtension(file)),
                "keep matching filter, clear only when hiding copy");
            capture(stage+"-"+Path.GetExtension(file)[1..],this);
            if (file == "Report.docx")
            {
                await Press(zh ? "back" : "done");
                await Wait("back to copy", () => Loaded(copy));
                Check(List().SelectedItem as string == copy && Safe(), "return selects the verified sibling");
                int index = List().Items.IndexOf(copy);
                List().SelectedIndex = -1;
                List().SelectedIndex = index;
                await Wait("open again", () => Name() == copy && Value() == updated);
            }
            await Press("quote");
            await Wait("quoted", () => workspaceBrowser == null);
            expected += extra;
            Check(Safe(),file+" quotes the new name and new content");
            capture(stage+"-quoted-"+Path.GetExtension(file)[1..],this);
        }
        if (phase == "reopen")
        {
            Check(Safe(), "three copy quotes persist without any resubmission");
            await Open();
            await Preview(examples[0].Item3);
            Check(Value() == "Reviewed Report" && Safe(), "copy reopens after process restart");
            capture(stage+"-reopened",this);
            if (zh)
            {
                HideInspector();
                await CheckOfficeNavigation(capture, PressDesktopButton, Check, Wait,
                    (control,label) => control.GetLogicalDescendants().OfType<Button>()
                        .First(b => AutomationProperties.GetName(b) == label || b.Content as string == label));
                Check(db.ReadDrafts().Any(d => d.Text == expected), "home save preserves project draft");
            }
            return;
        }
        await Open();
        await Preview("Race.docx");
        var browser = List();
        string race = "Race - "+suffix+".docx";
        var source = Path.Combine(root,"Race.docx");
        var target = Path.Combine(root,race);
        bool replaced = false;
        // Inject a different valid document during the list refresh, after verified publication.
        browser.PropertyChanged += (_,e) =>
        {
            if (replaced || e.Property != ListBox.ItemsSourceProperty || !File.Exists(target)) return;
            File.Copy(source,target,true);
            replaced = true;
        };
        Find<TextBox>("document.value")!.Text = "Pending";
        browser.SelectedIndex = browser.Items.IndexOf("Report.docx");
        Check(Name() == "Race.docx" && Value() == "Pending" && browser.SelectedItem as string == "Race.docx" && Safe(),
            "row change does not replace dirty preview");
        await PressDesktopButton(Find<Button>("document.save")!);
        await Wait("replaced", () => replaced && Status()?.StartsWith(T("已另存，未能重新核对","Saved, but could not reopen and verify")) == true);
        Check(Find<TextBox>("document.value") == null && Btn("quote") == null && Safe(),
            "no stale quote or edited body after replacement");
        capture(stage+"-replaced",this);
    }
}
#endif
