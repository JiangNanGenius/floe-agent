// SPDX-License-Identifier: MPL-2.0
using System.Diagnostics;
using System.Text.Json.Nodes;
using Floe.Windows;
using Floe.Windows.Link;
using Microsoft.Data.Sqlite;

static class Recovery
{
    const string Peer = "fixture";
    const int Interrupted = 23;
    static JsonObject Request(ProjectGrant g, string operation, string? id = null)
    {
        var r = new JsonObject { ["version"] = 2, ["operation"] = operation, ["projectID"] = g.Project, ["grantID"] = g.Id };
        if (id != null) r["operationID"] = id;
        return r;
    }

    static Task<JsonObject> Send(Runtime app, JsonObject r) =>
        app.DeviceTask(Peer, DeviceProtocol.TaskRequest(DeviceProtocol.Encode(r)), () => true);

    static Preferences Settings() => new() { Executor = true, Chinese = false, Selected = "model",
        Models = [new("model", "Model", "http://127.0.0.1:1/v1", "fixture", "chat")] };

    static void Sql(string folder, string sql)
    {
        using var connection = new SqliteConnection(new SqliteConnectionStringBuilder {
            DataSource = Path.Combine(folder, "desktop.sqlite"), Pooling = false }.ToString());
        connection.Open();
        using var cmd = connection.CreateCommand();
        cmd.CommandText = sql;
        cmd.ExecuteNonQuery();
    }

    // Run only in the isolated child. Exit at the first dispatch after durable
    // admission, before any provider I/O, without running Store.Dispose.
    internal static async Task Interrupt(string folder)
    {
        if (Directory.EnumerateFileSystemEntries(folder).Any()) throw new IOException("Expected empty fixture");
        var root = Directory.CreateDirectory(Path.Combine(folder, "Project")).FullName;
        using var db = new Store(folder);
        var g = db.Grant(Peer, root, true);
        var app = new Runtime(db, Settings());
        var create = Request(g, "create", Store.Uuid());
        create["text"] = "Review report";
        app.Changed += () =>
        {
            var t = app.Active ?? throw new InvalidDataException();
            var id = Store.Uuid();
            var control = Request(g, "control", id);
            control["command"] = new JsonObject
            {
                ["version"] = 1, ["operationID"] = id, ["operation"] = "resolveApproval",
                ["conversationID"] = t.Id, ["runID"] = t.Run, ["callID"] = Store.Uuid(),
                ["decision"] = new JsonObject { ["allow"] = true }
            };
            // Simulate a control whose final response never became durable.
            db.Reserve(g, id, Runtime.Fingerprint(DeviceProtocol.TaskRequest(DeviceProtocol.Encode(control))), t);
            var legacy = Store.Uuid();
            db.Reserve(g, legacy, "legacy");
            // Simulate a task host that lost power while a tool and a
            // guidance write were in flight. No engine ack has been received.
            db.BeginStep(t, "workspace.readFile");
            db.QueueGuidance(t, Store.Uuid(), "pending review", g);
            db.QueueGuidance(t, Store.Uuid(), "private local guidance", null);
            File.WriteAllText(Path.Combine(folder, "requests.json"), new JsonArray(create, control, legacy).ToJsonString());
            Environment.Exit(Interrupted);
        };
        await Send(app, create);
        throw new InvalidDataException("Missing dispatch");
    }

    static void Check(bool ok, string label)
    {
        if (!ok) throw new InvalidDataException(label);
        Console.WriteLine("PASS " + label);
    }

