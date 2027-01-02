// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Input;
using Avalonia.VisualTree;
using System.Text.Json;

namespace Floe.Windows;

internal sealed record TaskLocation(string Root, string Name, long Stamp, long Registration);
internal sealed record MoveSource(BatchEntry Entry, TaskLocation From, long Revision, string? Draft, long DataVersion);

internal sealed partial class Store
{
    internal TaskLocation? MoveLocation(string root)
    {
        if (root == "") return new("", "", 0, 0);
        if (!WorkspaceFolder.LocalName(root, out var path) || path != root || PlanStamp(root) is not { } stamp)
            return null;
        EnsureWorkspaceRegistry();
        using var cmd = Cmd("SELECT seq FROM local_workspace_roots WHERE location=@p0", root);
        if (cmd.ExecuteScalar() is not long registration) return null;
        return new(root, WorkspaceName(root), stamp, registration);
    }

    // Only ordinary text can change ownership. A missing, unreadable or older
    // attachment record is not evidence that a task is safe to move.
    internal MoveSource? CaptureMove(Conversation t)
    {
        if (!Guid.TryParseExact(t.Id, "D", out var key) || key == Guid.Empty ||
            !key.ToString("D").Equals(t.Id, StringComparison.OrdinalIgnoreCase) ||
            t.Mode is not ("agent" or "chat") || t.Outcome is not (null or "completed" or "cancelled") ||
            (t.Run == null) != (t.Outcome == null) || t.Run != null && !Guid.TryParseExact(t.Run,"D",out _) ||
            Threads().Find(item => item.Id == t.Id) != t || !MaySaveDraft(t.Id) ||
            MoveLocation(t.Root) is not { } from || !NoTaskDependencies(t)) return null;
        var flag = HistoryFlags().GetValueOrDefault(t.Id);
        if (flag is not (null or "pinned")) return null;
        using var invalid = Cmd("""
            SELECT 1 FROM run_steps WHERE owner=@p0
            UNION ALL SELECT 1 FROM messages m LEFT JOIN attachment_summaries a USING(seq)
              WHERE owner=@p0 AND (role IS NULL OR role NOT IN ('user','assistant') OR content IS NULL
                OR images IS NOT NULL OR a.seq IS NOT NULL OR
                (role='user' AND (substr(content,1,4)='--- ' OR instr(content,char(10)||'--- ')>0)))
            UNION ALL SELECT 1 WHERE NOT EXISTS(SELECT 1 FROM messages WHERE owner=@p0 AND role='user')
            UNION ALL SELECT 1 WHERE @p1 IS NOT NULL AND NOT EXISTS(
              SELECT 1 FROM device_runs WHERE owner=@p0 AND run=@p1)
            """, t.Id, t.Run);
        if (invalid.ExecuteScalar() != null) return null;
        using var children = Cmd("SELECT 1 FROM sqlite_master WHERE type='table' AND name='delegation_receipts'");
        if (children.ExecuteScalar() != null)
        {
            using var child = Cmd("SELECT 1 FROM delegation_receipts WHERE owner=@p0", t.Id);
            if (child.ExecuteScalar() != null) return null;
        }

        string? draft = null;
        using (var cmd = Cmd("SELECT slot,owner,body FROM composer_drafts WHERE slot=@p0 OR owner=@p0", t.Id))
        using (var row = cmd.ExecuteReader())
        {
            if (row.Read())
            {
                if (row.GetString(0) != t.Id || row.GetString(1) != t.Id) return null;
                var value = JsonSerializer.Deserialize<ComposerDraft>(DraftBytes(t.Id, (byte[])row[2], false));
                if (value == null || value.Slot != t.Id || value.Mode is not ("agent" or "chat") ||
                    value.Text == null || value.Files is not { Length: 0 } || row.Read()) return null;
                draft = JsonSerializer.Serialize(value);
            }
        }
        long revision = 0;
        using (var cmd = Cmd("SELECT revision,root,stamp FROM task_moves WHERE owner=@p0", t.Id))
        using (var row = cmd.ExecuteReader())
        {
            if (row.Read())
            {
                if (row.GetString(1) != from.Root || row.GetInt64(2) != from.Stamp) return null;
                revision = row.GetInt64(0);
            }
        }
        using var version = Cmd("PRAGMA data_version");
        return new(BatchSnapshot(t, flag), from, revision, draft, (long)version.ExecuteScalar()!);
    }

