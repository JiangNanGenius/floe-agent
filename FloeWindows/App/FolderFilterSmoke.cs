// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Controls.Presenters;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckFolderFilter(Action<string, Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Link != null || app.Active != null) throw new InvalidOperationException();
        bool zh = prefs.Chinese = Environment.GetEnvironmentVariable("FLOE_TEST_FOLDER_FILTER") == "zh";
        string stage = zh ? "zh-wide" : "en-compact";
        prefs.Notifications = false;
        prefs.Theme = zh ? "Dark" : "Light";
        Program.ApplyTheme(prefs);
        LayoutApp();
        if (OperatingSystem.IsMacOS()) SystemDecorations = Avalonia.Controls.SystemDecorations.None;
        Width = zh ? 1150 : 740;
        Height = 978;
        // Wait for ActualThemeVariantChanged's posted layout before capturing the draft editor.
        await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
        await Task.Delay(220);
        string root = Path.Combine(Path.GetTempPath(), "Studio");
        string attachment = Path.Combine(root, "Keep.txt");
        var owner = db.New(T("项目报价","Project quote"), root, "chat");
        Select(owner, root);
        input.Text = "Draft B";
        await AddPickedFiles([attachment]);
        input.SelectionStart = 2;
        input.SelectionEnd = 5;
        var editor = input;
        bool Safe()
        {
            if (selected != owner) throw new InvalidDataException("Task changed");
            if (project != root) throw new InvalidDataException("Project changed");
            if (editor != input) throw new InvalidDataException("Editor replaced");
            if (input.Text != "Draft B") throw new InvalidDataException("Draft");
            if (input.SelectedText != "aft") throw new InvalidDataException($"Draft selection {input.SelectionStart} {input.SelectionEnd}");
            if (!attachments.SequenceEqual([attachment])) throw new InvalidDataException("Attachment");
            return !db.History(owner.Id).Any() && app.Active == null;
        }
        void Check(bool ok, string label)
        {
            if (!ok) throw new InvalidDataException(label);
            File.AppendAllText(Path.Combine(db.DirectoryPath, "folder.log"), $"PASS {stage} {label}\n");
        }
        async Task Wait(string name, Func<bool> ready)
        {
            for (int i = 0; !ready(); i++)
            {
                if (i > 200) throw new TimeoutException(name);
                await Task.Delay(25);
            }
            await Task.Delay(160);
        }
        static void Keypress(Control control, Key key, KeyModifiers mods = KeyModifiers.None) =>
            control.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = key, KeyModifiers = mods });
        TControl? By<TControl>(string id) where TControl : Control => workspaceBrowser?.GetLogicalDescendants()
            .OfType<TControl>().FirstOrDefault(c => AutomationProperties.GetAutomationId(c) == id);
        TextBox Filter() => By<TextBox>("workspace.files.filter")!;
        ListBox Entries() => By<ListBox>("workspace.entries")!;
        bool Loaded() => By<TextBox>("workspace.files.filter")?.IsEffectivelyVisible == true && Entries().ItemCount == 7;
        bool One(string item) => Entries().ItemCount == 1 && Entries().Items[0] as string == item;
        bool Previewed(string text) => workspaceBrowser!.GetLogicalDescendants().OfType<SelectableTextBlock>()
            .Any(t => t.IsEffectivelyVisible && t.Text == text);

        await Task.Delay(250);
        Check(Safe(), "initial selection and attachment");
        await PressDesktopButton(space);
        await Wait("space files", Loaded);
        Keypress(this, Key.F, KeyModifiers.Control);
        await Wait("space focus", () => Filter().IsFocused);
        var first = Filter();
        Check(AutomationProperties.GetName(first) == T("筛选当前文件夹","Filter This Folder"), "folder accessibility label");
        Check(inSpace && !search.IsVisible, "space Ctrl F focuses current folder only");
        Check(Safe(), "space preserves task draft");
        first.Text = "OnlyInBody";
        await Wait("no matches", () => Entries().ItemCount == 0);
        Check(By<TextBlock>("workspace.status")!.Text == T("没有匹配的文件", "No Matching Files"), "no body or recursive hits");
        capture(stage + "-empty", this);
        first.Text = "Report";
        first.Text = "keep";
        first.Text = "报价";
        await Wait("matching", () => One("报价-Delta.txt"));
        Check(By<Button>("workspace.attach") == null, "detached search never adds a file action");
        capture(stage + "-folder", this);
        var presenter = first.GetVisualDescendants().OfType<TextPresenter>().First();
        presenter.PreeditText = "输";
        Keypress(first, Key.F, KeyModifiers.Control | KeyModifiers.Shift);
        Keypress(first, Key.Escape);
        Keypress(first, Key.Enter);
        Check(first.IsFocused && first.Text == "报价" && !search.IsVisible && Entries().SelectedIndex == -1 && Safe(),
            "preedit does not clear, change focus or select");
        presenter.PreeditText = null;
        Keypress(first, Key.Enter);
        await Wait("matched preview", () => Previewed("Selected item"));
        Check(By<Button>("workspace.attach") == null && Safe(), "Enter previews exact match, no insertion");
        capture(stage + "-preview", this);
        Keypress(this, Key.F, KeyModifiers.Control);
        await Wait("back to filter", () => first.IsFocused);
        Check(first.SelectedText == "报价", "Ctrl F selects prior filter");
        Keypress(first, Key.Escape);
        await Wait("clear folder", Loaded);
        Check(inSpace && first.IsFocused && (zh ? Previewed("Selected item") : Entries().SelectedIndex == -1),
            "first Escape clears in place and preserves visible preview");
        if (zh)
        {
            first.Text = "report";
            await Wait("document filter", () => One("Report.docx"));
            Entries().SelectedIndex = 0;
            await Wait("document preview", () => By<TextBox>("document.value")?.Text == "Report draft");
            var field = By<TextBox>("document.value")!;
            field.Text = "Local edit";
            first.Text = "keep";
            await Wait("edit preserved", () => first.Text == "report");
            Check(One("Report.docx") && field.IsEffectivelyVisible && field.Text == "Local edit",
                "filter cannot hide a dirty Office preview");
            await PressDesktopButton(workspaceBrowser!.GetLogicalDescendants().OfType<Button>()
                .First(b => b.Content as string == "还原"));
        }
        first.Text = "SuBFoLdEr";
        await Wait("directory", () => One("Subfolder/"));
        Check(!Previewed("Selected item"), "hidden previous result loses its preview");
        Entries().SelectedIndex = 0;
        await Wait("open child", () => workspaceBrowser!.GetLogicalDescendants().OfType<Button>()
            .Any(b => b.Content as string == T("打开文件夹", "Open Folder")));
        await PressDesktopButton(workspaceBrowser!.GetLogicalDescendants().OfType<Button>()
            .Single(b => b.Content as string == T("打开文件夹", "Open Folder")));
        await Wait("child names", () => One("OnlyInBody.txt"));
        Check(string.IsNullOrEmpty(first.Text), "navigation clears filter and keeps folder ownership");
        Keypress(this, Key.Escape);
        await Wait("task again", () => !OnPage && workspaceBrowser == null && input.IsFocused);
        Check(Safe(), "task focus, text, selection and file restored");

        Keypress(input, Key.D0, KeyModifiers.Control | KeyModifiers.Alt);
        await Wait("inspector", Loaded);
        var current = Filter();
        first.Text = "obsolete";
        await Task.Delay(150);
        Check(Loaded() && string.IsNullOrEmpty(current.Text) && Safe(), "old filter cannot update new inspector");
        if (zh)
        {
            input.Focus();
            Keypress(input, Key.F, KeyModifiers.Control);
            await Wait("find conversation", () => this.GetVisualDescendants().OfType<TextBox>().Any(
                t => t.IsFocused && AutomationProperties.GetName(t) == "会话内查找"));
            var find = this.GetVisualDescendants().OfType<TextBox>().Single(t => t.IsFocused);
            Keypress(find, Key.Escape);
            Check(!current.IsFocused && !search.IsVisible, "split conversation keeps its own Ctrl F");
        }
        current.Focus();
        current.Text = "DeLtA";
        await Wait("match in inspector", () => One("报价-Delta.txt"));
        Keypress(current, Key.F, KeyModifiers.Control);
        Check(current.IsFocused && current.SelectedText == "DeLtA", "focused inspector uses its own filter");
        Keypress(current, Key.Down);
        await Wait("matched file", () => By<Button>("workspace.attach") != null);
        Check(Previewed("Selected item") && Safe(), "Down selects filtered file, draft is untouched");
        var stale = By<Button>("workspace.attach")!;
        Keypress(this, Key.F, KeyModifiers.Control);
        await Wait("preview to filter", () => current.IsFocused);
        stale.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Check(workspaceBrowser != null && Safe(), "old attachment action ignored after compact preview closes");
        current.Text = "report";
        await Wait("office hit", () => One("Report.docx"));
        Entries().SelectedIndex = 0;
        await Wait("office edit", () => By<TextBox>("document.value")?.Text == "Report draft");
        var edit = By<TextBox>("document.value")!;
        edit.Text = "Unsaved Office";
        edit.Focus();
        Keypress(edit, Key.F, KeyModifiers.Control);
        await Task.Delay(180);
        Check(edit.IsEffectivelyVisible && edit.Text == "Unsaved Office" && !current.IsEffectivelyVisible &&
            By<TextBlock>("workspace.status")!.Text == T("请先另存或还原文档修改。", "Save a copy or reset your document edits first."),
            "unsaved Office edits block keyboard return");
        await PressDesktopButton(workspaceBrowser!.GetLogicalDescendants().OfType<Button>()
            .First(b => b.Content as string == T("还原","Reset")));
        // Reset disables itself. Send Ctrl+F from the actual document field,
        // since an unfocused split follows the conversation shortcut.
        await Wait("reset value", () => edit.Text == "Report draft");
        Check(edit.Focus() && edit.IsFocused && workspaceBrowser!.IsKeyboardFocusWithin,
            "reset document can take keyboard focus");
        Keypress(edit, Key.F, KeyModifiers.Control);
        await Wait("after reset", () => current.IsFocused);
        capture(stage + "-task-filter", this);
        Keypress(current, Key.F, KeyModifiers.Control | KeyModifiers.Shift);
        Check(search.IsVisible && search.IsFocused, "Ctrl Shift F still searches tasks");
        Keypress(search, Key.Escape);
        current.Focus();
        Keypress(current, Key.Escape);
        await Wait("clear inspector", Loaded);
        Keypress(current, Key.Escape);
        await Wait("return from inspector", () => !OnPage && workspaceBrowser == null && input.IsFocused);
        Check(Safe() && findInFolder == null, "Escape returns to original composer with draft and attachment");
    }
}
#endif
