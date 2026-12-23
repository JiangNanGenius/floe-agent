// SPDX-License-Identifier: MPL-2.0
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Avalonia.Threading;

namespace Floe.Windows;

internal sealed partial class Runtime
{
    // The wire contract uses JSONEncoder's default Date epoch, not Unix seconds.
    static double Date(long ms) => ms / 1000d - 978307200;
    static string Clip(string text, int count) => text.Length <= count ? text :
        text[..(char.IsHighSurrogate(text[count - 1]) ? count - 1 : count)];
    static bool Same(string? a, string? b) => Guid.TryParse(a, out var x) && Guid.TryParse(b, out var y) && x == y;
    static bool Identifier(string a, string? b) => a == b || Same(a,b);
    private long revision;
    private object Summary(Conversation t)
    {
        bool live = t.Id == Active?.Id;
        return new
        {
            conversationID = t.Id,
            title = Clip(t.Title, 240),
            isRunning = live,
            runID = t.Run,
            phase = live ? (Stopping ? "cancelling" : "running") : "ended",
            stopping = live && Stopping,
            hasPendingQuestion = live && Pending?.Question == true,
            hasPendingApproval = live && Pending?.Question == false,
            updatedAt = Date(t.Updated)
        };
    }
    private object Detail(Conversation t, bool cursor = false)
    {
        var live = t.Id == Active?.Id;
        var p = live ? Pending : null;
        var history = Db.History(t.Id);
        string output = live ? Answer : cursor ? Db.RunAnswer(t) ?? "" :
            history.LastOrDefault(m => m.Role == "assistant")?.Content ?? "";
        string? prompt = history.LastOrDefault(m => m.Role == "user")?.Content;
        var visible = Clip(output, 64000);
        if (!cursor) revision = Math.Max(revision + 1, Store.Now);
        return new
        {
            conversationID = t.Id,
            title = Clip(t.Title, 240),
            version = cursor ? 0 : revision,
            fetchedAt = Date(cursor ? t.Updated : Store.Now),
            run = t.Run == null ? null : new
            {
                runID = t.Run,
                startedAt = Date(live ? started : t.Updated),
                phase = live ? (Stopping ? "cancelling" : "running") : "ended",
                prompt = Clip(prompt ?? "", 500),
                answerText = visible,
                reasoningText = "",
                answerTruncated = visible != output,
                reasoningTruncated = false,
                awaitingModel = live && p == null,
                stopping = live && Stopping,
                toolActivities = Array.Empty<object>(),
                queuedInputs = Array.Empty<object>()
            },
            pendingApproval = p?.Question != false ? null : new
            {
                conversationID = t.Id,
                runID = t.Run,
                workspaceID = t.Id,
                workspaceName = Path.GetFileName(t.Root),
                callID = p.Id,
                toolName = "windows.action",
                scope = new { local = new { } },
                reason = Clip(p.Title, 500),
                text = Clip(p.Text, 8100),
                changesState = true,
                canAllow = p.Text.Length <= 8100 && p.Title.Length <= 500,
                riskLabels = new[] { "host" },
                rememberToolScopes = Array.Empty<string>(),
                rememberFileScopes = Array.Empty<string>(),
                requestedAt = Date(p.Created)
            },
            pendingQuestion = p?.Question != true ? null : new
            {
                requestID = p.Id,
                conversationID = t.Id,
                runID = t.Run,
                toolCallID = p.Id,
                waitPolicy = "required",
                state = "awaitingAnswer",
                createdAt = Date(p.Created),
                updatedAt = Date(p.Created),
                questions = new[]{new {questionID=p.Id,text=Clip(p.Text,500),answerSensitivity="ordinary",
                    options=Array.Empty<object>(),selectionMode="single",allowsFreeText=true,waitPolicy="required",
                    status="pending",revision=1}}
            },
            lastTerminal = live || t.Run == null ? null : new
            {
                runID = t.Run,
                conversationID = t.Id,
                outcome = t.Outcome,
                confirmed = true,
                finishedAt = Date(t.Updated)
            }
        };
    }
    private async Task<JsonObject> Remote(string peer, JsonObject req)
    {
        if (!Dispatcher.UIThread.CheckAccess()) return await Dispatcher.UIThread.InvokeAsync(() => Remote(peer, req));
        if (!Settings.Executor || Link == null || !Link.Peers.Any(p => p.Id == peer && p.Trusted) || (int?)req["version"] != 1)
            throw new UnauthorizedAccessException();
        return await HandleRemote(peer, req);
    }
    internal async Task<JsonObject> HandleRemote(string peer, JsonObject req, bool reserved = false)
    {
        static JsonObject Reply(string kind, object value) => new()
        {
            ["version"] = 1,
            ["kind"] = kind,
            [kind == "taskList" ? "tasks" : kind == "taskDetail" ? "detail" : kind == "taskPage" ? "page" : kind] = JsonSerializer.SerializeToNode(value)
        };
        var op = (string?)req["operation"];
        var rows = Db.Threads().Take(10000).ToList();
        if (op == "listTasks") return Reply("taskList", rows.Take(200).Select(Summary));
        if (op == "listPage")
        {
            int offset = (int)req["offset"]!;
            if (offset < 0 || offset > rows.Count) throw new InvalidDataException();
            return Reply("taskPage", new
            {
                offset,
                totalCount = rows.Count,
                hasMore = offset + 200 < rows.Count,
                tasks = rows.Skip(offset).Take(200).Select(Summary)
            });
        }
        JsonNode target = op == "answerQuestion" ? req["target"]! : req;
        var thread = rows.Single(t => Same(t.Id, (string?)target["conversationID"]));
        if (op == "taskDetail") return Reply("taskDetail", Detail(thread));
        var operationID = Guid.Parse((string)req["operationID"]!).ToString();
        bool valid = Active?.Id == thread.Id && Same(Active.Run, (string?)target["runID"]) && !Stopping
            && (reserved || Db.Admit(peer, operationID));
        var pending = Pending;
        bool accepted;
        switch (op)
        {
            case "resolveApproval":
                var decision = req["decision"]!;
                var allow = (bool)decision["allow"]!;
                accepted = valid && pending?.Question == false && Identifier(pending.Id, (string?)req["callID"])
                    && decision["rememberFileScope"] == null && decision["rememberToolScope"] == null
                    && (!allow || (pending.Text.Length <= 8100 && pending.Title.Length <= 500))
                    && pending.Answer.TrySetResult(allow ? "allow" : null);
                return Reply("approval", new { operationID, resolution = accepted ? "accepted" : "notPending" });
            case "answerQuestion":
            case "cancelQuestion":
                var answer = (string?)req["answer"]?["freeText"];
                accepted = valid && pending?.Question == true && Identifier(pending.Id, (string?)target["requestID"])
                    && (op == "cancelQuestion" || (Identifier(pending.Id, (string?)target["questionID"]) &&
                        (int?)target["expectedRevision"] == 1 && !string.IsNullOrWhiteSpace(answer) &&
                        Encoding.UTF8.GetByteCount(answer) <= 8192))
                    && pending.Answer.TrySetResult(op == "cancelQuestion" ? null : answer);
                return Reply("question", new { operationID, accepted, alreadySettled = !accepted });
            case "steer":
                string text = (string)req["text"]!;
                accepted = valid && core != null && pending == null && !string.IsNullOrWhiteSpace(text) && Encoding.UTF8.GetByteCount(text) <= 16384;
                if (accepted) await Steer(text);
                return Reply("steer", new { operationID, accepted, promoted = false });
            case "stop":
                if (valid) Stop();
                return Reply("stop", new { operationID, accepted = valid });
            default: throw new InvalidDataException();
        }
    }
}
