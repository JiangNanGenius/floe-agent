// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private string ScheduleLabel(string state) => state switch
    {
        "damaged" => T("无法读取此计划，已停止运行", "Unreadable schedule. Execution stopped."),
        "enabled" => T("已启用", "Enabled"),
        "paused" => T("已暂停", "Paused"),
        "ended" => T("已结束", "Ended"),
        "review" or "interrupted" => T("待核对，请查看原会话", "Needs review in the conversation"),
        "folder" => T("项目目录不可用或已更换", "Project folder unavailable or replaced"),
        "scope" => T("原会话或运行模式已改变", "Conversation or mode changed"),
        "zone" => T("原时区不可用，请编辑", "Time zone unavailable. Edit the schedule."),
        "model" => T("请切回原模型或编辑计划", "Restore the model or edit this schedule"),
        "running" => T("运行中", "Running"),
        "completed" => T("已完成", "Completed"),
        "cancelled" => T("已停止", "Stopped"),
        "failed" => T("失败", "Failed"),
        "skipped" => T("已跳过", "Skipped"),
        "missed" => T("已错过，合并记录且未补发", "Missed. Grouped, not replayed."),
        "upstream" => T("前序任务未成功，后续任务未运行", "Previous task did not succeed. Follow-up did not run."),
        _ => T("待核对", "Needs review")
    };

    private static string ScheduleTime(long utc, string zone, bool seconds = false)
    {
        if (utc is < -62135596800000 or > 253402300799999) return "—";
        var time = DateTimeOffset.FromUnixTimeMilliseconds(utc);
        try { return TimeZoneInfo.ConvertTime(time, TimeZoneInfo.FindSystemTimeZoneById(zone)).ToString(seconds ? "yyyy-MM-dd HH:mm:ss zzz" : "yyyy-MM-dd HH:mm zzz"); }
        catch (Exception ex) when (ex is TimeZoneNotFoundException or InvalidTimeZoneException)
        { return time.ToString("yyyy-MM-dd HH:mm 'UTC'"); }
    }

    // NumericUpDown formats or reverts the text on blur, before Save gets the click.
    private sealed class ScheduleHours : NumericUpDown
    {
        protected override Type StyleKeyOverride => typeof(NumericUpDown);
        private TextBox? editor;
        private string Draft => (editor == null ? Text : editor.Text) ?? "";

        protected override void OnApplyTemplate(Avalonia.Controls.Primitives.TemplateAppliedEventArgs e)
        {
            base.OnApplyTemplate(e);
            editor = e.NameScope.Find("PART_TextBox") as TextBox;
        }

        internal bool TryRead(out int hours) =>
            int.TryParse(Draft, ParsingNumberStyle, NumberFormat, out hours) &&
            hours is >= 1 and <= 168 && Value == hours;

        protected override void OnLostFocus(Avalonia.Interactivity.RoutedEventArgs e)
        {
            var raw = Draft;
            base.OnLostFocus(e);
            if (Text != raw) SetCurrentValue(TextProperty, raw);
        }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            if (e.Key == Key.Enter && !TryRead(out _)) { e.Handled = true; return; }
            base.OnKeyDown(e);
        }

        protected override void OnSpin(SpinEventArgs e)
        {
            if (TryRead(out _)) base.OnSpin(e);
        }
    }

    internal async Task ScheduleDialog()
    {
        var origin = inCenter ? null : selected?.Id;
        string caption = T("定时任务", "Schedules");
        try { InitializeSchedules(Store.Now); }
        catch { Notice(T("无法打开定时任务，请检查可用空间。", "Could not open schedules. Check free space."), true); return; }
        string[] kinds = [T("单次", "Once"), T("每天", "Daily"), T("每周", "Weekly"),
            T("固定间隔", "Interval"), T("本轮成功后", "After this run succeeds")];
        var window = Dialog(caption, new Border(), 690, 620);
        if (Program.Smoke) window.ShowActivated = false;
        window.MinWidth = 420; window.MinHeight = 380;
        var grid = GridOf("*", "Auto,*,Auto");
        grid.Margin = new(18);
        var header = Place(grid, GridOf("*,Auto"));
        var heading = Place(header, Text(caption, 19, true));
        var actions = Place(header, new WrapPanel(), 1);
        var body = new StackPanel { Spacing = 12, Margin = new(0, 14) };
        var scroller = Place(grid, new ScrollViewer { Content = body }, 0, 1);
        var footer = Place(grid, GridOf("*,Auto"), 0, 2);
        var statusText = Place(footer, Text("", 13));
        var bottom = Place(footer, new WrapPanel(), 1);
        window.Content = grid;
        bool listing = true;
        (ScheduleEntry Plan,string Run)? launched = null;
        (ScheduleEntry Plan,ScheduleReceipt? Receipt,Conversation Chat,long Sequence)? destination = null;
        int page = 0;
        string unavailable = T("原任务不可用，请重新核对。","The original task is unavailable. Check it again.");
        var error = T("无法完成，请刷新后重试。", "Could not complete. Refresh and retry.");
        Button ActionButton(string label, Action callback, bool primary = false, int? listPage = null) => Do(label, () =>
        {
            if (listPage is int version && (page != version || scheduleListWindow != window || !window.IsVisible ||
                closing || Exiting || updating)) return;
            statusText.Text = "";
            try { callback(); }
            catch { statusText.Text = error; }
        }, primary);
        void Page(string title, bool main = false)
        {
            page++;
            listing = main;
            scheduleListWindow = main ? window : null;
            heading.Text = title;
            actions.Children.Clear();
            body.Children.Clear();
            bottom.Children.Clear();
            statusText.Text = "";
            scroller.ScrollToHome();
        }
        Button OpenButton(string label, ScheduleEntry row, ScheduleReceipt? receipt = null, bool primary = false)
        {
            int version = page;
            return ActionButton(label, () =>
            {
                if (page != version || !window.IsVisible || closing || Exiting || updating || preparing || TemporaryChatActive ||
                    blockDocumentExit?.Invoke() == true || TextFlowView.Composing(input)) return;
                if (db.ScheduleDestination(row,receipt) is not { } target)
                {
                    statusText.Text = unavailable;
                    return;
                }
                destination = (row,receipt,target.Chat,target.Sequence);
                window.Close();
            },primary);
        }
        // Receipts keep the trigger, not a copy of the editable schedule.
        string RecordedKind(ScheduleReceipt receipt) => receipt.Kind switch
        {
            "manual" => T("手动", "Manual"),
            "follow" => T("后续任务", "Follow-up"),
            _ => T("定时", "Scheduled")
        };
        string CurrentTitle(SchedulePlan plan) => T("当前计划 · ", "Current schedule · ") + plan.Title;
        void RunRow(ScheduleEntry row, ScheduleReceipt receipt, bool recent)
        {
            string kind = RecordedKind(receipt);
            var zone = row.Plan.Pattern.Zone;
            var times = ScheduleTime(receipt.Due ?? receipt.Started, zone, true);
            if (!recent && receipt.Ended != null && receipt.State is not ("skipped" or "missed"))
            {
                string end = ScheduleTime(receipt.Ended.Value, zone, true);
                if (times != end) times += " → " + end;
            }
            var line = GridOf("*,Auto");
            var info = Place(line,new StackPanel { Spacing = 4, Margin = new(0,0,8,0) });
            if (recent)
            {
                var title = CurrentTitle(row.Plan) + (row.Plan.Root.Length > 0 ? "  ·  " + HistoryProject(row.Plan.Root) : "");
                info.Children.Add(Single(title,14,true));
            }
            info.Children.Add(Text(kind + "  ·  " + ScheduleLabel(receipt.State),14,!recent));
            info.Children.Add(Text(times,13));
            if (db.ScheduleDestination(row,receipt) != null)
            {
                string label = receipt.State == "upstream" ? T("查看前序任务", "View previous task") : T("打开任务","Open Task");
                var open = Place(line,OpenButton(label,row,receipt),1);
                open.Foreground = Accent;
                AutomationProperties.SetAutomationId(open,"schedule.openRun");
            }
            else if (receipt.State == "failed")
                info.Children.Add(Text(T("无法定位本次运行的消息。","No message could be located for this run."),13));
            body.Children.Add(Box(line,GroupColor));
        }
        void History(ScheduleEntry row)
        {
            Page(T("运行记录", "Run history"));
            actions.Children.Add(ActionButton(T("返回", "Back"), ListPlans));
            var plan = row.Plan;
            body.Children.Add(Text(CurrentTitle(plan), 16, true));
            body.Children.Add(Text(T("当前指令 · ", "Current instructions · ") + plan.Prompt));
            var receipts = db.ScheduleHistory(row.Id);
            if (receipts.Count > 0)
                body.Children.Add(Text(T("过去的运行可能使用了不同的设置。", "Earlier runs may have used different settings."), 13));
            if (receipts.Count == 0) body.Children.Add(Text(T("暂无运行记录", "No runs yet")));
            foreach (var receipt in receipts) RunRow(row,receipt,false);
            bottom.Children.Add(OpenButton(T("打开会话", "Open chat"), row, primary:true));
        }
        void PauseOrResume(ScheduleEntry row)
        {
            if (row.State == "enabled") db.UpdateSchedule(row with { State = "paused" });
            else
            {
                var owner = db.ScheduleOwner(row.Owner);
                if (ScheduleBlock(row, owner) is { } reason) { statusText.Text = ScheduleLabel(reason); return; }
                if (row.Plan.Pattern.Kind == ScheduleKind.AfterSuccess &&
                    (owner?.Run != row.Plan.Pattern.Upstream || owner?.Outcome != "running"))
                { statusText.Text = T("原运行已结束，请编辑计划。", "The original run ended. Edit this schedule."); return; }
                if (row.Due <= Store.Now) db.RecordSchedule(row, Store.Now, "missed");
                else db.UpdateSchedule(row with { State = "enabled" });
            }
            ListPlans();
        }
        void RunNow(ScheduleEntry row)
        {
            if (ScheduleBusy) { statusText.Text = T("已有任务在处理，请稍后再试。", "Busy. Retry after the active task finishes."); return; }
            var owner = db.ScheduleOwner(row.Owner);
            if (ScheduleBlock(row, owner) is { } reason) { statusText.Text = ScheduleLabel(reason); return; }
            long now = Store.Now;
            bool consume = row.State == "enabled" && row.Due <= now;
            launched = (row,LaunchSchedule(row, owner!, now, !consume));
            window.Close();
        }
        void ListPlans()
        {
            Page(caption, true);
            actions.Children.Add(ActionButton(T("新建", "New"), () => Edit(null), true));
            bottom.Children.Add(ActionButton(T("完成", "Done"), () => window.Close()));
            var rows = db.ScheduleEntries().Where(row => origin == null || row.Owner == origin).ToList();
            var remote = origin == null ? db.FollowUps() : [];
            if (rows.Count == 0 && remote.Count == 0)
                body.Children.Add(Text(T("在当前会话中安排一次或重复任务。", "Schedule a one-time or recurring task in this conversation.")));
            foreach (var row in rows)
            {
                var plan = row.Plan;
                var pattern = plan.Pattern;
                var owner = db.ScheduleOwner(row.Owner);
                var latest = db.ScheduleHistory(row.Id, 1).FirstOrDefault();
                bool active = latest?.State == "running";
                string kind = pattern.Kind == ScheduleKind.Interval ? T($"每 {pattern.Hours} 小时", $"Every {pattern.Hours} h") : kinds[(int)pattern.Kind];
                string state = active ? (owner?.Run == latest!.Run && owner != null ? StateOf(owner) : ScheduleLabel("review"))
                    : row.State == "enabled" && row.Due <= Store.Now
                    ? T("等待启动", "Waiting to start") : ScheduleLabel(row.State);
                var card = new StackPanel { Spacing = 5 };
                if (row.State != "damaged") card.Children.Add(Text(plan.Title +
                    (plan.Root.Length > 0 ? "  ·  " + HistoryProject(plan.Root) : ""), 16, true));
                card.Children.Add(Text(row.State == "damaged" ? state : kind + "  ·  " + state));
                if (row.Due is long due)
                    card.Children.Add(Text(ScheduleTime(due, pattern.Zone) + "  ·  " + pattern.Zone, 13));
                card.Children.Add(Text((owner?.Title ?? ScheduleLabel("scope")) + "  ·  " + plan.ModelName, 13));
                if (latest != null && !active)
                    card.Children.Add(Text(T("最近记录 · ", "Last record · ") + RecordedKind(latest) +
                        "  ·  " + ScheduleLabel(latest.State), 13));
                var controls = new WrapPanel();
                controls.Children.Add(OpenButton(T("会话", "Chat"),row));
                controls.Children.Add(ActionButton(T("记录", "History"), () => History(row)));
                if (!active && row.State != "damaged")
                {
                    controls.Children.Add(ActionButton(T("编辑", "Edit"), () => Edit(row)));
                    if (row.State != "ended" && (row.Due != null || pattern.Kind == ScheduleKind.AfterSuccess))
                        controls.Children.Add(ActionButton(row.State == "enabled" ? T("暂停", "Pause") : T("恢复", "Resume"), () => PauseOrResume(row)));
                    if (row.State == "enabled")
                        controls.Children.Add(ActionButton(T("跳过一次", "Skip next"), () => { db.RecordSchedule(row, Store.Now, "skipped"); ListPlans(); }));
                    if (pattern.Kind != ScheduleKind.AfterSuccess)
                        controls.Children.Add(ActionButton(T("立即运行", "Run now"), () => RunNow(row), listPage: page));
                }
                if (!active)
                {
                    controls.Children.Add(ButtonOf(T("删除", "Delete"), async () =>
                    {
                        try
                        {
                            if (!await ConfirmIn(window, T($"删除「{plan.Title}」和运行记录？原会话会保留。",
                                $"Delete “{plan.Title}” and its run history? The conversation will remain."))) return;
                            db.RemoveSchedule(row);
                            ListPlans();
                        }
                        catch { statusText.Text = error; }
                    }));
                }
                card.Children.Add(controls);
                body.Children.Add(Box(card, GroupColor, 14, 14));
            }
            if (rows.Count != 0) body.Children.Add(Text(T("应用或托盘运行时执行。休眠和退出期间错过的时段合并记录，不自动补发。",
                "Runs while the app or tray is open. Missed times during sleep or exit are grouped and not replayed."), 13));
            var plans = rows.Where(row => row.State != "damaged").ToDictionary(row => row.Id);
            var recent = db.ScheduleHistory(null,12,origin).Where(run => plans.ContainsKey(run.Plan)).ToList();
            if (recent.Count != 0) body.Children.Add(Text(T("最近运行","Recent Runs"),16,true));
            foreach (var run in recent) RunRow(plans[run.Plan],run,true);
            if (remote.Count > 0) body.Children.Add(Text(T("项目跟进 Beta", "Project follow-ups Beta"), 16, true));
            foreach (var plan in remote)
            {
                if (db.FollowUpGrant(plan) is not { } grant) continue;
                string source = DeviceName(new(Store.DeviceLabel(grant.Peer), "", false, false, grant.Peer, true));
                string name = plan.Kind == "quote" ? T("报价草稿", "Quote draft") : T("项目简报", "Project brief");
                string state = plan.State switch
                {
                    "stopped" => T("已停止", "Stopped"),
                    "paused" => T("已暂停", "Paused"),
                    _ => plan.Once ? T("仅这次", "Once") : T("每 24 小时", "Every 24 hours")
                };
                var card = new StackPanel { Spacing = 6 };
                card.Children.Add(Text(name + "  ·  " + state, 15, true));
                card.Children.Add(Text(source + "  ·  " + grant.Name + (plan.Folder == "." ? "" : "/" + plan.Folder), 13));
                if (plan.State == "stopped" && plan.Binding == "")
                    card.Children.Add(Text(T("无法确认原文件夹。请在发起设备上重新选择文件夹并新建跟进。",
                        "The original folder could not be verified. Select it again on the requesting device and start a new follow-up."), 13));
                if (plan.Next is long due)
                    card.Children.Add(Text(T("下次检查  ", "Next check  ") +
                        ScheduleTime(checked(due * 1000), TimeZoneInfo.Local.Id), 13));
                foreach (var check in db.FollowUpHistory(plan.Id).AsEnumerable().Reverse())
                {
                    string label = check.Outcome switch
                    {
                        "unchanged" => T("无变化", "Unchanged"),
                        "empty" => T("暂无资料", "No material"),
                        "draft" => T("查看草稿", "View draft"),
                        _ => T("检查未完成", "Check failed")
                    };
                    string heading = ScheduleTime(checked(check.At * 1000), TimeZoneInfo.Local.Id) + "  ·  " + label;
                    if (check.Draft == null) card.Children.Add(Text(heading, 13));
                    else card.Children.Add(new Expander { Header = heading, HorizontalAlignment = HorizontalAlignment.Stretch,
                        Content = new SelectableTextBlock { Text = check.Draft, TextWrapping = TextWrapping.Wrap } });
                }
                if (plan.State != "stopped")
                {
                    var controls = new WrapPanel();
                    if (!plan.Once && plan.State is ("active" or "paused") && app.CanPauseOrResumeFollowUp(grant))
                    {
                        bool pause = plan.State == "active";
                        if (!pause)
                            card.Children.Add(Text(T("恢复后将立即安排一次检查。", "Resuming schedules a check right away."), 13));
                        controls.Children.Add(ActionButton(pause ? T("暂停跟进", "Pause follow-up") : T("恢复跟进", "Resume follow-up"),
                            () => app.SetLocalFollowUpPaused(plan, grant, pause), listPage: page));
                    }
                    controls.Children.Add(ActionButton(T("停止跟进", "Stop follow-up"),
                        () => app.StopLocalFollowUp(plan), listPage: page));
                    card.Children.Add(controls);
                }
                body.Children.Add(Box(card, GroupColor, 14, 14));
            }
        }
        void Edit(ScheduleEntry? row)
        {
            var id = row?.Owner ?? selected?.Id;
            var owner = id == null ? null : db.ScheduleOwner(id);
            if (id != null && owner == null) { statusText.Text = ScheduleLabel("scope"); return; }
            if (prefs.Current() is not { } profile) { statusText.Text = T("请先添加模型。", "Add a model first."); return; }
            var original = row?.Plan;
            var root = owner?.Root ?? project;
            var taskMode = owner?.Mode ?? mode;
            if (taskMode == "goal") { statusText.Text = T("请从普通任务设置定时。", "Schedule from a regular task."); return; }
            if (original != null && (root != original.Root || taskMode != original.Mode) ||
                owner != null && owner.Id == selected?.Id && mode != taskMode)
            { statusText.Text = T("请先核对会话的项目与模式。", "Check the conversation folder and mode first."); return; }
            long stamp;
            try { stamp = SchedulePlan.FolderStamp(root); }
            catch { statusText.Text = ScheduleLabel("folder"); return; }
            if (original != null && original.Stamp != stamp) { statusText.Text = ScheduleLabel("folder"); return; }
            var pattern = original?.Pattern;
            var wall = pattern?.Wall ?? DateTime.Now.AddMinutes(10);
            var zones = TimeZoneInfo.GetSystemTimeZones().Select(t => t.Id).Prepend(TimeZoneInfo.Local.Id)
                .Append("UTC").Distinct().ToList();
            if (pattern != null && !zones.Contains(pattern.Zone)) zones.Insert(0, pattern.Zone);
            var zone = new ComboBox { ItemsSource = zones, SelectedItem = pattern?.Zone ?? TimeZoneInfo.Local.Id, HorizontalAlignment = HorizontalAlignment.Stretch };
            var titleBox = new TextBox { Text = original?.Title ?? "", Watermark = T("可选标题", "Optional title"), MaxLength = 150 };
            var prompt = new TextBox { Text = original?.Prompt ?? "", AcceptsReturn = true, MinHeight = 84,
                MaxHeight = 190, TextWrapping = TextWrapping.Wrap, Watermark = T("到时要做什么？", "What should happen?") };
            var kind = new ComboBox { ItemsSource = kinds, SelectedIndex = (int)(pattern?.Kind ?? ScheduleKind.Once), HorizontalAlignment = HorizontalAlignment.Stretch };
            var date = new CalendarDatePicker { SelectedDate = wall.Date };
            var time = new TimePicker { SelectedTime = new TimeSpan(wall.Hour, wall.Minute, 0), ClockIdentifier = "24HourClock" };
            var hours = new ScheduleHours
            {
                Minimum = 1, Maximum = 168, Increment = 1, FormatString = "0",
                ParsingNumberStyle = System.Globalization.NumberStyles.Integer | System.Globalization.NumberStyles.AllowDecimalPoint,
                Value = pattern?.Hours ?? 6
            };
            var interval = Field(T("间隔小时数", "Hours between runs"), hours);
            var hoursError = T("请输入 1 至 168 之间的整数小时。", "Enter a whole number of hours from 1 to 168.");
            hours.AddHandler(TextBox.TextChangedEvent, (_, _) =>
            {
                if (body.Children.Contains(interval) && statusText.Text == hoursError && hours.TryRead(out _))
                    statusText.Text = "";
            });
            date.MinWidth = 135;
            date.Margin = new(0, 0, 8, 0);
            var dates = new WrapPanel { Children = { date, time } };
            var when = new StackPanel { Spacing = 6, Children = { dates, Text(T("时区", "Time zone"), 13), zone } };
            var follow = Text(T("仅在当前会话正在执行的这一次任务成功后运行。", "Runs only if the current turn in this conversation succeeds."), 13);
            void Timing()
            {
                interval.IsVisible = kind.SelectedIndex == (int)ScheduleKind.Interval;
                if (!interval.IsVisible && statusText.Text == hoursError) statusText.Text = "";
                follow.IsVisible = kind.SelectedIndex == (int)ScheduleKind.AfterSuccess;
                when.IsVisible = !follow.IsVisible;
            }
            kind.SelectionChanged += (_, _) => Timing();
            Timing();
            Page(row == null ? T("新建定时任务", "New schedule") : T("编辑定时任务", "Edit schedule"));
            string modeName = taskMode switch { "chat" => T("聊天", "Chat"), "plan" => T("计划", "Plan"), _ => T("智能体", "Agent") };
            body.Children.Add(Text((owner?.Title ?? T("新会话", "New conversation")) + "  ·  " + modeName + "  ·  " + profile.Name));
            if (root.Length > 0) body.Children.Add(Text(root, 13));
            if (original != null && SchedulePlan.Fingerprint(profile) != original.ModelStamp)
                body.Children.Add(Text(T("保存后将使用当前模型。", "Saving will switch this schedule to the current model.")));
            prompt.TextChanged += (_, _) => { if (!string.IsNullOrWhiteSpace(prompt.Text)) statusText.Text = ""; };
            AutomationProperties.SetName(titleBox, T("标题", "Title"));
            AutomationProperties.SetName(prompt, T("任务内容", "Instructions"));
            AutomationProperties.SetName(kind, T("重复", "Repeat"));
            AutomationProperties.SetName(zone, T("时区", "Time zone"));
            body.Children.Add(titleBox); body.Children.Add(prompt); body.Children.Add(kind);
            body.Children.Add(when); body.Children.Add(interval); body.Children.Add(follow);
            bottom.Children.Add(ActionButton(T("取消", "Cancel"), ListPlans));
            bottom.Children.Add(ActionButton(T("保存", "Save"), () =>
            {
                var text = prompt.Text?.Trim() ?? "";
                if (text.Length == 0) { statusText.Text = T("请输入任务内容。", "Enter instructions."); prompt.Focus(); return; }
                var title = string.IsNullOrWhiteSpace(titleBox.Text) ? RuntimeText(text.Split('\n')[0], 40) : titleBox.Text.Trim();
                if (prefs.Current() != profile || SchedulePlan.FolderStamp(root) != stamp ||
                    id != null && db.ScheduleOwner(id) != owner)
                { statusText.Text = T("会话或配置有变，请重新打开。", "Conversation or settings changed. Reopen this editor."); return; }
                if (date.SelectedDate == null || time.SelectedTime == null || zone.SelectedItem is not string tz)
                { statusText.Text = T("请检查日期、时间和时区。", "Check the date, time and time zone."); return; }
                var frequency = (ScheduleKind)kind.SelectedIndex;
                string? upstream = null;
                if (frequency == ScheduleKind.AfterSuccess)
                {
                    if (owner?.Run == null || owner.Outcome != "running" || app.Active?.Run != owner.Run)
                    { statusText.Text = T("请在当前会话运行中设置跟随。", "Choose follow-up during an active run."); return; }
                    upstream = owner.Run;
                }
                int intervalHours = 6;
                if (frequency == ScheduleKind.Interval && !hours.TryRead(out intervalHours))
                {
                    statusText.Text = hoursError;
                    hours.Focus();
                    return;
                }
                var timing = new SchedulePattern(frequency, date.SelectedDate.Value.Date + time.SelectedTime.Value,
                    tz, intervalHours, upstream);
                long now = Store.Now;
                var due = timing == pattern ? row!.Due : timing.Next(now);
                if (due == null && frequency != ScheduleKind.AfterSuccess)
                { statusText.Text = T("请选择未来的时间。", "Choose a future time."); return; }
                var plan = new SchedulePlan(title, text, timing, root, stamp, taskMode, profile.Name, SchedulePlan.Fingerprint(profile));
                if (row == null)
                {
                    var create = owner == null ? new Conversation(Store.Uuid(), title, root, taskMode, now) : null;
                    db.CreateSchedule(new(Store.Uuid(), owner?.Id ?? create!.Id, plan, due), create);
                    if (create != null) LoadThreads();
                }
                else db.UpdateSchedule(row with { Plan = plan, Due = due, State = row.State == "paused" ? "paused" : "enabled" });
                ListPlans();
            }, true));
            Dispatcher.UIThread.Post(() => prompt.Focus(), DispatcherPriority.Loaded);
        }
        void Reload()
        {
            if (!listing || !window.IsVisible) return;
            try { ListPlans(); } catch { statusText.Text = error; }
        }
        window.KeyDown += (_, e) =>
        {
            if (e.Key != Key.Escape || e.Handled) return;
            e.Handled = true;
            if (listing) window.Close(); else ReloadList();
        };
        void ReloadList() { try { ListPlans(); } catch { statusText.Text = error; } }
        ReloadList();
        var priorPrompt = app.Pending;
        void PromptChanged()
        {
            if (priorPrompt == app.Pending) return;
            priorPrompt = app.Pending;
            Reload();
        }
        app.Changed += PromptChanged;
        ScheduleChanged += Reload;
        app.FollowUpsChanged += Reload;
        try { await window.ShowDialog(this); }
        finally { scheduleListWindow = null; app.FollowUpsChanged -= Reload; ScheduleChanged -= Reload; app.Changed -= PromptChanged; }
        if (destination is { } requested)
        {
            if (closing || Exiting || updating || preparing || TemporaryChatActive || blockDocumentExit?.Invoke() == true) return;
            try
            {
                if (db.ScheduleDestination(requested.Plan,requested.Receipt) != (requested.Chat,requested.Sequence))
                {
                    Notice(unavailable,true);
                    return;
                }
                Select(requested.Chat,requested.Chat.Root);
                if (!OnPage && selected == requested.Chat && requested.Sequence > 0 && textFlow != null)
                {
                    CloseTaskBrowser();
                    CloseFiles();
                    CloseTextFlow();
                    ShowHistory(requested.Sequence);
                    textFlow.TurnPage(requested.Sequence,0);
                }
            }
            catch (Exception ex) when (ex is Microsoft.Data.Sqlite.SqliteException or InvalidCastException or IOException)
            { Notice(unavailable,true); }
        }
        else if (launched is { } started)
        {
            if (closing || Exiting || updating || preparing || TemporaryChatActive ||
                blockDocumentExit?.Invoke() == true || TextFlowView.Composing(input)) return;
            Conversation? chat;
            try { chat = db.ScheduleLaunchOwner(started.Plan,started.Run); }
            catch (Exception ex) when (ex is Microsoft.Data.Sqlite.SqliteException or InvalidCastException or IOException)
            { chat = null; }
            if (chat == null)
            {
                Notice(T("未能打开本次运行，请查看运行记录。","Could not open this run. Check its history."),true);
                return;
            }
            Select(chat,chat.Root);
        }
        FocusComposer();
    }
}
