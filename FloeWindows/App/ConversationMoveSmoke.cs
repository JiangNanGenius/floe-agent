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
        string action = T("移到工作区…", "Move to Workspace…");
        Button Find(Control view, string id) => view.GetLogicalDescendants().OfType<Button>().Single(t =>
            AutomationProperties.GetAutomationId(t) == id || AutomationProperties.GetName(t) == id || t.Content as string == id);
        async Task<MenuItem> Open(Control view)
        {
            var row = Find(view, "history." + Current().Id);
            await PressDesktopButton(Find(view, "history.actions." + Current().Id));
            await wait("task actions", () => row.ContextMenu?.IsOpen == true);
            var command = row.ContextMenu!.Items.OfType<MenuItem>().Single(x => x.Header as string == action);
            row.ContextMenu.Close();
            command.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
            await wait("choose target", () => OwnedWindows.Count == 1);
            var dialog = OwnedWindows.Single();
            check(dialog.Title == action, "same move title as menu");
            var labels = dialog.GetLogicalDescendants().OfType<Button>()
                .Select(b => b.Content as string ?? AutomationProperties.GetName(b))
                .Where(name => !string.IsNullOrWhiteSpace(name)).ToArray();
            string personal = T("个人任务", "Personal Task");
            check(labels.Length >= 3 && labels[^1] == T("取消", "Cancel") && (Current().Root.Length == 0
                ? !labels.Contains(personal) && labels.Contains("Alpha/Studio") && labels.Contains("Beta/Studio")
                : labels[^2] == personal && labels[0] == (Current().Root == a ? "Beta/Studio" : "Alpha/Studio")),
                "available workspaces first, then personal if applicable, cancel last");
            return command;
        }
        async Task Choose(string name)
        {
            await PressDesktopButton(Find(OwnedWindows.Single(), name));
            await wait("dismiss", () => OwnedWindows.Count == 0 && !choosingTaskLocation);
        }
        const string otherTitle = "Writing", otherDraft = "Not sent";
        void Background()
        {
            var active = db.Threads().Single(t => t.Title == otherTitle);
            check(selected == active && project == "" && db.RestoreSelection() == (active, ""),
                "moving another task never changes selected ID or its project");
            check(input.Text == otherDraft && input.SelectedText == "Not" && mode == "chat",
                "active editor and selection remain independent");
            check(db.ReadDrafts().Any(d => d.Slot == Current().Id && d.Text == draft),
                "moved background draft stays with its original owner");
        }
        if (stage.EndsWith("background-moved"))
        {
            Background();
            check(!OnPage && Current().Root == b && db.CaptureMove(Current())?.Revision == 6,
                "restart restores unrelated task after background moves");
            capture(stage + "-reopen", this);
            return;
        }
        if (stage.EndsWith("moved"))
        {
            Verify(b);
            check(db.CaptureMove(Current())?.Revision == 4, "ownership revision survives restart");
            capture(stage + "-reopen", this);
            var active = db.New(otherTitle, "", "chat");
            db.Append(active.Id, new("user", "Working here"));
            Select(active, "");
            input.Text = otherDraft;
            input.SelectionStart = 0;
            input.SelectionEnd = 3;
            check(FlushDraft(), "active draft persisted separately");
            var editor = input;
            await wait("background sidebar", () => projects.IsVisible);
            check(Find(projects, "Alpha/Studio") != Find(projects, "Beta/Studio"),
                "same-name projects are distinguishable in sidebar");
            await Open(projects);
            await Choose("Alpha/Studio");
            check(!OnPage && input == editor && Current().Root == a, "sidebar move keeps the unrelated task in place");
            Background();
            capture(stage + "-sidebar", this);

            var projectRow = projects.GetLogicalDescendants().OfType<Button>().Single(x =>
                x.ContextMenu != null && ToolTip.GetTip(x) as string == a);
            projectRow.ContextMenu!.Items.OfType<MenuItem>().Single(i =>
                (string?)i.Header == T("项目任务","Project tasks")).RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
            await wait("scoped center", () => centerRoot == a);
            centerQuery.Text = "Meet";
            await wait("filter", () => renderedTaskFilter == "Meet");
            var list = centerRows;
            await Open(centerRows);
            await Choose("Beta/Studio");
            check(inCenter && centerPage == CenterPage.All && centerRoot == a && centerQuery.Text == "Meet" &&
                list == centerRows && editor == input && Current().Root == b &&
                !centerRows.GetLogicalDescendants().OfType<Button>().Any(x =>
                    AutomationProperties.GetAutomationId(x) == "history." + Current().Id),
                "scoped move keeps list and filter, removing only the row that left the project");
            check(centerFilters.GetLogicalDescendants().OfType<Button>().Any(x =>
                x.Content as string == "Alpha/Studio  ×"), "retained project filter disambiguates same-name workspaces");
            Background();
            capture(stage + "-filtered", this);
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
        centerQuery.Text = "Meet";
        await wait("query", () => renderedTaskFilter == "Meet");
        var results = centerRows;
        var composerBefore = input;
        var reviewBefore = filePolicy;
        db.ChoosePolicy(original.Id,a,FilePolicy.FullAccess);
        db.ChoosePolicy(null,b,FilePolicy.FullAccess);
        await Open(centerRows);
        capture(stage + "-center", OwnedWindows.Single());
        await Choose("Beta/Studio");
        check(db.ReviewPolicy(original.Id,b)==FilePolicy.Ask, "moving never carries full access to another project");
        var updated = Find(centerRows, "history." + original.Id);
        check(inCenter && results == centerRows && centerQuery.Text == "Meet" && centerRoot == null &&
            centerPage == CenterPage.All && updated.GetLogicalDescendants().OfType<TextBlock>()
                .Any(x => x.Text?.Contains("Beta/Studio") == true), "center retains query and shows new project");
        check(selected == Current() && project == b && db.RestoreSelection() == (Current(), b) &&
            input == composerBefore && input.Text == draft && input.SelectedText == "Unsent" &&
            filePolicy != null && filePolicy != reviewBefore, "current task rebinds scope without replacing the editor");
        capture(stage + "-retained", this);
        await PressDesktopButton(updated);
        await wait("explicit open", () => !OnPage);
        Verify(b);
        await Open(projects);
        await Choose(T("个人任务", "Personal Task"));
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
