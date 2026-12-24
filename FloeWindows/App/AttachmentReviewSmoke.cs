// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;
using Microsoft.Data.Sqlite;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckAttachmentReview(Action<string,Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Active != null || app.Link != null) throw new InvalidOperationException();
        bool zh = prefs.Chinese = Environment.GetEnvironmentVariable("FLOE_TEST_ATTACHMENT_REVIEW") == "zh";
        string phase = Environment.GetEnvironmentVariable("FLOE_REVIEW_PHASE")!;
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
        string beta = Path.Combine(root,"Beta","notes.txt");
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
        bool Read(string text) => Find<ContentControl>("workspace.preview")?.GetLogicalDescendants()
            .OfType<SelectableTextBlock>().Any(x => x.Text == text && x.IsEffectivelyVisible) == true;
        void Sql(string statement)
        {
            using var dbFile = new SqliteConnection(new SqliteConnectionStringBuilder
                { DataSource = Path.Combine(db.DirectoryPath,"desktop.sqlite"), Pooling = false }.ToString());
            dbFile.Open();
            using var cmd = dbFile.CreateCommand();
            cmd.CommandText = statement;
            cmd.ExecuteNonQuery();
        }
        async Task Open()
        {
            await ChooseInspectorAction("files");
            await Wait("root", () => Loaded("Alpha/"));
        }
        async Task Folder(string parent)
        {
            List().SelectedIndex = List().Items.IndexOf(parent+"/");
            await Wait("folder", () => workspaceBrowser!.GetLogicalDescendants().OfType<Button>()
                .Any(b => b.Content as string == T("打开文件夹","Open Folder")));
            await PressDesktopButton(workspaceBrowser!.GetLogicalDescendants().OfType<Button>()
                .Single(b => b.Content as string == T("打开文件夹","Open Folder")));
            await Wait("folder contents", () => Loaded("notes.txt"));
        }
        async Task Stage(string parent, params string[] names)
        {
            await Open();
            await Folder(parent);
            await Wait("names", () => names.All(Loaded));
            await Press("select");
            foreach (string name in names) List().Selection.Select(List().Items.IndexOf(name));
            await Wait("add", () => Btn("selection.attach") != null);
            await Press("selection.attach");
            await Wait("added", () => workspaceBrowser == null);
        }
        async Task<MenuItem> Review(string name, bool snapshot = false)
        {
            var button = Btn("attachments")!;
            var flyout = (MenuFlyout)button.Flyout!;
            await PressDesktopButton(button);
            await Wait("menu", () => flyout.IsOpen);
            var rows = flyout.Items.OfType<MenuItem>().ToArray();
            var item = rows.Single(i => i.Header as string == name);
            var popup = TopLevel.GetTopLevel(item)!;
            if (snapshot)
            {
                Check(rows.Length == 4 && rows.Any(i => i.Header as string == Path.Combine("Beta","notes.txt")) &&
                    rows.All(i => i.Header is string s && !s.Contains("Keep.txt") && !s.Contains(root)),
                    "same names distinguished by relative folder, picker omitted");
                using var image = new Avalonia.Media.Imaging.RenderTargetBitmap(
                    new PixelSize((int)Math.Ceiling(popup.Bounds.Width),(int)Math.Ceiling(popup.Bounds.Height)));
                image.Render(popup);
                image.Save(Path.Combine(Environment.GetEnvironmentVariable("FLOE_TEST_IMAGES")!,stage+"-menu.png"));
            }
            var center = item.TranslatePoint(new Rect(item.Bounds.Size).Center,popup)!.Value;
            var hit = popup.InputHitTest(center);
            if (hit != item && item.GetVisualDescendants().All(x => x != hit)) throw new InvalidDataException("Menu hit");
            using var pointer = new Pointer(Avalonia.Input.Pointer.GetNextFreeId(),PointerType.Mouse,true);
            item.RaiseEvent(new PointerPressedEventArgs(item,pointer,popup,center,1,
                new PointerPointProperties(RawInputModifiers.LeftMouseButton,PointerUpdateKind.LeftButtonPressed),KeyModifiers.None));
            item.RaiseEvent(new PointerReleasedEventArgs(item,pointer,popup,center,2,
                new PointerPointProperties(RawInputModifiers.None,PointerUpdateKind.LeftButtonReleased),KeyModifiers.None,MouseButton.Left));
            await Wait("dismissed", () => !flyout.IsOpen);
            return item;
        }

        if (phase == "stage")
        {
            var task = db.New(T("核对附件","Check attachments"),root,"chat");
            Select(task,root);
            input.Text = prompt;
            await AddPickedFiles([keep]);
            input.SelectionStart = 1;
            input.SelectionEnd = 3;
            var editor = input;
            bool Safe() => input == editor && input.Text == prompt && input.SelectedText == prompt[1..3] &&
                selected == task && app.Active == null;
            await Stage("Alpha","notes.txt","quote.txt","extra.txt");
            await Stage("Beta","notes.txt");
            await Open();
            Check(attachments.Count == 5 && Safe(),"two folders attached to the same original draft");
            Check(files.GetLogicalDescendants().OfType<TextBlock>().Any(t => t.Text == Path.Combine("Alpha","notes.txt")) &&
                files.GetLogicalDescendants().OfType<TextBlock>().Any(t => t.Text == Path.Combine("Beta","notes.txt")),
                "same names also distinguished on draft chips");
            capture(stage+"-list",this);
            await Folder("Alpha");
            List().SelectedIndex = List().Items.IndexOf("notes.txt");
            await Wait("ordinary preview", () => Read("Alpha notes"));
            var single = Btn("attachment.remove")!;
            Check(single?.Content as string == T("从附件移除","Remove Attachment") &&
                Btn("attach") == null && Btn("reload") != null && Safe(),"attached file offers direct removal");
            capture(stage+"-single",this);
            string alpha = Path.Combine(root,"Alpha","notes.txt");
            var before = attachments.ToArray();
            File.WriteAllText(alpha,"Other notes");
            try
            {
                await Press("attachment.remove");
                await Wait("changed file", () => Find<TextBlock>("workspace.status")?.Text ==
                    T("文件已变更，请重新读取。","File changed. Reload before using it."));
                Check(attachments.SequenceEqual(before) && Read("Alpha notes") && Safe(),
                    "changed file cannot remove or replace the old reference");
                await Press("reload");
                await Wait("changed preview", () => Read("Other notes"));
                Check(Btn("attach") == null && Btn("attachment.remove") == null &&
                    attachments.SequenceEqual(before) && Safe(),"changed preview cannot rebind a staged attachment");
            }
            finally { File.WriteAllText(alpha,"Alpha notes"); }
            await Press("reload");
            await Wait("verified original", () => Read("Alpha notes") && Btn("attachment.remove") != null);
            single!.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await Task.Delay(150);
            Check(attachments.SequenceEqual(before) && Safe(),"old preview removal ignored");
            var live = Btn("attachment.remove")!;
            if (zh)
            {
                Sql("CREATE TRIGGER no_single BEFORE INSERT ON composer_drafts BEGIN SELECT RAISE(ABORT,'fixture'); END");
                try
                {
                    await PressDesktopButton(live);
                    await Wait("single rollback", () => Find<TextBlock>("workspace.status")?.Text == DraftFailure);
                    Check(attachments.SequenceEqual(before) && Safe() && Read("Alpha notes") &&
                        db.ReadDrafts().Single(d => d.Slot == task.Id).Files.Length == 5,"single removal rollback");
                }
                finally { Sql("DROP TRIGGER no_single"); }
            }
            await PressDesktopButton(live);
            await Wait("single removed", () => Btn("attach")?.IsEffectivelyEnabled == true);
            var remaining = before.Where(f => f != alpha).ToArray();
            Check(attachments.SequenceEqual(remaining) && db.ReadDrafts().Single(d => d.Slot == task.Id)
                .Files.Select(f => f.Path).SequenceEqual(remaining) && List().SelectedItem as string == "notes.txt" &&
                Btn("attachment.remove") == null && Read("Alpha notes") && attachments.Contains(beta) && Safe(),
                "direct removal keeps current preview, order, picker and same-name sibling");
            capture(stage+"-single-removed",this);
            await Press("attach");
            await Wait("attach again", () => workspaceBrowser == null);
            live.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await Task.Delay(150);
            Check(attachments.SequenceEqual(remaining.Append(alpha)) && Safe(),"explicit reattach and expired remove");
            await Open();
            var old = await Review(Path.Combine("Alpha","notes.txt"),true);
            await Wait("Alpha", () => Read("Alpha notes"));
            Check(!Read("Beta notes") && Btn("open") == null && Btn("insert") == null && Btn("attach") == null &&
                Safe(),"read only, correct owner and content");
            capture(stage+"-preview",this);
            var remove = Btn("attachment.remove")!;
            var staleChip = files.GetLogicalDescendants().OfType<Button>().First();
            if (zh)
            {
                Sql("CREATE TRIGGER no_review BEFORE INSERT ON composer_drafts BEGIN SELECT RAISE(ABORT,'fixture'); END");
                try
                {
                    await PressDesktopButton(remove);
                    Check(attachments.Count == 5 && Read("Alpha notes") && Safe() &&
                        db.ReadDrafts().Single(d => d.Slot == task.Id).Files.Length == 5 &&
                        Find<TextBlock>("workspace.status")?.Text == DraftFailure,
                        "failed storage preserves selection, preview, memory and SQLite");
                    await Task.Delay(100);
                    capture(stage+"-failed",this);
                }
                finally { Sql("DROP TRIGGER no_review"); }
            }
            await PressDesktopButton(remove);
            await Wait("same folder", () => Loaded("quote.txt") && attachments.Count == 4);
            Check(List().SelectedItem as string == "notes.txt" && attachments.Contains(beta) &&
                !attachments.Contains(Path.Combine(root,"Alpha","notes.txt")) && Safe(),"removed only Alpha and returned to exact row");
            capture(stage+"-return",this);
            old.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
            staleChip.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            remove.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await Task.Delay(200);
            Check(Loaded("quote.txt") && attachments.Count == 4 && attachments.Contains(keep) && Safe(),
                "detached menu, chip and previous remove cannot mutate");
            await Press("select");
            List().Selection.Clear();
            foreach (string file in new[]{"extra.txt","quote.txt"}) List().Selection.Select(List().Items.IndexOf(file));
            await Wait("remove selected", () => Btn("selection.remove") != null);
            Check(Btn("selection.attach") == null && Safe(),"only attached items selected, no duplicate add");
            capture(stage+"-subset",this);
            await Press("selection.remove");
            await Wait("subset", () => attachments.Count == 2);
            Check(Loaded("quote.txt") && attachments.SequenceEqual([keep,beta]) && Safe() &&
                db.ReadDrafts().Single(d => d.Slot == task.Id).Files.Select(f=>f.Path).SequenceEqual([keep,beta]),
                "removed just the subset, order and other references intact");
            await Review("notes.txt");
            await Wait("Beta", () => Read("Beta notes"));
            await Press("back");
            await Wait("back", () => Loaded("notes.txt"));
            Check(List().SelectedItem as string == "notes.txt" && List().ItemCount == 1 && Safe(),
                "back from preview selects the matching Beta entry");
            await Press("back");
            await Wait("root again", () => Loaded("Report.docx"));
            List().SelectedIndex = List().Items.IndexOf("Report.docx");
            await Wait("office", () => Find<TextBox>("document.value")?.Text == "Report draft");
            var field = Find<TextBox>("document.value")!;
            field.Text = "Uncommitted";
            await Press("back");
            Check(field.IsEffectivelyVisible && field.Text == "Uncommitted" && Btn("attachments")?.IsEffectivelyVisible == false &&
                Safe(),"unsaved Office edits remain protected");
            await PressDesktopButton(workspaceBrowser!.GetLogicalDescendants().OfType<Button>()
                .Single(b=> b.Content as string == T("还原","Reset")));
            await Wait("reset", () => field.Text == "Report draft");
            HideInspector();
            return;
        }

        Check(input.Text == prompt && input.SelectedText == prompt[1..3] && attachments.SequenceEqual([keep,beta]),
            "reopened draft and selection, removed subset stays removed");
        await Open();
        List().SelectedIndex = List().Items.IndexOf("Keep.txt");
        await Wait("picker preview", () => Read("Picker only"));
        Check(Btn("attachment.remove") == null && Btn("attach") == null && attachments.SequenceEqual([keep,beta]),
            "picker attachment is not converted to a project reference");
        HideInspector();
        await Open();
        await Folder("Beta");
        List().SelectedIndex = List().Items.IndexOf("notes.txt");
        await Wait("ordinary reopened", () => Read("Beta notes") && Btn("attachment.remove") != null);
        var oldDirect = Btn("attachment.remove")!;
        Check(Btn("attach") == null && input.SelectedText == prompt[1..3],"reopened project attachment is removable");
        HideInspector();
        await Open();
        var prior = File.GetLastWriteTimeUtc(beta);
        File.WriteAllText(beta,"Fake notes");
        File.SetLastWriteTimeUtc(beta,prior);
        await Review("notes.txt");
        await Wait("changed", () => Find<TextBlock>("workspace.status")?.Text ==
            T("附件已变更，无法预览原内容。","Attachment changed. Original preview unavailable."));
        Check(!Read("Fake notes") && Btn("attachment.remove") == null && attachments.Count == 2,
            "replaced file not presented as attached bytes");
        capture(stage+"-changed",this);
        await Press("back");
        File.WriteAllText(beta,"Beta notes");
        await Review("notes.txt");
        await Wait("verified", () => Read("Beta notes"));
        Check(attachments.SequenceEqual([keep,beta]) && input.Text == prompt,"restored attachment resolves only at matching digest");
        var stale = Btn("attachment.remove")!;
        var second = db.New("Second",root,"chat");
        Select(second,root);
        input.Text = "Different draft";
        await AddPickedFiles([keep]);
        oldDirect.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        stale.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        await Open();
        Check(Btn("attachments")?.IsEffectivelyVisible == false && !Read("Beta notes") &&
            attachments.SequenceEqual([keep]) && input.Text == "Different draft" && app.Active == null,
            "no project menu for picker-only draft, previous owner cannot mutate");
    }
}
#endif
