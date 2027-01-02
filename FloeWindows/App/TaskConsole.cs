// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Link;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Button remoteFilter = new();
    private TextBlock taskContext = new();
    private Dictionary<string, DeviceOrigin> origins = [];
    private readonly Dictionary<string, (string Text, string[] Files, string Mode)> drafts = [];
    private Prompt? lastPrompt;
    private bool stopping;
    // The launchpad shares one text slot. File versions stay scoped to their original project.
    private string DraftTextKey => selected?.Id ?? "new/";
    private string DraftKey => selected?.Id ?? "new/" + project;
    private readonly Dictionary<string, string[]> homeFiles = new(WorkspaceFolder.Paths);
    private bool ViewingRun => app.Active is { } active && selected?.Id == active.Id && selected.Run == active.Run;

    private Border compose = new();
    private string answerDraft = "";
    private Conversation? lastRun;
    private string ReplyLimitLabel => T("回复已达长度上限", "Reply length limit reached");
    private TextBox? answerBox;
    private double reviewOffsetY;
    private (bool Note, int Start, int End) answerSelection;

    private string DeviceName(DeviceOrigin origin)
    {
        if (origin.Peer is not { } id || app.Link is not { } link) return origin.Device;
        string? name = link.Peers.FirstOrDefault(p => p.Id == id)?.Name;
        if (string.IsNullOrWhiteSpace(name) || name == id)
        {
            string key;
            try { key = LinkService.NetworkId(id); }
            catch (DeviceFailure) { return origin.Device; }
            name = link.Members.FirstOrDefault(m => m.EndpointId == key)?.Name;
        }
        return string.IsNullOrWhiteSpace(name) || name.Any(char.IsControl) ? origin.Device : RuntimeText(name.Trim(), 48);
    }

    // A full-width inspector or another page can hide the conversation without
    // unmounting this prompt. Ignore queued clicks and focus requests while hidden.
    private bool CurrentReview(Border owner, Prompt request) =>
        review == owner && !OnPage && owner.IsEffectivelyVisible && owner.IsEffectivelyEnabled &&
        ViewingRun && ReferenceEquals(displayed, request) && ReferenceEquals(app.Pending, request) &&
        !app.Stopping && !request.Answer.Task.IsCompleted;

    private void FocusComposer()
    {
        if (OnPage || !conversation.IsVisible) return;
        if (TemporaryChatActive) { temporary?.Editor?.Focus(); return; }
        if (displayed == null) input.Focus();
        else if (displayed is { Question: true } request && answerBox is { } box)
        {
            var owner = review;
            var previousFocus = FocusManager?.GetFocusedElement() as Control;
            if (previousFocus?.IsEffectivelyVisible != true) previousFocus = null;
            // A question can arrive while the user is typing in the split file inspector.
            if (previousFocus != null && previousFocus == findInFolder?.Field) return;
            Dispatcher.UIThread.Post(() =>
            {
                // A task search hit can focus Find after the question panel mounts.
                if (box == answerBox && CurrentReview(owner, request) &&
                    (FocusManager?.GetFocusedElement() is not Control { IsEffectivelyVisible: true } focus || focus == previousFocus))
                    box.Focus();
            }, DispatcherPriority.Loaded);
        }
    }

    private Control ReviewPanel(Prompt request)
    {
        review.Background = PendingSurface;
        var owner = review;
        bool Current() => CurrentReview(owner, request);
        void Resolve(string? answer) { if (Current()) request.Answer.TrySetResult(answer); }
        string heading = request.Question ? T("需要你的回答", "Question") : request.Title;
        Control body = Plain(request.Text);
        if (request.File is { } file)
        {
            heading = file.Tool switch
            {
                "workspace.applyPatch" => T("应用文件补丁", "Apply file patch"),
                "workspace.writeFile" => T("替换文件内容", "Replace file contents"),
                _ when file.Overwrite => T("创建或覆盖文件", "Create or overwrite file"),
                _ => T("创建文件", "Create file")
            };
            body = new StackPanel { Spacing = 4, Children = {
                Plain(T("目标路径  ", "Target path  ") + file.Path),
                Text(file.Tool == "workspace.applyPatch" ? T("变更预览", "Changes") : T("文件内容", "File contents"), 13, true),
                Plain(string.IsNullOrEmpty(file.Preview) ? T("（空文件）", "(Empty file)") : file.Preview),
                new Expander { Header = T("技术详情", "Technical details"), Content = Plain(request.Text),
                    HorizontalAlignment = HorizontalAlignment.Stretch }
            }};
        }
        if (!request.Question && app.Active is { } task)
        {
            if (request.Title == "high") heading = T("高风险 · 执行命令","High risk · Run command");
            body = new StackPanel { Spacing=5, Children = {
                Text(T("任务  ","Task  ") + task.Title,13,true),
                Plain(T("项目  ","Project  ") + (task.Root.Length==0 ? T("无","None") : task.Root)),
                body
            }};
        }
        var card = request.Card;
        if (card is { Count: > 1 }) heading += $"  {card.Index}/{card.Count}";
        var choices = card is { Options.Length: > 0 };
        TextBox AnswerField(string placeholder, string value, bool note = false)
        {
            var field = new TextBox { Watermark = placeholder, Text = value, ClearSelectionOnLostFocus = false };
            // A remount replaces both controls. Keep only the active range for this pending question.
            if (answerSelection.Note == note)
            {
                field.SelectionStart = Math.Clamp(answerSelection.Start, 0, value.Length);
                field.SelectionEnd = Math.Clamp(answerSelection.End, 0, value.Length);
            }
            void Remember()
            {
                if (field.Parent != owner.Child || !Current()) return;
                answerBox = field;
                answerSelection = (note, field.SelectionStart, field.SelectionEnd);
            }
            field.GotFocus += (_, e) => { if (e.Source == field) Remember(); };
            field.PropertyChanged += (_, e) =>
            {
                if (answerBox == field && (e.Property == TextBox.SelectionStartProperty ||
                    e.Property == TextBox.SelectionEndProperty)) Remember();
            };
            return field;
        }
        if (choices)
        {
            // Remember the last edited field for navigation, but keep choice edits bound to the custom answer.
            var custom = AnswerField(T("其他回答", "Other answer"), card!.Custom);
            var items = new StackPanel { Spacing = 4, Children = { body } };
            var buttons = new Dictionary<string, Button>();
            void RenderChoices()
            {
                foreach (var choice in card!.Options)
                {
                    var b = buttons[choice.Id];
                    bool on = card.Selection.Contains(choice.Id);
                    var label = new StackPanel { Spacing = 2 };
                    var mark = card.Multiple ? on ? "☑" : "☐" : on ? "◉" : "○";
                    label.Children.Add(Text(mark + "   " + choice.Label, 14, on));
                    if (choice.Detail != null) label.Children.Add(Text(choice.Detail, 12));
                    b.Content = label;
                    b.Background = on ? Tint : GroupColor;
                    Hint(b, choice.Label + (on ? T("，已选", ", selected") : ""));
                }
            }
            foreach (var choice in card!.Options)
            {
                var button = Do("", () =>
                {
                    if (!Current()) return;
                    if (!card.Multiple)
                    {
                        card.Selection.Clear();
                        card.Custom = "";
                        custom.Text = "";
                    }
                    if (!card.Selection.Add(choice.Id)) card.Selection.Remove(choice.Id);
                    RenderChoices();
                });
                button.HorizontalAlignment = HorizontalAlignment.Stretch;
                button.HorizontalContentAlignment = HorizontalAlignment.Left;
                buttons.Add(choice.Id, button);
                items.Children.Add(button);
            }
            RenderChoices();
            body = items;
            answerBox = custom;
            custom.TextChanging += (_, _) =>
            {
                if (custom.Parent != owner.Child || !Current()) return;
                card.Custom = custom.Text ?? "";
                if (!card.Multiple && !string.IsNullOrWhiteSpace(card.Custom)) { card.Selection.Clear(); RenderChoices(); }
            };
        }
        else answerBox = null;
        var viewer = new ScrollViewer { MaxHeight = 190, Content = body };
        var panel = new StackPanel { Margin = new(12), Spacing = 6, Children = {
            Text(heading, 15, true), viewer
        }};
        // Switching tasks rebuilds the card. Keep only this prompt's reading position.
        viewer.ScrollChanged += (_, e) =>
        {
            if (e.Source == viewer && e.OffsetDelta.Y != 0 && e.ExtentDelta.Y == 0 && e.ViewportDelta.Y == 0 &&
                owner.Child == panel && Current()) reviewOffsetY = viewer.Offset.Y;
        };
        void RestoreReading(object? sender, Avalonia.Interactivity.RoutedEventArgs e)
        {
            viewer.Loaded -= RestoreReading;
            if (owner.Child == panel && Current() && viewer.Offset.Y == 0)
                viewer.Offset = new(0, Math.Min(reviewOffsetY, viewer.ScrollBarMaximum.Y));
        }
        if (reviewOffsetY > 0) viewer.Loaded += RestoreReading;
        if (answerBox != null) panel.Children.Add(answerBox);
        if (request.Question && (!choices || card!.Notes))
        {
            var reply = AnswerField(choices ? T("备注（可选）", "Optional note") : T("输入回答", "Your answer"), answerDraft, note: choices);
            reply.TextChanging += (_, _) => { if (Current()) answerDraft = reply.Text ?? ""; };
            panel.Children.Add(reply);
            if (!choices || answerSelection.Note) answerBox = reply;
        }
        panel.Children.Add(Row(Do(T("拒绝", "Decline"), () => Resolve(null)),
            Do(T("停止任务", "Stop task"), () => { if (Current()) app.Stop(); }),
            Do(!request.Question ? T("仅允许一次", "Allow once") :
                card != null && card.Index < card.Count ? T("下一步", "Next") : T("回答", "Answer"), () =>
            {
                if (!Current()) return;
                if (!request.Question) { Resolve("allow"); return; }
                var answer = QuestionCard.Validate(card, card?.Selection ?? [], card?.Custom, choices ? answerDraft : answerBox?.Text);
                if (answer != null) Resolve(answer);
                else Notice(T("请检查选择或回答长度。", "Check your selection or answer length."), true);
            }, true)));
        return panel;
    }

    private string StateOf(Conversation t)
    {
        if (app.Active is { } active && active.Id == t.Id && active.Run == t.Run)
        {
            if (app.Stopping) return T("正在停止", "Stopping");
            if (app.Pending is { } p) return p.Question ? T("待回答", "Needs an answer") : T("待审批", "Needs approval");
            return T("正在运行", "Running");
        }
        if (t.Mode == "goal" && db.GoalFor(t) is { } goal) return GoalState(goal);
        return t.Outcome switch
        {
            "completed" when db.CurrentReplyMarker(t) is { Limited: true } => ReplyLimitLabel,
            "completed" => T("已完成", "Completed"),
            "cancelled" => T("已停止", "Stopped"),
            "interrupted" => T("已中断", "Interrupted"),
            "failed" => T("未完成", "Failed"),
            _ => T("未启动", "Not started")
        };
    }

    private void UpdateTaskContext()
    {
        taskContext.IsVisible = false;
        if (selected == null || selected.Mode == "goal" && db.GoalFor(selected)?.Closed == true) return;
        var origin = origins.GetValueOrDefault(selected.Id);
        if (origin == null && selected.Outcome != "interrupted")
        {
            if (selected.Run != null && db.WebConversation(selected.Id, selected.Run) != null)
            {
                var scope = selected.Root == "" ? T("独立对话，无文件访问", "Independent chat, no file access")
                    : WorkspaceLabel(selected.Root) + "   ·   " + (selected.Mode == "agent"
                        ? T("文件写入需确认", "Writes require approval") : T("无文件访问", "No file access"));
                taskContext.Text = "WebUI   ·   " + StateOf(selected) + "   ·   " + scope;
                taskContext.IsVisible = true;
            }
            return;
        }
        var text = StateOf(selected);
        if (origin != null)
        {
            text += "   ·   " + T("来自设备 ", "From device ") + DeviceName(origin) +
                "   ·   " + (localLabels.GetValueOrDefault(selected.Root) ?? Path.GetFileName(selected.Root));
            if (origin.Run != selected.Run) text += "   ·   " + T("本机已接手", "Continued locally");
            else if (origin.Revoked) text += "   ·   " + T("项目授权已撤销", "Project access revoked");
            else text += "   ·   " + (origin.Files ? T("已授权文件访问", "File access granted") : T("未授权文件访问", "No file access"));
        }
        if (selected.Outcome == "interrupted" || origin?.Uncertain == true && !ViewingRun)
            text += "\n" + T("请先核对会话记录和项目文件。不会自动重试操作或沿用审批。",
                "Check the conversation and project files first. Actions and approvals won't be replayed.");
        taskContext.Foreground = ViewingRun && app.Pending != null || selected.Outcome == "interrupted" ? PendingInk : Muted;
        taskContext.Text = text;
        taskContext.IsVisible = true;
    }

    private void LoadRemoteFilter(bool rowsOnly = false)
    {
        origins = db.DeviceOrigins(out var outstanding);
        var label = T("任务中心", "Task center");
        if (app.Active == null && outstanding.Count > 0) label += T("  ·  需核对", "  ·  Review needed");
        if (!rowsOnly)
        {
            NavStyle(newTask, "new", T("新建任务", "New task"), selected == null && project == "" && !OnPage && !TemporaryChatActive);
            NavStyle(remoteFilter, "list", label, inCenter && !TemporaryChatActive);
            NavStyle(space, "space", T("空间", "Space"), inSpace);
            NavStyle(creative,"creative",T("创意模式","Creative"),inCreative);
            if (!inCenter) return;
            CenterCategories();
        }
        if (!remoteOnly) return;
        if (centerRoot != null) return;
        foreach (var unresolved in outstanding)
        {
            var alert = Text(unresolved.Project + "  ·  " + unresolved.Device + "\n" +
                T("操作结果待核对。请检查记录和文件，避免重复执行。",
                  "Outcome unknown. Check history and files before repeating an action."), 12);
            centerRows.Children.Add(Box(alert, Tint, 9));
        }
    }

    internal void ShowRemoteTasks()
    {
        Reveal();
        if (DraftBusy) return;
        if (app.Active is { } active && db.DeviceOrigins(out _).GetValueOrDefault(active.Id)
            is { Revoked: false } origin && origin.Run == active.Run && app.CanRevealRun(active))
        {
            OpenActive(active, null);
            return;
        }
        if (!ShowTrayList(CenterPage.Remote) || app.Active != null) return;

        var flags = db.HistoryFlags();
        var candidates = db.Threads().Where(t =>
            flags.GetValueOrDefault(t.Id) != "archived" &&
            origins.TryGetValue(t.Id, out var source) && !source.Revoked && source.Run == t.Run &&
            (t.Outcome == "interrupted" || source.Uncertain)).Take(2).ToArray();
        if (candidates.Length == 1) Select(candidates[0], candidates[0].Root);
    }

    internal void ShowNotifiedTask()
    {
        Reveal();
        // The shared NotifyIcon click identifies neither a conversation nor a run.
        // Even a sole remaining row may have replaced the original notification.
        if (!ShowTrayList(CenterPage.All)) return;
        try { trayVisit = TrayVisit.Capture(db, selected, project, homeScope); }
        catch (Microsoft.Data.Sqlite.SqliteException) { Notice(T("无法读取任务位置，请检查本地存储。", "Could not read the task location. Check local storage."), true); }
    }

    private bool ShowTrayList(CenterPage page)
    {
        // After a discard prompt only show the list, never infer a new target.
        if (DraftBusy || BlockPageChange(() => ShowTrayList(page))) return false;
        BeginPage();
        centerQuery.Text = "";
        centerPage = page;
        centerScroll.Offset = default;
        SetSidebar(false);
        LoadThreads();
        return true;
    }

    private void RefreshDevicesInHistory()
    {
        LoadThreads();
        UpdateTaskContext();
        UpdateActiveReturn(recheck: true);
    }

    private void StyleSendButton(Button button)
    {
        button.CornerRadius = new(20);
        button.Padding = new(10);
        // The disabled surface is neutral even when a theme uses dark ink on a bright accent.
        IBrush disabled = Dark ? Brushes.White : Brush.Parse("#45505F");
        button.PropertyChanged += (_, change) =>
        {
            if (change.Property != IsEnabledProperty && change.Property != Button.ContentProperty) return;
            if (button.Content is Viewbox { Child: Avalonia.Controls.Shapes.Path icon } &&
                (icon.Stroke == navLabel || icon.Stroke == disabled))
                icon.Stroke = button.IsEnabled ? navLabel : disabled;
        };
    }

    private void UpdateRunAction()
    {
        var active = app.Active;
        bool mine = ViewingRun, queued = QueueMode;
        var target = (active?.Id, active?.Run, mine, queued);
        if (!target.Equals(send.Tag) && send.Parent is Grid actions)
        {
            actions.Children.Remove(send);
            actions.Children.Remove(stopRun);
            var label = !mine ? T("发送", "Send") :
                queued ? T("加入队列", "Add to queue") : T("立即追加", "Steer now");
            Button action = null!;
            action = ButtonOf(label, async () =>
            {
                if (!compose.IsVisible || action != send ||
                    target != (app.Active?.Id, app.Active?.Run, ViewingRun, QueueMode)) return;
                if (active == null || mine) await Submit();
            }, true);
            Hint(action, label);
            StyleSendButton(action);
            action.Content = Glyph(!mine ? "up" : queued ? "queue" : "steer", navLabel, 18);
            action.Tag = target;
            ToolTip.SetTip(action, label + "  Ctrl+Enter");
            var row = Grid.GetColumnSpan(input) > 1 ? 1 : 0;
            send = Place(actions, action, 5, row);
            Button stop = null!;
            stop = IconAction("stop", T("停止", "Stop"), () =>
            {
                if (stopRun == stop && ViewingRun && app.Active == active && compose.IsVisible) app.Stop();
                return Task.CompletedTask;
            });
            stop.Content = Glyph("stop", Dark ? Brushes.Salmon : Brushes.Firebrick, 20);
            stop.IsVisible = mine;
            ToolTip.SetTip(stop,T("停止","Stop") + "  Ctrl+.");
            stopRun = Place(actions, stop, 4, row);
            delivery.IsVisible = OwnBatch;
            if (delivery.IsVisible)
            {
                string name = queued ? T("排队", "Queue") : T("立即追加", "Steer now");
                var display = GridOf("22,*");
                Place(display, Glyph(queued ? "queue" : "steer", Muted, 15));
                Place(display, Single(name, 12), 1).Foreground = Muted;
                delivery.Content = display;
                Hint(delivery, name);
            }
        }
        stopRun.IsEnabled = !app.Stopping;
        send.IsEnabled = !app.Recovering && !updating && (active == null || mine) &&
            prefs.Current() != null && (!string.IsNullOrWhiteSpace(input.Text) || attachments.Count > 0) && !app.Stopping;
        if (selected?.Mode == "goal" && (active == null ?
            db.GoalFor(selected)?.State is not ("paused" or "blocked" or "review") :
            mine && db.GoalFor(active)?.State != "working"))
            send.IsEnabled = false;
        send.Background = send.IsEnabled ? navFill : Brush.Parse("#677285");
        recoverySlot.IsVisible = !hasPlanReceipt && recoverySlot.Child != null;
        if (failedPrompt.Child is Button edit) edit.IsEnabled = CanEditFailedInput();
        RefreshQueue();
    }
}
