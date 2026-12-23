// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Border taskReturn = new(), pageReturn = new(), temporaryReturn = new();
    private Border? returnSlot;
    private object? returnPage;
    private Conversation? returnRun;
    private TextBlock? returnStatus;
    private Func<bool>? blockDocumentExit;

    // Keep a single live action. Streaming and prompt changes must not replace
    // the button between pointer down and pointer up. A page or run change must.
    private void UpdateActiveReturn(bool recheck = false)
    {
        var slot = TemporaryChatActive ? temporaryReturn : OnPage ? pageReturn : taskReturn;
        var context = OnPage ? pageHeader.Content : null;
        var run = app.Active;
        bool hidden = run == null || slot == taskReturn && ViewingRun || recheck && !app.CanRevealRun(run);
        if (hidden || returnSlot != slot || returnPage != context || !ReferenceEquals(returnRun, run))
        {
            if (returnSlot != null) returnSlot.Child = null;
            returnSlot = null;
            returnStatus = null;
            returnRun = null;
            returnPage = null;
        }
        if (hidden || run == null) return;
        if (returnSlot == null)
        {
            if (!app.CanRevealRun(run)) return;
            var name = T("返回正在运行的任务", "Return to Running Task");
            Button button = null!;
            button = Do("", () => OpenActive(run, button));
            Hint(button, name);
            AutomationProperties.SetAutomationId(button, "workspace.returnToActiveTask");
            button.Padding = new(7, 4);
            button.MinHeight = 40;
            button.CornerRadius = new(12);
            returnStatus = Single("", 12, true);
            var row = Row(Glyph("steer", Accent, 16), returnStatus);
            row.Spacing = 5;
            button.Content = row;
            slot.Child = button;
            returnSlot = slot;
            returnRun = run;
            returnPage = context;
        }
        var state = StateOf(run);
        returnStatus!.Text = state;
        returnStatus.Foreground = app.Pending != null ? PendingInk : Accent;
        var action = (Button)slot.Child!;
        action.IsEnabled = !app.Stopping && !closing && !Exiting && !updating;
        AutomationProperties.SetHelpText(action, state);
    }

    // Notifications and header navigation resolve the same original run again
    // after a discard prompt. Never substitute the next active conversation.
    private void OpenActive()
    {
        if (app.Active is { } run) OpenActive(run, null);
    }

    private void OpenActive(Conversation run, Button? source)
    {
        if (closing || Exiting || updating || preparing || !IsVisible ||
            source != null && (returnSlot?.Child != source || !source.IsEffectivelyVisible || !source.IsEffectivelyEnabled) ||
            !app.CanRevealRun(run)) return;
        if (blockDocumentExit?.Invoke() == true) return;
        if (CheckTemporaryExit(() => OpenActive(run, source))) return;
        var live = db.Threads().Find(t => t.Id == run.Id);
        if (live == null || live.Run != run.Run || live.Root != run.Root || live.Outcome != "running" ||
            db.HistoryFlags().GetValueOrDefault(run.Id) == "archived") return;
        var scope = inCenter ? CurrentScope : null;
        Select(live, live.Root);
        if (OnPage || !ViewingRun) return;
        if (scope != null) returnToResults = scope;
        search.Text = "";
        search.IsVisible = false;
    }
}
