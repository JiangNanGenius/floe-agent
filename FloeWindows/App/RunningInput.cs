// SPDX-License-Identifier: MPL-2.0
using System.Text.Json;
using Avalonia.Input;
using Avalonia.Interactivity;

namespace Floe.Windows;

internal sealed record WaitingInput(string Owner, string Batch, string Id, string Preview, bool Attached);

internal sealed partial class Store
{
    internal void PrepareQueue()
    {
        Exec("""
            CREATE TABLE IF NOT EXISTS input_policy(
                owner TEXT PRIMARY KEY REFERENCES threads(id) ON DELETE CASCADE, queued INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS pending_inputs(
                owner TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
                batch TEXT NOT NULL, id TEXT PRIMARY KEY, preview TEXT NOT NULL,
                attached INTEGER NOT NULL, payload TEXT NOT NULL, position INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS pending_effort(
                id TEXT PRIMARY KEY REFERENCES pending_inputs(id) ON DELETE CASCADE,
                binding TEXT NOT NULL,mode TEXT NOT NULL,level TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS pending_files(
                id TEXT PRIMARY KEY REFERENCES pending_inputs(id) ON DELETE CASCADE,data BLOB NOT NULL) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS pending_owner ON pending_inputs(owner);
            """);
        // StartRun commits the message and the reserved run id together. A
        // crash before UI cleanup must not present that message for replay.
        Exec("""
            DELETE FROM pending_inputs WHERE EXISTS(
                SELECT 1 FROM device_runs d WHERE d.owner=pending_inputs.owner AND d.run=pending_inputs.id)
            """);
    }

    internal Dictionary<string, bool> InputPolicies()
    {
        Dictionary<string, bool> result = [];
        using var cmd = Cmd("SELECT owner,queued FROM input_policy");
        using var rows = cmd.ExecuteReader();
        while (rows.Read()) result.Add(rows.GetString(0), rows.GetBoolean(1));
        return result;
    }

    internal void SetInputPolicy(string owner, bool? queued)
    {
        if (queued == null) Exec("DELETE FROM input_policy WHERE owner=@p0", owner);
        else Exec("INSERT OR REPLACE INTO input_policy VALUES(@p0,@p1)", owner, queued.Value);
    }

    internal List<WaitingInput> Waiting(string owner)
    {
        using var cmd = Cmd("SELECT batch,id,preview,attached FROM pending_inputs WHERE owner=@p0 ORDER BY position", owner);
        using var r = cmd.ExecuteReader();
        List<WaitingInput> rows = [];
        while (r.Read()) rows.Add(new(owner, r.GetString(0), r.GetString(1), r.GetString(2), r.GetBoolean(3)));
        return rows;
    }

    internal void QueueInput(WaitingInput row, Message payload, ComposerDraft? consumedDraft = null, RunEffort? effort = null)
    {
        Exec("BEGIN IMMEDIATE");
        try
        {
            Exec("""
                INSERT INTO pending_inputs VALUES(@p0,@p1,@p2,@p3,@p4,@p5,
                    (SELECT COALESCE(MAX(position),0)+1 FROM pending_inputs WHERE owner=@p0))
                """,
                row.Owner, row.Batch, row.Id, row.Preview, row.Attached, JsonSerializer.Serialize(payload));
            if (effort != null)
                Exec("INSERT INTO pending_effort VALUES(@p0,@p1,@p2,@p3)",row.Id,effort.Binding,effort.Mode,effort.Level);
            if (row.Attached && SealFiles(row.Owner,row.Id,payload.LocalFiles) is { } data)
                Exec("INSERT INTO pending_files VALUES(@p0,@p1)",row.Id,data);
            if (consumedDraft != null)
            {
                if (row.Owner != consumedDraft.Slot) throw new InvalidOperationException();
                WriteDraft(consumedDraft);
            }
            Exec("COMMIT");
        }
        catch { Exec("ROLLBACK"); throw; }
    }

