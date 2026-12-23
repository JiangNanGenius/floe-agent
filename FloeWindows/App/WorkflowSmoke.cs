// SPDX-License-Identifier: MPL-2.0
using Avalonia.VisualTree;
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckWorkflow(int port, Action<string, Window?> capture)
    {
        if (!Program.Smoke || app.Link != null || app.Active != null) throw new InvalidOperationException();
        prefs.Chinese = true; prefs.Notifications = false; prefs.Theme = "Light";
        Program.ApplyTheme(prefs);
        var model = new ModelProfile("fixture", "Studio", $"http://127.0.0.1:{port}/v1", "fixture", "chat");
        prefs.Models.Add(model); prefs.Selected = model.Id;
        string root = Directory.CreateDirectory(Path.Combine(db.DirectoryPath, "Studio")).FullName;
        var other = db.New("B", "", "chat");
        Select(null, root);
        var log = new List<string>();
        void Require(bool valid, string name)
        {
            if (!valid) throw new InvalidDataException(name);
            log.Add("PASS " + name);
        }
        async Task Wait(string phase, Func<bool> condition)
        {
            for (var i = 0; !condition(); i++)
            {
                if (i == 400) throw new TimeoutException(phase);
                await Task.Delay(25);
            }
            await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
        }
        async Task Pointer(Button button)
        {
            await Task.Delay(150);
            if (!button.IsEffectivelyVisible || !button.IsEnabled) throw new InvalidOperationException("Inactive action");
            var window = (Window)TopLevel.GetTopLevel(button)!;
            var center = button.TranslatePoint(new Rect(button.Bounds.Size).Center, window)!.Value;
            var hit = window.InputHitTest(center);
            if (hit != button && (hit as Control)?.FindLogicalAncestorOfType<Button>() != button &&
                button.GetVisualDescendants().All(x => x != hit)) throw new InvalidDataException("Hit test missed " + AutomationProperties.GetName(button));
            var pointer = new Pointer(Avalonia.Input.Pointer.GetNextFreeId(), PointerType.Mouse, true);
            button.RaiseEvent(new PointerPressedEventArgs(button, pointer, window, center, 1,
                new PointerPointProperties(RawInputModifiers.LeftMouseButton, PointerUpdateKind.LeftButtonPressed), KeyModifiers.None));
            button.RaiseEvent(new PointerReleasedEventArgs(button, pointer, window, center, 2,
                new PointerPointProperties(RawInputModifiers.None, PointerUpdateKind.LeftButtonReleased), KeyModifiers.None, MouseButton.Left));
            pointer.Dispose();
        }
        void KeyPress(KeyModifiers modifiers) => input.RaiseEvent(new KeyEventArgs
            { RoutedEvent = KeyDownEvent, Key = Key.Enter, KeyModifiers = modifiers });
        string FileIn(string name) => Path.Combine(root, name);
        File.WriteAllText(FileIn("keep.txt"), "attachment-snapshot");
        File.WriteAllText(FileIn("remove.txt"), "must-not-appear");
        await Task.Delay(300);
        input.Text = "Draft";
        input.CaretIndex = input.Text.Length;
        input.Focus();
        KeyPress(KeyModifiers.None);
        await Task.Delay(100);
        Require(input.Text!.IndexOfAny(new[] { (char)10, (char)13 }) >= 0 && app.Active == null, "Enter inserts newline without starting a task");
        input.Text = "first";
        Button Named(Control control, string label) => control.GetLogicalDescendants().OfType<Button>()
            .First(b => AutomationProperties.GetName(b) == label || b.Content as string == label);
        await Pointer(Named(this, "项目文件"));
        await Wait("workspace opened", () => workspaceBrowser != null);
        var browser = workspaceBrowser!;
        var list = browser.GetLogicalDescendants().OfType<ListBox>().Single();
        await Wait("workspace listing", () => list.Items.Contains("keep.txt"));
        list.SelectedIndex = list.Items.IndexOf("keep.txt");
        await Wait("preview", () => browser.GetLogicalDescendants().OfType<Button>().Any(b => AutomationProperties.GetAutomationId(b) == "workspace.attach"));
        capture("workspace", browser);
        await Pointer(browser.GetLogicalDescendants().OfType<Button>().Single(b => AutomationProperties.GetAutomationId(b) == "workspace.attach"));
        await Wait("workspace closed", () => workspaceBrowser == null);
        Require(workspaceAttachments.Count == 1 && attachments.Single() == FileIn("keep.txt"), "main window preview attaches inspected bytes");
        File.WriteAllText(FileIn("keep.txt"), "replaced");
        bool stale = false;
        try { await Submit(); } catch (IOException) { stale = true; }
        Require(stale && app.Active == null && input.Text == "first" && attachments.Count == 1, "changed file refused before admission");
        File.WriteAllText(FileIn("keep.txt"), "attachment-snapshot");
        AttachFiles([FileIn("remove.txt")]);
        await Pointer(files.GetLogicalDescendants().OfType<Button>().Last());
        Require(attachments.SequenceEqual(new[]{FileIn("keep.txt")}) && input.IsFocused, "mouse removes one attachment and restores focus");
        mode = "chat";
        Select(other, other.Root);
        input.Text = "Draft in B";
        Select(null, root);
        Require(mode == "chat" && input.Text == "first" && attachments.Count == 1, "draft, mode and attachment follow conversation");
        await Task.Delay(250);
        Require(!compose.GetLogicalDescendants().OfType<Button>().Any(b =>
            AutomationProperties.GetName(b) == "Studio" && b.IsEffectivelyVisible && b.Flyout == null), "chat hides project controls");
        capture("attachments", this);
        KeyPress(KeyModifiers.Control);
        await Wait("admit first", () => ViewingRun && File.Exists(FileIn("first-ready")));
        var a = selected!;
        Require(workspaceAttachments.Count == 0, "admission clears old workspace version binding");
        var displayed = db.DisplayHistory(a.Id).Single().Content;
        Require(displayed.Contains("keep.txt") && !displayed.Contains("attachment-snapshot") &&
            db.History(a.Id).Single().Content.Contains("attachment-snapshot"), "verified attachment names only in the bubble");
        Require(QueueMode && stopRun.IsVisible && !app.Stopping && !preparing, "Ctrl Enter sends and releases composer");
        input.Text = "queued";
        await Pointer(send);
        await Wait("queued", () => db.Waiting(a.Id).Count == 1);
        Require(input.Text == "" && !app.Stopping && db.History(a.Id).Count == 1, "queue does not stop or prematurely append");
        input.Text = "remove this";
        KeyPress(KeyModifiers.Control);
        await Wait("queue 2", () => db.Waiting(a.Id).Count == 2);
        var actions = queuePanel.GetLogicalDescendants().OfType<Button>().Where(b => b.Flyout != null).ToArray();
        ((MenuItem)((MenuFlyout)actions.Last().Flyout!).Items[1]!).RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Require(db.Waiting(a.Id).First().Preview == "remove this", "move pending message to front");
        await Pointer(queuePanel.GetLogicalDescendants().OfType<Button>().First(b =>
            AutomationProperties.GetName(b) == "移除 remove this"));
        Require(db.Waiting(a.Id).Count == 1, "remove one queued item");
        input.Text = "draft while busy";
        await Task.Delay(200);
        capture("queued", this);
        var staleStop = stopRun;
        var staleSend = send;
        Select(other, other.Root);
        staleSend.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        staleStop.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Require(input.Text == "Draft in B" && !app.Stopping && db.Waiting(a.Id).Count == 1, "stale buttons cannot control a different task");
        File.WriteAllText(FileIn("release"), "");
        await Wait("background queue", () => app.Active == null && db.RunAnswer(db.Threads().Single(t => t.Id == a.Id)) == "queued result");
        Require(selected?.Id == other.Id && input.Text == "Draft in B" && db.Waiting(a.Id).Count == 0, "background queue drains only into original task");
        Select(db.Threads().Single(t => t.Id == a.Id), root);
        Require(input.Text == "draft while busy", "background completion preserves unsent draft");
        input.Text = "steer-start";
        await Pointer(send);
        await Wait("steer ready", () => File.Exists(FileIn("steer-ready")));
        input.Text = "change direction";
        await Pointer(send);
        await Wait("steer row", () => db.Waiting(a.Id).Count == 1);
        await Pointer(queuePanel.GetLogicalDescendants().OfType<Button>().First());
        await Wait("promoted", () => app.Active == null);
        Require(db.RunAnswer(selected!)?.EndsWith("steered result") == true && db.Waiting(a.Id).Count == 0, "promote queued text into the current model turn");
        input.Text = "stop-start";
        await Pointer(send);
        await Wait("stop ready", () => File.Exists(FileIn("stop-ready")));
        input.Text = "after cancellation";
        await Pointer(send);
        await Pointer(stopRun);
        await Wait("stopped", () => app.Active == null);
        Require(selected?.Outcome == "cancelled" && db.Waiting(a.Id).Count == 1, "stop leaves next message unsent");
        await Task.Delay(200);
        capture("stopped-queue", this);
        input.Text = "Unsaved";
        MenuFlyout FirstActions() => (MenuFlyout)transcript.GetLogicalDescendants().OfType<Button>().First(b => b.Flyout is MenuFlyout).Flyout!;
        var reuse = (MenuItem)FirstActions().Items[1]!;
        reuse.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Require(input.Text == "Unsaved\n\nfirst" && attachments.Count == 0, "reuse visible prompt without embedded file name or bytes");
        db.Append(other.Id, new("user", "legacy\n\n--- doc.txt ---\ncontents"));
        Select(other, "");
        reuse.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Require(input.Text == "Draft in B" && FirstActions().Items.Count == 1, "stale reuse ignored and legacy file requires text selection");
        await Pointer(Named(projects, "收起 Studio"));
        Require(selected?.Id == other.Id && input.Text == "Draft in B" && folded.Contains(root), "disclosure changes only expansion");
        await Pointer(Named(projects, "Studio"));
        Require(selected == null && project == root && db.RestoreSelection() == (null, root) && !folded.Contains(root),
            "project name opens empty task without inserting history");
        input.Text = "Project draft";
        await Pointer(newTask);
        Require(project == "" && input.Text == "" && db.RestoreSelection() == (null, ""), "independent home keeps project draft separate");
        await Pointer(Named(projects, "Studio"));
        Require(input.Text == "Project draft", "project draft restored");
        await Task.Delay(180);
        var row = Named(projects, a.Title);
        ((MenuItem)row.ContextMenu!.Items[0]!).RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Require(db.HistoryFlags()[a.Id] == "pinned", "pin persists");
        await Task.Delay(180);
        row = Named(projects, a.Title);
        ((MenuItem)row.ContextMenu!.Items[1]!).RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Require(db.HistoryFlags()[a.Id] == "archived", "archive keeps history");
        await Pointer(remoteFilter);
        await Pointer(Named(projects, "归档"));
        await Task.Delay(250);
        capture("archive", this);
        await Pointer(Named(threads, "恢复 " + a.Title));
        Require(selected?.Id == a.Id && input.Text == "Unsaved\n\nfirst" && db.Waiting(a.Id).Count == 1 && db.HistoryFlags().Count == 0,
            "restore opens original draft and unsent queue");
        await Pointer(remoteFilter);
        await Pointer(Named(projects, "需核对"));
        await Task.Delay(220);
        capture("task-center", this);
        await Pointer(Named(threads, a.Title));
        await Task.Delay(220);
        capture("grouped", this);
        var settingsButton = this.GetLogicalDescendants().OfType<Button>().Single(b => AutomationProperties.GetAutomationId(b) == "sidebar.settings");
        await Pointer(settingsButton);
        await Wait("settings", () => OwnedWindows.Count == 1);
        var settingsWindow = OwnedWindows.Single();
        void Esc() => settingsWindow.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = Key.Escape });
        OpenSettingsCategory(settingsWindow, "模型供应商");
        await Pointer(Named(settingsWindow, "添加模型"));
        TextBox[] Fields() => settingsWindow.GetLogicalDescendants().OfType<TextBox>().ToArray();
        var count = prefs.Models.Count;
        Fields()[0].Text = "cancelled";
        Esc();
        Require(settingsWindow.IsVisible && prefs.Models.Count == count, "Esc cancels model edit and returns to list");
        await Pointer(Named(settingsWindow, "添加模型"));
        Fields()[0].Text = "Studio draft";
        Fields()[1].Text = model.BaseUrl;
        Fields()[2].Text = "second";
        await Pointer(Named(settingsWindow, "保存"));
        Require(settingsWindow.IsVisible && prefs.Models.Count == count + 1 && db.Load().Selected == model.Id, "save only new profile and preserve default");
        Esc();
        await Wait("return to task", () => OwnedWindows.Count == 0 && input.IsFocused);
        Require(input.Text == "Unsaved\n\nfirst" && selected?.Id == a.Id, "settings return to same conversation with draft and focus");
        var restart = Directory.CreateDirectory(Path.Combine(db.DirectoryPath, "recovery")).FullName;
        using (var store = new Store(restart))
        {
            store.PrepareQueue();
            var pending = new WaitingInput(a.Id, Store.Uuid(), Store.Uuid(), "reserved", false);
            store.Put(a);
            store.QueueInput(pending, new("user", pending.Preview));
            store.QueueInput(pending with { Id = Store.Uuid(), Preview = "unsent" }, new("user", "unsent"));
            store.StartRun(a with { Run = pending.Id, Outcome = "running" }, new("user", pending.Preview), null);
        }
        using (var recovered = new Store(restart))
        {
            recovered.PrepareQueue();
            Require(recovered.Threads().Single().Outcome == "interrupted" &&
                recovered.Waiting(a.Id).Single().Preview == "unsent" && recovered.History(a.Id).Count == 1,
                "restart drops admitted input and retains unsent without replay");
        }
        File.WriteAllLines(Path.Combine(db.DirectoryPath, "workflow-passed"), log);
    }
}
