// SPDX-License-Identifier: MPL-2.0
using System.Text;
using System.Text.Json.Nodes;
using System.Security.Cryptography;
using Floe.Windows;
using Floe.Windows.Link;

#if WINDOWS
if (args is ["--portable-setup-check", "--smoke-test"])
{
    if (Environment.GetEnvironmentVariable("GITHUB_ACTIONS") != "true" ||
        Environment.GetEnvironmentVariable("RUNNER_ENVIRONMENT") != "github-hosted")
        throw new InvalidOperationException("Disposable Windows runner required");
    var root = AppContext.BaseDirectory;
    var prompt = PortableSetup.Prompt(true);
    if (prompt.Buttons.Count != 3 || !prompt.Buttons[0].ShowShieldIcon || !prompt.Buttons[1].ShowShieldIcon ||
        prompt.DefaultButton != prompt.Buttons[2] || prompt.Verification?.Checked != false ||
        PortableSetup.Registered(root)) throw new InvalidDataException("Portable prompt");
    const string key = @"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\FloePortable.exe";
    const string fonts = @"SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts";
    const string name = "Noto Sans Mono CJK SC Regular (OpenType)";
    foreach (var machine in new[] { false, true })
    {
        var hive = machine ? Microsoft.Win32.Registry.LocalMachine : Microsoft.Win32.Registry.CurrentUser;
        using var existing = hive.OpenSubKey(key);
        using var prior = hive.OpenSubKey(fonts);
        if (existing != null || prior?.GetValue(name) != null) throw new InvalidDataException("Unexpected portable registration");
        var launch = PortableSetup.Elevation(machine, "test-user");
        if (launch.Verb != "runas" || !launch.UseShellExecute || launch.FileName != Environment.ProcessPath ||
            launch.ArgumentList.Count != 2 || launch.ArgumentList[0] != (machine ? "--portable-system" : "--portable-user"))
            throw new InvalidDataException("Portable elevation");
        PortableSetup.Apply(root, machine);
        if (!PortableSetup.Registered(root)) throw new InvalidDataException("Missing registration");
        PortableSetup.Apply(root, machine);
        using var alias = hive.OpenSubKey(key);
        using var registered = hive.OpenSubKey(fonts);
        if (!Equals(alias?.GetValue(""), Path.Combine(root, "FloeAgent.exe")) ||
            registered?.GetValue(name) is not string location ||
            !File.Exists(machine ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Fonts),location) : location))
            throw new InvalidDataException("Portable registration failed");
        Console.WriteLine("PASS portable setup and repeat " + (machine ? "all users" : "current user"));
    }
    return;
}
#endif
if (args is ["--windows-access", "--smoke-test"])
{
    await WindowsAccessTests.Verify();
    return;
}
if (args is ["--provider-requests", "--smoke-test"])
{
    await ProviderRequestTests.Verify();
    return;
}
if (args is ["--office-delivery", "--smoke-test"])
{
    OfficeDelivery.Verify();
    return;
}
if (args is ["--transcript-reading", "--smoke-test"])
{
    TranscriptReading.Verify();
    return;
}
if (args is ["--workspace-return", "--smoke-test"])
{
    await WorkspaceReturn.Verify();
    return;
}
if (args is ["--approval-preview", "--smoke-test", "after"])
{
    await ApprovalPreview.Verify(args);
    return;
}
if (args.Length == 1 && args[0] == "--toolbox")
{
    await ToolboxTests.Verify(); return;
}
if (args.Length == 1 && args[0] == "--follow-wake")
{
    await FollowUpTests.Wake(); return;
}
if (args.Length == 1 && args[0] == "--follow")
{
    await FollowUpTests.Verify(); return;
}
if (args.Length == 2 && args[0] == "--interrupt")
{
    await Recovery.Interrupt(args[1]); return;
}
if (args.Length == 2 && args[0] == "--tools")
{
    await ToolBoundary.Verify(args[1]); return;
}
if (args.Length == 1 && args[0] == "--routes")
{
    await Routes.Verify();
    return;
}
if (args.Length == 2 && args[0] == "--interop")
{
    await LabHost.Run(args[1]);
    return;
}
static void Check(bool condition, string scenario)
{
    if (!condition) throw new InvalidDataException(scenario);
    Console.WriteLine("PASS " + scenario);
}
static async Task Fails(Func<Task> fn, string code, string scenario)
{
    try { await fn(); } catch (DeviceFailure e) when (e.Code == code) { Check(true, scenario); return; }
    throw new InvalidDataException(scenario);
}
var tmp = Directory.CreateTempSubdirectory("floe-device-");
try
{
    await Recovery.Verify(tmp);
    await ProgressChecks.Verify(tmp);
    await UpdateRoutes.Verify(tmp.FullName);
    var root = tmp.CreateSubdirectory("Project").FullName;
    var data = tmp.CreateSubdirectory("Data").FullName;
    const string peer = "phone";
    var op = Store.Uuid();
    using var db = new Store(data);
    var prefs = new Preferences { Executor = true };
    var app = new Runtime(db, prefs);
    ProjectGrant g = db.Grant(peer, root, false);
    JsonObject Request(string operation) => new() { ["version"] = 2, ["operation"] = operation, ["projectID"] = g.Project, ["grantID"] = g.Id };
    Task<JsonObject> Send(JsonObject body, string caller = peer) =>
        app.DeviceTask(caller, DeviceProtocol.TaskRequest(DeviceProtocol.Encode(body)), () => prefs.Executor);
    var list = new JsonObject { ["version"] = 2, ["operation"] = "directory" };
    var directory = await Send(list);
    Check(directory["projects"]!.AsArray().Count == 1 && !directory.ToJsonString().Contains(tmp.Name), "directory contains only assigned project, no paths");
    await Fails(() => Send(list, "other"), "notShared", "unassigned peer");
    var create = Request("create");
    create["operationID"] = op; create["text"] = "请总结项目进展";
    await Fails(() => Send(create, "other"), "notShared", "no borrowing grants");
    create["root"] = root;
    await Fails(() => Send(create), "invalidResponse", "no path injection");
    create.Remove("root");
    var query = Request("receipt"); query["operationID"] = op;
    Check((string?)(await Send(query))["receipt"]!["state"] == "unknown", "unknown before delivery");
    var model = new ModelProfile("local", "Fixture", "http://127.0.0.1:1/v1", "fixture", "chat", false);
    if (args.Length == 1) model = model with { BaseUrl = args[0] };
    prefs.Models.Add(model); prefs.Selected = model.Id;
    var first = await Send(create);
    var receipt = first["receipt"]!;
    Check((string?)receipt["state"] == "accepted", "accepted");
    if (app.OwnedRun != null) await app.OwnedRun.WaitAsync(TimeSpan.FromSeconds(15));
    var t = db.Threads().Single();
    Check(t.Root == root && t.Mode == "agent" && t.Id == (string?)receipt["conversationID"] &&
        t.Run == (string?)receipt["runID"] && db.History(t.Id)[0].Content == (string?)create["text"], "real Agent startup with explicit local root and natural language");
    if (args.Length == 1) Check(t.Outcome == "completed" && db.RunAnswer(t) == "Floe · 验证通过", "Swift host streamed final answer");
    Check(JsonNode.DeepEquals(receipt, (await Send(query))["receipt"]), "receipt after lost reply");
    Check(JsonNode.DeepEquals(first, await Send(create)) && db.Threads().Count == 1, "idempotent replay");
    create["text"] = "different"; await Fails(() => Send(create), "conflict", "changed request");
    var pending = Store.Uuid(); db.Reserve(g, pending, "test");
    using (var reopened = new Store(data))
    {
        Check(JsonNode.DeepEquals(reopened.Receipt(g, op, null), receipt), "persistent final receipt");
        Check((string?)reopened.Receipt(g, pending, null)!["state"] == "pending", "crash retains uncertain receipt");
    }
    var progress = Request("progress"); progress["conversationID"] = t.Id;
    var snapshot = await Send(progress);
    progress["after"] = (string?)snapshot["nextCursor"];
    var unchanged = await Send(progress);
    Check((bool)snapshot["changed"]! && !(bool)unchanged["changed"]! && !unchanged.ContainsKey("detail"), "stable cursor");
    var other = db.New("Other", data, "agent");
    progress["conversationID"] = other.Id;
    await Fails(() => Send(progress), "notShared", "different root");
    progress["conversationID"] = db.New("Local", root, "agent").Id;
    await Fails(() => Send(progress), "notShared", "local conversation in the same project");
    if (args.Length == 0)
    {
        db.Append(t.Id, new Message("assistant", "fixture"));
        db.Put(t with { Outcome = "completed" });
    }
    var result = Request("result"); result["conversationID"] = t.Id; result["runID"] = t.Run; result["offset"] = 0;
    var answer = await Send(result);
    Check(Encoding.UTF8.GetString(Convert.FromBase64String((string)answer["bytes"]!)) == db.RunAnswer(db.Threads().Single(i => i.Id == t.Id)), "final result");
    result["path"] = "data.txt";
    await Fails(() => Send(result), "notShared", "file grant required");
    g = db.Grant(peer, root, true);
    await Fails(() => Send(query), "notShared", "old grant rejected after scope change");
    result["grantID"] = g.Id;
    await Fails(() => Send(result), "notShared", "old run inaccessible under replacement grant");
    var fileRun = t with { Id = Store.Uuid(), Run = Store.Uuid(), Outcome = "completed" };
    db.StartRun(fileRun, new Message("user", "local fixture"), g);
    result["conversationID"] = fileRun.Id; result["runID"] = fileRun.Run;
    var bytes = RandomNumberGenerator.GetBytes(400000);
    File.WriteAllBytes(Path.Combine(root, "data.txt"), bytes);
    var page = await Send(result);
    result["offset"] = 393216;
    var tail = await Send(result);
    Check((bool)page["hasMore"]! && !(bool)tail["hasMore"]! && (string?)tail["digest"] == Convert.ToHexStringLower(SHA256.HashData(bytes))
        && Convert.FromBase64String((string)page["bytes"]!).Concat(Convert.FromBase64String((string)tail["bytes"]!)).SequenceEqual(bytes), "chunked file and hash");
    foreach (var path in new[] { "./data.txt", "../file", "a//b", ".env", "C:/data.txt", "data.txt:stream", "credentials.json" })
    {
        result["path"] = path; await Fails(() => Send(result), "notShared", "protected path " + path);
    }
    db.Withdraw(peer);
    Check(db.Receipt(g, pending, null) == null && !db.Admit(peer, op.ToLowerInvariant()), "purged receipts with replay prevention");
    await Fails(() => Send(list), "notShared", "revoked");
}
finally { tmp.Delete(true); }
