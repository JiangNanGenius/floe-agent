// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Microsoft.Data.Sqlite;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckConversationMove(string stage, Action<string, Window?> capture,
        Action<bool, string> check, Func<string, Func<bool>, Task> wait)
    {
        if (!Program.Smoke) throw new InvalidOperationException();
        string a = Path.Combine(db.DirectoryPath, "Alpha", "Studio");
        string b = Path.Combine(db.DirectoryPath, "Beta", "Studio");
        string file = Path.Combine(a, "original.txt");
        const string title = "Meeting", draft = "Unsent text";
        Conversation Current() => db.Threads().Single(t => t.Title == title);
        void Verify(string root)
        {
            var t = Current();
            check(selected == t && t.Root == root && project == root && !OnPage && t.Mode == "agent" &&
                t.Outcome == "completed" && t.Updated == 1000, "returns to the moved task with its original metadata");
            check(db.HistoryFlags().GetValueOrDefault(t.Id) == "pinned" &&
                db.History(t.Id).Select(m => m.Content).SequenceEqual(["First", "Second"]), "pinned transcript intact");
            check(input.Text == draft && input.SelectedText == "Unsent" && attachments.Count == 0,
                "plain draft and selection intact");
            check(File.ReadAllText(file) == "Original" && !File.Exists(Path.Combine(b, "original.txt")),
                "neither project file moved");
            check(db.WebConversation(t.Id, t.Run!) == null && db.MaySaveDraft(t.Id) && app.Web == null,
                "ordinary task remains private");
        }
        if (stage.EndsWith("moved"))
        {
            Verify(b);
            check(db.CaptureMove(Current())?.Revision == 4, "ownership revision survives restart");
            capture(stage + "-reopen", this);
            return;
        }
        Directory.CreateDirectory(a);
        Directory.CreateDirectory(b);
        File.WriteAllText(file, "Original");
        db.RememberLocalRoot(a);
        db.RememberLocalRoot(b);
        var original = new Conversation(Store.Uuid(), title, "", "agent", Store.Now, Store.Uuid(), "running");
        db.StartRun(original, new("user", "First"), null);
        db.Append(original.Id, new("assistant", "Second"));
        original = original with { Outcome = "completed", Updated = 1000 };
        db.Put(original);
        db.FlagHistory(original.Id, "pinned");
        Select(original, "");
        input.Text = draft; input.SelectionStart = 0; input.SelectionEnd = 6;
        await Task.Delay(400);
        check(FlushDraft(), "draft persisted before opening menu");
        string action = T("移动任务…", "Move task…");
        Button Find(Control view, string id) => view.GetLogicalDescendants().OfType<Button>().Single(t =>
            AutomationProperties.GetAutomationId(t) == id || AutomationProperties.GetName(t) == id || t.Content as string == id);
        async Task<MenuItem> Open(Control view)
        {
            var row = Find(view, "history." + original.Id);
            await PressDesktopButton(Find(view, "history.actions." + original.Id));
            await wait("task actions", () => row.ContextMenu?.IsOpen == true);
            var command = row.ContextMenu!.Items.OfType<MenuItem>().Single(x => x.Header as string == action);
            row.ContextMenu.Close();
            command.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
            await wait("choose target", () => OwnedWindows.Count == 1);
            return command;
        }
        async Task Choose(string name)
        {
            await PressDesktopButton(Find(OwnedWindows.Single(), name));
            await wait("dismiss", () => OwnedWindows.Count == 0 && !choosingTaskLocation);
        }
        await Open(threads);
        capture(stage + "-personal", OwnedWindows.Single());
        await Choose(T("取消", "Cancel"));
        Verify("");
        var initial = db.CaptureMove(Current())!;
        check(initial != null && initial.Entry.Task.Id == original.Id, "canonical production ID and original receipt");
        var stale = await Open(threads);
        await Choose("Alpha/Studio");
        Verify(a);
        stale.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        check(OwnedWindows.Count == 0, "retired row has no action");
        await PressDesktopButton(remoteFilter);
        await wait("center", () => inCenter);
        await Open(centerRows);
        capture(stage + "-center", OwnedWindows.Single());
        await Choose("Beta/Studio");
        Verify(b);
        await Open(projects);
        await Choose(T("个人", "Personal"));
        Verify("");

        TaskLocation Target(string folder) => db.MoveLocation(folder) ?? throw new InvalidDataException();
        void Refuse(MoveSource old, TaskLocation to, string reason)
        {
            var before = Current();
            try { db.MoveConversation(old, to); }
            catch (InvalidOperationException) { check(Current() == before, reason); return; }
            throw new InvalidOperationException(reason);
        }
        Refuse(initial!, Target(a), "same source after round trip rejects old action");
        var snapshot = db.CaptureMove(Current())!;
        var oldTarget = Target(a);
        Directory.Move(a, a + ".saved");
        Directory.CreateDirectory(a);
        try { Refuse(snapshot, oldTarget, "replaced destination refused"); }
        finally { Directory.Delete(a); Directory.Move(a + ".saved", a); }
        db.FlagHistory(original.Id, "archived");
        Refuse(snapshot, Target(b), "archived while choosing refused");
        db.FlagHistory(original.Id, "pinned");
        db.WriteDraft(new(original.Id, "Other", "agent", 0, 0, []));
        Refuse(snapshot, Target(b), "changed text draft refused");
        check(FlushDraft(), "draft restored");
        using (var conn = new SqliteConnection(new SqliteConnectionStringBuilder
            { DataSource = Path.Combine(db.DirectoryPath, "desktop.sqlite"), Pooling = false }.ToString()))
        {
            conn.Open();
            using var fail = conn.CreateCommand();
            fail.CommandText = """
                CREATE TRIGGER deny_move BEFORE UPDATE ON task_moves
                BEGIN SELECT RAISE(ABORT,'fixture'); END;
                """;
            fail.ExecuteNonQuery();
            var pre = db.CaptureMove(Current())!;
            try { db.MoveConversation(pre, Target(b)); throw new InvalidDataException("injected failure ignored"); }
            catch (SqliteException) { check(Current() == original && db.CaptureMove(Current()) == pre, "SQLite failure rolls back root and revision"); }
            fail.CommandText = "DROP TRIGGER deny_move";
            fail.ExecuteNonQuery();
        }
        await Open(threads);
        await Choose("Beta/Studio");
        Verify(b);
        capture(stage + "-task", this);
        var oldSource = db.CaptureMove(Current())!;
        Directory.Move(b, b + ".saved");
        Directory.CreateDirectory(b);
        try { Refuse(oldSource, Target(a), "replaced source refused"); }
        finally { Directory.Delete(b); Directory.Move(b + ".saved", b); }

        foreach (var reason in new[] { "running", "failed", "interrupted", "web", "device", "plan", "goal",
            "pending", "queue", "scheduled", "attachment", "image", "legacy", "draftFiles", "activity", "undo" })
        {
            var item = db.New(reason, a, reason is "plan" or "goal" ? reason : "chat");
            if (reason is "running" or "failed" or "interrupted" or "web" or "device")
            {
                item = item with { Run = Store.Uuid(), Outcome = reason is "web" or "device" ? "completed" : reason };
                db.StartRun(item, new("user", "Text"), reason == "device" ?
                    new("peer", "project", "grant", a, Store.PlanStamp(a)!.Value, true) : null,
                    webOperation: reason == "web" ? Store.Uuid() : null);
            }
            else db.Append(item.Id, new("user", reason == "legacy" ? "Q\n\n--- sample.txt ---\nData" : "Text",
                reason == "image" ? ["image"] : null, reason == "attachment" ? new("Text", ["note.txt"]) : null));
            switch (reason)
            {
                case "activity": db.Append(item.Id, new("activity", "workspace.readFile")); break;
                case "pending":
                    db.SaveProposal(item.Id, "Draft", Store.Uuid(), Store.PlanStamp(a)); break;
                case "queue": db.QueueInput(new(item.Id, Store.Uuid(), Store.Uuid(), "Next", false), new("user", "Next")); break;
                case "scheduled":
                    db.PrepareSchedules();
                    var pattern = new SchedulePattern(ScheduleKind.Once, DateTime.UtcNow.AddHours(2), TimeZoneInfo.Utc.Id, 1, null);
                    var plan = new SchedulePlan("fixture", "later", pattern, a, Store.PlanStamp(a)!.Value, "chat", "fixture", "fixture");
                    db.CreateSchedule(new(Store.Uuid(), item.Id, plan, Store.Now + 7200000), null);
                    break;
                case "draftFiles": db.WriteDraft(new(item.Id, "Text", "chat", 0, 0, [new(a, file, null, null, null)])); break;
                case "undo":
                    var dir = Directory.CreateDirectory(Path.Combine(db.DirectoryPath, "Tasks", item.Id, "undo", "scope"));
                    File.WriteAllText(Path.Combine(dir.FullName, "journal.jsonl"), "fixture");
                    break;
            }
            check(db.CaptureMove(item) == null, reason + " blocks moving");
        }
        Verify(b);
    }
}
