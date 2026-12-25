// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Host;
using Microsoft.Data.Sqlite;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckDraftRestart(string stage, Action<string, Window?> capture)
    {
        if (!Program.Smoke) throw new InvalidOperationException();
        string root = Path.Combine(db.DirectoryPath, "Studio");
        string file = Path.Combine(root, "review.txt");
        string picked = Path.Combine(root, "notes.txt");
        string other = Path.Combine(db.DirectoryPath, "Other");
        var passed = new List<string>();
        void Check(bool ok, string name)
        {
            if (!ok) throw new InvalidOperationException(name);
            passed.Add("PASS " + stage + " " + name);
        }
        Conversation Find(string title) => db.Threads().Single(t => t.Title == title);
        void Sql(string statement)
        {
            using var fixture = new SqliteConnection(new SqliteConnectionStringBuilder
                { DataSource = Path.Combine(db.DirectoryPath, "desktop.sqlite"), Pooling = false }.ToString());
            fixture.Open();
            using var cmd = fixture.CreateCommand();
            cmd.CommandText = statement;
            cmd.ExecuteNonQuery();
        }
        async Task<bool> Readable(string path)
        {
            try { await ReadAttachmentBytes(path, 1000); return true; }
            catch (IOException) { return false; }
        }
        Check(app.Active == null && !TemporaryChatActive, "no automatic run or temporary session");
        if (stage == "seed")
        {
            Directory.CreateDirectory(root);
            Directory.CreateDirectory(other);
            File.WriteAllText(file, "untouched");
            File.WriteAllText(picked, "firstdata");
            var a = db.New("Review", root, "agent");
            var b = db.New("Outline", root, "chat");
            var web = db.New("Browser", "", "chat") with { Run = Store.Uuid(), Outcome = "completed" };
            var peer = db.New("Device", root, "agent") with { Run = Store.Uuid(), Outcome = "completed" };
            db.StartRun(web, new("user", "web"), null, webOperation: Store.Uuid());
            db.StartRun(peer, new("user", "remote"), new("device", "project", "grant", root, 1, false));
            foreach (var task in new[] { web, peer })
            {
                Select(task, task.Root);
                input.Text = "excluded";
                Check(FlushDraft() && !db.ReadDrafts().Any(d => d.Slot == task.Id), "exclude " + task.Title);
            }
            Select(null, root);
            input.Text = "Home selection";
            await AddPickedFiles([picked]);
            input.SelectionStart = 5; input.SelectionEnd = 14;
            Select(null, other);
            Check(input.Text == "Home selection" && attachments.Count == 0, "one home text with scoped attachments");
            Select(b, root);
            input.Text = "Second draft";
            input.SelectionStart = 2; input.SelectionEnd = 7;
            Select(a, root);
            input.Text = "Review the next section";
            var folder = new WorkspaceFolder(root);
            workspaceAttachments[(DraftKey, file)] = new(folder, "review.txt", Utf8Text.Sha256Hex(File.ReadAllBytes(file)));
            AttachFiles([file]);
            input.SelectionStart = 7; input.SelectionEnd = 15;
            await Task.Delay(550);
            Check(db.ReadDrafts().Single(d => d.Slot == a.Id) is { Start: 7, End: 15 }, "debounced selection saved");
            input.Text += " today";
            input.SelectionStart = 7; input.SelectionEnd = 15;
            // Exit immediately, before the next timer tick.
        }
        else if (stage == "reopen")
        {
            var a = Find("Review");
            Check(!DraftUnavailable && selected?.Id == a.Id && input.Text == "Review the next section today" &&
                input.SelectedText == "the next", "reopen last session and range");
            Check(attachments.Single() == file && await Readable(file), "unchanged workspace attachment");
            input.Focus();
            await Task.Delay(300);
            capture("reopened", this);
            File.WriteAllText(file, "different");
            Check(!await Readable(file), "reject modified workspace file");
            File.Delete(file);
            Check(!await Readable(file), "reject missing workspace file");
            Select(null, other);
            Check(input.SelectedText == "selection" && attachments.Count == 0, "home selection and scope");
            Select(null, root);
            Check(attachments.Single() == picked && await Readable(picked), "unchanged picker reference");
            File.WriteAllText(picked, "otherdata");
            Check(!await Readable(picked), "reject same-size picker replacement");
            Select(Find("Outline"), root);
            Check(input.Text == "Second draft" && input.SelectedText == "cond ", "independent conversation range");
            db.Delete(a.Id);
            Check(!db.ReadDrafts().Any(d => d.Slot == a.Id), "delete cascades draft");
            input.Text = "transfer pending";
            Check(FlushDraft(), "persist ordinary draft before transfer");
            Sql("CREATE TRIGGER draft_failure BEFORE DELETE ON composer_drafts BEGIN SELECT RAISE(ABORT,'fixture'); END");
            try
            {
                await OpenTemporaryChat();
                Check(!TemporaryChatActive && input.Text == "transfer pending" && draftWriteFailed, "failed removal blocks transfer");
                bool failed = false;
                try { db.StartRun(Find("Outline") with { Run = Store.Uuid() }, new("user", "never sent"), null,
                    consumedDraft: Snapshot(true, true)); }
                catch (SqliteException) { failed = true; }
                Check(failed && db.History(Find("Outline").Id).Count == 0 &&
                    db.ReadDrafts().Any(d => d.Text == input.Text), "failed consumption rolls admission back");
                failed = false;
                var owner = Find("Outline").Id;
                try { db.QueueInput(new(owner, Store.Uuid(), Store.Uuid(), "queued", false),
                    new("user", "never queued"), Snapshot(true, true)); }
                catch (SqliteException) { failed = true; }
                Check(failed && db.Waiting(owner).Count == 0 && db.ReadDrafts().Any(d => d.Text == input.Text),
                    "failed consumption rolls queue back");
            }
            finally { Sql("DROP TRIGGER draft_failure"); }
            await OpenTemporaryChat();
            Check(TemporaryChatActive && temporary?.Editor?.Text == "transfer pending", "retry transfer after storage recovers");
            temporary!.Editor!.Text = "memory only";
            await Task.Delay(450);
            Check(!db.ReadDrafts().Any(d => d.Slot == Find("Outline").Id), "no temporary autosave");
        }
        else if (stage == "verify")
        {
            Check(selected?.Title == "Outline" && string.IsNullOrEmpty(input.Text) && db.ReadDrafts().Count == 1,
                "neither temporary nor transferred text restored");
            Check(!db.Threads().Any(t => t.Title == "Review"), "no deleted session");
            Select(null, root);
            Check(input.Text == "Home selection" && !await Readable(picked), "preserve original digest after another restart");
            attachments.Clear(); ForgetWorkspaceAttachments(DraftKey);
            input.Text = "Retain local edits";
            Sql("CREATE TRIGGER draft_full BEFORE INSERT ON composer_drafts BEGIN SELECT RAISE(ABORT,'fixture'); END");
            try
            {
                Select(Find("Outline"), root);
                Check(selected == null && input.Text == "Retain local edits" && status.Text == DraftFailure &&
                    db.ReadDrafts().Single().Text == "Home selection", "visible failure preserves editor and last saved version");
            }
            finally { Sql("DROP TRIGGER draft_full"); }
            Check(FlushDraft() && !draftWriteFailed && db.ReadDrafts().Single().Text == input.Text, "successful retry");
            Sql("INSERT INTO composer_drafts SELECT id,id,x'00' FROM threads WHERE title='Outline'");
        }
        else if (stage == "final")
        {
            Check(selected == null && input.Text == "Retain local edits" && attachments.Count == 0, "latest text without removed attachments");
            Check(!DraftUnavailable, "one unusable draft does not hide valid drafts");
            input.Text = "";
            Select(Find("Outline"), root);
            Check(DraftUnavailable && status.IsVisible && string.IsNullOrEmpty(input.Text), "unreadable slot is isolated and reported");
            await OpenTemporaryChat();
            Check(!TemporaryChatActive, "cannot transfer unreadable slot");
            Check(!NeedsDraftConfirmation(), "unreadable slot alone does not block closing");
            input.Text = "unsaved outline";
            input.SelectionStart = 7; input.SelectionEnd = 2;
            Select(null, other);
            Check(selected == null && !DraftUnavailable && NeedsDraftConfirmation(),
                "another conversation has a memory-only draft");
            var inaccessible = new HashSet<string>();
            db.ReadDrafts(inaccessible);
            Check(inaccessible.SetEquals([Find("Outline").Id]), "original inaccessible slot untouched");
            Select(Find("Outline"), root);
            Check(input.Text == "unsaved outline" && input.SelectionStart == 7 && input.SelectionEnd == 2,
                "return to the unsaved draft and its range");
            input.Text = "";
            Select(null, root);
            Check(!NeedsDraftConfirmation(), "explicitly clearing the draft removes the warning");
        }
        else throw new InvalidOperationException();
        File.WriteAllLines(Path.Combine(db.DirectoryPath, stage + ".passed"), passed);
    }
}
