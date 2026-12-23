// SPDX-License-Identifier: MPL-2.0
using System.Diagnostics;
using System.Text;
using System.Text.Json.Nodes;
using Floe.Windows;
using Floe.Windows.Link;

static class FollowUpTests
{
    internal static async Task Wake()
    {
        var root = new DirectoryInfo(Environment.CurrentDirectory);
        if (!root.Name.StartsWith("floe-c1-", StringComparison.Ordinal) ||
            !File.Exists(Path.Combine(root.FullName, "Data", "desktop.sqlite"))) throw new InvalidDataException();
        using var db = new Store(Path.Combine(root.FullName, "Data"));
        var plan = db.FollowUps().Single();
        var app = new Runtime(db, new Preferences { Executor = true, Bridge = true, Chinese = true });
        await app.PollFollowUps(plan.Next!.Value, peer => peer == "synthetic");
    }

    internal static async Task Verify()
    {
        var dir = Directory.CreateTempSubdirectory("floe-c1-");
        try { await Run(dir); }
        finally { dir.Delete(true); }
    }

    private static async Task Run(DirectoryInfo dir)
    {
        void Check(bool value, string name)
        {
            if (!value) throw new InvalidDataException(name);
            Console.WriteLine("PASS " + name);
        }
        string root = dir.CreateSubdirectory("Project").FullName;
        string data = dir.CreateSubdirectory("Data").FullName;
        string notes = Directory.CreateDirectory(Path.Combine(root, "notes")).FullName;
        var csv = Path.Combine(root, "offers.csv");
        const string prices = "项目,数量,单价\n支架,3,14\n卡扣,2,\n";
        File.WriteAllText(csv, prices);
        File.WriteAllText(Path.Combine(notes, "brief.md"), "交期周五");
        foreach (string file in new[] { ".private.txt", "credentials.csv", "secret.txt", "unused.tsv" })
            File.WriteAllText(Path.Combine(root, file), "excluded");
        if (!OperatingSystem.IsWindows())
        {
            File.CreateSymbolicLink(Path.Combine(root, "link.txt"), Path.Combine(notes, "brief.md"));
            Directory.CreateSymbolicLink(Path.Combine(root, "alias"), notes);
        }
        const string peer = "synthetic";
        var prefs = new Preferences { Executor = true, Bridge = true, Chinese = true };
        var db = new Store(data);
        var app = new Runtime(db, prefs);
        try
        {
            var grant = db.Grant(peer, root, false);
            var id = Store.Uuid();
            JsonObject Query(string op) => new()
            {
                ["version"] = 2, ["operation"] = op, ["projectID"] = grant.Project, ["grantID"] = grant.Id
            };
            JsonObject Start(string plan, string folder = ".", string kind = "quote", bool? once = null)
            {
                var m = Query("followStart");
                m["operationID"] = plan; m["folder"] = folder; m["kind"] = kind;
                if (once != null) m["once"] = once.Value;
                return m;
            }
            JsonObject Status(string plan)
            {
                var m = Query("followStatus"); m["planID"] = plan;
                return m;
            }
            JsonObject Control(string plan, string action, int revision)
            {
                var m = Query("followControl");
                m["operationID"] = Store.Uuid(); m["planID"] = plan; m["revision"] = revision; m["action"] = action;
                return m;
            }
            JsonObject Receipt(string operation)
            {
                var m = Query("receipt"); m["operationID"] = operation; return m;
            }
            Task<JsonObject> Send(JsonObject m, string who = peer) =>
                app.DeviceTask(who, DeviceProtocol.TaskRequest(DeviceProtocol.Encode(m)), () => prefs.Executor);
            async Task Denied(JsonObject m, string code, string name, string who = peer)
            {
                try { await Send(m, who); }
                catch (DeviceFailure e) when (e.Code == code) { Check(true, name); return; }
                throw new InvalidDataException(name);
            }
            Task<JsonObject> DirectoryRequest() => Send(new() { ["version"] = 2, ["operation"] = "directory" });
            FollowUp Plan(string plan) => db.FollowUps(plan).Single();
            bool Paired(string who) => who == peer;
            Check((await DirectoryRequest())["projects"]![0]!["followVersion"] == null, "no file grant no advertisement");
            await Denied(Start(id), "notShared", "no file access");
            grant = db.Grant(peer, root, true);
            Check((int?)(await DirectoryRequest())["projects"]![0]!["followVersion"] == 1, "directory capability");
            await Denied(Start(id), "notShared", "no inherited project access", "other-peer");
            foreach (var f in new[] { "..", "/absolute", "notes/..", "C:/temp", ".hidden", "notes\\outside", "alias" })
                await Denied(Start(Store.Uuid(), f), "notShared", "invalid folder rejected");
            var invalid = Start(id); invalid["once"] = "yes";
            await Denied(invalid, "invalidResponse", "strict bool");
            invalid = Start(id); invalid["tools"] = new JsonArray();
            await Denied(invalid, "invalidResponse", "no extra execution options");
            Check((string?)(await Send(Receipt(id)))["receipt"]!["state"] == "unknown", "unknown before admission");
            await Send(Start(id)); // lose reply and reopen the actual store before the first scan
            db.Dispose();
            db = new Store(data); app = new Runtime(db, prefs);
            var reply = (await Send(Receipt(id)))["receipt"]!;
            Check((string?)reply["planID"] == id && reply["conversationID"] == null && reply["runID"] == null, "durable receipt without thread");
            Check(JsonNode.DeepEquals(reply, (await Send(Start(id, once: false)))["receipt"]), "same ID omitted and false");
            await Denied(Start(id, once: true), "conflict", "once changes intent");
            await Denied(Start(Store.Uuid()), "conflict", "duplicate scope");
            var ordinary = Query("create"); ordinary["operationID"] = id; ordinary["text"] = "example";
            await Denied(ordinary, "conflict", "shared idempotency scope");
            var due = Plan(id).Next!.Value;
            prefs.Executor = false;
            await app.PollFollowUps(due, Paired);
            Check(db.FollowUpHistory(id).Count == 0, "disabled executor does not run");
            prefs.Executor = true;
            await app.PollFollowUps(due, _ => false);
            Check(db.FollowUpHistory(id).Count == 0, "unpaired device does not run");
            await app.PollFollowUps(due, Paired);
            var first = db.FollowUpHistory(id).Single();
            Check(first.Outcome == "draft" && first.Draft!.Contains("支架") && first.Draft.Contains("42") &&
                first.Draft.Contains("单价待核对") && !first.Draft.Contains("交期") && !first.Draft.Contains("excluded"),
                "offline draft, known subtotal, no guessed price, nonrecursive and filtered");
            Check(File.ReadAllText(csv) == prices && db.Threads().Count == 0 && app.Active == null, "no task, model or project write");
            Check(Plan(id).Next == due + 86400, "24 hour cadence");
            var status = await Send(Status(id));
            var cursor = Status(id); cursor["after"] = (string)status["nextCursor"]!;
            Check((bool?)(await Send(cursor))["changed"] == false && (await Send(cursor))["plan"] == null, "cursor no resend");
            await app.PollFollowUps(due + 86400 * 4, Paired);
            Check(db.FollowUpHistory(id) is [_, { Outcome: "unchanged" }], "missed intervals coalesced and no duplicate");
            db.Dispose();
            var addition = Path.Combine(root, "new.csv");
            File.WriteAllText(addition, "项目,数量,单价\n螺栓,6,8\n");
            var start = new ProcessStartInfo("dotnet") { UseShellExecute = false, WorkingDirectory = dir.FullName };
            start.ArgumentList.Add(typeof(FollowUpTests).Assembly.Location);
            start.ArgumentList.Add("--follow-wake");
            using (var child = Process.Start(start)!)
            {
                using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(20));
                try { await child.WaitForExitAsync(timeout.Token); }
                finally { if (!child.HasExited) child.Kill(true); }
                Check(child.ExitCode == 0, "separate process reopened project check");
            }
            db = new Store(data); app = new Runtime(db, prefs);
            var delta = (await Send(Status(id)))["plan"]!["checks"]!.AsArray().Last()!;
            string second = (string)delta["draft"]!;
            Check(second.Contains("螺栓") && second.Contains("48") && !second.Contains("支架") &&
                !second.Contains("offers.csv") && File.ReadAllText(csv) == prices, "second draft after restart includes only new file");
            File.WriteAllText(addition, "项目,数量,单价\n螺栓,6,9\n");
            var baseline = Plan(id).Baseline;
            var large = Path.Combine(root, "zzz.txt");
            using (var stream = File.Create(large)) stream.SetLength(8 * 1024 * 1024 + 1);
            await app.PollFollowUps(Plan(id).Next!.Value, Paired);
            Check(db.FollowUpHistory(id).Last().Outcome == "failed" && Plan(id).Baseline == baseline,
                "partial scan failure preserves original file baseline");
            File.Delete(large);
            await app.PollFollowUps(Plan(id).Next!.Value, Paired);
            var changed = db.FollowUpHistory(id).Last().Draft!;
            Check(changed.Contains("54") && !changed.Contains("支架"), "retry includes changed file only");
            File.Delete(addition);
            await app.PollFollowUps(Plan(id).Next!.Value, Paired);
            Check(db.FollowUpHistory(id).Last() is { Outcome: "unchanged", Draft: null },
                "deletion alone never regenerates remaining quotes");
            var pause = Control(id, "pause", 1);
            await Send(pause); await Send(pause);
            Check(Plan(id) is { Revision: 2, State: "paused", Next: null }, "pause and replay");
            await Denied(Control(id, "resume", 1), "conflict", "stale revision");
            await Send(Control(id, "resume", 2));
            File.WriteAllText(csv, new string('材', 260) + "\n" + string.Concat(Enumerable.Repeat(new string('件', 260) + "\n", 24)));
            await app.PollFollowUps(Plan(id).Next!.Value, Paired);
            Check(db.FollowUpHistory(id).Any(x => x.Draft?.Contains("件") == true && Encoding.UTF8.GetByteCount(x.Draft) <= 8192),
                "changed source produces bounded UTF-8 draft");
            for (int n = 0; n < 9; n++) await app.PollFollowUps(Plan(id).Next!.Value, Paired);
            var recent = db.FollowUpHistory(id);
            Check(recent.Count == 7 && recent.SequenceEqual(recent.OrderBy(c => c.At)), "seven chronological checks");
            var claim = db.ClaimFollowUp(Plan(id), Plan(id).Next!.Value);
            app.StopLocalFollowUp(Plan(id));
            db.FinishFollowUp(claim, new("draft", "ignored", "late"));
            Check(Plan(id) is { Revision: 4, State: "stopped", Next: null } &&
                db.FollowUpHistory(id).All(c => c.Draft != "late"), "local stop fences in-flight result");
            await Denied(Control(id, "resume", 4), "conflict", "stop is final");
            var once = Store.Uuid();
            await Send(Start(once, "notes", "brief", true));
            await Denied(Control(once, "pause", 1), "conflict", "once cannot pause");
            await app.PollFollowUps(Plan(once).Next!.Value, Paired);
            Check(Plan(once) is { Revision: 1, State: "stopped", Next: null } &&
                db.FollowUpHistory(once).Single().Draft!.Contains("交期周五"), "once returns brief then ends");
            await Send(Start(once, "notes", "brief", true));
            await app.PollFollowUps(due + 86400 * 30, Paired);
            Check(db.FollowUpHistory(once).Count == 1, "once cannot replay");
            Directory.CreateDirectory(Path.Combine(root, "empty"));
            var empty = Store.Uuid();
            await Send(Start(empty, "empty", "brief", true));
            await app.PollFollowUps(Plan(empty).Next!.Value, Paired);
            Check(Plan(empty).State == "stopped" && db.FollowUpHistory(empty).Single().Outcome == "empty", "empty once ends");
            var failure = Store.Uuid();
            await Send(Start(failure, "empty", "brief", true));
            Directory.Delete(Path.Combine(root, "empty"));
            await app.PollFollowUps(Plan(failure).Next!.Value, Paired);
            Check(Plan(failure).State == "stopped" && db.FollowUpHistory(failure).Single().Outcome == "failed", "missing folder never succeeds");
            var crash = Store.Uuid();
            await Send(Start(crash, "notes", "brief", true));
            db.ClaimFollowUp(Plan(crash), Plan(crash).Next!.Value);
            db.Dispose();
            db = new Store(data); app = new Runtime(db, prefs);
            await app.PollFollowUps(due + 86400 * 30, Paired);
            Check(Plan(crash).State == "stopped" && db.FollowUpHistory(crash).Single().Outcome == "failed", "interrupted once not replayed");
            var secondary = db.Grant("other-peer", root, true);
            var stolen = Status(id);
            stolen["grantID"] = secondary.Id;
            stolen["projectID"] = secondary.Project;
            await Denied(stolen, "notShared", "other file-authorized peer cannot read plan", secondary.Peer);
            var outside = dir.CreateSubdirectory("Elsewhere").FullName;
            var distinct = db.Grant(peer, outside, true);
            var cross = Status(id);
            cross["grantID"] = distinct.Id;
            cross["projectID"] = distinct.Project;
            await Denied(cross, "notShared", "same peer cannot change project");
            var priorGrant = grant;
            grant = distinct;
            var displaced = Store.Uuid();
            await Send(Start(displaced));
            Directory.Move(outside, outside + "-prior");
            await Task.Delay(80);
            Directory.CreateDirectory(outside);
            File.WriteAllText(Path.Combine(outside, "new.txt"), "replacement");
            await app.PollFollowUps(Plan(displaced).Next!.Value, Paired);
            Check(Plan(displaced).State == "stopped" && db.FollowUpHistory(displaced).Count == 0, "replaced root stops before reading");
            await Denied(Status(displaced), "notShared", "root identity checked on read");
            grant = priorGrant;
            var rotating = Store.Uuid();
            await Send(Start(rotating));
            await app.PollFollowUps(Plan(rotating).Next!.Value, Paired);
            var beforeRotation = Status(rotating);
            grant = db.Grant(peer, root, false);
            Check(db.FollowUpHistory(rotating).Count == 0 && db.FollowUps(rotating).Count == 0,
                "file grant downgrade erases checks");
            await Denied(beforeRotation, "notShared", "old authorization generation denied");
            grant = db.Grant(peer, root, true);
            await Denied(Status(rotating), "notShared", "restoring file access does not restore plan");
            var active = Store.Uuid();
            await Send(Start(active));
            var late = db.ClaimFollowUp(Plan(active), Plan(active).Next!.Value);
            var old = Receipt(active);
            db.Withdraw(peer);
            db.FinishFollowUp(late, new("draft", "ignored", "late"));
            Check(db.FollowUps().Count == 0 && db.FollowUpHistory(id).Count == 0, "withdrawal removes plans and drafts");
            await Denied(old, "notShared", "receipt inaccessible after withdrawal");
            grant = db.Grant(peer, root, true);
            await Denied(Status(id), "notShared", "new grant cannot inherit result");
            await Denied(Start(active), "conflict", "revocation preserves operation tombstone");
        }
        finally { db.Dispose(); }
    }
}