    internal Message? WaitingMessage(WaitingInput row)
    {
        using var cmd = Cmd("""
            SELECT payload FROM pending_inputs WHERE owner=@p0 AND batch=@p1 AND id=@p2
            AND NOT EXISTS (SELECT 1 FROM device_runs WHERE owner=@p0 AND run=@p2)
            """, row.Owner, row.Batch, row.Id);
        var message = cmd.ExecuteScalar() is string json ? JsonSerializer.Deserialize<Message>(json) : null;
        if (!row.Attached || message?.Attachments == null) return message;
        using var lookup = Cmd("SELECT data FROM pending_files WHERE id=@p0 AND length(data)<=@p1",row.Id,MaxFileIndex);
        return message with { LocalFiles=UnsealFiles(row.Owner,row.Id,lookup.ExecuteScalar() as byte[]) };
    }

    // Reuse the original position slots. Pending review items, including those
    // between live rows, keep their position, payload and delivery state.
    internal bool ReorderWaiting(Conversation active, List<WaitingInput> expected, WaitingInput row, int destination)
    {
        int index = expected.IndexOf(row);
        if (active.Outcome != "running" || active.Id != row.Owner || active.Run == null ||
            index < 0 || destination < 0 || destination >= expected.Count || destination == index ||
            (destination != 0 && Math.Abs(destination - index) != 1)) return false;
        Exec("BEGIN IMMEDIATE");
        try
        {
            var positions = new List<long>();
            bool matches = true;
            using (var cmd = Cmd("""
                SELECT q.id,q.preview,q.attached,q.position FROM pending_inputs q
                JOIN threads t ON t.id=q.owner AND t.run=@p2 AND t.outcome='running'
                    AND t.root=@p3 AND t.mode=@p4
                WHERE q.owner=@p0 AND q.batch=@p1
                  AND NOT EXISTS (SELECT 1 FROM device_runs d WHERE d.owner=q.owner AND d.run=q.id)
                ORDER BY q.position
                """, row.Owner,row.Batch,active.Run,active.Root,active.Mode))
            using (var r = cmd.ExecuteReader())
            {
                while (r.Read())
                {
                    if (positions.Count >= expected.Count || r.GetValue(3) is not long position ||
                        positions.Count > 0 && positions[^1] >= position ||
                        expected[positions.Count] != new WaitingInput(row.Owner,row.Batch,r.GetString(0),r.GetString(1),r.GetBoolean(2)))
                    {
                        matches = false;
                        break;
                    }
                    positions.Add(position);
                }
            }
            if (!matches || positions.Count != expected.Count)
            {
                Exec("ROLLBACK");
                return false;
            }

            var reordered = expected.ToList();
            reordered.RemoveAt(index);
            reordered.Insert(destination,row);
            for (int i = Math.Min(index,destination); i <= Math.Max(index,destination); i++)
            {
                if (Exec("""
                    UPDATE pending_inputs SET position=@p3 WHERE owner=@p0 AND batch=@p1 AND id=@p2
                    AND NOT EXISTS (SELECT 1 FROM device_runs WHERE owner=@p0 AND run=@p2)
                    """, row.Owner,row.Batch,reordered[i].Id,positions[i]) != 1)
                {
                    Exec("ROLLBACK");
                    return false;
                }
            }
            Exec("COMMIT");
            return true;
        }
        catch { Exec("ROLLBACK"); throw; }
    }

    internal bool EditWaiting(WaitingInput row, Message original, string text)
    {
        if (row.Attached || original is not { Role:"user", Images:null, Attachments:null } ||
            string.IsNullOrWhiteSpace(text)) return false;
        // Keep the original serialization for comparison, including legacy rows.
        using var read = Cmd("SELECT payload FROM pending_inputs WHERE owner=@p0 AND id=@p1", row.Owner, row.Id);
        if (read.ExecuteScalar() is not string raw || JsonSerializer.Deserialize<Message>(raw) != original) return false;
        int end = Math.Min(text.Length, 120);
        if (char.IsHighSurrogate(text[end-1])) end--;
        var preview = text[..end].ReplaceLineEndings(" ");
        return Exec("""
            UPDATE pending_inputs SET preview=@p2,payload=@p3 WHERE owner=@p0 AND id=@p1 AND attached=0
            AND batch=@p4 AND payload=@p5 AND NOT EXISTS (SELECT 1 FROM device_runs WHERE owner=@p0 AND run=@p1)
            """, row.Owner, row.Id, preview, JsonSerializer.Serialize(original with { Content = text }), row.Batch, raw) == 1;
    }

    internal bool RemoveWaiting(WaitingInput row) =>
        Exec("DELETE FROM pending_inputs WHERE owner=@p0 AND batch=@p1 AND id=@p2", row.Owner, row.Batch, row.Id) == 1;
}

