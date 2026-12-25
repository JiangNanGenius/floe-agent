// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed record BatchEntry(Conversation Task, string? Flag, long LastMessage, long GoalRevision);

internal sealed partial class Store
{
    internal BatchEntry BatchSnapshot(Conversation t, string? flag)
    {
        using var cmd = Cmd("SELECT coalesce(max(seq),0) FROM messages WHERE owner=@p0", t.Id);
        return new(t, flag, (long)cmd.ExecuteScalar()!, t.Mode == "goal" ? GoalFor(t)?.Revision ?? -1 : 0);
    }

    // SQLite compares owner IDs byte-for-byte. Windows may resolve two case
    // spellings to the same directory, so reject ambiguous rows and caches.
    internal static bool CanonicalTaskId(string id) =>
        Guid.TryParseExact(id, "D", out var value) && value != Guid.Empty &&
        value.ToString("D").Equals(id, StringComparison.OrdinalIgnoreCase);

    internal static bool ExactCacheName(string tasks, string id)
    {
        if (!CanonicalTaskId(id)) return false;
        try
        {
            if ((File.GetAttributes(tasks) & FileAttributes.ReparsePoint) != 0) return false;
            var options = new EnumerationOptions { MatchCasing = MatchCasing.CaseInsensitive,
                AttributesToSkip = 0, IgnoreInaccessible = false };
            foreach (var entry in new DirectoryInfo(tasks).EnumerateFileSystemInfos(id, options))
                if (entry.Name != id || entry is not DirectoryInfo ||
                    (entry.Attributes & FileAttributes.ReparsePoint) != 0) return false;
            return true;
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException) { return true; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return false; }
    }

    internal bool CacheIsUnowned(string id)
    {
        using var query = Cmd("SELECT 1 FROM threads WHERE id=@p0 COLLATE NOCASE", id);
        return query.ExecuteScalar() == null;
    }

    // A bulk delete must not silently discard pending work, recovery records or another device's history.
    internal bool CanDeleteBatchItem(BatchEntry entry)
    {
        var t = entry.Task;
        if (entry.Flag != "archived" || t.Mode is not ("agent" or "chat") ||
            t.Outcome is not (null or "completed" or "cancelled") ||
            !CanonicalTaskId(t.Id) || !MaySaveDraft(t.Id)) return false;
        using var match = Cmd("SELECT count(*) FROM threads WHERE id=@p0 COLLATE NOCASE", t.Id);
        if ((long)match.ExecuteScalar()! != 1 || !ExactCacheName(Path.Combine(DirectoryPath, "Tasks"), t.Id)) return false;
        using var draft = Cmd("SELECT 1 FROM composer_drafts WHERE owner=@p0", t.Id);
        return draft.ExecuteScalar() == null && NoTaskDependencies(t);
    }

    private bool NoTaskDependencies(Conversation t)
    {
        using var pending = Cmd("""
            SELECT 1 FROM pending_inputs WHERE owner=@p0
            UNION ALL SELECT 1 FROM plan_reviews WHERE owner=@p0
            UNION ALL SELECT 1 FROM local_goals WHERE owner=@p0
            """, t.Id);
        if (pending.ExecuteScalar() != null) return false;
        using var schedules = Cmd("SELECT 1 FROM sqlite_master WHERE type='table' AND name='schedule_plans'");
        if (schedules.ExecuteScalar() != null)
        {
            using var plan = Cmd("SELECT 1 FROM schedule_plans WHERE owner=@p0", t.Id);
            if (plan.ExecuteScalar() != null) return false;
        }
        // Inspect only app-owned undo metadata. Never traverse a link or touch the workspace itself.
        try
        {
            var dir = new DirectoryInfo(DirectoryPath);
            foreach (var part in new[] { "Tasks", t.Id, "undo" })
            {
                dir = new DirectoryInfo(Path.Combine(dir.FullName, part));
                if ((File.GetAttributes(dir.FullName) & FileAttributes.ReparsePoint) != 0) return false;
            }
            foreach (var folder in dir.EnumerateDirectories())
                if ((folder.Attributes & FileAttributes.ReparsePoint) != 0 ||
                    folder.EnumerateFileSystemInfos("journal.jsonl").Any()) return false;
            return true;
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException) { return true; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return false; }
    }

    internal bool ChangeBatch(BatchEntry[] selection, bool restore, bool delete)
    {
        if (selection.Length == 0 || delete && !restore ||
            selection.Select(t => t.Task.Id).Distinct().Count() != selection.Length) return false;
        Exec("BEGIN IMMEDIATE");
        try
        {
            var rows = Threads().ToDictionary(t => t.Id);
            var flags = HistoryFlags();
            foreach (var item in selection)
            {
                var t = item.Task;
                if (rows.GetValueOrDefault(t.Id) != t || t.Outcome == "running" ||
                    (item.Flag == "archived") != restore || BatchSnapshot(t, flags.GetValueOrDefault(t.Id)) != item ||
                    delete && !CanDeleteBatchItem(item))
                {
                    Exec("ROLLBACK"); return false;
                }
            }
            foreach (var item in selection)
            {
                if (!delete) FlagHistory(item.Task.Id, restore ? null : "archived");
                else if (!DeleteHistory(item.Task)) { Exec("ROLLBACK"); return false; }
            }
            Exec("COMMIT");
            return true;
        }
        catch { Exec("ROLLBACK"); throw; }
    }
}

