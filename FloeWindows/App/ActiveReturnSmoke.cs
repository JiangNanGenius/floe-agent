// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.VisualTree;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Floe.Windows.Link;
using System.Text.Json.Nodes;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckActiveReturn(int port, Action<string, Window?> capture)
    {
        if (!Program.Smoke || app.Link != null || app.Active != null || ShowActivated) throw new InvalidOperationException();
        string root = Directory.CreateDirectory(Path.Combine(db.DirectoryPath, "Studio")).FullName;
        string office = Path.Combine(Path.GetTempPath(), "Office");
        string attachment = Path.Combine(root, "local.txt");
        File.WriteAllText(attachment, "never send this");
        var model = new ModelProfile("fixture", "Studio", $"http://127.0.0.1:{port}/v1", "fixture", "chat");
        prefs.Models.Add(model);
        prefs.Selected = model.Id;
        prefs.Notifications = false;
        prefs.Chinese = true;
        prefs.Executor = true;
        if (OperatingSystem.IsMacOS()) SystemDecorations = Avalonia.Controls.SystemDecorations.None;
        Width = 1150; Height = 978;
        void Check(bool ok, string label)
        {
            if (!ok) throw new InvalidDataException(label);
            File.AppendAllText(Path.Combine(db.DirectoryPath, "return.log"), "PASS " + label + "\n");
        }
        async Task Wait(string name, Func<bool> condition)
        {
            for (int i = 0; !condition(); i++)
            {
                if (i > 320) throw new TimeoutException(name);
                await Task.Delay(25);
            }
            await Task.Delay(170);
        }
        Task Press(Button button) => PressDesktopButton(button);
        static Button Named(Control parent, string name) => parent.GetLogicalDescendants().OfType<Button>().First(b =>
            b.IsEffectivelyVisible && (b.Content as string == name || AutomationProperties.GetName(b) == name || AutomationProperties.GetAutomationId(b) == name));
        Button[] Actions() => this.GetLogicalDescendants().OfType<Button>().Where(b => b.IsEffectivelyVisible &&
            AutomationProperties.GetAutomationId(b) == "workspace.returnToActiveTask").ToArray();
        async Task<Button> Entry(string name, string status)
        {
            await Wait(name, () => Actions().Length == 1);
            var item = Actions().Single();
            Check(item.Flyout == null && AutomationProperties.GetName(item) ==
                T("返回正在运行的任务", "Return to Running Task") && item.GetLogicalDescendants()
                .OfType<TextBlock>().Any(b => b.Text == status && b.Bounds.Width > 0) &&
                item.TranslatePoint(default, this) is { Y: < 52 } pos && pos.X + item.Bounds.Width <= Bounds.Width + 1,
                name + " single visible status in header");
            capture(name, this);
            return item;
        }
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
        static void KeyOn(Control c, Key key, KeyModifiers mods = KeyModifiers.None) =>
            c.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = key, KeyModifiers = mods });
        void RightClick(Button row)
        {
            var center = row.TranslatePoint(new Rect(row.Bounds.Size).Center, this)!.Value;
            var hit = this.InputHitTest(center);
            Check(hit == row || row.GetVisualDescendants().Any(x => x == hit), "right pointer hits task");
            using var mouse = new Pointer(Avalonia.Input.Pointer.GetNextFreeId(), PointerType.Mouse, true);
            row.RaiseEvent(new PointerPressedEventArgs(row, mouse, this, center, 1,
                new PointerPointProperties(RawInputModifiers.RightMouseButton, PointerUpdateKind.RightButtonPressed), KeyModifiers.None));
            row.RaiseEvent(new PointerReleasedEventArgs(row, mouse, this, center, 2,
                new PointerPointProperties(RawInputModifiers.None, PointerUpdateKind.RightButtonReleased), KeyModifiers.None, MouseButton.Right));
        }
        async Task<MenuItem> MenuOn(Button row, Button? more, string shot, bool stop = false, bool projectMenu = false)
        {
            var menu = row.ContextMenu!;
            var origin = more ?? row;
            Check(origin.Focus(), shot + " focus origin");
            if (more != null) await Press(more);
            else if (projectMenu) KeyOn(row, Key.Apps);
            else if (shot.EndsWith("-right")) RightClick(row);
            else KeyOn(row, Key.F10, KeyModifiers.Shift);
            await Wait(shot, () => menu.IsOpen && menu.Bounds.Width > 0);
            var items = menu.Items.OfType<MenuItem>().ToArray();
            var host = TopLevel.GetTopLevel(items[0]) ?? throw new InvalidDataException("Missing popup");
            Check(items.All(i => i.IsEffectivelyVisible && i.Bounds.Width > 0 && i.Bounds.Height > 0), shot + " visible menu");
            if (projectMenu) Check(items[0].Header as string == T("项目任务","Project tasks"), shot + " project menu");
            else
            {
                Check(items.Select(i => i.Header as string).SequenceEqual(new[] {
                    T("停止任务","Stop task"), T("置顶","Pin"), T("重命名","Rename") }) &&
                    items[0].IsEnabled && !items[1].IsEnabled && !items[2].IsEnabled, shot + " stop first, organize disabled");
                var id = app.Active!.Id;
                items[1].RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
                Refresh();
                Check(!db.HistoryFlags().ContainsKey(id) && menu.IsOpen && row.ContextMenu == menu,
                    shot + " disabled pin and stable refresh");
            }
            capture(shot,this);
            if (host is { } popup && popup != this && popup.Bounds.Width > 0 &&
                popup.Bounds.Height > 0 && Environment.GetEnvironmentVariable("FLOE_TEST_IMAGES") is { } folder)
            {
                using var image = new Avalonia.Media.Imaging.RenderTargetBitmap(
                    new PixelSize((int)Math.Ceiling(popup.Bounds.Width),(int)Math.Ceiling(popup.Bounds.Height)));
                image.Render(popup);
                image.Save(Path.Combine(folder,shot+"-menu.png"));
            }
            if (stop) PressRow(items[0], host, shot);
            else
            {
                KeyOn(items[0], Key.Escape);
                await Wait(shot + " return", () => !menu.IsOpen && origin.IsFocused);
                Check(origin.IsFocused && !menu.IsOpen && !OnPage, shot + " escape returns focus");
            }
            return items[0];
        }
        void Stale(Button old) => old.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        var b = db.New("B", root, "chat");
        Select(null, root);
        Check(Actions().Length == 0, "idle hidden");
        input.Text = "stop-start";
        await Press(send);
        await Wait("running", () => ViewingRun && File.Exists(Path.Combine(root, "stop-ready")));
        var a = selected!;
        Check(Actions().Length == 0 && QueueMode, "no action for current run");
        input.Text = "hold";
        await Press(send);
        await Wait("queued", () => db.Waiting(a.Id).Count == 1);
        var queued = db.Waiting(a.Id).Single();
        input.Text = "A draft";
        Select(b, root);
        input.Text = "B draft";
        await AddPickedFiles([attachment]);
        input.SelectionStart = 2;
        input.SelectionEnd = 6;
        var first = await Entry("zh-wide-draft", "正在运行");
        input.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = Key.Enter, KeyModifiers = KeyModifiers.Control });
        Stale(send);
        Refresh();
        Check(!send.IsEnabled && !stopRun.IsVisible && Actions().Single() == first && selected == b &&
            !db.History(b.Id).Any() && app.Active?.Run == a.Run && db.Waiting(a.Id).Single() == queued, "refresh keeps hit target and B cannot submit");
        await Press(first);
        Check(ViewingRun && selected?.Id == a.Id && input.Text == "A draft" && Actions().Length == 0 &&
            attachments.Count == 0 && db.Waiting(a.Id).Single() == queued, "return leaves queue and A draft untouched");
        Select(b, root);
        await Task.Delay(170);
        Check(input.Text == "B draft" && input.SelectedText == "draf" && attachments.SequenceEqual([attachment]) &&
            prefs.Selected == model.Id && mode == "chat", "B text selection file mode and model preserved");
        Stale(first);
        Check(selected == b, "detached action ignored on re-entry");
        var cancelled = Actions().Single();
        bool DraftIntact() => selected == b && input.Text == "B draft" && input.SelectedText == "draf" &&
            attachments.SequenceEqual([attachment]) && prefs.Selected == model.Id && mode == "chat";
        await MenuOn(Named(projects, "sidebar.project"), null, "zh-wide-project", projectMenu: true);
        var row = Named(projects, "history." + a.Id);
        var more = Named(projects, "history.actions." + a.Id);
        var oldStop = await MenuOn(row, null, "zh-wide-right");
        oldStop.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Check(app.Active?.Run == a.Run && !app.Stopping && DraftIntact(), "dismissed stop ignored; B draft intact");
        Check(await MenuOn(row, null, "zh-wide-key") == oldStop && DraftIntact(), "same keyboard actions");
        Check(await MenuOn(row, more, "zh-wide-more", stop: true) == oldStop, "same more actions");
        await Wait("cancel", () => app.Active == null);
        Check(DraftIntact() && !db.History(b.Id).Any(), "stopping A keeps B text selection attachment mode and model");
        Stale(cancelled);
        Check(selected == b && Actions().Length == 0 && db.Waiting(a.Id).Single() == queued, "cancelled click does not jump or drain");
        var resumed = db.Threads().Single(t => t.Id == a.Id);
        Select(resumed, root);
        input.Text = "choices";
        mode = "chat";
        await Press(send);
        await Wait("question", () => app.Pending?.Card != null);
        var question = app.Pending!;
        await Press(Named(review, "PDF"));
        Select(b, root);
        Stale(cancelled);
        oldStop.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Check(!app.Stopping && app.Pending == question && !question.Answer.Task.IsCompleted && DraftIntact(),
            "stale stop cannot hit the next run or consume B");
        Check(app.Active?.Id == a.Id && app.Active.Run != a.Run && selected == b, "old action cannot return to next round of same task");
        await Press(remoteFilter);
        centerQuery.Text = "choices";
        var fromCenter = await Entry("zh-wide-center", "待回答");
        await Press(fromCenter);
        Check(!OnPage && ViewingRun && displayed == question && !question.Answer.Task.IsCompleted &&
            question.Card!.Selection.SetEquals(["a"]), "question remains unanswered and keeps selected choice");
        await Press(remoteFilter);
        Check(centerQuery.Text == "choices", "return to previous center query");
        await Press(space);
        Stale(fromCenter);
        Check(inSpace && !spaceTools, "old page callback ignored");
        await Press(await Entry("zh-wide-files", "待回答"));
        Check(!OnPage && displayed == question && !question.Answer.Task.IsCompleted, "files return");
        Width = 740;
        await Press(space);
        var oldFiles = Actions().Single();
        await Press(Named(pageHeader, "space.tools"));
        Stale(oldFiles);
        Check(inSpace && spaceTools, "old files action cannot leave tools");
        await Press(await Entry("zh-compact-tools", "待回答"));
        Check(!OnPage && displayed == question, "tools return");
        prefs.Chinese = false;
        LayoutApp();
        await Press(creative);
        await Press(await Entry("en-compact-creative", "Needs an answer"));
        Check(!OnPage && ViewingRun && !question.Answer.Task.IsCompleted, "creative return");
        db.RememberLocalRoot(office);
        await ShowSpace(office);
        TControl? ById<TControl>(string id) where TControl : Control =>
            detail.GetLogicalDescendants().OfType<TControl>().FirstOrDefault(x => AutomationProperties.GetAutomationId(x) == id);
        await Wait("office", () => ById<ListBox>("workspace.entries")?.Items.Contains("Report.docx") == true);
        var list = ById<ListBox>("workspace.entries")!;
        list.SelectedIndex = list.Items.IndexOf("Report.docx");
        await Wait("document", () => ById<TextBox>("document.value")?.Text == "Report draft");
        var edit = ById<TextBox>("document.value")!;
        edit.Text = "Keep edits here";
        var documentReturn = await Entry("en-compact-edit", "Needs an answer");
        await Press(documentReturn);
        await Task.Delay(180);
        Check(inSpace && edit.Text == "Keep edits here" &&
            ById<TextBlock>("workspace.status")?.Text == "Save a copy or reset your document edits first.", "unsaved document blocks return");
        capture("en-compact-blocked", this);
        await Press(Named(detail, "Reset"));
        await Press(documentReturn);
        Check(!OnPage && displayed == question && !question.Answer.Task.IsCompleted, "explicit reset permits return");
        app.Stop();
        await Wait("stop question", () => app.Active == null);
        Select(null, root);
        db.ChooseFileReview(null, root, true);
        mode = "agent";
        input.Text = "local-deny";
        await Press(send);
        await Wait("approval", () => app.Pending?.File?.Path == "local-deny.txt");
        var approval = app.Pending!;
        Select(b, root);
        await Wait("approval row", () => Actions().Length == 1);
        await MenuOn(Named(projects,"history." + app.Active!.Id), null, "en-compact-key");
        Check(DraftIntact() && app.Pending == approval && !approval.Answer.Task.IsCompleted, "menu leaves approval and draft untouched");
        await Press(await Entry("en-compact-approval", "Needs approval"));
        Check(ViewingRun && displayed == approval && !approval.Answer.Task.IsCompleted && prefs.Selected == model.Id,
            "return cannot approve or switch model");
        await Task.Delay(180);
        capture("en-compact-review", this);
        await Press(Named(review, "Decline"));
        await Wait("denied", () => app.Active == null);
        Check(!File.Exists(Path.Combine(root, "local-deny.txt")) && Actions().Length == 0, "denial leaves file absent and status hidden");

        Width = 1150;
        Select(null, "");
        await Press(temporaryEntry);
        temporary!.Editor!.Text = "temporary draft";
        const string peer = "3b5cd8e4a414e82d4ca70db0b1c02519a35720216eaaeb126932db317a887904";
        var grant = db.Grant(peer, root, true);
        var create = new JsonObject { ["version"] = 2, ["operation"] = "create", ["operationID"] = Store.Uuid(),
            ["grantID"] = grant.Id, ["projectID"] = grant.Project, ["text"] = "choices" };
        await app.DeviceTask(peer, DeviceProtocol.TaskRequest(DeviceProtocol.Encode(create)), () => true);
        await Wait("remote", () => app.Pending != null);
        var remotePrompt = app.Pending!;
        var fromTemporary = await Entry("en-wide-temporary", "Needs an answer");
        await Press(fromTemporary);
        await Wait("keep", () => exitPrompt?.IsVisible == true);
        await Press(Named(exitPrompt!, "Keep editing"));
        await Wait("kept", () => exitPrompt == null);
        Check(temporary?.Draft == "temporary draft" && !remotePrompt.Answer.Task.IsCompleted, "keep editing cancels navigation");
        await Press(fromTemporary);
        await Wait("revoke", () => exitPrompt?.IsVisible == true);
        db.Withdraw(peer);
        await Press(Named(exitPrompt!, "Discard & leave"));
        await Wait("late callback", () => exitPrompt == null);
        Check(TemporaryChatActive && temporary?.Draft == "temporary draft" && selected == null &&
            !remotePrompt.Answer.Task.IsCompleted && !db.ReadDrafts().Any(d => d.Text == "temporary draft"),
            "revocation during confirmation blocks navigation and does not store draft");
        RefreshDevicesInHistory();
        Check(Actions().Length == 0, "revoked entry disappears");
        app.Stop();
        await Wait("stopped", () => app.Active == null);
        Stale(fromTemporary);
        Check(TemporaryChatActive && Actions().Length == 0 && db.Waiting(a.Id).Single() == queued, "stale temporary exit");
        var replacement = db.Grant(peer, root, true);
        create["operationID"] = Store.Uuid();
        create["projectID"] = replacement.Project;
        create["grantID"] = replacement.Id;
        await app.DeviceTask(peer, DeviceProtocol.TaskRequest(DeviceProtocol.Encode(create)), () => true);
        await Wait("new remote", () => app.Pending != null);
        var next = app.Pending!;
        Stale(fromTemporary);
        Check(exitPrompt == null && TemporaryChatActive, "old entry cannot prompt for replacement grant");
        await Press(Actions().Single());
        await Wait("discard", () => exitPrompt?.IsVisible == true);
        await Press(Named(exitPrompt!, "Discard & leave"));
        await Wait("revealed", () => exitPrompt == null);
        Check(!TemporaryChatActive && ViewingRun && displayed == next && !next.Answer.Task.IsCompleted &&
            !db.ReadDrafts().Any(d => d.Text == "temporary draft"), "explicit discard returns without keeping text or answering");
        capture("en-wide-question", this);
        app.Stop();
        await Wait("stop new remote", () => app.Active == null);
        Check(Actions().Length == 0 && db.Waiting(a.Id).Single() == queued && !db.History(b.Id).Any(), "finished");
    }
}
