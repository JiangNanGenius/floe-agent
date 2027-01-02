// SPDX-License-Identifier: MPL-2.0
using Avalonia.VisualTree;
using Avalonia.Input;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Border goalPanel = new();
    private bool runningGoal;

    private string GoalState(Goal g) => g.State switch
    {
        "working" => T("执行中", "Working"),
        "due" or "checking" => T("查证中", "Checking"),
        "paused" => T("已暂停", "Paused"),
        "review" => T("待验收", "Needs review"),
        "completed" => T("已达标", "Verified"),
        "stopped" => T("已停止", "Stopped"),
        "interrupted" => T("已中断", "Interrupted"),
        _ => T("未完成", "Incomplete")
    };

    private string GoalInstruction(GoalSpec spec, bool verify)
    {
        string prefix = verify ? T("只读查证。逐项说明证据、缺口和无法核实的部分，不得修改文件。\n\n",
            "Read-only check. Identify evidence, gaps and unknowns for each criterion. Do not modify files.\n\n") : "";
        return prefix + spec.Objective + "\n\n" + T("验收条件", "Acceptance criteria") + "\n" + spec.Criteria;
    }

    private Task<GoalSpec?> GoalEditor(GoalSpec spec, bool start, Func<GoalSpec, bool?>? saveEdit = null,
        Func<GoalSpec, Func<bool>, Task<bool?>>? startGoal = null)
    {
        var objective = new TextBox { Text = spec.Objective, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap,
            MaxLength = 4096, MinHeight = 60, MaxHeight = 108 };
        var criteria = new TextBox { Text = spec.Criteria, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap,
            MaxLength = 4096, MinHeight = 104, MaxHeight = 165 };
        objective.ClearSelectionOnLostFocus = criteria.ClearSelectionOnLostFocus = false;
        var panel = new StackPanel { Spacing = 10 };
        var window = Dialog(start ? T("设置目标", "Set goal") : T("编辑目标", "Edit goal"), panel, 510, 460);
        panel.Children.Add(Text(T("目标", "Goal"), 15, true));
        panel.Children.Add(objective);
        panel.Children.Add(Text(T("验收条件 · 每行一项，最多 8 项", "Acceptance criteria · Up to 8, one per line"), 14, true));
        panel.Children.Add(criteria);
        var hint = Text(start ? T("执行一轮，再只读查证一次。由你确认是否达标。",
            "One work pass and one read-only check. You decide if the goal is met.") :
            T("保存后保持暂停。", "Saving leaves the goal paused."), 13);
        panel.Children.Add(hint);
        bool finished = false, saving = false, locked = false;
        window.Closed += (_, _) => finished = true;
        GoalSpec Read() => new(objective.Text?.Trim() ?? "", criteria.Text?.Trim() ?? "");
        bool Composing() => TextFlowView.Composing(objective) || TextFlowView.Composing(criteria);
        Button ok = null!;
        ok = ButtonOf(start ? T("开始执行", "Start") : T("保存", "Save"), Save, true);
        void Update() => ok.IsEnabled = !finished && !saving && !locked && Read().Valid;
        async Task Save()
        {
            if (finished || saving || locked || Composing() || Read() is not { Valid: true } value) return;
            saving = true;
            Update();
            bool? saved;
            try
            {
                if (start)
                {
                    objective.IsReadOnly = criteria.IsReadOnly = true;
                    saved = await startGoal!(value, () => !finished && Read() == value);
                }
                else saved = saveEdit?.Invoke(value);
            }
            catch (Exception e) when (e is not OutOfMemoryException) { saved = null; }
            finally
            {
                saving = false;
                if (start && !finished) objective.IsReadOnly = criteria.IsReadOnly = false;
            }
            if (finished) return;
            if (saved != true)
            {
                locked = saved == null;
                if (start)
                    hint.Text = locked
                        ? T("请复制修改内容，关闭后核对任务列表。", "Copy your changes, then close and check the task list.")
                        : T("未能开始。请检查内容和附件后重试。", "Could not start. Check your goal and attachments, then try again.");
                else
                    hint.Text = locked
                        ? T("无法确认保存结果。请复制修改内容，关闭后核对原目标。",
                            "Save not confirmed. Copy your changes, close this window and check the original goal.")
                        : T("未保存。请检查内容后重试。", "Not saved. Check your changes and try again.");
                Update();
                return;
            }
            finished = true;
            window.Close(value);
        }
        void Cancel()
        {
            if (finished || (saving && !start)) return;
            finished = true;
            window.Close(null);
        }
        criteria.TextChanged += (_, _) => Update();
        objective.TextChanged += (_, _) => Update();
        Update();
        panel.Children.Add(Row(Do(T("取消", "Cancel"), Cancel), ok));
        window.Opened += (_, _) => criteria.Focus();
        window.KeyDown += (_, e) => { if (!e.Handled && e.Key == Key.Escape && !Composing()) Cancel(); };
        return window.ShowDialog<GoalSpec?>(this);
    }

    private Task<bool[]?> ReviewEvidence(Goal g, string evidence)
    {
        var panel = new StackPanel { Spacing = 12 };
        var window = Dialog(T("验收目标", "Review goal"), panel, 540, 510);
        panel.Children.Add(Text(TranscriptText(g.Spec.Objective), 15, true));
        panel.Children.Add(new ScrollViewer { MaxHeight = 160, Content = Plain(TranscriptText(evidence)) });
        panel.Children.Add(Text(T("逐项核对后勾选", "Check each item against the evidence"), 14, true));
        var items = g.Spec.Items.Select(s => new CheckBox { Content = Text(TranscriptText(s), 14) }).ToArray();
        var ok = Do(T("确认达标", "Confirm completion"), () =>
        {
            if (items.All(i => i.IsChecked == true)) window.Close(items.Select(i => i.IsChecked == true).ToArray());
        }, true);
        ok.IsEnabled = false;
        foreach (var item in items)
        {
            panel.Children.Add(item);
            item.IsCheckedChanged += (_, _) => ok.IsEnabled = items.All(i => i.IsChecked == true);
        }
        panel.Children.Add(Row(Do(T("返回", "Back"), () => window.Close(null)), ok));
        window.KeyDown += (_, e) => { if (e.Key == Key.Escape) window.Close(null); };
        return window.ShowDialog<bool[]?>(this);
    }

    private async Task RunGoal(Conversation task, Message message, GoalTurn turn, ComposerDraft? consumed = null, Action<bool>? goalReceipt = null)
    {
        if (runningGoal || app.Active != null || TemporaryChatActive) throw new InvalidOperationException();
        var model = prefs.Current();
        var run = Store.Uuid();
        runningGoal = true;
        try
        {
            await app.Run(task, message, run, consumedDraft: consumed, goal: turn, goalReceipt: goalReceipt, desktopCommandPolicy: true);
            if (closing || Exiting || updating || app.Active != null) return;
            var latest = db.Threads().Find(t => t.Id == task.Id && t.Run == run);
            if (latest == null || db.GoalFor(latest) is not { State: "due" } due) return;
            // Only this invocation can start the single follow-up. Never scan pending rows on startup.
            if (prefs.Current() != model || Store.PlanStamp(latest.Root) != due.Stamp)
            {
                db.ChangeGoal(latest, due, "pause");
                RefreshGoalPanel();
                return;
            }
            try
            {
                await app.Run(latest, new("user", GoalInstruction(due.Spec, true)),
                    goal: new(due.Spec, due.Stamp, due, true));
            }
            catch
            {
                if (db.GoalFor(latest) == due) db.ChangeGoal(latest, due, "pause");
                RefreshGoalPanel();
                throw;
            }
        }
        finally { runningGoal = false; }
    }

    private void RefreshGoalPanel()
    {
        var panel = goalPanel;
        panel.IsVisible = false;
        panel.Child = null;
        if (selected is not { Mode: "goal" } task || TemporaryChatActive || closing || Exiting ||
            db.GoalFor(task) is not { } g) return;
        var card = new StackPanel { Spacing = 5 };
        panel.Child = Box(card, Tint, 10, 10);
        panel.IsVisible = true;
        var header = GridOf("Auto,*");
        Place(header, Text(T("目标", "Goal") + " · " + GoalState(g), 14, true)).Margin = new(0,0,12,0);
        var title = Place(header, Single(TranscriptText(g.Spec.Objective), 14, true), 1);
        ToolTip.SetTip(title, TranscriptText(g.Spec.Objective));
        card.Children.Add(header);
        card.Children.Add(new ScrollViewer { MaxHeight = 68, Content = Plain(TranscriptText(g.Spec.Criteria)) });
        var buttons = new WrapPanel { Orientation = Avalonia.Layout.Orientation.Horizontal };
        card.Children.Add(buttons);
        bool Current() => panel == goalPanel && card.IsAttachedToVisualTree() && card.IsEffectivelyVisible &&
            !closing && !Exiting && !updating && !preparing && !OnPage && !TemporaryChatActive &&
            selected?.Id == task.Id && selected.Run == task.Run && project == g.Root && mode == "goal" &&
            (g.Live ? app.Active?.Run == g.Run && !app.Stopping : app.Active == null) && db.GoalFor(task) == g;

        void Action(string label, string op, bool primary = false)
        {
            var button = ButtonOf(label, async () =>
            {
                if (!Current()) return;
                if (op == "edit")
                {
                    bool? SaveEdit(GoalSpec value)
                    {
                        if (!Current() || Store.PlanStamp(g.Root) != g.Stamp) return null;
                        if (db.ChangeGoal(task, g, "edit", value)) return true;
                        return Current() ? false : null;
                    }
                    if (await GoalEditor(g.Spec, false, SaveEdit) == null) return;
                    // A successful edit has already advanced the revision. Refresh is not a second save.
                    if (!closing && !Exiting && !updating && !OnPage && selected?.Id == task.Id &&
                        selected.Run == task.Run && project == g.Root && mode == "goal")
                    { LoadThreads(); ReadHistory(); Refresh(); }
                    return;
                }
                bool[]? accepted = null;
                if (op == "accept" && (accepted = await ReviewEvidence(g, db.RunAnswer(task) ?? "")) == null) return;
                if (op == "remove" && !await Confirm(T("移除目标？", "Remove goal?"),
                    T("保留会话、草稿和项目文件。", "Keep this conversation, drafts and project files."))) return;
                if (op == "continue" && g.State == "interrupted" && !await Confirm(T("继续前请核对结果", "Review before continuing"),
                    T("检查已有文件和操作，避免重复执行。", "Check existing files and actions to avoid duplicate work."))) return;
                if (!Current()) return;
                if (op == "continue")
                {
                    if (prefs.Current() == null) { Notice(T("请先配置模型。", "Set up a model first."), true); return; }
                    if (!FlushDraft() || DraftUnavailable) { Notice(DraftFailure, true); return; }
                    await RunGoal(task, new("user", GoalInstruction(g.Spec, false)), new(g.Spec, g.Stamp, g));
                    return;
                }
                db.ChangeGoal(task, g, op, accepted: accepted);
                if (g.Live) app.Stop();
                if (op == "remove")
                {
                    selected = task with { Mode = "agent" };
                    mode = "agent";
                    LayoutApp();
                    FlushDraft();
                }
                else { LoadThreads(); ReadHistory(); Refresh(); }
            }, primary);
            button.IsEnabled = g.Live ? !app.Stopping : app.Active == null;
            buttons.Children.Add(button);
        }
        if (g.Live) Action(T("暂停", "Pause"), "pause");
        else if (!g.Closed)
        {
            if (Store.PlanStamp(g.Root) == g.Stamp)
            {
                if (g.State == "review") Action(T("验收", "Review"), "accept", true);
                Action(T("继续", "Continue"), "continue", g.State != "review");
                Action(T("编辑", "Edit"), "edit");
            }
            else card.Children.Add(Text(T("原项目不可用。", "Original project unavailable."), 13));
            Action(T("停止", "Stop"), "stop");
        }
        else Action(T("移除目标", "Remove goal"), "remove");
    }
}