internal sealed partial class Workbench
{
    private WrapPanel batchBar = new();
    private sealed record BatchScope(CenterPage Page, string? Root, string Query);
    private sealed class CenterSelection(BatchScope scope)
    {
        internal readonly BatchScope Scope = scope;
        internal readonly Dictionary<string, BatchEntry> Chosen = [];
        internal readonly List<CheckBox> Rows = [];
        internal readonly HashSet<string> UnsafeDeletes = [];
        internal Action? Refresh;
        internal bool Updating;
    }
    private CenterSelection? selection;
    private BatchScope CurrentScope => new(centerPage, centerRoot, centerQuery.Text?.Trim() ?? "");
    private bool LiveSelection(CenterSelection s) => selection == s && inCenter && CurrentScope == s.Scope &&
        batchBar.IsAttachedToVisualTree() && batchBar.IsEffectivelyVisible && !closing && !Exiting && !updating;

    private void EndSelection()
    {
        selection = null;
        LoadThreads();
    }

    private Control SelectionRow(CenterSelection s, Conversation task, string? flag, Control content)
    {
        var check = new CheckBox
        {
            // The gap between the two labels must also hit the checkbox.
            Background = Brushes.Transparent,
            Content = new Border { Background = Brushes.Transparent, Child = content },
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch, Padding = new(10, 7),
            IsChecked = s.Chosen.ContainsKey(task.Id),
            IsEnabled = task.Outcome != "running" && app.Active?.Id != task.Id
        };
        AutomationProperties.SetAutomationId(check, "center.pick." + task.Id);
        var hint = TaskTitle(task.Title) + (task.Root.Length == 0 ? "" : "\n" + task.Root);
        AutomationProperties.SetName(check, hint);
        ToolTip.SetTip(check, hint);
        var snapshot = db.BatchSnapshot(task, flag);
        if (flag == "archived" && (task.Id == selected?.Id || !db.CanDeleteBatchItem(snapshot)))
            s.UnsafeDeletes.Add(task.Id);
        check.IsCheckedChanged += (_, _) =>
        {
            if (!check.IsEnabled || !check.IsAttachedToVisualTree() || !LiveSelection(s)) return;
            if (check.IsChecked == true) s.Chosen[task.Id] = snapshot;
            else s.Chosen.Remove(task.Id);
            if (!s.Updating) s.Refresh?.Invoke();
        };
        s.Rows.Add(check);
        return check;
    }

    private void BatchButton(List<Conversation> visible, Dictionary<string,string> flags)
    {
        batchBar.Children.Clear();
        var scope = CurrentScope;
        if (selection is { } previous)
        {
            var fresh = new CenterSelection(scope);
            var shown = visible.ToDictionary(t => t.Id);
            bool same = previous.Scope == scope && previous.Chosen.Values.All(e =>
                shown.GetValueOrDefault(e.Task.Id) == e.Task && app.Active?.Id != e.Task.Id &&
                db.BatchSnapshot(e.Task, flags.GetValueOrDefault(e.Task.Id)) == e);
            if (same) foreach (var pair in previous.Chosen) fresh.Chosen.Add(pair.Key, pair.Value);
            selection = same ? fresh : null;
        }
        batchBar.IsVisible = selection != null;
        if (selection is not { } s)
        {
            centerActions.Children.Add(Nav("schedule",T("定时任务","Schedules"),ScheduleDialog));
            if (visible.Count == 0) return;
            Button start = null!;
            start = Do(T("选择","Select"), () =>
            {
                if (!start.IsAttachedToVisualTree() || !start.IsEffectivelyVisible || !inCenter ||
                    scope != CurrentScope || closing || Exiting || updating) return;
                selection = new(scope);
                LoadThreads();
            });
            start.IsEnabled = visible.Any(t => t.Outcome != "running" && app.Active?.Id != t.Id);
            AutomationProperties.SetAutomationId(start,"center.batch");
            centerActions.Children.Add(start);
            return;
        }
        bool restore = centerPage == CenterPage.Archived;
        var done = Do(T("完成","Done"), () => { if (LiveSelection(s)) EndSelection(); });
        var toggle = Do("", () =>
        {
            if (!LiveSelection(s)) return;
            bool add = s.Rows.Any(r => r.IsEnabled && r.IsChecked != true);
            s.Updating = true;
            try { foreach (var r in s.Rows) if (r.IsEnabled) r.IsChecked = add; }
            finally { s.Updating = false; s.Refresh?.Invoke(); }
        });
        var count = Text("",13);
        count.VerticalAlignment = VerticalAlignment.Center;
        count.Margin = new(8,0);
        var apply = ButtonOf(restore ? T("恢复所选","Restore") : T("归档所选","Archive"), () => ApplyBatch(s,false), true);
        var delete = ButtonOf(T("删除所选…","Delete…"), () => ApplyBatch(s,true));
        delete.Foreground = Dark ? Brushes.Salmon : Brushes.Firebrick;
        batchBar.Children.Add(done); batchBar.Children.Add(toggle); batchBar.Children.Add(count);
        batchBar.Children.Add(apply);
        if (restore) batchBar.Children.Add(delete);
        s.Refresh = () =>
        {
            int n = s.Chosen.Count;
            count.Text = T($"已选 {n} 项",$"{n} selected");
            toggle.IsEnabled = s.Rows.Any(r => r.IsEnabled);
            toggle.Content = toggle.IsEnabled && s.Rows.All(r => !r.IsEnabled || r.IsChecked == true) ?
                T("取消全选","Deselect all") : T("全选","Select all");
            apply.IsEnabled = n > 0;
            delete.IsEnabled = restore && n > 0 && !s.UnsafeDeletes.Overlaps(s.Chosen.Keys);
            ToolTip.SetTip(delete, T("仅可删除没有待办或恢复记录的本机普通会话。",
                "Only local conversations without pending work or recovery records can be deleted."));
        };
    }