    internal static async Task Verify(DirectoryInfo tmp)
    {
        var old = tmp.CreateSubdirectory("Preview1").FullName;
        Sql(old, """
            CREATE TABLE preferences(k TEXT PRIMARY KEY,v TEXT NOT NULL);
            CREATE TABLE threads(id TEXT PRIMARY KEY,title TEXT,root TEXT,mode TEXT,updated INTEGER,run TEXT,outcome TEXT);
            CREATE TABLE messages(seq INTEGER PRIMARY KEY,owner TEXT REFERENCES threads(id) ON DELETE CASCADE,role TEXT,content TEXT,images TEXT);
            CREATE INDEX transcript ON messages(owner,seq);
            CREATE TABLE operations(peer TEXT,op TEXT,PRIMARY KEY(peer,op));
            INSERT INTO preferences VALUES('settings','{"Theme":"Dark","Tray":false}');
            INSERT INTO threads VALUES('done','Finished','','chat',1,'first','completed'),('lost','In progress','','agent',2,'second','running');
            INSERT INTO messages VALUES(1,'done','assistant','保留结果','["fixture.png"]'),(2,'lost','user','keep me',NULL);
            INSERT INTO operations VALUES('peer','old');
            """);
        using (var preview = new Store(old))
        {
            Check(preview.Load() is { Theme: "Dark", Tray: false } && !preview.Admit("peer", "old") &&
                preview.Threads().Count == 2 && preview.Threads()[0].Outcome == "interrupted" &&
                preview.Threads()[1].Outcome == "completed" && preview.History("lost").Single().Content == "keep me" &&
                preview.History("done", true).Single() is { Content: "保留结果", Images: ["fixture.png"] } &&
                preview.DeviceOrigins(out _).Count == 0, "Preview 1 schema retains settings, completed history, images and operation IDs");
        }

        var path = tmp.CreateSubdirectory("Interrupted").FullName;
        using var child = Process.Start(new ProcessStartInfo("dotnet") {
            UseShellExecute = false, ArgumentList = { typeof(Recovery).Assembly.Location, "--interrupt", path }
        })!;
        try { await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(15)); }
        finally { if (!child.HasExited) child.Kill(true); }
        Check(child.ExitCode == Interrupted, "host exited after admission before provider or reply");
        var requests = JsonNode.Parse(File.ReadAllText(Path.Combine(path, "requests.json")))!.AsArray();
        var create = requests[0]!.AsObject();
        var control = requests[1]!.AsObject();
        var legacy = (string)requests[2]!;
        // Simulate an older v2 DB that lacks labels and includes an incomplete receipt.
        Sql(path, """
            DROP TABLE device_origins;
            UPDATE device_receipts SET reply='{"state":"accepted"}' WHERE fingerprint='legacy';
            """);
        using var db = new Store(path);
        var app = new Runtime(db, Settings());
        var g = db.Grants(Peer).Single();
        var t = db.Threads().Single();
        var query = Request(g, "receipt", (string)create["operationID"]!);
        var saved = (await Send(app, query))["receipt"]!;
        Check((string?)saved["state"] == "accepted" && (string?)saved["conversationID"] == t.Id &&
            (string?)saved["runID"] == t.Run && JsonNode.DeepEquals(saved, (await Send(app, create))["receipt"]),
            "reconnect receipt and duplicate creation identify the same interrupted run");
        var progress = Request(g, "progress");
        progress["conversationID"] = t.Id;
        var detail = (await Send(app, progress))["detail"]!;
        Check((string?)detail["lastTerminal"]?["outcome"] == "interrupted" && detail["pendingApproval"] == null &&
            db.RunAnswer(t) == null && db.History(t.Id).Count == 1 && app.OwnedRun == null,
            "interrupted progress with no restored approvals or automatic restart");
        Check((string?)detail["run"]?["queuedInputs"]?.AsArray().Single()?["text"] ==
            "Received, delivery unconfirmed · pending review" &&
            (string?)detail["run"]?["toolActivities"]?.AsArray().Single()?["state"] == "Outcome unconfirmed" &&
            !detail.ToJsonString().Contains("private local guidance"), "no fabricated delivery, tool success or local guidance after interruption");
        query["operationID"] = (string)control["operationID"]!;
        var pending = (await Send(app, query))["receipt"]!;
        Check((string?)pending["state"] == "pending" && JsonNode.DeepEquals(pending, (await Send(app, control))["receipt"]) &&
            !Directory.EnumerateFileSystemEntries(g.Root).Any() && db.Threads().Count == 1 && app.Active == null,
            "pending approval lookup and same-request retry have no effect");
        control["command"]!["decision"]!["allow"] = false;
        try { await Send(app, control); throw new InvalidDataException("Changed approval"); }
        catch (DeviceFailure e) when (e.Code == "conflict") { Check(true, "changed approval cannot reuse operation ID"); }
        query["operationID"] = legacy;
        Check((string?)(await Send(app, query))["receipt"]?["state"] == "pending" &&
            db.DeviceOrigins(out var alerts)[t.Id].Uncertain && alerts.Count == 1,
            "partial legacy receipt stays uncertain, origin backfilled");
        Sql(path, "UPDATE device_receipts SET reply='{' WHERE fingerprint='legacy'");
        Check((string?)(await Send(app, query))["receipt"]?["state"] == "pending" && db.DeviceOrigins(out _).Count == 1,
            "malformed receipt never becomes unknown");
        db.Withdraw(Peer);
        Check(db.Steps(t, g, true).Count == 0, "revocation removes grant-bound previews");
        try { await Send(app, query); throw new InvalidDataException("Revoked query"); }
        catch (DeviceFailure e) when (e.Code == "notShared") { }
        Check(db.DeviceOrigins(out var cleared)[t.Id].Revoked && cleared.Count == 0 && db.History(t.Id).Count == 1 &&
            !db.Admit(Peer, legacy.ToLowerInvariant()), "revocation clears remote receipts but retains local history and replay protection");
    }
}
