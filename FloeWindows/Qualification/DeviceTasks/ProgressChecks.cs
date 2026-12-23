// SPDX-License-Identifier: MPL-2.0
using System.Text.Json.Nodes;
using Floe.Windows;
using Floe.Windows.Host;
using Floe.Windows.Link;

internal static class ProgressChecks
{
    internal static async Task Verify(DirectoryInfo tmp)
    {
        const string peer = "phone";
        var root = tmp.CreateSubdirectory("Progress").FullName;
        using var db = new Store(tmp.CreateSubdirectory("Snapshots").FullName);
        var grant = db.Grant(peer, root, false);
        var host = new Runtime(db, new Preferences { Chinese = false, Executor = true });
        var t = new Conversation(Store.Uuid(), "Test", root, "agent", Store.Now, Store.Uuid(), "completed");
        db.StartRun(t, new("user", "Original"), grant);
        var progress = new JsonObject { ["version"] = 2, ["operation"] = "progress", ["projectID"] = grant.Project,
            ["grantID"] = grant.Id, ["conversationID"] = t.Id };
        Task<JsonObject> Fetch() => host.DeviceTask(peer, DeviceProtocol.TaskRequest(DeviceProtocol.Encode(progress)), () => true);
        progress["after"] = (string)(await Fetch())["nextCursor"]!;
        for (var i = 0; i < 52; i++)
        {
            var step = db.BeginStep(t, "web.search");
            db.EndStep(t, step, "completed");
            var id = Store.Uuid();
            db.QueueGuidance(t, id, "extra " + i, grant);
            db.EndStep(t, id, "sent");
        }
        db.QueueGuidance(t, Store.Uuid(), "private.txt", null);
        db.Append(t.Id, new("activity", "private output"));
        db.Append(t.Id, new("user", "private local follow-up"));
        var reply = await Fetch();
        var run = reply["detail"]!["run"]!;
        var inputs = run["queuedInputs"]!.AsArray();
        var tools = run["toolActivities"]!.AsArray();
        if (inputs.Count != 20 || tools.Count != 50 || tools.Select(a => (string?)a!["id"]).Distinct().Count() != 50 ||
            !(string.Concat(inputs[0]!["text"]).EndsWith("extra 32")) || !string.Concat(inputs.Last()!["text"]).EndsWith("extra 51") ||
            reply.ToJsonString().Contains("private") || (string?)run["prompt"] != "Original") throw new InvalidDataException();
        progress["after"] = (string)reply["nextCursor"]!;
        var reconnected = new Runtime(db, new Preferences { Executor = true, Chinese = false });
        if ((bool?) (await reconnected.DeviceTask(peer, progress, () => true))["changed"] != false) throw new InvalidDataException();
        Console.WriteLine("PASS bounded snapshots, private local inputs excluded, client reconnect with same cursor");
        var local = t with { Run = Store.Uuid() };
        db.StartRun(local, new("user", "private local task"), null);
        try { await Fetch(); throw new InvalidDataException("stale cursor read new run"); }
        catch (DeviceFailure e) when (e.Code == "notShared") { }
        var detail = await host.HandleRemote(peer, new() { ["operation"] = "taskDetail", ["conversationID"] = local.Id });
        if (detail["detail"]!["run"]!["queuedInputs"]!.AsArray().Count != 0 ||
            detail["detail"]!["run"]!["toolActivities"]!.AsArray().Count != 0) throw new InvalidDataException();
        Console.WriteLine("PASS run-scoped v1 details and stale v2 cursor blocked on local takeover");

        // Only disposable fixture data. The phone is never given an undo tool.
        var journal = tmp.CreateSubdirectory("Undo").FullName;
        ToolHost Open() => new(root, journal, (_, _) => Task.FromResult(true), _ => { });
        var file = Path.Combine(root, "review.txt");
        File.WriteAllText(file, "original");
        using (var writer = Open())
            await writer.ExecuteAsync("workspace.writeFile", new JsonObject { ["path"] = "review.txt", ["content"] = "proposal" }, "agent", default);
        File.WriteAllText(file, "new user edit");
        using var reopened = Open();
        try { await reopened.ExecuteAsync("workspace.undo", new JsonObject(), "agent", default); throw new InvalidDataException(); }
        catch (HostToolException ex) when (ex.Code == HostErrorCode.Conflict) { }
        if (File.ReadAllText(file) != "new user edit") throw new InvalidDataException();
        File.WriteAllText(file, "proposal");
        await reopened.ExecuteAsync("workspace.undo", new JsonObject(), "agent", default);
        if (File.ReadAllText(file) != "original") throw new InvalidDataException();
        Console.WriteLine("PASS synthetic undo after restart refuses changed content and restores matching content");
    }
}
