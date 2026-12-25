// SPDX-License-Identifier: MPL-2.0
using Avalonia.VisualTree;
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Floe.Windows.Host;
using Microsoft.Data.Sqlite;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckUnsent(string stage, Action<string, Window?> capture)
    {
        if (!Program.Smoke || app.Active != null || ShowActivated || app.Link != null) throw new InvalidOperationException();
        prefs.Chinese = stage.StartsWith("zh-");
        prefs.Models.Add(new ModelProfile("fixture", "Studio", "http://127.0.0.1:1/v1", "fixture", "chat"));
        prefs.Selected = "fixture";
        if (OperatingSystem.IsMacOS()) SystemDecorations = Avalonia.Controls.SystemDecorations.None;
        Width = stage.EndsWith("-wide") ? 1150 : 740;
        Height = 978;
        string root = db.DirectoryPath;
        string alpha = Path.Combine(root,"Alpha","Studio"), beta = Path.Combine(root,"Beta","Studio");
        string aFile = Path.Combine(alpha,"report.txt"), bFile = Path.Combine(beta,"report.txt");
        void Check(bool ok, string label)
        {
            if (!ok) throw new InvalidDataException(label);
            File.AppendAllText(Path.Combine(root,stage+".log"), "PASS " + stage + " " + label + "\n");
        }
        void Sql(string query)
        {
            using var c = new SqliteConnection(new SqliteConnectionStringBuilder
                { DataSource = Path.Combine(root,"desktop.sqlite"), Pooling = false }.ToString());
            c.Open();
            using var cmd = c.CreateCommand();
            cmd.CommandText = query;
            cmd.ExecuteNonQuery();
        }
        async Task Wait(string name, Func<bool> ready)
        {
            for (int i = 0; !ready(); i++)
            {
                if (i > 200) throw new TimeoutException(name);
                await Task.Delay(25);
            }
            await Task.Delay(140);
        }
        Task Click(Button b) => PressDesktopButton(b);
        Task Project(string path, bool plus = false)
        {
            string label = (plus ? T("新建任务 · ","New task · ") : "") + HistoryProject(path);
            return Click(projects.GetLogicalDescendants().OfType<Button>().Single(b => AutomationProperties.GetName(b) == label));
        }
        List<UnsentItem> Items(string path) => db.UnsentChoices(db.DraftScopeFor(path)!);
        void NewKey() => RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = Key.N, KeyModifiers = KeyModifiers.Control });
        void Choose(MenuItem item) => item.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        void PressRow(MenuItem row, TopLevel host, string shot)
        {
            var center = row.TranslatePoint(new Rect(row.Bounds.Size).Center, host)!.Value;
            var hit = host.InputHitTest(center);
            Check(hit == row || row.GetVisualDescendants().Any(x => x == hit),shot+" pointer hits chosen menu row");
            using var pointer = new Pointer(Avalonia.Input.Pointer.GetNextFreeId(), PointerType.Mouse, true);
            row.RaiseEvent(new PointerPressedEventArgs(row, pointer, host, center, 1,
                new PointerPointProperties(RawInputModifiers.LeftMouseButton, PointerUpdateKind.LeftButtonPressed), KeyModifiers.None));
            row.RaiseEvent(new PointerReleasedEventArgs(row, pointer, host, center, 2,
                new PointerPointProperties(RawInputModifiers.None, PointerUpdateKind.LeftButtonReleased), KeyModifiers.None, MouseButton.Left));
        }
        async Task<MenuItem[]> MenuItems(string shot, int click = -1)
        {
            var button = recoverDraft!;
            Check(button is { IsEffectivelyVisible: true } && AutomationProperties.GetName(button) ==
                T("恢复未发送草稿","Recover Unsent Draft") && button.Content is Viewbox, shot+" one accessible icon");
            await Click(button!);
            var flyout = (MenuFlyout)button!.Flyout!;
            await Wait("menu", () => flyout.IsOpen);
            var items = flyout.Items.OfType<MenuItem>().ToArray();
            var labels = items.Select(i => (string)i.Header!).ToArray();
            Check(items.Length == Items(project).Count && labels.Distinct().Count() == items.Length &&
                labels.All(l => l.Length >= 19 && l.All(c => char.IsDigit(c) || "- :·".Contains(c))),
                shot+" distinct local dates, no title or path");
            capture(stage+"-"+shot, this);
            var host = TopLevel.GetTopLevel(items.First()) ?? throw new InvalidDataException("Missing popup");
            Check(items.All(row => row.IsEffectivelyVisible && row.Bounds.Width > 0 && row.Bounds.Height > 0),
                shot+" menu open="+flyout.IsOpen+" rows actually visible in "+host.GetType().Name+" "+items[0].Bounds);
            if (host is { } popup && popup != this && popup.Bounds.Width > 0 &&
                popup.Bounds.Height > 0 && Environment.GetEnvironmentVariable("FLOE_TEST_IMAGES") is { } folder)
            {
                using var image = new Avalonia.Media.Imaging.RenderTargetBitmap(
                    new PixelSize((int)Math.Ceiling(popup.Bounds.Width),(int)Math.Ceiling(popup.Bounds.Height)));
                image.Render(popup);
                image.Save(Path.Combine(folder,stage+"-"+shot+"-menu.png"));
            }
            if (click < 0) flyout.Hide();
            else
            {
                var row = items[click];
                PressRow(row,host,shot);
                await Wait("pointer selection closes menu", () => !flyout.IsOpen);
            }
            return items;
        }

        LayoutApp();
        await Task.Delay(250);
        if (stage == "zh-wide")
        {
            Directory.CreateDirectory(alpha); Directory.CreateDirectory(beta);
            File.WriteAllText(aFile,"never-send-file-text");
            File.WriteAllText(bFile,"never-send-file-text");
            db.RememberLocalRoot(alpha); db.RememberLocalRoot(beta);
            var thread = db.New("Existing",alpha,"agent");
            LoadThreads();
            Check(recoverDraft == null && Items("").Count == 0, "empty home has no recovery menu");
            input.Text="personal memo";
            input.SelectionStart=1; input.SelectionEnd=5;
            mode="plan";
            await Project(alpha);
            Check(project==alpha && input.Text=="" && Items("").Count==1 && attachments.Count==0,
                "project name starts fresh without moving personal draft");
            await Wait("project compositor mounted",()=>input.IsEffectivelyVisible && input.Bounds.Width>0 &&
                projects.IsEffectivelyVisible && newTask.Bounds.Width>0 && input.IsFocused);
            capture(stage+"-alpha-new",this);
            await Click(newTask);
            await MenuItems("personal-before-project",0);
            await Wait("restore personal selection",()=>input.SelectedText=="erso");
            Check(input.Text=="personal memo" && mode=="plan" && Items("").Count==0,
                "personal text mode and selection restored only in personal scope");
            input.Clear();
            await Project(beta);
            input.Text = "shared text";
            await AddPickedFiles([bFile]);
            Select(null,alpha); // Successful folder selection from the composer.
            await Task.Delay(180);
            Check(project == alpha && input.Text == "shared text" && attachments.Count == 0 && Items(beta).Count == 0,
                "composer folder selection switches common text only, no archive");
            var folder = new WorkspaceFolder(alpha);
            workspaceAttachments[(DraftKey,aFile)] = new(folder,"report.txt",Utf8Text.Sha256Hex(File.ReadAllBytes(aFile)));
            AttachFiles([aFile]);
            input.Text = "alpha material";
            input.SelectionStart = 6; input.SelectionEnd = 14;
            mode = "plan";
            var disclosure=projects.GetLogicalDescendants().OfType<Button>().Single(b =>
                AutomationProperties.GetAutomationId(b)=="sidebar.disclosure");
            await Click(disclosure);
            Check(folded.Contains(alpha) && project==alpha && input.SelectedText=="material" &&
                attachments.Single()==aFile && Items(alpha).Count==0,"disclosure touches only expansion");
            await Wait("folded row mounted",()=>!disclosure.IsAttachedToVisualTree() && projects.Bounds.Height>0);
            capture(stage+"-alpha-folded",this);
            await Project(beta,true);
            Check(project == beta && input.Text == "" && attachments.SequenceEqual([bFile]) &&
                Items(alpha).Count == 1 && recoverDraft == null, "plus saves source, retains target attachment, same-named roots isolated");
            await Click(newTask);
            Check(project == "" && input.Text == "" && attachments.Count == 0 && Items(beta).Count == 1,
                "attachment-only project draft stored separately");
            await Task.Delay(1020 - DateTime.Now.Millisecond);
            input.Text = "first personal";
            NewKey();
            Check(Items("").Count == 1 && input.Text == "", "Ctrl+N separates ordinary home draft");
            input.Text = "second personal";
            NewKey();
            var personal = Items("");
            Check(personal.Count == 2 && personal[0].Sequence > personal[1].Sequence &&
                db.ReadUnsent(homeScope!,personal[0]).Draft.Text == "second personal", "two explicit creations ordered newest first");
            var menu = await MenuItems("personal");
            input.Text = "edited since menu";
            Choose(menu[0]);
            Check(input.Text == "edited since menu" && Items("").SequenceEqual(personal), "edit invalidates stale choice");
            menu = await MenuItems("swap",1);
            Check(input.Text == "first personal" && Items("").Count == 2 && !Items("").Contains(personal[1]) &&
                db.ReadUnsent(homeScope!,Items("")[0]).Draft.Text == "edited since menu", "exchange consumes only selected item");
            Choose(menu[1]);
            Check(input.Text == "first personal" && Items("").Count == 2, "replayed menu ignored");
            Select(thread,alpha);
            input.Text = "ordinary draft";
            await Click(newTask);
            Check(input.Text == "first personal" && Items("").Count == 2 && db.ReadDrafts().Any(d =>
                d.Slot == thread.Id && d.Text == "ordinary draft"), "return from saved task only restores home");
            await Click(remoteFilter);
            await Click(newTask);
            Check(input.Text == "first personal" && Items("").Count == 2, "return from center does not archive");
            Select(null,alpha);
            await Task.Delay(180);
            Check(input.Text == "first personal" && attachments.Count == 0 && Items(alpha).Count == 1, "shared text follows project switch");
            input.Text = "replace me";
            input.SelectionStart = 1; input.SelectionEnd = 5;
        }
        else if (stage == "en-compact")
        {
            Check(project == alpha && input.Text == "replace me" && input.SelectedText == "epla" && Items(alpha).Count == 1,
                "reopen preserves home, scope and archive count");
            var menu = await MenuItems("project");
            Choose(menu[0]);
            input.Text = "edited during validation";
            await Task.Delay(250);
            Check(input.Text == "edited during validation" && Items(alpha).Count == 1 && attachments.Count == 0,
                "edit during asynchronous validation wins");
            menu = await MenuItems("mode");
            Choose(menu[0]);
            mode = "chat";
            await Task.Delay(250);
            Check(mode == "chat" && input.Text == "edited during validation" && Items(alpha).Count == 1 &&
                attachments.Count == 0,"mode change during validation wins");
            mode = "agent";
            string extra = Path.Combine(alpha,"other.txt");
            File.WriteAllText(extra,"synthetic");
            menu = await MenuItems("file");
            Choose(menu[0]);
            AttachFiles([extra]);
            await Task.Delay(250);
            Check(attachments.SequenceEqual([extra]) && input.Text == "edited during validation" &&
                Items(alpha).Count == 1,"new attachment during validation wins");
            await Click(files.GetLogicalDescendants().OfType<Button>().Single());
            menu = await MenuItems("retry",0);
            await Wait("restore attachment", () => attachments.Count == 1);
            Check(input.Text == "alpha material" && input.SelectedText == "material" && mode == "plan" &&
                attachments.Single() == aFile && (await ReadAttachmentBytes(aFile,100)).Length > 0,
                "restored scope, selection, mode and verified file");
            capture(stage+"-restored",this);
            File.WriteAllText(aFile,"wrong-file-content!!");
            bool rejected = false;
            try { await ReadAttachmentBytes(aFile,100); } catch (IOException) { rejected = true; }
            Check(rejected, "restored attachment still guarded at send time");
            menu = await MenuItems("exchange");
            Choose(menu[0]);
            Check(input.Text == "edited during validation" && attachments.Count == 0 && Items(alpha).Count == 1,
                "current draft can be recovered again without mixing files");
            var changedItem = Items(alpha).Single();
            var savedBytes = db.ReadUnsent(db.DraftScopeFor(alpha)!,changedItem).Encoded;
            menu = await MenuItems("changed-file");
            Choose(menu[0]);
            await Wait("review changed file before restoring", () => OwnedWindows.Count == 1);
            var review = OwnedWindows.Single();
            Check(input.Text == "edited during validation" && attachments.Count == 0 &&
                review.GetLogicalDescendants().OfType<Button>().Any(b => b.Content as string == T("仅取回文字","Recover text only")),
                "changed input requires an explicit choice");
            await Click(review.GetLogicalDescendants().OfType<Button>().Single(b => b.Content as string == T("取消","Cancel")));
            await Wait("cancel recovery", () => OwnedWindows.Count == 0);
            Check(db.ReadUnsent(db.DraftScopeFor(alpha)!,changedItem).Encoded.SequenceEqual(savedBytes),
                "cancel preserves the original attachment reference and draft");
            Check(input.Text == "edited during validation" && Items(alpha).Count == 1 && attachments.Count == 0,
                "changed attachment not silently restored");
            var priorAlpha=Items(alpha).Count;
            var betaRow=projects.GetLogicalDescendants().OfType<Button>().Single(b =>
                AutomationProperties.GetName(b)==HistoryProject(beta));
            var actions=projects.GetLogicalDescendants().OfType<Button>().Single(b =>
                AutomationProperties.GetName(b)==T("项目操作 · ","Project actions · ")+HistoryProject(beta));
            await Click(actions);
            await Wait("project menu",()=>betaRow.ContextMenu?.IsOpen==true);
            var create=betaRow.ContextMenu!.Items.OfType<MenuItem>().Single(i=>i.Header as string==T("新建任务","New task"));
            Check(create.IsEffectivelyVisible && create.IsEnabled,"project menu offers new task");
            var popup=TopLevel.GetTopLevel(create) ?? throw new InvalidDataException("Project actions");
            PressRow(create,popup,"project-new");
            await Wait("menu starts project",()=>project==beta && betaRow.ContextMenu?.IsOpen!=true && input.IsFocused);
            Check(input.Text=="" && attachments.Count==0 && Items(alpha).Count==priorAlpha+1 &&
                db.ReadUnsent(db.DraftScopeFor(alpha)!,Items(alpha)[0]).Draft.Text=="edited during validation",
                "menu saves previous draft in exact project and keeps target archive");
            capture(stage+"-menu-project",this);
            menu = await MenuItems("same-name");
            Choose(menu.Single());
            await Wait("restore picker", () => attachments.Count == 1);
            Check(input.Text == "" && attachments.Single() == bFile && Items(beta).Count == 0 && recoverDraft == null,
                "picked file belongs to beta only and menu hides after last recovery");
            await Click(newTask);
            input.Text = "keep on failure";
            Check(FlushDraft(), "persist working draft");
        }
        else if (stage == "zh-compact")
        {
            Check(project == "" && input.Text == "keep on failure" && Items("").Count == 2, "personal drafts persist across launches");
            var original = Items("");
            Sql("CREATE TRIGGER reject_swap BEFORE INSERT ON composer_drafts BEGIN SELECT RAISE(ABORT,'storage full'); END");
            try
            {
                var menu = await MenuItems("storage");
                Choose(menu[0]);
                Check(input.Text == "keep on failure" && Items("").SequenceEqual(original) &&
                    db.ReadDrafts().Single(d => d.Slot == ComposerDraft.Home).Text == input.Text,
                    "failed exchange rolls back archive, home and editor");
            }
            finally { Sql("DROP TRIGGER reject_swap"); }
            Sql("CREATE TRIGGER reject_new BEFORE DELETE ON composer_drafts BEGIN SELECT RAISE(ABORT,'storage full'); END");
            try
            {
                await Click(newTask);
                Check(input.Text == "keep on failure" && Items("").SequenceEqual(original), "failed new leaves old text and list");
            }
            finally { Sql("DROP TRIGGER reject_new"); }
            var stale = (await MenuItems("stale"))[0];
            await Click(remoteFilter);
            ReturnToTask();
            Choose(stale);
            Check(Items("").SequenceEqual(original) && input.Text == "keep on failure", "old menu after page switch is inert");
            preparing = true;
            NewKey();
            preparing = false;
            Check(Items("").SequenceEqual(original) && input.Text == "keep on failure", "submission preparation blocks new");
            input.Text = "transient-only";
            await Click(temporaryEntry);
            Check(TemporaryChatActive && !recoverDraft!.IsEffectivelyVisible, "temporary editor has no archive entry");
            await Click(newTask);
            await Wait("discard", () => exitPrompt != null);
            await Click(exitPrompt!.GetLogicalDescendants().OfType<Button>().Single(b => b.Content as string == "放弃并退出"));
            await Wait("temporary ended", () => !TemporaryChatActive);
            Check(input.Text == "" && Items("").SequenceEqual(original), "discard never archives temporary text");
            await Project(alpha);
            var old = (await MenuItems("root"))[0];
            Directory.Move(alpha,alpha+".prior");
            Directory.CreateDirectory(alpha);
            Choose(old);
            await Task.Delay(200);
            Check(Items(alpha).Count == 0 && input.Text == "" && attachments.Count == 0, "replaced root cannot use old menu");
            await Click(newTask);
            input.Text = "still here";
        }
        else if (stage == "en-wide")
        {
            Check(project == "" && input.Text == "still here" && Items("").Count == 2, "ordinary working draft survived");
            var entries = Items("");
            Sql($"UPDATE unsent_drafts SET body=x'00' WHERE seq={entries[0].Sequence}");
            var menu = await MenuItems("damaged");
            Choose(menu[0]);
            Check(input.Text == "still here" && Items("").SequenceEqual(entries), "damaged item preserved without overwriting editor");
            menu = await MenuItems("other");
            Choose(menu[1]);
            Check(input.Text == "second personal" && Items("").Count == 2 && Items("").Contains(entries[0]),
                "other draft recoverable alongside corrupted item");
            Check(db.ReadDrafts().Any(d=>d.Text=="ordinary draft") && app.Active==null && app.Pending==null,
                "ordinary conversation remains independent and no action started");
        }
        else throw new ArgumentException();
        Check(db.Threads().Count==1 && db.Threads().Single().Run==null && app.Active==null, "no new conversation or run");
    }
}
