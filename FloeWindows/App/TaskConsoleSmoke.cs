// SPDX-License-Identifier: MPL-2.0
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Floe.Windows.Link;
using System.Text.Json.Nodes;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    // Real view tree, runtime and provider process. The test transport supplies
    // a synthetic authenticated peer and never starts the public device link.
    private async Task CheckTaskConsole(int port, Action<string> capture)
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
            await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
            capture(name);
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
            Require((string?)send.Content == T("查看任务", "View task") && !app.Stopping, "Cross-chat stop");
        }
        var staleSend = send;
        var id = await Start("请整理评审报告");
        await WaitFor(() => app.Pending?.Question == true);
        CheckBackground();
        Click(staleSend);
        CheckBackground();
        await Capture("background-zh");
        Click(send);
        Require(ViewingRun && selected?.Id == id && review.Child != null && !app.Stopping, "Open pending task");
        Require(taskContext.Text!.Contains("待回答") && taskContext.Text.Contains("Studio") &&
            taskContext.Text.Contains(Store.DeviceLabel(peer)), "Missing source or project");
        await Capture("question-zh");
        Require(answerBox?.IsFocused == true && !compose.IsVisible && live.Text != "正在处理…", "Question focus");
        prefs.Chinese = false;
        LayoutApp();
        await Capture("question-en");
        Require(answerBox?.IsFocused == true && status.Text!.Contains("Needs an answer"), "English focus");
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
        Require(!compose.IsVisible && live.Text != "正在处理…" && status.Text!.Contains("待审批"), "Approval status");
        var oldAllow = review.GetLogicalDescendants().OfType<Button>().Last();
        prefs.Chinese = false;
        remoteOnly = false;
        Select(local, local.Root);
        CheckBackground();
        Click(oldAllow);
        Require(app.Pending?.Answer.Task.IsCompleted == false, "Stale approval from A");
        await Capture("background-en");
        ShowNotifiedTask();
        Require(ViewingRun && taskContext.Text!.Contains("Needs approval"), "Open approval from notification");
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
        Click(send);
        Require(ViewingRun && !app.Stopping && selected?.Id == stopped, "Stop navigation");
        Click(review.GetLogicalDescendants().OfType<Button>().Single(b => (string?)b.Content == "Stop task"));
        await app.OwnedRun!.WaitAsync(TimeSpan.FromSeconds(15));
        Require(selected?.Outcome == "cancelled", "Stop on selected task");
        var interrupted = new Conversation(Store.Uuid(), "Review summary", folder, "agent", Store.Now, Store.Uuid(), "interrupted");
        db.StartRun(interrupted, new("user", interrupted.Title), grant);
        db.Reserve(grant, Store.Uuid(), "legacy");
        db.Reserve(grant, Store.Uuid(), "approval", interrupted);
        lastFinishedRemote = null;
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
