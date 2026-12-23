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
            var center = button.TranslatePoint(new Rect(button.Bounds.Size).Center, this)!.Value;
            var hit = this.InputHitTest(center);
            if (hit != button && (hit as Control)?.FindLogicalAncestorOfType<Button>() != button &&
                button.GetVisualDescendants().All(x => x != hit)) throw new InvalidDataException("Hit test missed " + AutomationProperties.GetName(button));
            var pointer = new Pointer(Avalonia.Input.Pointer.GetNextFreeId(), PointerType.Mouse, true);
            button.RaiseEvent(new PointerPressedEventArgs(button, pointer, this, center, 1,
                new PointerPointProperties(RawInputModifiers.LeftMouseButton, PointerUpdateKind.LeftButtonPressed), KeyModifiers.None));
            button.RaiseEvent(new PointerReleasedEventArgs(button, pointer, this, center, 2,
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
        AttachFiles([FileIn("keep.txt"), FileIn("remove.txt")]);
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
