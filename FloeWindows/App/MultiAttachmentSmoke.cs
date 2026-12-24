// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckMultiAttachments(int port, Action<string, Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Active != null || app.Link != null) throw new InvalidOperationException();
        bool zh = prefs.Chinese = Environment.GetEnvironmentVariable("FLOE_MULTI_LANGUAGE") == "zh";
        string phase = Environment.GetEnvironmentVariable("FLOE_MULTI_PHASE")!;
        string stage = zh ? "zh-wide" : "en-compact";
        prefs.Notifications = false;
        prefs.Models.Add(new("fixture", "Studio", $"http://127.0.0.1:{port}/v1", "fixture", "chat"));
        prefs.Selected = "fixture";
        prefs.Theme = zh ? "Light" : "Dark";
        Program.ApplyTheme(prefs);
        LayoutApp();
        if (OperatingSystem.IsMacOS()) SystemDecorations = Avalonia.Controls.SystemDecorations.None;
        Width = zh ? 1150 : 740;
        Height = 978;
        await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
        await Task.Delay(250);
        string root = Path.Combine(Path.GetTempPath(), "Studio");
        const string a = "A-quote.txt", b = "B-note.md", c = "C-quote.txt", keep = "Keep.txt";
        string prompt = T("核对两份报价", "Review both quotes");
        string PathOf(string name) => Path.Combine(root,name);
        var expected = new[] { keep,a,c }.Select(PathOf).ToArray();
        void Check(bool ok, string label)
        {
            if (!ok) throw new InvalidDataException(label);
            File.AppendAllText(Path.Combine(db.DirectoryPath,phase+".log"), $"PASS {stage} {label}\n");
        }
        async Task Wait(string name, Func<bool> ready)
        {
            for (int i = 0; !ready(); i++)
            {
                if (i > 280) throw new TimeoutException(name);
                await Task.Delay(25);
            }
            await Task.Delay(140);
        }
        if (phase == "send")
        {
            Check(selected?.Root == root && input.Text == prompt && input.SelectedText == prompt[1..3] &&
                attachments.SequenceEqual(expected), "draft selection and exact file list persisted");
            capture(stage+"-restored",this);
            File.WriteAllText(PathOf(c),"CHANGED-MARKER");
            await PressDesktopButton(send);
            await Wait("version rejected", () => !preparing && status.Text?.Contains("8 MB") == true);
            Check(app.Active == null && !db.History(selected!.Id).Any() && input.Text == prompt &&
                attachments.SequenceEqual(expected), "changed attachment prevents the entire send");
            File.WriteAllText(PathOf(c),"LAST-MARKER");
            await PressDesktopButton(send);
            await Wait("confirmed send", () => app.Active == null && db.DisplayHistory(selected!.Id)
                .Any(m => m.Content == "Selection received."));
            var first = db.DisplayHistory(selected!.Id).First();
            Check(first.Attachments?.Names.SequenceEqual([keep,a,c]) == true && !first.Content.Contains("-MARKER") &&
                input.Text == "" && attachments.Count == 0, "one explicit send, correct summary without hidden file text");
            capture(stage+"-sent",this);
            return;
        }

        var task = db.New(T("项目报价", "Project quotes"), root, "chat");
        Select(task, root);
        input.Text = prompt;
        await AddPickedFiles([PathOf(keep)]);
        input.SelectionStart = 1;
        input.SelectionEnd = 3;
        var editor = input;
        bool Safe() => selected == task && input == editor && input.Text == prompt && input.SelectedText == prompt[1..3] &&
            attachments.SequenceEqual([PathOf(keep)]) && app.Active == null && !db.History(task.Id).Any();
        TControl? Id<TControl>(string name) where TControl : Control => workspaceBrowser?.GetLogicalDescendants()
            .OfType<TControl>().FirstOrDefault(t => AutomationProperties.GetAutomationId(t) == "workspace."+name);
        ListBox List() => Id<ListBox>("entries")!;
        TextBox Filter() => Id<TextBox>("files.filter")!;
        Button? Btn(string name) => Id<Button>(name);
        Button? Add() => Btn("selection.attach");
        Task Press(string name) => PressDesktopButton(Btn(name)!);
        bool Loaded() => Id<ListBox>("entries")?.Items.Contains(a) == true && Filter().IsEffectivelyVisible;
        string[] SelectedNames() => List().Selection.SelectedIndexes.Order().Select(i => (string)List().Items[i]!).ToArray();
        async Task Click(string name, KeyModifiers mods = KeyModifiers.None)
        {
            var list = List();
            int index = list.Items.IndexOf(name);
            if (index < 0) throw new InvalidDataException("Missing item "+name);
            list.ScrollIntoView(index);
            await Task.Delay(120);
            var item = (ListBoxItem)list.ContainerFromIndex(index)!;
            var point = item.TranslatePoint(new Rect(item.Bounds.Size).Center,this)!.Value;
            var hit = this.InputHitTest(point);
            if (hit != item && !item.GetVisualDescendants().Any(x => x == hit)) throw new InvalidDataException("Missed "+name);
            using var pointer = new Pointer(Avalonia.Input.Pointer.GetNextFreeId(),PointerType.Mouse,true);
            var raw = mods == KeyModifiers.Control ? RawInputModifiers.Control :
                mods == KeyModifiers.Shift ? RawInputModifiers.Shift : RawInputModifiers.None;
            item.RaiseEvent(new PointerPressedEventArgs(item,pointer,this,point,1,
                new PointerPointProperties(raw|RawInputModifiers.LeftMouseButton,PointerUpdateKind.LeftButtonPressed),mods));
            item.RaiseEvent(new PointerReleasedEventArgs(item,pointer,this,point,2,
                new PointerPointProperties(raw,PointerUpdateKind.LeftButtonReleased),mods,MouseButton.Left));
            await Task.Delay(150);
        }
        async Task Ready() => await Wait("attach available", () => Add()?.IsEffectivelyEnabled == true);
        static void Stale(Button button) => button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));

        await PressDesktopButton(space);
        await Wait("space", Loaded);
        Check(Btn("select")?.IsEffectivelyVisible == false && Add() == null && Safe(), "no batch attachment in detached Space");
        ReturnToTask();
        await Task.Delay(170);
        await ChooseInspectorAction("files");
        await Wait("files", Loaded);
        await Press("select");
        await Click(a, KeyModifiers.Control);
        await Click(c, KeyModifiers.Shift);
        await Ready();
        Check(SelectedNames().SequenceEqual([a,b,c]) && Safe(), "Ctrl and Shift range without attaching");
        capture(stage+"-range",this);
        var old = Add()!;
        Filter().Text = "quote";
        await Wait("filter", () => List().ItemCount == 2 && Add() != null);
        Stale(old);
        Check(SelectedNames().SequenceEqual([a,c]) && Safe(), "filter drops hidden selection and fences stale add");
        capture(stage+"-filtered",this);
        Filter().Clear();
        await Wait("clear", () => List().Items.Contains(b) && Add() != null);
        Check(SelectedNames().SequenceEqual([a,c]), "clear cannot revive hidden items");
        await Press("selection.cancel");
        await Click("Child/",KeyModifiers.Control);
        Check(Add() == null && List().SelectedIndex >= 0, "folder is never an attachment");
        List().RaiseEvent(new KeyEventArgs { RoutedEvent=KeyDownEvent, Key=Key.Enter });
        await Wait("child", () => List().ItemCount == 1 && List().Items.Contains(a));
        Check(SelectedNames().Length == 0 && Add() == null && Safe(), "folder change resets all selections");
        await Press("back");
        await Wait("parent", () => List().Items.Contains(b));

        if (zh)
        {
            await Press("select");
            await Click(a);
            await Click("Report.docx",KeyModifiers.Shift);
            Check(SelectedNames().Length > 8 && Add() == null && Id<TextBlock>("status")!.Text!.Contains("8") &&
                Safe(), "over count is rejected without truncation");
            await Press("selection.cancel");
            await Press("select");
            await Click("Limit.txt");
            await Ready();
            await Press("selection.attach");
            await Wait("aggregate", () => Id<TextBlock>("status")!.Text!.Contains("8 MB"));
            Check(Safe(), "8 MB total includes the draft's existing attachment");
            await Press("selection.cancel");
            await Press("select");
            foreach (var bad in new[] {"Invalid.bin","Huge.txt","Report.docx"})
            {
                await Click(a);
                await Click(bad,KeyModifiers.Control);
                await Wait("refused "+bad, () => Id<TextBlock>("status")!.Text!.Contains("8 MB"));
                Check(Add() == null && Safe(), "no partial addition for "+bad);
                await Press("selection.cancel");
                await Press("select");
            }
            await Click(a);
            await Click("Remove.txt",KeyModifiers.Control);
            await Ready();
            File.Delete(PathOf("Remove.txt"));
            await Press("selection.attach");
            await Wait("missing", () => Id<TextBlock>("status")!.Text!.Contains("8 MB"));
            Check(Safe(), "file removed after selection blocks whole set");
            await Press("selection.cancel");
            await Click("Report.docx");
            TextBox? DocumentEditor() => workspaceBrowser!.GetLogicalDescendants().OfType<TextBox>()
                .FirstOrDefault(t => AutomationProperties.GetAutomationId(t) == "document.value");
            await Wait("office", () => DocumentEditor()?.Text == "Report draft");
            var edit = DocumentEditor()!;
            edit.Text = "Uncommitted";
            await Press("done");
            Check(Btn("select")?.IsEffectivelyVisible == false && edit.Text == "Uncommitted" && Safe(), "no loss of unsaved Office draft");
            await PressDesktopButton(workspaceBrowser!.GetLogicalDescendants().OfType<Button>().First(t => t.Content as string=="还原"));
            await Press("done");
            if (workspaceBrowser == null) await ChooseInspectorAction("files");
            await Wait("back", Loaded);
        }
        if (!zh)
        {
            await Press("select");
            await Click(a);
            await Ready();
            var lost = Add()!;
            Directory.Move(root, root+".previous");
            Directory.CreateDirectory(root);
            File.WriteAllText(PathOf(a),"OTHER-MARKER");
            Stale(lost);
            await Wait("replacement closes inspector", () => workspaceBrowser == null);
            Check(Safe(), "same path replacement rejected");
            File.Delete(PathOf(a));
            Directory.Delete(root);
            Directory.Move(root+".previous",root);
            await ChooseInspectorAction("files");
            await Wait("restored", Loaded);
        }
        await Press("select");
        await Click(a);
        await Click(c,KeyModifiers.Control);
        await Ready();
        var previous = File.GetLastWriteTimeUtc(PathOf(c));
        File.WriteAllText(PathOf(c),"FAKE-MARKER");
        File.SetLastWriteTimeUtc(PathOf(c),previous);
        await Press("selection.attach");
        await Wait("changed", () => Id<TextBlock>("status")!.Text!.Contains("8 MB"));
        Check(Safe(), "same timestamp and size with different hash blocks whole set");
        File.WriteAllText(PathOf(c),"LAST-MARKER");
        await Press("refresh");
        await Wait("fresh list", Loaded);
        Check(SelectedNames().Length == 0 && Safe(), "refresh clears selection");
        await Press("select");
        await Click(keep);
        await Click(a,KeyModifiers.Control);
        await Click(c,KeyModifiers.Control);
        await Ready();
        await Press("selection.attach");
        await Wait("appended", () => workspaceBrowser == null);
        Check(selected == task && input == editor && input.Text == prompt && input.SelectedText == prompt[1..3] &&
            attachments.SequenceEqual(expected) && app.Active == null && !db.History(task.Id).Any(), "one atomic append, no duplicates, no send");
        var draft = db.ReadDrafts().Single(d => d.Slot == task.Id);
        Check(draft.Files.Length == 3 && draft.Files.Skip(1).All(f => f.Project == root && f.Relative != null && f.Digest?.Length == 64 &&
            f.Stamp == Store.PlanStamp(root)), "saved root stamps and hashes");
        capture(stage+"-draft",this);
    }
}
#endif
