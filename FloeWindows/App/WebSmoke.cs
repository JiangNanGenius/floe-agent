// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Interactivity;
using Avalonia.Input;
using Avalonia.LogicalTree;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json.Nodes;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    // Smoke profile only. Credentials live in local variables. No URL,
    // Authorization header, request or response body goes into evidence.
    private async Task CheckWeb(int port, Action<string, Window?> capture)
    {
        if (!Program.Smoke || app.Web != null || app.Link != null || app.Active != null) throw new InvalidOperationException();
        var results = new List<string>();
        void Check(bool ok, string scenario)
        {
            if (!ok) throw new InvalidDataException(scenario);
            results.Add("PASS " + scenario);
            File.AppendAllText(Path.Combine(db.DirectoryPath, "web-checks.log"), "PASS " + scenario + "\n");
        }
        async Task Wait(Func<bool> test)
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(12));
            while (!test()) await Task.Delay(30, timeout.Token);
            await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
        }
        async Task Toggle(bool enable)
        {
            Button Named(string name) => this.GetLogicalDescendants().OfType<Button>()
                .Single(b => b.IsEffectivelyVisible && AutomationProperties.GetName(b) == name);
            static void Click(Button b) => b.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            var lang = T("-zh", "-en");
            if (enable)
            {
                prefs.Theme = T("Light", "Dark");
                Program.ApplyTheme(prefs);
                Select(null, "");
                if (!prefs.Chinese) { Width = MinWidth; Height = MinHeight; }
                LayoutApp();
                await Task.Delay(350);
                Click(Named(T("收起侧栏", "Hide sidebar") + "  Ctrl+B"));
                await Wait(() => !sidebar.IsVisible);
                capture("collapsed" + lang, this);
                Click(Named(T("显示侧栏", "Show sidebar")));
                await Wait(() => sidebar.IsVisible);
            }
            var settings = Named(T("设置", "Settings"));
            var at = settings.TranslatePoint(new Point(), this);
            Check(at is { X: >= 0 and < 30 } && at.Value.Y > Bounds.Height - 70 &&
                settings.Bounds.Size == new Size(44, 44) && settings.IsEffectivelyVisible &&
                settings.Content is Viewbox && ToolTip.GetTip(settings) as string == T("设置", "Settings") &&
                settings.Parent is Grid footer && footer.Children.OfType<Button>().Count() == 1,
                "single bottom-left 44x44 Settings gear with localized hint" + lang);
            if (enable)
            {
                capture("settings-entry" + lang, this);
                Check(settings.Focus(NavigationMethod.Tab), "Settings gear receives keyboard focus" + lang);
                await Task.Delay(220);
                capture("settings-focus" + lang, this);
                settings.RaiseEvent(new KeyEventArgs { RoutedEvent = KeyDownEvent, Key = Key.Enter });
            }
            else Click(settings);
            await Wait(() => OwnedWindows.Count == 1);
            if (enable) Check(true, "Enter opens Settings" + lang);
            var modal = OwnedWindows.Single();
            try
            {
                var toggle = modal.GetLogicalDescendants().OfType<ToggleSwitch>().Single(b => AutomationProperties.GetName(b) == "WebUI");
                var open = modal.GetLogicalDescendants().OfType<Button>().Single(b => b.Content as string == T("打开网页", "Open in Browser"));
                Check(toggle.IsEffectivelyVisible && toggle.IsChecked != enable && open.IsEnabled != enable &&
                    open.IsVisible != enable, "General opens with one WebUI switch reflecting listener state");
                if (!prefs.Chinese) modal.Width = modal.MinWidth;
                if (enable)
                {
                    await Task.Delay(300);
                    capture("general-default" + lang, modal);
                    OpenSettingsCategory(modal, T("设备 Beta", "Devices Beta"));
                    await Task.Delay(350);
                    var panels = modal.GetLogicalDescendants().OfType<Expander>().ToArray();
                    Check(panels.Length == 2 && panels.Last().Header as string == T("配对新设备", "Pair new device") &&
                        app.Link == null, "Settings opens Devices without enabling connections" + lang);
                    capture("settings-devices" + lang, modal);
                    panels.Last().IsExpanded = true;
                    await Task.Delay(480);
                    Check(panels.Last().GetLogicalDescendants().OfType<TextBox>().Count() == 2, "pairing panel accessible");
                    capture("settings-pair" + lang, modal);
                    OpenSettingsCategory(modal, T("通用", "General"));
                    await Wait(() => toggle.IsEffectivelyVisible);
                }
                toggle.IsChecked = enable;
                toggle.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                await Wait(() => toggle.IsEnabled);
                await Task.Delay(350);
                Check(toggle.IsChecked == enable && open.IsVisible == enable && open.IsEnabled == enable && (app.Web?.Enabled == true) == enable,
                    enable ? "desktop switch starts WebUI" : "desktop switch stops WebUI");
                capture((enable ? "web-on" : "web-off") + T("-zh", "-en"), modal);
            }
            finally { modal.Close(); }
            await Wait(() => OwnedWindows.Count == 0);
        }

        using var client = new HttpClient(new HttpClientHandler { UseProxy = false, AllowAutoRedirect = false })
            { Timeout = TimeSpan.FromSeconds(6) };
        string origin = "", token = "";
        async Task<JsonObject> Request(string path, int expected = 200, string? payload = null,
            string? host = null, string? from = null, string mime = "application/json")
        {
            using var req = new HttpRequestMessage(payload == null ? HttpMethod.Get : HttpMethod.Post, origin + path);
            if (payload != null) req.Content = new StringContent(payload, Encoding.UTF8, mime);
            if (host != null) req.Headers.Host = host;
            if (from != null) req.Headers.Add("Origin", from);
            if (token.Length != 0) req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            using var response = await client.SendAsync(req);
            if ((int)response.StatusCode != expected || response.Headers.Contains("Access-Control-Allow-Origin"))
                throw new InvalidDataException("Unexpected WebUI status " + (int)response.StatusCode + ", expected " + expected);
            var json = JsonNode.Parse(await response.Content.ReadAsStringAsync())!.AsObject();
            if (expected >= 400 && json["error"] == null) throw new InvalidDataException("Missing safe error");
            return json;
        }

        prefs.Chinese = true;
        prefs.Notifications = false;
        var hidden = db.New("Studio", "", "chat");
        await Toggle(true);
        origin = app.Web!.Origin;
        Check(origin.StartsWith("http://127.0.0.1:") && !prefs.Bridge && !prefs.Executor, "loopback only and no remote enablement");
        foreach (var route in new[] { "/", "/index.html", "/brand.png", "/app.js", "/app.css" })
        {
            using var asset = await client.GetAsync(origin + route);
            var bytes = await asset.Content.ReadAsByteArrayAsync();
            Check(asset.IsSuccessStatusCode && bytes.Length != 0 && asset.Headers.CacheControl?.NoStore == true &&
                asset.Headers.Contains("Content-Security-Policy") && !asset.Headers.Contains("Access-Control-Allow-Origin"), "embedded " + route);
        }
        await Request("/api/state", 401);
        await Request("/api/state", 403, host: "localhost");
        await Request("/api/state", 403, from: "https://other.invalid");
        await Request("/app.js?x=1", 404);
        await Request("/%2Fapp.js", 404);
        await Request("/desktop.sqlite", 404);
        await Request("/api/pair", 415, "{}", mime: "text/plain");
        await Request("/api/pair", 413, new string('x', 33000));
        await Request("/api/pair", 400, "{");
        await Request("/api/pair", 400, """{"ticket":"a","ticket":"b"}""");
        Check(true, "host, origin, unauthenticated, static allowlist, media type, length and malformed JSON");
        string Pair(string value) => new JsonObject { ["ticket"] = value }.ToJsonString();
        var ticket = app.Web.NewTicket();
        await Request("/api/pair", 403, Pair(ticket), from: "null");
        token = (string)(await Request("/api/pair", 200, Pair(ticket), from: origin))["token"]!;
        await Request("/api/pair", 401, Pair(ticket));
        var state = await Request("/api/state");
        Check(state["tasks"]!.AsArray().Count == 0 && state["notice"] != null &&
            !state.ToJsonString().Contains(hidden.Title), "null origin rejected before one-time pair and existing conversations excluded");
        var projectID = (string)state["projects"]![0]!["id"]!;
        JsonObject Create(string prompt) => new() { ["operationID"] = Store.Uuid(), ["projectID"] = projectID, ["text"] = prompt };
        var create = Create("summarize");
        await Request("/api/tasks", 409, create.ToJsonString());
        var model = new ModelProfile("browser", "Local fixture", $"http://127.0.0.1:{port}/v1", "fixture", "chat");
        prefs.Models.Add(model); prefs.Selected = model.Id;
        await Request("/api/tasks/" + hidden.Id, 404);
        var invalid = Create("no");
        invalid["path"] = "private.txt";
        await Request("/api/tasks", 400, invalid.ToJsonString());
        invalid.Remove("path");
        invalid["projectID"] = hidden.Id;
        await Request("/api/tasks", 403, invalid.ToJsonString());
        var started = await Request("/api/tasks", 200, create.ToJsonString());
        var id = (string)started["id"]!;
        var routeTask = "/api/tasks/" + id;
        Check((string?)(await Request("/api/tasks", 200, create.ToJsonString()))["id"] == id &&
            db.Threads().Count == 2, "creation replay starts only one actual run");
        var mismatch = create.DeepClone().AsObject();
        mismatch["text"] = "changed";
        await Request("/api/tasks", 409, mismatch.ToJsonString());
        await Wait(() => app.Pending?.Question == true);
        Check((string?)(await Request(routeTask))["status"] == "waiting", "waiting for desktop answer");
        await Request(routeTask + "/approve", 404, "{}");
        var pending = app.Pending!;
        var remote = await app.HandleRemote("selftest", new JsonObject
        {
            ["operation"] = "answerQuestion", ["operationID"] = Store.Uuid(),
            ["target"] = new JsonObject { ["conversationID"] = id, ["runID"] = app.Active!.Run,
                ["requestID"] = pending.Id, ["questionID"] = pending.Id, ["expectedRevision"] = 1 },
            ["answer"] = new JsonObject { ["freeText"] = "Not from the desktop" }
        });
        Check((bool?)remote["question"]?["accepted"] == false && !pending.Answer.Task.IsCompleted,
            "device controls cannot answer for the desktop");
        OpenActive();
        await Wait(() => answerBox?.IsFocused == true);
        capture("desktop-question", this);
        answerBox!.Text = "Report";
        review.GetLogicalDescendants().OfType<Button>().Last().RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        await app.OwnedRun!.WaitAsync(TimeSpan.FromSeconds(12));
        var done = await Request(routeTask);
        Check((string?)done["status"] == "completed" && (string?)done["answer"] == "Web fixture complete" &&
            db.RunAnswer(db.Threads().Single(t => t.Id == id)) == "Web fixture complete", "real Swift model turn and result");
        var previous = db.Threads().Single(t => t.Id == id);
        db.Put(previous with { Run = Store.Uuid() });
        await Request(routeTask, 403);
        await Request("/api/tasks", 403, create.ToJsonString());
        await Request(routeTask + "/stop", 403, new JsonObject { ["operationID"] = Store.Uuid() }.ToJsonString());
        Check((await Request("/api/state"))["tasks"]!.AsArray().Count == 0, "local takeover removes old browser access");
        var stopped = await Request("/api/tasks", 200, Create("stop").ToJsonString());
        var stopRoute = "/api/tasks/" + (string)stopped["id"]! + "/stop";
        await Wait(() => app.Pending?.Question == true);
        string stop = new JsonObject { ["operationID"] = Store.Uuid() }.ToJsonString();
        await Request(stopRoute, 200, stop);
        await app.OwnedRun!.WaitAsync(TimeSpan.FromSeconds(12));
        Check((string?)(await Request(stopRoute, 200, stop))["status"] == "cancelled", "stop and same-operation retry");
        // The harness owns this temporary directory. No user's project is opened.
        var lab = Path.Combine(Path.GetTempPath(), "FloeWeb-" + Store.Uuid());
        string Root(string parent) => Directory.CreateDirectory(Path.Combine(lab, parent, "Studio")).FullName;
        var first = Root("Alpha");
        var other = Root("Beta");
        var desk = db.New("Desktop-only", first, "agent");
        db.Append(desk.Id, new("assistant", "Desktop-only history"));
        db.RememberLocalRoot(first);
        db.RememberLocalRoot(other);
        File.WriteAllText(Path.Combine(first, "note.txt"), "Only Alpha");
        File.WriteAllText(Path.Combine(other, "note.txt"), "Only Beta");
        File.WriteAllText(Path.Combine(first, ".env"), "Hidden fixture");
        const string projectLabel = "Alpha/Studio";
        async Task SettingsAccess(string? control, string? shot = null)
        {
            var gear = this.GetLogicalDescendants().OfType<Button>().Single(b =>
                b.IsEffectivelyVisible && AutomationProperties.GetName(b) == T("设置", "Settings"));
            await PressDesktopButton(gear);
            await Wait(() => OwnedWindows.Count == 1);
            var dialog = OwnedWindows.Single();
            try
            {
                if (!prefs.Chinese) dialog.Width = dialog.MinWidth;
                await Task.Delay(320);
                Button Find(string name) => dialog.GetLogicalDescendants().OfType<Button>().Single(b =>
                    b.IsEffectivelyVisible && AutomationProperties.GetName(b) == name);
                var allow = (CheckBox)Find(projectLabel);
                Check(Find("Beta/Studio") is CheckBox { IsChecked: false }, "sibling project stays private");
                if (control != null)
                {
                    await PressDesktopButton(Find(control));
                    await Task.Delay(220);
                }
                if (shot != null)
                {
                    Find(projectLabel).BringIntoView();
                    await Task.Delay(280);
                    capture(shot, dialog);
                }
                if (control == null) Check(allow.IsChecked == false, "new activation defaults to no grants");
            }
            finally { dialog.Close(); }
            await Wait(() => OwnedWindows.Count == 0);
        }
        async Task<string> Project()
        {
            var s = await Request("/api/state");
            var data = s.ToJsonString();
            var list = s["projects"]!.AsArray();
            Check(list.Count == 2 && (string?)list[1]!["name"] == "Studio" &&
                !data.Contains(desk.Id) && !data.Contains("Desktop-only") && !data.Contains("Beta/") && !data.Contains("Alpha/") &&
                !data.Contains("FloeWeb-"), "only the selected relative display name, no desktop history or absolute paths");
            return (string)list[1]!["id"]!;
        }
        JsonObject Job(string name, string id)
        {
            var j = Create(name);
            j["projectID"] = id;
            return j;
        }
        async Task<string> Start(JsonObject request)
        {
            var item = await Request("/api/tasks", 200, request.ToJsonString());
            var route = "/api/tasks/" + (string)item["id"]!;
            Check(item["projectID"]!.ToString() == request["projectID"]!.ToString() &&
                db.Threads().Single(t => t.Id == item["id"]!.ToString()).Root == first, "project and run bound to new task");
            return route;
        }
        async Task Finish(string route, string answer)
        {
            await app.OwnedRun!.WaitAsync(TimeSpan.FromSeconds(12));
            var item = await Request(route);
            Check((string?)item["status"] == "completed" && (string?)item["answer"] == answer, "project result " + answer);
        }
        async Task<Button> Approval(string route)
        {
            await Wait(() => app.Pending?.File != null);
            OpenActive();
            await Wait(() => review.IsEffectivelyVisible && taskContext.Text?.Contains("WebUI") == true);
            await Task.Delay(220);
            Check(app.Pending!.LocalOnly && (string?)(await Request(route))["status"] == "waiting", "desktop-only file review");
            await Request(route + "/approve", 404, "{}");
            return review.GetLogicalDescendants().OfType<Button>().Single(b => b.Content as string == "仅允许一次");
        }
        Check((await Request("/api/state"))["projects"]!.AsArray().Count == 1, "registration grants nothing");
        await SettingsAccess(projectLabel, "project-no-files-zh");
        string plain = await Project();
        var firstJob = Job("no-files", plain);
        var plainRoute = await Start(firstJob);
        await Finish(plainRoute, "No file tools");
        await Request("/api/tasks/" + desk.Id, 404);
        var oldGrant = app.Web.Tasks.Access(first)!;
        await SettingsAccess(projectLabel + " 文件", "project-files-zh");
        var allowed = await Project();
        Check(plain != allowed && oldGrant.Revoked && !app.Web.Tasks.Change(first, oldGrant.Stamp, oldGrant, false, false),
            "file change rotates grant and stale settings cannot revoke its replacement");
        await Request(plainRoute, 403);
        await Request("/api/tasks", 403, firstJob.ToJsonString());
        firstJob["projectID"] = allowed;
        await Request("/api/tasks", 409, firstJob.ToJsonString());
        var read = Job("read", allowed);
        var readRoute = await Start(read);
        await Finish(readRoute, "Only Alpha");
        Check((string?)(await Request("/api/tasks", 200, read.ToJsonString()))["answer"] == "Only Alpha", "read replay returns original receipt");
        await Finish(await Start(Job("hidden", allowed)), "Blocked");
        var write = Job("write", allowed);
        var writeRoute = await Start(write);
        var approve = await Approval(writeRoute);
        capture("web-approval-zh", this);
        string output = Path.Combine(first, "written.txt");
        Check(!File.Exists(output), "no preapproval file");
        await PressDesktopButton(approve);
        await Finish(writeRoute, "Saved");
        await Request("/api/tasks", 200, write.ToJsonString());
        Check(File.ReadAllText(output) == "Approved" && !File.Exists(Path.Combine(other, "written.txt")), "one approved file only");
        var declineRoute = await Start(Job("decline", allowed));
        await Approval(declineRoute);
        await PressDesktopButton(review.GetLogicalDescendants().OfType<Button>().Single(b => b.Content as string == "拒绝"));
        await Finish(declineRoute, "Blocked");
        Check(!File.Exists(Path.Combine(first, "decline.txt")), "declined write not applied");
        var editRoute = await Start(Job("edit", allowed));
        var edit = await Approval(editRoute);
        File.WriteAllText(output, "Changed locally");
        await PressDesktopButton(edit);
        await Finish(editRoute, "Blocked");
        Check(File.ReadAllText(output) == "Changed locally", "desktop edits made during approval are retained");
        var revokedRoute = await Start(Job("revoke", allowed));
        var stale = await Approval(revokedRoute);
        await SettingsAccess(projectLabel);
        stale.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        await app.OwnedRun!.WaitAsync(TimeSpan.FromSeconds(12));
        await Request(revokedRoute, 403);
        await Request(readRoute, 403);
        await Request("/api/tasks", 403, write.ToJsonString());
        state = await Request("/api/state");
        Check(!state.ToJsonString().Contains(allowed) && !File.Exists(Path.Combine(first, "revoke.txt")),
            "revoked project and tasks disappear and pending approval is inert");
        await SettingsAccess(projectLabel);
        await SettingsAccess(projectLabel + " 文件");
        var replacement = await Project();
        Check(replacement != allowed, "regrant cannot revive old project");
        await Request(readRoute, 403);
        var driftRoute = await Start(Job("drift", replacement));
        var drift = await Approval(driftRoute);
        Directory.Move(first, first + "-prior");
        Directory.CreateDirectory(first);
        await PressDesktopButton(drift);
        await app.OwnedRun!.WaitAsync(TimeSpan.FromSeconds(12));
        await Request(driftRoute, 403);
        Check(!File.Exists(Path.Combine(first, "drift.txt")) && !File.Exists(Path.Combine(first + "-prior", "drift.txt")) &&
            (await Request("/api/state"))["projects"]!.AsArray().Count == 1, "root changed during approval fences both folders");
        Check(db.History(desk.Id).Single().Content == "Desktop-only history" && !prefs.Executor && !prefs.Bridge,
            "desktop history and remote settings untouched");
        await SettingsAccess(projectLabel);
        await SettingsAccess("Beta/Studio", "shared-duplicates-zh");
        var duplicates = (await Request("/api/state"))["projects"]!.AsArray();
        Check(duplicates.Count == 3 && duplicates.Skip(1).Select(p => (string)p!["name"]!).Order()
            .SequenceEqual(new[] { "1 · Studio", "2 · Studio" }), "shared duplicates numbered without parent names");
        var kept = await Request("/api/tasks", 200, Create("continue").ToJsonString());
        await Wait(() => app.Pending?.Question == true);
        string unused = app.Web.NewTicket();
        await Toggle(false);
        try { await client.GetAsync(origin + "/"); throw new InvalidDataException("Listener active after switch off"); }
        catch (HttpRequestException) { }
        Check(app.Active?.Id == (string?)kept["id"] && app.Pending!.Answer.TrySetResult("Report"), "disable leaves current run on desktop");
        await app.OwnedRun!.WaitAsync(TimeSpan.FromSeconds(12));
        Check(db.Threads().Single(t => t.Id == (string?)kept["id"]).Outcome == "completed", "task finished with listener closed");
        prefs.Chinese = false;
        await Toggle(true);
        origin = app.Web!.Origin;
        await Request("/api/state", 401);
        await Request("/api/pair", 401, Pair(unused));
        token = (string)(await Request("/api/pair", 200, Pair(app.Web.NewTicket())))["token"]!;
        state = await Request("/api/state");
        Check(state["tasks"]!.AsArray().Count == 0 && (string?)state["projects"]![0]!["id"] != projectID,
            "fresh activation rejects old credentials and hides earlier tasks");
        Check(state["projects"]!.AsArray().Count == 1, "reopening starts with independent chat only");
        await SettingsAccess(null, "registered-en");
        await SettingsAccess(projectLabel);
        await SettingsAccess(projectLabel + " files", "shared-en");
        await Request(readRoute, 404);
        create["projectID"] = (string)state["projects"]![0]!["id"]!;
        await Request("/api/tasks", 409, create.ToJsonString());
        await Toggle(false);
        foreach (var t in db.Threads()) db.Delete(t.Id);
        File.WriteAllLines(Path.Combine(db.DirectoryPath, "web-passed"), results);
    }
}