internal sealed partial class Workbench
{
    private StackPanel queuePanel = new();
    private Button delivery = new(), stopRun = new();
    private readonly Dictionary<string, bool> queuePreference;
    private sealed record Batch(string Owner, string Run, string Id, ModelProfile Model, string Mode, string Root, long Stamp, RunEffort? Effort);
    private Batch? batch;
    private bool OwnBatch => ViewingRun && batch != null && batch.Owner == app.Active!.Id && batch.Run == app.Active.Run;
    private bool QueueMode => OwnBatch && queuePreference.GetValueOrDefault(DraftKey, prefs.QueueByDefault);
    private int queueRevision;
    private string? editingQueue;
    private (string? Id, string? Run, bool Local, int Revision)? shownQueue;
    private static long RootStamp(string path) => path.Length == 0 ? 0 : Directory.GetCreationTimeUtc(path).Ticks;

    private Button PlaceDelivery(Panel options)
    {
        var owner = DraftKey;
        var button = Chip("queue", "", () => Task.CompletedTask, 112);
        Task Change(bool? queued)
        {
            if (DraftKey == owner && OwnBatch && button == delivery)
            {
                db.SetInputPolicy(owner, queued);
                if (queued.HasValue) queuePreference[owner] = queued.Value;
                else queuePreference.Remove(owner);
                UpdateRunAction();
                FocusComposer();
            }
            return Task.CompletedTask;
        }
        Menu(button,
            Item(T("跟随通用设置", "Use general setting"), () => Change(null)),
            Item(T("排队", "Queue"), () => Change(true)), Item(T("立即追加", "Steer now"), () => Change(false)));
        options.Children.Add(button);
        return button;
    }

    private void Enqueue(Conversation active, Message message)
    {
        if (!OwnBatch || batch == null || batch.Model != prefs.Current() || batch.Mode != mode ||
            batch.Root != project || RootStamp(project) != batch.Stamp)
            throw new InvalidOperationException(T("任务设置已更改，请完成后再发。", "Task settings changed. Send after this run."));
        if (db.Waiting(active.Id).Count >= 16)
            throw new InvalidOperationException(T("队列已满。", "Queue full."));
        var preview = input.Text?.Trim();
        if (string.IsNullOrEmpty(preview)) preview = Path.GetFileName(attachments.First());
        db.QueueInput(new(active.Id, batch.Id, Store.Uuid(), RuntimeText(preview, 120), attachments.Count > 0), message, AfterAdmission(), batch.Effort);
        queueRevision++;
    }

    private async Task RunLocal(Conversation owner, Message message, WaitingInput? queued = null, ComposerDraft? consumedDraft = null,
        PlanReview? confirmedPlan = null)
    {
        string run = confirmedPlan?.Operation ?? queued?.Id ?? Store.Uuid();
        var model = prefs.Current()!;
        var effort = queued != null ? db.PendingEffort(queued) :
            ChosenEffort(consumedDraft?.Slot == ComposerDraft.Home ? null : owner.Id, owner.Mode, model);
        var group = new Batch(owner.Id, run, run, model, owner.Mode, owner.Root, RootStamp(owner.Root), effort);
        for (;;)
        {
            batch = group;
            try
            {
                var runningTurn = app.Run(owner, message, group.Run, consumedDraft: consumedDraft,
                    localPlan: owner.Mode == "plan", confirmedPlan: confirmedPlan, effort: group.Effort);
                confirmedPlan = null;
                consumedDraft = null;
                if (!runningTurn.IsFaulted && queued != null)
                {
                    db.RemoveWaiting(queued);
                    queueRevision++;
                    RefreshQueue();
                }
                await runningTurn;
            }
            finally { if (batch == group) batch = null; }
            if (closing || Exiting || updating || app.Active != null || prefs.Current() != group.Model) return;
            var finished = db.Threads().FirstOrDefault(t => t.Id == owner.Id);
            if (finished?.Run != group.Run || finished.Outcome != "completed" || finished.Mode != group.Mode ||
                finished.Root != group.Root || RootStamp(group.Root) != group.Stamp) return;
            queued = db.Waiting(owner.Id).FirstOrDefault(q => q.Batch == group.Id);
            if (queued == null || editingQueue == queued.Id || db.WaitingMessage(queued) is not { } next) return;
            group = group with { Run = queued.Id, Effort = db.PendingEffort(queued) };
            message = next;
            owner = finished;
        }
    }

