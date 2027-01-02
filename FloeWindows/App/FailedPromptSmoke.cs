// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Interactivity;
using Avalonia.VisualTree;
using Microsoft.Data.Sqlite;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private async Task CheckFailedPrompt(string stage, int port, Action<string,Window?> capture)
    {
        if (!Program.Smoke || app.Active != null || app.Link != null) throw new InvalidOperationException();
        bool zh = stage.StartsWith("zh");
        prefs.Chinese = zh;
        prefs.Theme = zh ? "Light" : "Dark";
        prefs.Notifications = false;
        prefs.DefaultFilePolicy = FilePolicy.Model; db.Save(prefs);
        var profile = new ModelProfile("fixture", "Studio", $"http://127.0.0.1:{port}/v1", "fixture", "chat");
        prefs.Models.Clear(); prefs.Models.Add(profile); prefs.Selected = profile.Id;
        Program.ApplyTheme(prefs);
        LayoutApp();
        Width = stage.StartsWith("zh-wide") ? 1150 : 740; Height = 820;
        string root = Directory.CreateDirectory(Path.Combine(db.DirectoryPath,"Project-A")).FullName;
        const string prompt = "Review the project notes.\nList missing details.";
        const string corrected = "List only the missing dates.";
        string log = Path.Combine(db.DirectoryPath, stage + ".log");
        void Check(bool ok, string name)
        {
            if (!ok) throw new InvalidDataException(name);
            File.AppendAllText(log, "PASS " + name + "\n");
        }
        async Task Wait(string name, Func<bool> test)
        {
            for (int i = 0; !test(); i++) { if (i > 480) throw new TimeoutException(name); await Task.Delay(25); }
            await Task.Delay(210);
        }
        void Stale(Button b) => b.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Button Edit() => (Button)failedPrompt.Child!;
        bool Empty() => string.IsNullOrEmpty(input.Text) && app.Active == null;
        void Ready()
        {
            var b = Edit();
            Check(b.IsEnabled && b.IsEffectivelyVisible && b.TranslatePoint(default,this) is { } pos &&
                pos.Y > 0 && pos.Y + b.Bounds.Height <= compose.TranslatePoint(default,this)!.Value.Y + 1 &&
                pos.X + b.Bounds.Width <= Bounds.Width && AutomationProperties.GetName(b) ==
                T("编辑失败任务的提示词", "Edit the Failed Run’s Prompt"), "localized edit action above composer");
        }
        async Task CheckPage(Conversation task)
        {
            var raw = db.History(task.Id).First(m => m.Role == "error");
            var shown = SearchableText(raw).Single();
            Check(raw.Content.Contains("<html>", StringComparison.OrdinalIgnoreCase) &&
                shown == T("模型服务请求失败", "Model request failed") +
                    (raw.Content.Contains("Error code: 400") ? " (HTTP 400)" : "") &&
                transcript.GetVisualDescendants().OfType<SelectableTextBlock>().Any(v => v.Text == shown) &&
                !transcript.GetVisualDescendants().OfType<SelectableTextBlock>().Any(v =>
                    v.Text?.Contains("<html>", StringComparison.OrdinalIgnoreCase) == true),
                "HTML service error hidden on screen and in find text");
            var bubble = mounted.Values.Single(c => c.GetVisualDescendants().OfType<SelectableTextBlock>()
                .Any(v => v.Text == shown));
            var copy = bubble.GetVisualDescendants().OfType<Button>().Single(b =>
                AutomationProperties.GetName(b) == T("复制整条消息", "Copy message"));
            Check(smokeCopiedText == null && Empty(), "no automatic copy or edit on failure");
            await PressDesktopButton(copy);
            Check(smokeCopiedText == shown && Empty(), "copy contains only the localized error");
        }
        await Task.Delay(380);
        if (stage.EndsWith("-fail"))
        {
            var first = db.New("Project notes",root,"agent");
            db.Append(first.Id, new("user","Previous request"));
            db.Append(first.Id, new("assistant","Previous reply"));
            Select(first,root);
            input.Text = prompt;
            await Wait("ready to submit", () => send.IsEnabled);
            await PressDesktopButton(send);
            await Wait("model failure", () => app.Active == null && selected?.Outcome == "failed");
            var failed = selected!;
            Check(Empty() && retry.IsVisible && failed.Run != null, "real failed run retains separate retry and empty input");
            Ready();
            await CheckPage(failed);
            capture(stage, this);
            db.Append(failed.Id, new("activity","workspace.readFile"));
            db.Append(failed.Id, new("user","Later guidance"));
            db.Append(failed.Id, new("error","Not a prompt"));
            var stale = Edit();
            await PressDesktopButton(remoteFilter);
            Stale(stale);
            Check(inCenter && Empty(), "late center click rejected");
            ReturnToTask();
            Stale(stale);
            Check(Empty(), "prior page action retired on return");
            var other = db.New("Other","", "chat");
            stale = Edit();
            Select(other,""); Stale(stale);
            Check(Empty() && !failedPrompt.IsVisible, "late action cannot fill a different conversation");
            Select(failed,root);
            input.Text = "Keep this draft";
            await Wait("draft protected", () => !Edit().IsEnabled);
            Stale(Edit());
            Check(input.Text == "Keep this draft" && FlushDraft(), "existing text never overwritten");
            capture(stage + "-draft", this);
            input.Text = "";
            string file = Path.Combine(root, "original.txt");
            File.WriteAllText(file,"Fixture");
            AttachFiles([file]);
            await Wait("attachment protected", () => !Edit().IsEnabled);
            Stale(Edit());
            Check(Empty() && attachments.SequenceEqual([file]), "staged attachment preserved");
            attachments.Clear(); Refresh(); Check(FlushDraft(),"manual clearing saved");
            stale = Edit();
            db.ChooseFileReview(failed.Id, root, true);
            Stale(stale);
            Check(Empty() && !failedPrompt.IsVisible, "changed file policy rejects old action");
            db.ChooseFileReview(failed.Id, root, false);
            LoadThreads();
            stale = Edit();
            Directory.Move(root,root + ".saved"); Directory.CreateDirectory(root);
            try
            {
                Stale(stale);
                Check(Empty() && !failedPrompt.IsVisible,"root replacement rejected");
            }
            finally { Directory.Delete(root); Directory.Move(root + ".saved",root); }
            LoadThreads();
            Check(db.RestoreSelection().Item1 == failed && Empty(), "reopen target is still the failed task");
            return;
        }
        if (stage.EndsWith("-success"))
        {
            Check(selected?.Outcome == "completed" && !failedPrompt.IsVisible && Empty(), "success remains final after restart");
            return;
        }
        Ready();
        var owner = selected!;
        await CheckPage(owner);
        var prior = db.History(owner.Id);
        var entry = Edit();
        capture(stage + "-reopen", this);
        await PressDesktopButton(entry);
        await Wait("focus", () => input.IsFocused);
        Check(input.Text == prompt && input.CaretIndex == prompt.Length && !entry.IsEnabled,
            "first user input of this run only, focused for editing");
        Check(app.Active == null && db.Waiting(owner.Id).Count == 0 && db.History(owner.Id).SequenceEqual(prior) &&
            db.Threads().Single(t => t.Id == owner.Id) == owner, "edit cannot send, queue, retry or rewrite history");
        capture(stage + "-edit", this);
        input.Text = corrected;
        await PressDesktopButton(send);
        await Wait("explicit success", () => app.Active == null && selected?.Outcome == "completed");
        Stale(entry);
        Check(Empty() && !failedPrompt.IsVisible && db.FailedInput(owner,out _) == null &&
            db.InitialPrompt(selected!) == corrected, "only explicit send starts a new run and invalidates old receipt");
        var finished = selected!;
        capture(stage + "-success",this);

        Conversation Fixture(Message message, string mode = "chat", bool local = true, string outcome = "failed")
        {
            var t = db.New("Test", "", mode) with { Run = Store.Uuid(), Outcome = "running" };
            db.StartRun(t, message, null, consumedDraft:new(t.Id, "", mode, 0, 0, []), localEditor:local);
            db.Put(t = t with { Outcome = outcome });
            return t;
        }
        const string page = "<html lang='en'><title>502 Bad gateway</title></html>";
        var error = T("模型服务请求失败", "Model request failed");
        Check(SearchableText(new("error", page)).Single() == error + " (HTTP 502)" &&
            SearchableText(new("error", "HTTP 503: " + page)).Single() == error + " (HTTP 503)",
            "only the available HTTP status retained");
        const string normal = "Request failed near <html> in input";
        Check(SearchableText(new("error", normal)).Single() == normal &&
            SearchableText(new("error", "<html> tag missing")).Single() == "<html> tag missing" &&
            SearchableText(new("user", page)).Single() == page &&
            SearchableText(new("assistant", "~~~html\n" + page + "\n~~~")).Single().Trim() == page,
            "plain errors, user HTML and code unchanged");
        var plain = new Message("user", "Safe question");
        var missing = Fixture(new("user","hidden-body", Attachments:new("Caption",["missing.txt"])));
        Select(missing,"");
        await Task.Delay(180);
        Check(failedPrompt.Child is TextBlock && Empty() && attachments.Count == 0 &&
            db.FailedInput(missing,out var body,true) is { Digest: null } && body == null, "missing file cannot become plain text");
        capture(stage + "-unavailable", this);
        var interrupted = Fixture(plain,outcome:"interrupted");
        Select(interrupted,"");
        await Task.Delay(180);
        Check(Edit().IsEnabled && !retry.IsVisible, "interrupted text editable without enabling retry");
        await PressDesktopButton(Edit());
        Check(input.Text == plain.Content && app.Active == null, "interruption never resumes automatically");
        foreach (var blocked in new[] { Fixture(plain, local:false), Fixture(plain, outcome:"cancelled"),
            Fixture(plain, outcome:"completed"), Fixture(plain, "plan"), Fixture(new("activity","tool")),
            Fixture(new("user","⟨credential:" + Store.Uuid() + "⟩")), Fixture(new("user","old\n\n--- old.txt ---\nbody")),
            Fixture(new("user","Password: placeholder")) })
            Check(db.FailedInput(blocked,out _) == null, "no action for uncertain origin, state or sensitive input");
        foreach (string origin in new[] { "web", "remote", "schedule", "old" })
        {
            var foreign = db.New(origin, origin == "remote" ? root : "", "chat")
                with { Run = Store.Uuid(), Outcome = "running" };
            if (origin == "old")
            {
                db.Append(foreign.Id, plain);
                db.Append(foreign.Id, new("error", page));
            }
            else db.StartRun(foreign, plain, origin == "remote" ?
                    new("peer","project","grant",root,Store.PlanStamp(root)!.Value,true) : null,
                    webOperation:origin == "web" ? Store.Uuid() : null);
            db.Put(foreign = foreign with { Outcome = "failed" });
            Select(foreign, foreign.Root);
            Check(!failedPrompt.IsVisible && Empty() && db.FailedInput(foreign,out _) == null, origin + " cannot offer local editing");
        }
        var image = Fixture(new("user", "Caption", ["fixture"]));
        Check(db.FailedInput(image, out var caption, true) is { Digest:null } && caption == null,
            "an image cannot be silently omitted");
        var pending = Fixture(plain);
        Select(pending, "");
        var pendingButton = Edit();
        db.WriteDraft(new(pending.Id, "Later draft", "chat", 0, 0, []));
        Stale(pendingButton);
        Check(Empty() && db.ReadDrafts().Any(d => d.Slot == pending.Id && d.Text == "Later draft"),
            "late draft in storage cannot be consumed by editing");
        db.WriteDraft(new(pending.Id, "", "chat", 0, 0, []));
        var changed = Fixture(plain);
        Select(changed,"");
        var old = Edit();
        using var connection = new SqliteConnection(new SqliteConnectionStringBuilder
            { DataSource = Path.Combine(db.DirectoryPath, "desktop.sqlite"), Pooling=false }.ToString());
        connection.Open();
        using var change = connection.CreateCommand();
        change.CommandText = "UPDATE messages SET content='Changed' WHERE owner=@id";
        change.Parameters.AddWithValue("@id",changed.Id);
        Check(change.ExecuteNonQuery()==1,"synthetic original replaced");
        Stale(old);
        Check(Empty() && db.FailedInput(changed,out _) == null,"changed source rejected");
        Select(finished,root);
    }
}
