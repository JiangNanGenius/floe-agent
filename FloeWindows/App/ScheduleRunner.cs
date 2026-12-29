// SPDX-License-Identifier: MPL-2.0
namespace Floe.Windows;

internal sealed partial class Workbench
{
    private readonly DispatcherTimer scheduleClock = new() { Interval = TimeSpan.FromSeconds(5) };
    private long scheduleLastTick, scheduleAvailable;
    private bool scheduleReady, scheduleStarting, scheduleWarning;
    private event Action? ScheduleChanged;
    private Window? scheduleListWindow;

    internal void StartSchedules()
    {
        if (scheduleClock.IsEnabled || Exiting) return;
        app.FollowUpsChanged += WakeFollowUps;
        scheduleClock.Tick += ScheduleTick;
        scheduleClock.Start();
        ScheduleTick(null, EventArgs.Empty);
    }

    internal void StopSchedules()
    {
        scheduleClock.Stop();
        scheduleClock.Tick -= ScheduleTick;
        app.FollowUpsChanged -= WakeFollowUps;
        scheduleReady = false;
    }

    private void InitializeSchedules(long now)
    {
        if (scheduleReady) return;
        db.PrepareSchedules();
        db.RecoverSchedules(now);
        scheduleAvailable = scheduleLastTick = now;
        scheduleReady = true;
    }

    private void WakeFollowUps() => Dispatcher.UIThread.Post(() =>
    {
        if (scheduleClock.IsEnabled && !closing && !Exiting) CheckFollowUps();
    });

    private async void CheckFollowUps()
    {
        if (app.Link is not { } link || closing || Exiting || updating) return;
        try { await app.PollFollowUps(Store.Now / 1000, peer => app.Link == link && link.Peers.Any(p => p.Id == peer)); }
        catch (Exception e) when (e is not OutOfMemoryException)
        {
            if (!Exiting && !closing) Notice(T("项目跟进未完成，请查看定时任务。", "Project check incomplete. See Schedules."), true);
        }
    }

    private void ScheduleTick(object? sender, EventArgs e)
    {
        if (Exiting || closing) return;
        try
        {
            CheckFollowUps();
            SchedulePoll(Store.Now);
            scheduleWarning = false;
        }
        catch
        {
            if (!scheduleWarning) Notice(T("定时任务暂时无法读取，将稍后重试。", "Schedules unavailable. Will retry."), true);
            scheduleWarning = true;
        }
    }

    private bool ScheduleBusy => scheduleStarting || preparing || batch != null || app.Active != null ||
        app.Pending != null || app.Installing || closing || updating || Exiting;

    private string? ScheduleBlock(ScheduleEntry entry, Conversation? owner)
    {
        var plan = entry.Plan;
        if (owner == null || owner.Root != plan.Root || owner.Mode != plan.Mode ||
            (selected?.Id == owner.Id && mode != plan.Mode) ||
            plan.Mode is not ("chat" or "plan" or "agent")) return "scope";
        if (owner.Outcome is "interrupted" || db.Waiting(owner.Id).Count != 0) return "review";
        if (prefs.Current() is not { } profile || SchedulePlan.Fingerprint(profile) != plan.ModelStamp)
            return "model";
        try
        {
            if (SchedulePlan.FolderStamp(plan.Root) != plan.Stamp) return "folder";
        }
        catch { return "folder"; }
        return null;
    }

    private void SchedulePoll(long now)
    {
        InitializeSchedules(now);
        if (now < scheduleLastTick || now - scheduleLastTick > 15000) scheduleAvailable = now;
        scheduleLastTick = now;
        bool changed = false;
        foreach (var row in db.ScheduleEntries(now))
        {
            try { changed |= ProcessSchedule(row, now); }
            catch (Exception ex) when (ex is ArgumentException or OverflowException or InvalidDataException or
                InvalidOperationException or Microsoft.Data.Sqlite.SqliteException { SqliteErrorCode: 19 })
            {
                // A duplicate slot or invalid calendar must not block other schedules.
                try { db.UpdateSchedule(row with { State = "review" }); changed = true; }
                catch (InvalidOperationException) { /* stale revision: reload on next tick */ }
            }
        }
        if (changed) ScheduleChanged?.Invoke();
    }

    private bool ProcessSchedule(ScheduleEntry row, long now)
    {
        var owner = db.ScheduleOwner(row.Owner);
        var pattern = row.Plan.Pattern;
        if (pattern.Kind == ScheduleKind.AfterSuccess)
        {
            if (owner == null || owner.Run != pattern.Upstream || owner.Run == null)
            {
                db.UpdateSchedule(row with { State = "review" });
                return true;
            }
            if (owner.Outcome == "running" && app.Active?.Run == owner.Run) return false;
            if (owner.Outcome != "completed" || owner.Updated <= scheduleAvailable)
            {
                db.RecordSchedule(row, now, owner.Outcome == "completed" ? "missed" : "upstream");
                return true;
            }
        }
        else
        {
            try { _ = TimeZoneInfo.FindSystemTimeZoneById(pattern.Zone); }
            catch (Exception e) when (e is InvalidTimeZoneException or TimeZoneNotFoundException)
            {
                db.UpdateSchedule(row with { State = "zone" });
                return true;
            }
            if (row.Due <= scheduleAvailable)
            {
                db.RecordSchedule(row, now, "missed");
                return true;
            }
        }
        if (ScheduleBusy || OwnedWindows.Any(w => w != scheduleListWindow || w.OwnedWindows.Any())) return false;
        if (ScheduleBlock(row, owner) is { } reason)
        {
            db.UpdateSchedule(row with { State = reason });
            return true;
        }
        LaunchSchedule(row, owner!, now, false);
        return true;
    }

    private string LaunchSchedule(ScheduleEntry row, Conversation owner, long now, bool manual)
    {
        if (ScheduleBusy || owner.Outcome == "running" || ScheduleBlock(row, owner) != null)
            throw new InvalidOperationException();
        // No await before Runtime.Run. The dispatcher keeps selection, model and scope stable
        // from the last check through the original StartRun transaction and permission path.
        var run = db.RecordSchedule(row, now, "running", manual);
        scheduleStarting = true;
        _ = FinishSchedule(row, owner, run);
        return run;
    }

    private async Task FinishSchedule(ScheduleEntry row, Conversation owner, string run)
    {
        try
        {
            await app.Run(owner, new Message("user", row.Plan.Prompt), run);
        }
        catch
        {
            if (!Exiting)
            {
                try { db.ScheduleLaunchFailed(run, Store.Now); }
                catch { /* An unresolved claim stays reserved for reconciliation on startup. */ }
                Notice(T("定时任务未能启动，请核对运行记录。", "Scheduled task could not start. Check its history."), true);
            }
        }
        finally
        {
            scheduleStarting = false;
            if (!Exiting && !closing) ScheduleChanged?.Invoke();
        }
    }
}