    private void RefreshQueue()
    {
        var key = (selected?.Id, app.Active?.Run, OwnBatch, queueRevision);
        if (key == shownQueue && queuePanel.Tag != null) return;
        shownQueue = key;
        queuePanel.Tag = key;
        queuePanel.Children.Clear();
        if (selected == null) return;
        var panel = queuePanel;
        var waiting = db.Waiting(selected.Id);
        var group = batch;
        var live = waiting.Where(q => OwnBatch && q.Batch == group?.Id).ToList();
        foreach (var row in waiting)
        {
            bool liveRow = OwnBatch && batch?.Id == row.Batch;
            var item = GridOf("*,Auto,Auto,Auto");
            var label = (liveRow ? T("排队中", "Queued") : T("待核对", "Review")) + "  ·  " + row.Preview;
            Place(item, Single(label, 13));
            bool Current() => panel == queuePanel && selected?.Id == row.Owner && key == shownQueue;
            if (liveRow && !row.Attached)
            {
                Place(item, ButtonOf(T("立即追加", "Steer now"), async () =>
                {
                    var queuedEffort = db.PendingEffort(row);
                    if (!Current() || !OwnBatch || app.Pending != null || app.Stopping || preparing ||
                        db.WaitingMessage(row) is not { } msg || !db.RemoveWaiting(row)) return;
                    queueRevision++; RefreshQueue();
                    try { await app.Steer(msg.Content); }
                    catch
                    {
                        // An uncertain delivery must never run again automatically.
                        db.QueueInput(row with { Batch = Store.Uuid() }, msg, effort: queuedEffort);
                        queueRevision++; RefreshQueue();
                        throw;
                    }
                    if (ViewingRun && selected?.Id == row.Owner) { ReadHistory(); Refresh(); }
                }), 1);
            }
            else if (app.Active == null)
            {
                Place(item, ButtonOf(T("发送", "Send"), async () =>
                {
                    if (!Current() || selected == null || app.Active != null || updating || preparing ||
                        prefs.Current() == null || db.WaitingMessage(row) is not { } msg) return;
                    if (!await Confirm(T("发送未完成的消息？", "Send pending message?"),
                        T("请先核对上次任务和文件。", "Check the previous task and files first.") + "\n" + row.Preview)) return;
                    if (Current() && app.Active == null && selected?.Id == row.Owner && db.WaitingMessage(row) != null)
                        await RunLocal(selected, msg, row);
                }), 1);
            }
            var menu = new List<MenuItem>();
            if (!row.Attached) menu.Add(Item(T("编辑", "Edit"), async () =>
            {
                if (!Current() || editingQueue != null || db.WaitingMessage(row) is not { } original) return;
                editingQueue = row.Id;
                try { await EditPending(row, original); }
                finally { editingQueue = null; }
            }));
            if (liveRow && group != null && live.Count > 1)
            {
                int index = live.IndexOf(row);
                Task Move(int to)
                {
                    if (!Current() || OnPage || TemporaryChatActive || closing || Exiting || updating ||
                        !OwnBatch || !ReferenceEquals(batch,group) || app.Active is not { } active ||
                        app.Stopping || editingQueue != null || preparing || project != group.Root ||
                        RootStamp(project) != group.Stamp || mode != group.Mode || prefs.Current() != group.Model)
                        return Task.CompletedTask;
                    bool moved = db.ReorderWaiting(active,live,row,to);
                    queueRevision++;
                    RefreshQueue();
                    if (!moved) Notice(T("队列已变化，请重新核对。","The queue changed. Check it again."));
                    return Task.CompletedTask;
                }
                if (index > 0)
                {
                    menu.Add(Item(T("移到队首", "Move to front"), () => Move(0)));
                    menu.Add(Item(T("上移", "Move up"), () => Move(index-1)));
                }
                if (index < live.Count-1)
                    menu.Add(Item(T("下移", "Move down"), () => Move(index+1)));
            }
            if (menu.Count > 0)
                Place(item, Menu(IconAction("more", T("消息操作", "Message actions"), () => Task.CompletedTask), menu.ToArray()), 2);
            Place(item, IconAction("remove", T("移除", "Remove") + " " + row.Preview, () =>
            {
                if (Current() && db.RemoveWaiting(row)) { queueRevision++; RefreshQueue(); }
                return Task.CompletedTask;
            }), 3);
            panel.Children.Add(item);
        }
    }