    internal Conversation MoveConversation(MoveSource source, TaskLocation destination)
    {
        var task = source.Entry.Task;
        Exec("BEGIN IMMEDIATE");
        try
        {
            if (WorkspaceFolder.Paths.Equals(task.Root, destination.Root) || CaptureMove(task) != source ||
                MoveLocation(destination.Root) != destination) throw new InvalidOperationException();
            // No message, file, tool state, device grant or web binding is copied.
            // Keep updated unchanged, so a move also preserves the history order.
            if (Exec("UPDATE threads SET root=@p0 WHERE id=@p1 AND root=@p2 AND run IS @p3",
                destination.Root, task.Id, task.Root, task.Run) != 1) throw new InvalidOperationException();
            Exec("""
                INSERT INTO task_moves VALUES(@p0,@p1,@p2,@p3)
                ON CONFLICT(owner) DO UPDATE SET revision=excluded.revision,root=excluded.root,stamp=excluded.stamp
                """, task.Id, checked(source.Revision + 1), destination.Root, destination.Stamp);
            // A task-specific exemption cannot travel to another project,
            // even when that project's new-task default is Full Access.
            ClearReview(task.Id);
            if (destination.Root.Length != 0)
                ChoosePolicy(task.Id, destination.Root, FilePolicy.Ask);
            var moved = task with { Root = destination.Root };
            // sidebar.last stores the selected task ID, not its workspace. Moving a
            // background task must not replace that ID or the active new-task slot.
            if (MoveLocation(task.Root) != source.From || MoveLocation(destination.Root) != destination)
                throw new InvalidOperationException();
            Exec("COMMIT");
            return moved;
        }
        catch { Exec("ROLLBACK"); throw; }
    }
}

internal sealed partial class Workbench
{
    private bool choosingTaskLocation;

    private async Task MoveConversation(Conversation task, Func<bool> attached)
    {
        var editor = input;
        var previous = selected;
        bool Available() => !closing && !Exiting && !updating && !preparing && !startingPlan && !TemporaryChatActive &&
            batch == null && !scheduleStarting && !transferringWorkspaceFile && app.Active == null && app.Pending == null && !app.Installing &&
            selected == previous && editor == input && attached() && !DraftUnavailable &&
            !unavailableDrafts.Contains(task.Id) && !workspaceAttachments.Keys.Any(k => k.Draft == task.Id) &&
            (selected?.Id == task.Id ? attachments.Count == 0 :
                !drafts.TryGetValue(task.Id, out var draft) || draft.Files.Length == 0);
        if (choosingTaskLocation || !attached() || !OnPage && DocumentBlocksTaskChange(task)) return;
        choosingTaskLocation = true;
        try
        {
            if (!Available() || !FlushDraft() || db.CaptureMove(task) is not { } source)
            {
                Notice(T("仅可移动空闲且无附件或执行依赖的本机文字会话。",
                    "Only idle local text chats without attachments or dependent work can move."), true);
                return;
            }
            string personal = T("个人任务", "Personal Task");
            var panel = new StackPanel { Spacing = 10 };
            var dialog = Dialog(T("移到工作区…", "Move to Workspace…"), panel, 458, 352);
            panel.Children.Add(Single(task.Title, 16));
            panel.Children.Add(Text(T("只更改任务归属，文件留在原处。", "Only the task moves. Files stay in place."), 13));
            var list = new StackPanel { Spacing = 4 };
            void Add(TaskLocation location, string label)
            {
                if (WorkspaceFolder.Paths.Equals(location.Root, task.Root)) return;
                var choose = Do("", () => dialog.Close(location));
                choose.Content = Single(label, 14);
                choose.HorizontalAlignment = HorizontalAlignment.Stretch;
                choose.HorizontalContentAlignment = HorizontalAlignment.Left;
                AutomationProperties.SetName(choose, label);
                if (location.Root.Length > 0) ToolTip.SetTip(choose, location.Root);
                list.Children.Add(choose);
            }
            foreach (var (root, label) in db.RegisteredLabels())
                if (db.MoveLocation(root) is { } target) Add(target, label == personal ? T("项目 · ", "Project · ") + label : label);
            if (task.Root.Length != 0) Add(db.MoveLocation("")!, personal);
            if (list.Children.Count == 0)
            {
                Notice(T("请先添加可用的工作区。", "Add an available workspace first.")); return;
            }
            panel.Children.Add(list);
            panel.Children.Add(Do(T("取消", "Cancel"), () => dialog.Close()));
            dialog.KeyDown += (_, e) => { if (e.Key == Key.Escape) { e.Handled = true; dialog.Close(); } };
            var draftText = input.Text;
            var draftMode = mode;
            var destination = await dialog.ShowDialog<TaskLocation?>(this);
            if (destination == null || closing || Exiting || !OnPage && DocumentBlocksTaskChange(task)) return;
            if (!Available() || draftText != input.Text || draftMode != mode || db.CaptureMove(task) != source)
                throw new InvalidOperationException();
            var result = db.MoveConversation(source, destination);
            if (selected?.Id == result.Id)
            {
                selected = result;
                project = result.Root;
                if (!OnPage)
                {
                    if (divider.IsVisible && conversation.IsEffectivelyVisible) textFlow?.KeepReadingAnchor();
                    CloseTaskBrowser();
                    CloseFiles();
                    folded.Remove(project);
                }
                refreshComposerProject();
                Refresh();
            }
            // Rebuild only the rows. Keep the current route, queries, scroll viewer and draft.
            LoadThreads();
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            if (!closing && !Exiting) Notice(T("任务或项目已变化，无法移动。请重新核对。",
                "Could not move the task. Check the task and project again."), true);
        }
        finally { choosingTaskLocation = false; }
    }
}
