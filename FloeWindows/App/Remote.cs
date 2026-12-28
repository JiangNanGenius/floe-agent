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
        bool live = t.Id == Active?.Id && t.Run == Active.Run;
        return new
        {
            conversationID = t.Id,
            title = Clip(t.Title, 240),
            isRunning = live,
            runID = t.Run,
            phase = live ? (Stopping ? "cancelling" : "running") : "ended",
            stopping = live && Stopping,
            hasPendingQuestion = live && Pending is { Question: true, LocalOnly: false },
            hasPendingApproval = live && Pending is { Question: false, LocalOnly: false },
            updatedAt = Date(t.Updated)
        };
    }
    private const int ApprovalTitleLimit = 500, ApprovalTextLimit = 8100;
    private static (bool Title, bool Text) RemoteApprovalCuts(Prompt p) =>
        (p.Title.Length > ApprovalTitleLimit, p.Text.Length > ApprovalTextLimit);

    private object RemoteApprovalCard(Conversation t, Prompt p)
    {
        var cuts = RemoteApprovalCuts(p);
        var card = new
        {
            conversationID = t.Id,
            runID = t.Run,
            workspaceID = t.Id,
            workspaceName = Path.GetFileName(t.Root),
            callID = p.Id,
            toolName = "windows.action",
            scope = new { local = new { } },
            reason = Clip(p.Title, ApprovalTitleLimit),
            text = Clip(p.Text, ApprovalTextLimit),
            changesState = true,
            canAllow = !cuts.Title && !cuts.Text,
            riskLabels = new[] { "host" },
            rememberToolScopes = Array.Empty<string>(),
            rememberFileScopes = Array.Empty<string>(),
            requestedAt = Date(p.Created)
        };
        if (!cuts.Title && !cuts.Text) return card;

        // Keep the original reason and arguments intact up to the same UTF-16 limits.
        // Only the host can supply this heading. Do not infer clipping from the payload.
        var preview = JsonSerializer.SerializeToNode(card)!.AsObject();
        preview["actionTitle"] = cuts switch
        {
            (true, true) => T("标题和操作内容显示不全，请在电脑上核对后再批准。",
                "Title and request text truncated. Review on the computer before approving."),
            (true, false) => T("标题显示不全，请在电脑上核对后再批准。",
                "Title truncated. Review on the computer before approving."),
            _ => T("操作内容显示不全，请在电脑上核对后再批准。",
                "Request text truncated. Review on the computer before approving.")
        };
        return preview;
    }

    private object Detail(Conversation t, ProjectGrant? grant = null)
    {
        var live = t.Id == Active?.Id && t.Run == Active.Run;
        var p = live && Pending?.LocalOnly != true ? Pending : null;
        bool cursor = grant != null;
        var initial = Db.InitialPrompt(t);
        // Old v1-only threads predate run boundaries. A scoped request must
        // never fall back to another turn or a later local instruction.
        var legacy = !cursor && initial == null ? Db.History(t.Id) : null;
        string output = live ? Answer : Db.RunAnswer(t) ??
            legacy?.LastOrDefault(m => m.Role == "assistant")?.Content ?? "";
        string? prompt = initial ?? legacy?.LastOrDefault(m => m.Role == "user")?.Content;
        var steps = Db.Steps(t, grant, false);
        var activities = steps.Select(s =>
        {
            var label = ToolLabel(s.Tool);
            var state = StepState(s.State, live);
            return new { id = s.Id, toolName = label, state, summary = label + " · " + state };
        }).ToArray();
        var guidance = Db.Steps(t, grant, true).Select(s => new
        {
            id = s.Id,
            text = Delivery(s.State, live) + " · " + s.Text,
            isGuidance = true
        }).ToArray();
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
                awaitingModel = live && !Stopping && p == null && !steps.Any(s => s.State == "running"),
                stopping = live && Stopping,
                toolActivities = activities,
                queuedInputs = guidance
            },
            pendingApproval = p is { Question: false } ? RemoteApprovalCard(t, p) : null,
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
                questions = new[]{new {questionID=p.Id,text=p.Card?.Text ?? Clip(p.Text,500),answerSensitivity="ordinary",
                    options=(p.Card?.Options ?? []).Select(o => new { id=o.Id, label=o.Label, detail=o.Detail }),
                    selectionMode=p.Card?.Multiple == true ? "multiple" : "single",
                    allowsFreeText=p.Card?.Notes ?? true,waitPolicy="required",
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
    internal async Task<JsonObject> HandleRemote(string peer, JsonObject req, ProjectGrant? grant = null)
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
        bool valid = !Recovering && Active?.Mode != "goal" && Active?.Id == thread.Id && Same(Active.Run, (string?)target["runID"]) && !Stopping
            && (grant != null || Db.Admit(peer, operationID));
        if (valid && thread.Run != null && Db.WebConversation(thread.Id, thread.Run) != null)
            valid = false;
        var pending = Pending;
        bool accepted;
        switch (op)
        {
            case "resolveApproval":
                var decision = req["decision"]!;
                var allow = (bool)decision["allow"]!;
                accepted = valid && pending is { Question: false, LocalOnly: false } && Identifier(pending.Id, (string?)req["callID"])
                    && decision["rememberFileScope"] == null && decision["rememberToolScope"] == null
                    && (!allow || RemoteApprovalCuts(pending) == (false, false))
                    && pending.Answer.TrySetResult(allow ? "allow" : null);
                return Reply("approval", new { operationID, resolution = accepted ? "accepted" : "notPending" });
            case "answerQuestion":
            case "cancelQuestion":
                var answer = op == "answerQuestion" ? QuestionCard.DeviceAnswer(pending?.Card, req["answer"]) : null;
                accepted = valid && pending?.Question == true && Identifier(pending.Id, (string?)target["requestID"])
                    && (op == "cancelQuestion" || (Identifier(pending.Id, (string?)target["questionID"]) &&
                        (int?)target["expectedRevision"] == 1 && answer != null))
                    && pending.Answer.TrySetResult(op == "cancelQuestion" ? null : answer);
                return Reply("question", new { operationID, accepted, alreadySettled = !accepted });
            case "steer":
                string text = (string)req["text"]!;
                accepted = valid && core != null && pending == null && !string.IsNullOrWhiteSpace(text) && Encoding.UTF8.GetByteCount(text) <= 16384;
                string? queuedInputID = accepted ? operationID.ToUpperInvariant() : null;
                if (accepted) await Steer(text, queuedInputID, grant);
                return Reply("steer", new { operationID, accepted, queuedInputID, promoted = false });
            case "stop":
                if (valid) Stop();
                return Reply("stop", new { operationID, accepted = valid });
            default: throw new InvalidDataException();
        }
    }
}
