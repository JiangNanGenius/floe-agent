// SPDX-License-Identifier: MPL-2.0
using Avalonia.Interactivity;
using Avalonia.Input;
using Avalonia.Automation;
using Avalonia.LogicalTree;
using Floe.Windows.Link;
using System.Text.Json.Nodes;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    // Real view tree, runtime and provider process. The test transport supplies
    // a synthetic authenticated peer and never starts the public device link.
    private async Task CheckTaskConsole(int port, Action<string, Window?> captureDialog)
    {
        if (!Program.Smoke || app.Link != null || app.Active != null) throw new InvalidOperationException();
        const string peer = "3b5cd8e4a414e82d4ca70db0b1c02519a35720216eaaeb126932db317a887904";
        var folder = Directory.CreateDirectory(Path.Combine(db.DirectoryPath, "Studio")).FullName;
        var grant = db.Grant(peer, folder, true);
        var local = db.New("Local notes", db.DirectoryPath, "chat");
        var model = new ModelProfile("console", "Studio", $"http://127.0.0.1:{port}/v1", "fixture", "chat");
        prefs.Models.Add(model);
        prefs.Selected = model.Id;
        prefs.Executor = true;
        prefs.Notifications = false;
        prefs.Chinese = true;
        Select(null, folder);
        await Capture("new-task");
        prefs.Theme = "Dark";
        Program.ApplyTheme(prefs);
        await Capture("new-task-dark");
        void Shortcut(Key key) => RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent,
            Key = key, KeyModifiers = KeyModifiers.Control });
        Button ActionNamed(string label) => this.GetLogicalDescendants().OfType<Button>()
            .Single(x => x.IsEffectivelyVisible && AutomationProperties.GetName(x) == label);
        void Choose(string key, int index)
        {
            var menu = (MenuFlyout)ActionNamed(key).Flyout!;
            ((MenuItem)menu.Items[index]!).RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        }
        input.Text = "Draft";
        Choose("示例", 1);
        Require(input.Text == "Draft\n梳理项目的目录结构" && app.Active == null, "Example replaced draft or submitted");
        string saved = input.Text!;
        Shortcut(Key.B);
        Require(!sidebar.IsVisible, "Sidebar shortcut");
        await Capture("collapsed-dark");
        await PressDesktopButton(ActionNamed("显示侧栏"));
        Require(sidebar.IsVisible && input.Text == saved, "Restore sidebar");
        Shortcut(Key.F);
        Require(search.IsVisible && search.IsFocused, "Search focus");
        search.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = Key.Escape });
        Require(!search.IsVisible && input.IsFocused, "Search return focus");
        Choose("智能体", 1);
        Require(input.Text == saved && mode == "plan", "Mode changed draft");
        prefs.Models.Add(model with { Id = "other", Name = new string('M', 95) });
        LayoutApp();
        var modelButton = compose.GetLogicalDescendants().OfType<Button>()
            .Single(b => AutomationProperties.GetName(b) == "Studio" && b.Flyout != null);
        ((MenuItem)((MenuFlyout)modelButton.Flyout!).Items[prefs.Models.Count-1]!).RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Require(prefs.Selected == "other" && input.Text == saved, "Model changed draft");
        prefs.Chinese = false;
        Width = MinWidth; Height = MinHeight;
        LayoutApp();
        await Capture("minimum-dark-en");
        Require(input.Bounds.Width > 100 && send.Bounds.Width >= 30 && compose.Bounds.Width >= 500, "Narrow composer controls");
        var devicePage = SettingsDialog();
        await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
        var devices = OwnedWindows.Single();
        try
        {
            OpenSettingsCategory(devices, "Devices Beta");
            devices.Width = devices.MinWidth;
            devices.GetLogicalDescendants().OfType<Expander>().First().IsExpanded = true;
            await Task.Delay(475);
            var toggles = devices.GetLogicalDescendants().OfType<ToggleSwitch>().ToArray();
            Require(toggles.Length == 5 && toggles.All(b => b.Bounds.Width > 30 && b.Focusable), "Role switches");
            Require(toggles[1].Focus(NavigationMethod.Tab), "Tab focus");
            captureDialog("devices-expanded-en", devices);
        }
        finally { devices.Close(); }
        await devicePage;
        var beforeEdit=prefs.Models.ToArray();
        var defaultModel=prefs.Selected;
        var settings = SettingsDialog();
        await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
        var window = OwnedWindows.Single();
        try
        {
            captureDialog("settings-dark-en", window);
            Click(window.GetLogicalDescendants().OfType<Button>().Single(b => AutomationProperties.GetName(b) == "Model providers"));
            await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
            captureDialog("models-dark-en", window);
            Click(window.GetLogicalDescendants().OfType<Button>().Single(b => AutomationProperties.GetName(b) == "Add model"));
            await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
            Button NavItem(string name) => window.GetLogicalDescendants().OfType<Button>().Single(b => AutomationProperties.GetName(b) == name);
            Button SaveButton() => window.GetLogicalDescendants().OfType<Button>().Single(b => b.Content is "Save");
            var fields = ModelEditorFields(window);
            fields[0].Text = "Studio – test";
            fields[1].Text = "invalid";
            fields[2].Text = "local-preview";
            Click(NavItem("Web search"));
            var searchUrl = (TextBox)SettingsTarget(window,"provider")!;
            searchUrl.Text = "invalid";
            Click(NavItem("General"));
            Click(SaveButton());
            await Task.Delay(200);
            Require(searchUrl.IsFocused && searchUrl.Text == "invalid", "Search validation did not restore editor");
            captureDialog("search-validation", window);
            searchUrl.Text = "";
            Click(NavItem("General"));
            Click(SaveButton());
            await Task.Delay(200);
            Require(fields[1].IsFocused && fields[2].Text == "local-preview" && prefs.Models.SequenceEqual(beforeEdit) && prefs.Selected==defaultModel,
                "Model validation lost edit");
            fields[1].Text = "http://127.0.0.1:1/v1";
            Click(NavItem("General"));
            Click(SaveButton());
            await Task.Delay(200);
            Require(window.IsVisible && fields[0].IsFocused && prefs.Models.SequenceEqual(beforeEdit) && prefs.Selected==defaultModel, "Hidden save changed a model");
            Require(fields[3].Watermark == "Enter a key if required", "New profile should have no saved key");
            captureDialog("edit-model-dark-en", window);
        }
        finally { window.Close(); }
        await settings;
        Width = 1180; Height = 800;
        prefs.Models.RemoveAt(prefs.Models.Count - 1);
        prefs.Selected = model.Id;
        prefs.Chinese = true;
        input.Text = "";
        mode = "agent";
        prefs.Theme = "Light";
        Program.ApplyTheme(prefs);
        await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
        Select(local, local.Root);
        input.Text = "Draft in A";
        static void Require(bool ok, string what)
        {
            if (!ok) throw new InvalidDataException(what);
        }
        static void Click(Button button) => button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        async Task WaitFor(Func<bool> condition)
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
            while (!condition()) await Task.Delay(20, timeout.Token);
            await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
        }
        async Task Capture(string name)
        {
            if (name.Contains("approval") || name.Contains("minimum") || name.Contains("new-task")) await Task.Delay(420);
            await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
            captureDialog(name, this);
        }
        async Task<string> Start(string prompt)
        {
            var create = new JsonObject
            {
                ["version"] = 2, ["operation"] = "create", ["operationID"] = Store.Uuid(),
                ["grantID"] = grant.Id, ["projectID"] = grant.Project, ["text"] = prompt
            };
            var reply = await app.DeviceTask(peer, DeviceProtocol.TaskRequest(DeviceProtocol.Encode(create)), () => true);
            return (string)reply["receipt"]!["conversationID"]!;
        }
        void CheckBackground()
        {
            Require(selected?.Id == local.Id && !ViewingRun && input.Text == "Draft in A", "Lost local selection or draft");
            Require(displayed == null && review.Child == null && !terminal.IsVisible, "Cross-chat prompt or activity");
            Require(!send.IsEnabled && !stopRun.IsVisible && !app.Stopping &&
                ActionNamed(T("返回正在运行的任务", "Return to Running Task")).IsEnabled, "Cross-chat stop");
        }
        var staleSend = send;
        var id = await Start("请整理评审报告");
        await WaitFor(() => app.Pending?.Question == true);
        CheckBackground();
        Click(staleSend);
        CheckBackground();
        await Capture("background-zh");
        await PressDesktopButton(ActionNamed(T("返回正在运行的任务", "Return to Running Task")));
        Require(ViewingRun && selected?.Id == id && review.Child != null && !app.Stopping, "Open pending task");
        Require(taskContext.Text!.Contains("待回答") && taskContext.Text.Contains("Studio") &&
            taskContext.Text.Contains(Store.DeviceLabel(peer)), "Missing source or project");
        await Capture("question-zh");
        Require(db.ScheduleOwner(id) == null && !db.LocalDelegationOwner(selected!), "Remote run became eligible for local execution");
        Require(answerBox?.IsFocused == true && !compose.IsVisible && live.Text != "正在处理…", "Question focus");
        prefs.Chinese = false;
        LayoutApp();
        await Capture("question-en");
        Require(answerBox?.IsFocused == true && taskContext.Text!.Contains("Needs an answer"), "English focus");
        prefs.Chinese = true;
        LayoutApp();
        var oldStop = review.GetLogicalDescendants().OfType<Button>().Single(b => (string?)b.Content == "停止任务");
        var staleAnswer = review.GetLogicalDescendants().OfType<Button>().Last();
        review.GetLogicalDescendants().OfType<TextBox>().Single().Text = "wrong";
        Select(local, local.Root);
        Click(staleAnswer);
        Click(oldStop);
        CheckBackground();
        Require(app.Pending?.Answer.Task.IsCompleted == false, "Stale answer from A");
        ShowRemoteTasks();
        Require(answerBox?.Text == "wrong" && !compose.IsVisible, "Answer draft lost");
        review.GetLogicalDescendants().OfType<TextBox>().Single().Text = "Report";
        Click(review.GetLogicalDescendants().OfType<Button>().Last());
        await WaitFor(() => app.Pending?.Question == false);
        await Capture("approval-zh");
        Require(!compose.IsVisible && live.Text != "正在处理…" && taskContext.Text!.Contains("待审批"), "Approval status");
        var oldAllow = review.GetLogicalDescendants().OfType<Button>().Last();
        prefs.Chinese = false;
        remoteOnly = false;
        Select(local, local.Root);
        CheckBackground();
        Click(oldAllow);
        Require(app.Pending?.Answer.Task.IsCompleted == false, "Stale approval from A");
        await Capture("background-en");
        var pendingApproval = app.Pending;
        var runningApproval = app.Active;
        ShowNotifiedTask();
        Require(inCenter && centerPage == CenterPage.All && selected?.Id == local.Id && !ViewingRun &&
            input.Text == "Draft in A" && pendingApproval?.Answer.Task.IsCompleted == false &&
            ReferenceEquals(pendingApproval, app.Pending), "Notification leaves the choice to the user");
        Button? ApprovalRow() => centerRows.GetLogicalDescendants().OfType<Button>()
            .SingleOrDefault(b => AutomationProperties.GetAutomationId(b) == "history." + id);
        await WaitFor(() => ApprovalRow()?.IsEffectivelyVisible == true);
        await PressDesktopButton(ApprovalRow()!);
        Require(ViewingRun && selected?.Id == id && selected.Run == runningApproval?.Run &&
            ReferenceEquals(pendingApproval, app.Pending) && app.Pending?.Answer.Task.IsCompleted == false &&
            taskContext.Text!.Contains("Needs approval"), "Open approval from the selected notification row");
        await Capture("approval-en");
        var labels = review.GetLogicalDescendants().OfType<TextBlock>().Select(x => x.Text).ToArray();
        Require(labels.Contains("Create file") && labels.Contains("Target path  review.txt") &&
            labels.Contains("approved only") && review.GetLogicalDescendants().OfType<Expander>().Single().Content
                is SelectableTextBlock raw && raw.Text!.Contains("workspace.createFile"), "Approval preview");
        Click(review.GetLogicalDescendants().OfType<Button>().First());
        await app.OwnedRun!.WaitAsync(TimeSpan.FromSeconds(15));
        Require(!File.Exists(Path.Combine(folder, "review.txt")) && db.RunAnswer(selected!) == "Floe · 验证通过" &&
            taskContext.Text!.Contains("Completed") && !retry.IsVisible, "Result or declined write");
        await Capture("completed-en");
        Select(local, local.Root);
        var stopped = await Start("Check status");
        await WaitFor(() => app.Pending != null);
        CheckBackground();
        await PressDesktopButton(ActionNamed(T("返回正在运行的任务", "Return to Running Task")));
        Require(ViewingRun && !app.Stopping && selected?.Id == stopped, "Stop navigation");
        Click(review.GetLogicalDescendants().OfType<Button>().Single(b => (string?)b.Content == "Stop task"));
        await app.OwnedRun!.WaitAsync(TimeSpan.FromSeconds(15));
        Require(selected?.Outcome == "cancelled", "Stop on selected task");
        var interrupted = new Conversation(Store.Uuid(), "Review summary", folder, "agent", Store.Now, Store.Uuid(), "interrupted");
        db.StartRun(interrupted, new("user", interrupted.Title), grant);
        db.Reserve(grant, Store.Uuid(), "legacy");
        db.Reserve(grant, Store.Uuid(), "approval", interrupted);
        ShowRemoteTasks();
        Require(selected?.Id == interrupted.Id && taskContext.Text!.Contains("Interrupted") &&
            taskContext.Text.Contains("Check the conversation") && !retry.IsVisible && origins[interrupted.Id].Uncertain,
            "Interrupted task should direct the user to review before retrying");
        await Capture("interrupted-en");
        prefs.Chinese = true;
        LayoutApp();
        await Capture("interrupted-zh");
        prefs.Chinese = false;
        LayoutApp();
        db.Withdraw(peer);
        RefreshDevicesInHistory();
        Require(taskContext.Text!.Contains("Project access revoked"), "Revocation label");
        await Capture("revoked-en");
        foreach (var item in new[] { id, stopped, interrupted.Id, local.Id }) db.Delete(item);
        Require(db.DeviceOrigins(out _).Count == 0, "Removed conversations retained device labels");
        File.WriteAllText(Path.Combine(db.DirectoryPath, "console-passed"), "OK");
    }
}
