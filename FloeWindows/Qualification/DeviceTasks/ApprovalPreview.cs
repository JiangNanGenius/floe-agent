// SPDX-License-Identifier: MPL-2.0
using System.Reflection;
using System.Text.Json.Nodes;
using Floe.Windows;
using Floe.Windows.Link;

// Friend console only. Simulate an active turn, never run a model or file tool.
// The pending prompt, progress projection and resolveApproval path are the real ones.
internal static class ApprovalPreview
{
    internal static async Task Verify(string[] args)
    {
        if (!OperatingSystem.IsWindows() || Environment.GetEnvironmentVariable("GITHUB_ACTIONS") != "true" ||
            Environment.GetEnvironmentVariable("RUNNER_ENVIRONMENT") != "github-hosted" ||
            !string.IsNullOrEmpty(Environment.GetEnvironmentVariable("FLOE_OTA_ARCHIVE")))
            throw new InvalidOperationException("Hosted Windows fixture required.");
        var work = Directory.CreateTempSubdirectory("floe-approval-");
        string home = work.FullName;
        string project = Path.Combine(home, "project");
        string profile = Path.Combine(home, "fixture");
        await UpdateRoutes.Verify(work.CreateSubdirectory("routes").FullName);

        static void Require(bool ok, string code)
        {
            if (!ok) throw new InvalidDataException(code);
        }
        const string peer = "synthetic";
        Directory.CreateDirectory(project);
        using var db = new Store(profile);
        db.PrepareQueue();
        var grant = db.Grant(peer, project, true);
        var task = new Conversation(Store.Uuid(), "Sample", grant.Root, "agent", Store.Now, Store.Uuid(), "running");
        db.StartRun(task, new("user", "sample"), grant);
        var prefs = new Preferences { Executor = true };
        var host = new Runtime(db, prefs);
        typeof(Runtime).GetProperty(nameof(Runtime.Active))!.SetValue(host, task);
        var ask = typeof(Runtime).GetMethod("Ask", BindingFlags.Instance | BindingFlags.NonPublic)!;
        JsonObject Body(string op) => new()
        {
            ["version"] = 2, ["operation"] = op, ["projectID"] = grant.Project, ["grantID"] = grant.Id
        };
        Task<JsonObject> Send(JsonObject request) =>
            host.DeviceTask(peer, DeviceProtocol.TaskRequest(DeviceProtocol.Encode(request)), () => true);
        async Task<string?> Resolve(string call, bool allow)
        {
            string op = Store.Uuid();
            var request = Body("control");
            request["operationID"] = op;
            request["command"] = new JsonObject
            {
                ["version"] = 1, ["operation"] = "resolveApproval", ["operationID"] = op,
                ["conversationID"] = task.Id, ["runID"] = task.Run, ["callID"] = call,
                ["decision"] = new JsonObject { ["allow"] = allow }
            };
            var receipt = (await Send(request))["receipt"]!;
            Require((string?)receipt["state"] == "accepted", "control envelope");
            return (string?)receipt["response"]?["approval"]?["resolution"];
        }

        foreach (bool zh in new[] { true, false })
        {
            prefs.Chinese = zh;
            string standard = zh ? "更改项目文件" : "Change project file";
            string bodyCut = zh ? "操作内容显示不全，请在电脑上核对后再批准。" :
                "Request text truncated. Review on the computer before approving.";
            string titleCut = zh ? "标题显示不全，请在电脑上核对后再批准。" :
                "Title truncated. Review on the computer before approving.";
            string bothCut = zh ? "标题和操作内容显示不全，请在电脑上核对后再批准。" :
                "Title and request text truncated. Review on the computer before approving.";
            string longTitle = new string('T',499) + "🙂";
            foreach (var (name,patch,title,size,warning) in new (string,bool,string,int,string?)[]
            {
                ("full",false,standard,128,null),
                ("patch",true,standard,256,null),
                ("both-exact",false,new string('T',500),8100,null),
                ("body",false,standard,8101,bodyCut),
                ("patch-cut",true,standard,8101,bodyCut),
                ("title",false,longTitle,8100,titleCut),
                ("both",true,longTitle,8101,bothCut),
                ("literal",false,standard,0,null)
            })
            {
                string tool = patch ? "workspace.applyPatch" : "workspace.writeFile";
                string field = patch ? "patch" : "content";
                string value = patch ? "@@ -1 +1 @@\n-before\n+after" : "after";
                var parameters = new JsonObject { ["path"] = "sample.txt", [field] = value };
                string Text() => tool + "\n" + parameters.ToJsonString();
                value = size == 0 ? bodyCut + " actionTitle" : value + new string('x',size - Text().Length);
                parameters[field] = value;
                string text = Text();
                Require(size == 0 ? text.Length < 8100 : text.Length == size, "input size");
                var review = new FileReview(tool, "sample.txt", value, false);
                using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(5));
                var answer = (Task<string?>)ask.Invoke(host, new object?[] {
                    title, text, false, deadline.Token, review, null, false })!;
                var pending = host.Pending ?? throw new InvalidDataException("no pending card");
                Require(pending.File == review && pending.Text == text && !pending.LocalOnly, "original");
                var request = Body("progress");
                request["conversationID"] = task.Id;
                var snapshot = await Send(request);
                var card = snapshot["detail"]!["pendingApproval"]!.AsObject();
                string? heading = args[2] == "after" ? warning : null;
                string expectedTitle = title == longTitle ? new string('T',499) : title;
                string expectedText = size == 8101 ? text[..8100] : text;
                Require((string?)card["text"] == expectedText && (string?)card["reason"] == expectedTitle &&
                    (string?)card["callID"] == pending.Id && (string?)card["toolName"] == "windows.action" &&
                    (bool?)card["canAllow"] == (warning == null), "projection");
                Require((string?)card["actionTitle"] == heading && card.ContainsKey("actionTitle") == (heading != null) &&
                    !card.ContainsKey("argumentsJSON") && !card.ContainsKey("previousText") && !card.ContainsKey("path") &&
                    card["riskLabels"]!.AsArray().Single()!.GetValue<string>() == "host" &&
                    card["rememberFileScopes"]!.AsArray().Count == 0 && card["rememberToolScopes"]!.AsArray().Count == 0,
                    "heading and scope");
                if (name == "literal")
                    Require(await Resolve(Store.Uuid(),true) == "notPending" && !answer.IsCompleted, "wrong call");
                request["after"] = (string)snapshot["nextCursor"]!;
                Require((bool?)(await Send(request))["changed"] == false, "unchanged card");
                if (warning != null)
                {
                    Require(await Resolve(pending.Id,true) == "notPending" && !pending.Answer.Task.IsCompleted &&
                        ReferenceEquals(pending,host.Pending), "clipped approval refused");
                    Require(await Resolve(pending.Id,false) == "accepted" && await answer == null, "denial");
                }
                else Require(await Resolve(pending.Id,true) == "accepted" && await answer == "allow", "complete approval");
                Require(host.Pending == null && !Directory.EnumerateFileSystemEntries(project).Any(), "no writes");
                Console.WriteLine("PASS approval " + (zh ? "zh " : "en ") + name + (heading == null ? " unchanged" : " notice"));
            }
        }
    }
}