    private Task<bool> ConfirmDeletion(BatchEntry[] targets)
    {
        string title = T($"永久删除 {targets.Length} 个会话？", $"Permanently delete {targets.Length} conversations?");
        var panel = new StackPanel { Spacing = 10 };
        var form = Dialog(title, panel, 520, 460);
        panel.Children.Add(Text(title,17,true));
        panel.Children.Add(Text(T("仅删除所选会话的历史记录，保留项目文件。","Only selected histories will be deleted. Project files will be kept."),13));
        var list = new StackPanel { Spacing = 8 };
        foreach (var item in targets)
        {
            var t = item.Task;
            list.Children.Add(Text(TaskTitle(t.Title),14,true));
            list.Children.Add(Plain(t.Root == "" ? T("独立会话","No project") : t.Root));
        }
        panel.Children.Add(new ScrollViewer { Content = list, MaxHeight = 200 });
        panel.Children.Add(new Expander { Header = T("会话标识","Conversation IDs"),
            Content = Plain(string.Join("\n",targets.Select((t,i) => $"{i+1}. {t.Task.Id}"))) });
        var cancel = Do(T("取消","Cancel"),()=>form.Close(false));
        var accept = Do(T("永久删除","Delete permanently"),()=>form.Close(true));
        accept.Foreground = Dark ? Brushes.Salmon : Brushes.Firebrick;
        panel.Children.Add(Row(cancel,accept));
        form.Opened += (_,_)=>cancel.Focus();
        form.KeyDown += (_,e)=>{ if (e.Key == Key.Escape) form.Close(false); };
        return form.ShowDialog<bool>(this);
    }

    private async Task ApplyBatch(CenterSelection s, bool delete)
    {
        if (!LiveSelection(s) || s.Chosen.Count == 0) return;
        var targets = s.Chosen.Values.ToArray();
        bool restore = s.Scope.Page == CenterPage.Archived;
        if (delete)
        {
            if (!restore || targets.Any(e => e.Task.Id == selected?.Id)) return;
            if (!targets.All(db.CanDeleteBatchItem))
            {
                EndSelection();
                Notice(T("任务已变化，请重新选择。","Tasks changed. Select again."),true);
                return;
            }
            if (!await ConfirmDeletion(targets) || !LiveSelection(s) || !targets.SequenceEqual(s.Chosen.Values)) return;
        }
        CommitTaskChanges(targets, s.Scope, restore, delete);
    }

    private void CommitTaskChanges(BatchEntry[] targets, BatchScope back, bool restore, bool delete)
    {
        bool leave = targets.Any(e => e.Task.Id == selected?.Id);
        if (leave && (delete || TemporaryChatActive || DraftBusy || !FlushDraft())) return;
        var protectedRoots = delete ? db.LocalRoots().ToHashSet(WorkspaceFolder.Paths) : null;
        try
        {
            if (targets.Any(e => app.Active?.Id == e.Task.Id) || !db.ChangeBatch(targets,restore,delete))
            {
                EndSelection();
                Notice(T("任务已变化，请重新选择。","Tasks changed. Select again."),true);
                return;
            }
        }
        catch (Microsoft.Data.Sqlite.SqliteException)
        { Notice(T("未保存，请检查本地存储。","Not saved. Check local storage."),true); return; }
        selection = null;
        if (delete) foreach (var entry in targets) ClearDeletedTask(entry.Task.Id, protectedRoots);
        if (leave) SelectAfterDraftSaved(null, project, back);
        else LoadThreads();
    }
}
