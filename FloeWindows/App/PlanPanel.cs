// SPDX-License-Identifier: MPL-2.0
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Border planPanel = new();
    private readonly HashSet<string> hiddenPlans = [];
    private bool startingPlan;
    private bool hasPlanReceipt;

    // Keep the action and its feedback together. A top-right toast covers the collapse button.
    private void PlanIssue(string message)
    {
        if (planPanel.IsVisible && planPanel.Child is Border { Child: StackPanel card })
        {
            var note = Text(message, 12);
            note.Foreground = PendingInk;
            if (card.Tag is TextBlock previous) card.Children.Remove(previous);
            card.Tag = note;
            card.Children.Add(note);
        }
        else Notice(message, true);
    }

    private void RefreshPlanPanel()
    {
        var panel = planPanel;
        hasPlanReceipt = false;
        panel.Child = null;
        panel.IsVisible = false;
        if (selected is not { } task || TemporaryChatActive || closing || Exiting) return;
        var plan = db.ReviewFor(task);
        // The receipt still prevents generic retry after the review card disappears.
        hasPlanReceipt = plan != null;
        if (plan is not { Pending: true } || mode != "plan") return;
        var card = new StackPanel { Spacing = 6 };
        panel.IsVisible = true;
        bool Current() => planPanel == panel && card.IsAttachedToVisualTree() && card.IsEffectivelyVisible &&
            !TemporaryChatActive && !OnPage && !closing && !Exiting && !updating && !preparing &&
            selected?.Id == task.Id && selected.Run == task.Run && project == plan.Root;
        if (hiddenPlans.Contains(plan.Operation))
        {
            panel.Child = card;
            card.Children.Add(Do(T("重新查看计划", "Review plan"), () =>
            {
                if (Current()) { hiddenPlans.Remove(plan.Operation); RefreshPlanPanel(); }
            }));
            return;
        }
        panel.Child = Box(card, Tint, 10, 10);
        var header = GridOf("*,Auto");
        string label = plan.State == "confirmed" ? T("已确认，尚未开始", "Confirmed, not started") :
            T("待确认的计划", "Review plan");
        if (plan.Root.Length != 0) label += "  ·  " + WorkspaceLabel(plan.Root);
        var title = Place(header, Single(label, 14, true));
        ToolTip.SetTip(title, label);
        Place(header, Do(T("收起", "Hide"), () =>
        {
            if (Current()) { hiddenPlans.Add(plan.Operation); RefreshPlanPanel(); }
        }), 1);
        card.Children.Add(header);
        var body = Plain(TranscriptText(plan.Body));
        card.Children.Add(new ScrollViewer { Content = body, MaxHeight = 126 });
        var footer = new WrapPanel { Orientation = Avalonia.Layout.Orientation.Horizontal };
        bool valid = Store.PlanStamp(plan.Root) == plan.Stamp;
        string scope = !valid ? T("项目已更改，请重新制定计划。", "Project changed. Create a new plan.") :
            plan.Root.Length == 0 ? T("智能体", "Agent") :
            db.ReviewPolicy(task.Id,task.Root) == FilePolicy.Model ? T("智能体 · 模型审批","Agent · Model review") :
            db.ReviewPolicy(task.Id, task.Root) == FilePolicy.FullAccess ? T("智能体 · 完全访问", "Agent · Full access") :
                T("智能体 · 更改文件前询问", "Agent · Ask before file changes");
        var note = Text(scope, 12);
        note.Foreground = Muted;
        note.Margin = new(0, 0, 12, 0);
        note.VerticalAlignment = VerticalAlignment.Center;
        footer.Children.Add(note);
        var run = ButtonOf(plan.State == "confirmed" ? T("重试启动", "Retry start") :
            T("确认并执行", "Confirm and run"), async () =>
        {
            if (!Current() || mode != "plan" || app.Active != null || startingPlan || app.Pending != null) return;
            if (prefs.Current() == null) { PlanIssue(T("请先配置模型。", "Set up a model first.")); return; }
            if (!FlushDraft() || DraftUnavailable) { PlanIssue(DraftFailure); return; }
            startingPlan = true;
            try
            {
                var confirmed = db.ConfirmProposal(task, plan);
                // Use the accepted revision only. Never invoke Submit, consume a draft or include draft attachments.
                var instruction = new Message("user", T("执行已确认的计划。", "Execute the confirmed plan."));
                await RunLocal(task with { Mode = "agent" }, instruction, confirmedPlan: confirmed);
            }
            catch (Exception e) when (e is not OutOfMemoryException)
            {
                if (closing || Exiting || selected?.Id != task.Id || OnPage || TemporaryChatActive) return;
                try
                {
                    var receipt = db.PlanReceipt(task.Id, plan.Operation);
                    selected = db.Threads().Find(t => t.Id == task.Id);
                    ReadHistory();
                    Refresh();
                    if (planPanel.IsVisible && Store.PlanStamp(plan.Root) != plan.Stamp) return;
                    PlanIssue(receipt == "confirmed" ? T("尚未启动，请核对后重试。", "Not started. Review and retry.") :
                        T("请核对计划和执行状态。", "Check the plan and run status."));
                }
                catch (Microsoft.Data.Sqlite.SqliteException)
                {
                    PlanIssue(T("状态未知，请重新打开会话核对。", "Status unknown. Reopen the conversation to check."));
                }
            }
            finally { startingPlan = false; }
        }, true);
        run.HorizontalAlignment = HorizontalAlignment.Right;
        run.IsEnabled = valid && app.Active == null && app.Pending == null;
        footer.Children.Add(run);
        card.Children.Add(footer);
    }
}