    private async Task EditPending(WaitingInput row, Message original)
    {
        var caption = T("编辑消息", "Edit message");
        var editor = new TextBox { Text = original.Content, AcceptsReturn = true, Height = 146, TextWrapping = TextWrapping.Wrap };
        Avalonia.Automation.AutomationProperties.SetName(editor, caption);
        var error = Text("", 13);
        var body = new StackPanel { Spacing = 12, Children = { editor, error } };
        var dialog = Dialog(caption, body, 522, 326);
        Button save = null!;
        save = Do(T("保存", "Save"), Commit, true);
        void Commit()
        {
            if (!save.IsEnabled || Exiting || closing || !dialog.IsVisible) return;
            if (string.IsNullOrWhiteSpace(editor.Text))
            {
                error.Text = T("请输入消息。", "Enter a message.");
                editor.Focus();
                return;
            }
            try
            {
                if (selected?.Id != row.Owner || TemporaryChatActive || OnPage || editingQueue != row.Id ||
                    !db.EditWaiting(row, original, editor.Text))
                {
                    save.IsEnabled = false;
                    error.Text = T("消息已变化，请返回队列核对。", "Message changed. Check the queue.");
                    return;
                }
            }
            catch (Exception e) when (e is Microsoft.Data.Sqlite.SqliteException or JsonException)
            {
                error.Text = T("未能保存，请重试。", "Could not save. Try again.");
                return;
            }
            queueRevision++;
            RefreshQueue();
            dialog.Close();
        }
        body.Children.Add(Row(Do(T("取消", "Cancel"), dialog.Close), save));
        dialog.Opened += (_, _) => { editor.Focus(); editor.CaretIndex = editor.Text?.Length ?? 0; };
        dialog.AddHandler(KeyDownEvent, (_, e) =>
        {
            if (e.Key == Key.Escape) { e.Handled = true; dialog.Close(); }
            else if (e.Key == Key.Enter && e.KeyModifiers == KeyModifiers.Control) { e.Handled = true; Commit(); }
        }, RoutingStrategies.Tunnel);
        await dialog.ShowDialog(this);
    }

    private void AttachFiles(IEnumerable<string> paths)
    {
        foreach (var path in paths)
            if (!attachments.Contains(path, StringComparer.OrdinalIgnoreCase)) attachments.Add(path);
        Refresh();
        FocusComposer();
    }

    private void RenderAttachments()
    {
        if (files.Tag is string[] old && old.SequenceEqual(attachments)) return;
        if (files.Tag != null) { draftMenuVersion++; ScheduleDraft(); }
        var panel = files;
        var identity = attachments.ToArray();
        files.Tag = identity;
        refreshDraftReview?.Invoke();
        files.Children.Clear();
        var duplicates = attachments.CountBy(path => Path.GetFileName(path), WorkspaceFolder.Paths)
            .Where(pair => pair.Value > 1).Select(pair => pair.Key).ToHashSet(WorkspaceFolder.Paths);
        foreach (var path in attachments)
        {
            var name = Path.GetFileName(path);
            if (duplicates.Contains(name))
            {
                // Never expose an absolute picker path to distinguish duplicate labels.
                var key = (DraftKey,path);
                var relative = workspaceAttachments.GetValueOrDefault(key)?.Relative ??
                    draftVersions.GetValueOrDefault(key)?.Relative;
                if (!string.IsNullOrEmpty(relative) && !Path.IsPathRooted(relative))
                    name = TaskTitle(relative,T("[凭据]","[Credential]"));
            }
            var remove = IconAction("remove", T("移除附件 ", "Remove attachment ") + name, () =>
            {
                if (files == panel && files.Tag == identity && attachments.Remove(path)) { workspaceAttachments.Remove((DraftKey, path)); draftVersions.Remove((DraftKey, path)); Refresh(); FocusComposer(); }
                return Task.CompletedTask;
            });
            var label = Single(name, 12);
            label.MaxWidth = 150;
            var chip = Box(Row(label, remove), Tint, 4);
            chip.Margin = new(0, 0, 6, 3);
            ToolTip.SetTip(chip, path);
            files.Children.Add(chip);
        }
    }
}
