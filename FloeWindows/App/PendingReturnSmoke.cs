// SPDX-License-Identifier: MPL-2.0
#if DEBUG
using Avalonia.Automation;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckPendingReturn(int port, Action<string, Window?> capture)
    {
        if (!Program.Smoke || ShowActivated || app.Link != null || app.Active != null) throw new InvalidOperationException();
        prefs.Chinese = true;
        prefs.Notifications = false;
        prefs.Models.Add(new("fixture", "Studio", $"http://127.0.0.1:{port}/v1", "fixture", "chat"));
        prefs.Selected = "fixture";
        if (OperatingSystem.IsMacOS()) SystemDecorations = Avalonia.Controls.SystemDecorations.None;
        Width = 1150; Height = 978;
        string root = Directory.CreateDirectory(Path.Combine(db.DirectoryPath, "Studio")).FullName;
        string file = Path.Combine(root, "draft.txt");
        File.WriteAllText(file, "unsent file");
        void Check(bool ok, string label)
        {
            if (!ok) throw new InvalidDataException(label);
            File.AppendAllText(Path.Combine(db.DirectoryPath, "pending.log"), "PASS " + label + "\n");
        }
        async Task Wait(string name, Func<bool> ready)
        {
            for (int i = 0; !ready(); i++)
            {
                if (i > 320) throw new TimeoutException(name);
                await Task.Delay(25);
            }
            await Task.Delay(180);
        }
        Button Named(string name) => review.GetLogicalDescendants().OfType<Button>().First(b =>
            b.IsEffectivelyVisible && (b.Content as string == name || AutomationProperties.GetName(b) == name));
        Button[] Actions() => this.GetLogicalDescendants().OfType<Button>().Where(b => b.IsEffectivelyVisible &&
            AutomationProperties.GetAutomationId(b) == "workspace.returnToActiveTask").ToArray();
        Button Entry(string image, string label)
        {
            var button = Actions().Single();
            Check(button.GetLogicalDescendants().OfType<TextBlock>().Any(t => t.Text == label && t.Bounds.Width > 0) &&
                button.TranslatePoint(default, this) is { Y: < 53 } pos && pos.X + button.Bounds.Width <= Bounds.Width + 1 &&
                !conversation.IsVisible && inspector.IsVisible && button.IsEffectivelyEnabled &&
                AutomationProperties.GetName(button) == T("返回正在运行的任务", "Return to Running Task"), image + " header hit target");
            Refresh();
            Check(Actions().Single() == button, image + " refresh keeps pointer target");
            capture(image, this);
            return button;
        }
        static void Stale(Button button) => button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        void Release(string name) => File.WriteAllText(Path.Combine(db.DirectoryPath, name), "");

        LayoutApp();
        Select(null, root);
        mode = "chat";
        input.Text = "choices";
        await PressDesktopButton(send);
        await Wait("running", () => ViewingRun && !preparing);
        input.Text = "A draft";
        var editor = input;
        await ChooseInspectorAction("browser");
        Check(taskBrowser != null && divider.IsVisible && conversation.IsVisible && Actions().Length == 0,
            "wide reader starts beside the active task");
        await PressDesktopButton(taskBrowser!.GetLogicalDescendants().OfType<Button>().Single(b =>
            AutomationProperties.GetAutomationId(b) == "reader.expand"));
        await Wait("full reader",()=>!conversation.IsVisible && readerExpanded);
        Check(taskBrowser != null && !conversation.IsVisible && Actions().Length == 0, "reader hides task without a pending action");
        Release("question");
        await Wait("question", () => app.Pending?.Card != null);
        var question = app.Pending!;
        var fromBrowser = Entry("zh-wide-reader", "待回答");
        await PressDesktopButton(fromBrowser);
        await Wait("review", () => conversation.IsVisible && displayed == question && taskBrowser == null);
        Check(input == editor && input.Text == "A draft" && !question.Answer.Task.IsCompleted && Actions().Length == 0,
            "reader return reveals mounted question without submitting draft");
        await PressDesktopButton(Named("PDF"));
        var panel = review.Child;
        var oldChoice = Named("Text");
        var oldNext = Named("下一步");
        var oldDecline = Named("拒绝");
        var oldStop = Named("停止任务");
        bool StillPending() => ReferenceEquals(displayed, question) && ReferenceEquals(app.Pending, question) &&
            !app.Stopping && !question.Answer.Task.IsCompleted && question.Card!.Selection.SetEquals(["a"]) &&
            review.Child == panel && editor == input && input.Text == "A draft";
        await PressDesktopButton(remoteFilter);
        await Wait("center hides question", () => inCenter && !conversation.IsVisible);
        Check(ViewingRun && StillPending(), "task center retains the mounted question");
        Stale(oldChoice);
        Check(StillPending(), "hidden question cannot change selection");
        Stale(oldNext);
        Stale(oldDecline);
        Stale(oldStop);
        Check(StillPending(), "hidden question cannot advance, decline or stop");
        var fromCenter = Actions().Single();
        await PressDesktopButton(fromCenter);
        await Wait("back to same question", () => !OnPage && conversation.IsVisible);
        Stale(fromCenter);
        Check(StillPending() && Actions().Length == 0, "second return cannot reopen or settle the question");
        await ChooseInspectorAction("progress");
        Check(conversation.IsVisible && divider.IsVisible && Actions().Length == 0, "split view has no duplicate action");
        Width = 740;
        await Wait("compact", () => !conversation.IsVisible);
        var fromProgress = Entry("zh-compact-progress", "待回答");
        Stale(oldChoice);
        Stale(oldNext);
        Check(StillPending() && !conversation.IsVisible, "compact inspector fences hidden question handlers");
        Stale(fromBrowser);
        Check(progressPane != null && !conversation.IsVisible, "detached reader action ignored");
        await PressDesktopButton(fromProgress);
        await Wait("choices", () => conversation.IsVisible && !inspector.IsVisible);
        Check(review.Child == panel && question.Card!.Selection.SetEquals(["a"]) && !question.Answer.Task.IsCompleted &&
            input.Text == "A draft" && db.Waiting(selected!.Id).Count == 0, "same choices and draft, nothing queued or answered");
        capture("zh-compact-question", this);
        await ChooseInspectorAction("files");
        var stopped = Entry("zh-compact-files", "待回答");
        app.Stop();
        await Wait("stopped", () => app.Active == null);
        Stale(stopped);
        Check(Actions().Length == 0 && workspaceBrowser != null, "stopped task cannot be reopened from a stale action");
        HideInspector();

        prefs.Chinese = false;
        var other = db.New("Second task", root, "chat");
        Select(null, root);
        db.ChooseFileReview(null, root, true);
        mode = "agent";
        input.Text = "local-deny";
        await PressDesktopButton(send);
        await Wait("approval run", () => ViewingRun && !preparing);
        var run = app.Active!;
        await ChooseInspectorAction("files");
        Check(Actions().Length == 0, "files quiet before request");
        Release("approval");
        await Wait("file approval", () => app.Pending?.File != null);
        var approval = app.Pending!;
        var fromFiles = Entry("en-compact-files", "Needs approval");
        Stale(stopped);
        Check(!conversation.IsVisible && ReferenceEquals(app.Active, run), "previous run cannot reveal new approval");
        Width = 1150;
        await Wait("split", () => conversation.IsVisible);
        Stale(fromFiles);
        Check(Actions().Length == 0 && workspaceBrowser != null && displayed == approval, "resizing invalidates compact action");
        capture("en-wide-split", this);
        var oldAllow = Named("Allow once");
        var oldDeny = Named("Decline");
        Width = 740;
        await Wait("files compact", () => !conversation.IsVisible);
        Stale(oldAllow);
        Stale(oldDeny);
        Check(!approval.Answer.Task.IsCompleted && !app.Stopping && ReferenceEquals(app.Pending, approval) &&
            !File.Exists(Path.Combine(root,"local-deny.txt")), "hidden file review cannot approve or decline");
        await PressDesktopButton(Actions().Single());
        await Wait("approval shown", () => conversation.IsVisible && displayed == approval);
        Check(!approval.Answer.Task.IsCompleted && !File.Exists(Path.Combine(root,"local-deny.txt")), "return cannot approve");
        Select(other, root);
        input.Text = "B draft";
        await AddPickedFiles([file]);
        input.SelectionStart = 2; input.SelectionEnd = 6;
        await ChooseInspectorAction("files");
        var otherAction = Entry("en-compact-other", "Needs approval");
        await PressDesktopButton(otherAction);
        await Wait("original task", () => conversation.IsVisible && ViewingRun && displayed == approval);
        Check(!approval.Answer.Task.IsCompleted && selected?.Id == run.Id && selected.Run == run.Run &&
            attachments.Count == 0 && input.Text != "B draft", "other inspector returns to exact owner without sending or approving");
        capture("en-compact-approval", this);
        await PressDesktopButton(Named("Decline"));
        await Wait("declined", () => app.Active == null);
        Select(other, root);
        await Task.Delay(200);
        Stale(otherAction);
        Check(selected == other && input.Text == "B draft" && input.SelectedText == "draf" && attachments.SequenceEqual([file]) &&
            !db.History(other.Id).Any() && !File.Exists(Path.Combine(root, "local-deny.txt")), "declined file absent, other task selection and attachment intact");
    }
}
#endif
