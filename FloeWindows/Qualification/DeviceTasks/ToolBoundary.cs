// SPDX-License-Identifier: MPL-2.0
using System.Text.Json.Nodes;
using Floe.Windows;
using Floe.Windows.Link;

// Exercise model-authored calls through the real runtime and Swift adapters.
static class ToolBoundary
{
    internal static async Task Verify(string url)
    {
        var tmp = Directory.CreateTempSubdirectory("floe-remote-boundary-");
        try
        {
            using var db = new Store(tmp.CreateSubdirectory("db").FullName);
            var root = tmp.CreateSubdirectory("project").FullName;
            const string peer = "synthetic";
            var settings = new Preferences { Executor = true, Selected = "model", Models = [new("model", "Model", url, "fixture", "chat")] };
            var app = new Runtime(db, settings);
            File.WriteAllText(Path.Combine(root, "note.txt"), "sample-only-6819");
            File.WriteAllText(Path.Combine(root, ".env"), "blocked-only-8421");
            foreach (var scenario in new[] { "denied", "read", "hidden", "write", "question", "withdraw", "switch", "stop", "steer" })
            {
                var g = db.Grant(peer, root, scenario != "denied");
                JsonObject Body(string op) => new() { ["version"] = 2, ["operation"] = op, ["projectID"] = g.Project, ["grantID"] = g.Id };
                Task<JsonObject> Send(JsonObject body) => app.DeviceTask(peer, DeviceProtocol.TaskRequest(DeviceProtocol.Encode(body)), () => true);
                var create = Body("create");
                create["text"] = scenario; create["operationID"] = Store.Uuid();
                var launch = (await Send(create))["receipt"]!;
                string cid = (string)launch["conversationID"]!, run = (string)launch["runID"]!;
                JsonObject? priorControl = null, priorReceipt = null;
                if (scenario == "steer")
                {
                    var oid = Store.Uuid();
                    var control = Body("control");
                    control["operationID"] = oid;
                    control["command"] = new JsonObject
                    {
                        ["version"] = 1,
                        ["operation"] = "steer",
                        ["operationID"] = oid,
                        ["conversationID"] = cid,
                        ["runID"] = run,
                        ["text"] = "include totals"
                    };
                    var once = await Send(control);
                    if ((bool?)once["receipt"]?["response"]?["steer"]?["accepted"] != true ||
                        !JsonNode.DeepEquals(once, await Send(control))) throw new InvalidDataException("steer receipt");
                }
                if (scenario is "write" or "question" or "withdraw" or "switch" or "stop")
                {
                    using var deadline = new CancellationTokenSource(10000);
                    while (app.Pending == null && app.Active != null) await Task.Delay(10, deadline.Token);
                    var pending = app.Pending ?? throw new InvalidOperationException("Missing " + scenario);
                    var oid = Store.Uuid();
                    var command = new JsonObject
                    {
                        ["version"] = 1,
                        ["operationID"] = oid,
                        ["operation"] = "resolveApproval",
                        ["conversationID"] = cid,
                        ["runID"] = run,
                        ["callID"] = pending.Id,
                        ["decision"] = new JsonObject { ["allow"] = true }
                    };
                    if (scenario == "question") command = new JsonObject
                    {
                        ["version"] = 1,
                        ["operation"] = "answerQuestion",
                        ["operationID"] = oid,
                        ["target"] = new JsonObject { ["conversationID"] = cid, ["runID"] = run, ["requestID"] = pending.Id, ["questionID"] = pending.Id, ["expectedRevision"] = 1 },
                        ["answer"] = new JsonObject { ["selectedOptionIDs"] = new JsonArray(), ["freeText"] = "Test answer" }
                    };
                    if (scenario == "stop") command = new JsonObject { ["version"] = 1, ["operation"] = "stop", ["operationID"] = oid, ["conversationID"] = cid, ["runID"] = run };
                    var control = Body("control"); control["operationID"] = oid; control["command"] = command;
                    if (scenario is "withdraw" or "switch")
                    {
                        if (scenario == "withdraw") db.Withdraw(peer);
                        else
                        {
                            Directory.Move(root, root + ".old"); Directory.CreateDirectory(root);
                        }
                        try { await Send(control); throw new Exception("stale control accepted"); }
                        catch (DeviceFailure e) when (e.Code == "notShared") { }
                        pending.Answer.TrySetResult("allow");
                    }
                    else
                    {
                        var once = await Send(control);
                        priorControl = control; priorReceipt = once;
                        if (!JsonNode.DeepEquals(once, await Send(control)) || (string?)once["receipt"]!["state"] != "accepted")
                            throw new InvalidDataException("control replay");
                    }
                }
                await app.OwnedRun!.WaitAsync(TimeSpan.FromSeconds(15));
                var t = db.Threads().Single(t => t.Id == cid);
                if (scenario == "stop" ? t.Outcome != "cancelled" : t.Outcome != "completed")
                    throw new InvalidDataException(scenario + " " + t.Outcome);
                if (scenario == "steer" && (db.History(cid).Count(m => m.Content == "include totals") != 1 ||
                    db.RunAnswer(t)?.Contains("steered") != true)) throw new InvalidDataException("steer was not consumed once");
                if (scenario == "write" && File.ReadAllText(Path.Combine(root, "write.txt")) != "safe") throw new Exception();
                if (File.Exists(Path.Combine(root, "withdraw.txt")) || File.Exists(Path.Combine(root, "switch.txt"))) throw new Exception("write after revocation");
                if (scenario == "question")
                {
                    // Use the desktop Run path in the SAME conversation. Keep it
                    // pending so both the running and terminal states are tested.
                    async Task Denied(JsonObject request)
                    {
                        try { await Send(request); throw new InvalidDataException("Exposed local run"); }
                        catch (DeviceFailure e) when (e.Code == "notShared") { }
                    }
                    var progress = Body("progress");
                    progress["conversationID"] = cid;
                    var before = await Send(progress);
                    progress["after"] = (string?)before["nextCursor"];
                    var local = app.Run(t, new Message("user", "private local follow-up"));
                    using var deadline = new CancellationTokenSource(10000);
                    while (app.Pending == null && !local.IsCompleted) await Task.Delay(10, deadline.Token);
                    var prompt = app.Pending ?? throw new InvalidDataException("No local question");
                    var localId = app.Active!.Run!;
                    if (app.Active.Id != cid || localId == run) throw new InvalidDataException();
                    await Denied(progress);
                    var result = Body("result");
                    result["conversationID"] = cid; result["offset"] = 0;
                    foreach (var id in new[] { run, localId })
                    {
                        result["runID"] = id;
                        await Denied(result);
                        foreach (var action in new[] { "stop", "steer", "answerQuestion", "resolveApproval" })
                        {
                            var op = Store.Uuid();
                            var request = Body("control");
                            request["operationID"] = op;
                            var command = new JsonObject
                            {
                                ["version"] = 1,
                                ["operation"] = action,
                                ["operationID"] = op,
                                ["conversationID"] = cid,
                                ["runID"] = id
                            };
                            if (action == "steer") command["text"] = "remote text";
                            if (action == "resolveApproval")
                            {
                                command["callID"] = prompt.Id;
                                command["decision"] = new JsonObject { ["allow"] = true };
                            }
                            if (action == "answerQuestion")
                            {
                                command = priorControl!["command"]!.DeepClone().AsObject();
                                command["operationID"] = op;
                                command["target"]!["runID"] = id;
                                command["target"]!["requestID"] = prompt.Id;
                                command["target"]!["questionID"] = prompt.Id;
                            }
                            request["command"] = command;
                            await Denied(request);
                        }
                    }
                    if (!JsonNode.DeepEquals(priorReceipt, await Send(priorControl!)) ||
                       !JsonNode.DeepEquals(launch, (await Send(create))["receipt"]) ||
                       app.Stopping || !prompt.Answer.TrySetResult("local only"))
                        throw new InvalidDataException("old receipts affected local task");
                    await local.WaitAsync(deadline.Token);
                    var updated = db.Threads().Single(x => x.Id == cid);
                    if (updated.Outcome != "completed" || db.RunAnswer(updated) != "private local result")
                        throw new InvalidDataException("local continuation failed");
                    await Denied(progress);
                    await Denied(result);
                    Console.WriteLine("PASS same conversation local takeover: active, terminal, stale and current IDs, controls, receipt replay");
                }
                if (scenario == "switch") { Directory.Delete(root); Directory.Move(root + ".old", root); }
                Console.WriteLine("PASS agent " + scenario);
            }
        }
        finally { tmp.Delete(true); }
    }
}
