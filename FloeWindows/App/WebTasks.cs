// SPDX-License-Identifier: MPL-2.0
using System.Text;
using System.Text.Json.Nodes;

namespace Floe.Windows;

// This scope is created by turning on the desktop switch. It has no root,
// paired device, file grant, extensions, network tools or shell. A fresh
// listener never imports records from a previous activation.
internal sealed class WebTasks(Runtime runtime)
{
    private sealed record Entry(string Id, string Run, string Title, string Prompt);
    private readonly string project = Store.Uuid();
    private readonly Dictionary<string, Entry> entries = [];
    private readonly Dictionary<string, (string Path, Entry Task)> operations = [];
    private string T(string zh, string en) => runtime.Settings.T(zh, en);

    private static string Field(JsonObject body, string key, int limit)
    {
        if (body[key] is not JsonValue node || !node.TryGetValue<string>(out var text) ||
            string.IsNullOrWhiteSpace(text) || text.Contains('\0') || Encoding.UTF8.GetByteCount(text) > limit)
            throw new WebError(400, "Invalid request");
        return text;
    }

    private Conversation? Current(Entry entry) => runtime.Db.WebConversation(entry.Id, entry.Run);
    private object Snapshot(Entry entry, Conversation t, bool summary = false)
    {
        bool live = runtime.Active?.Id == entry.Id && runtime.Active.Run == entry.Run;
        var status = live ? runtime.Pending != null ? "waiting" : "running" : t.Outcome switch
        {
            "completed" or "cancelled" or "interrupted" => t.Outcome,
            _ => "failed"
        };
        string output = summary ? "" : live ? runtime.Answer : runtime.Db.RunAnswer(t) ?? "";
        const int max = 65536;
        var answer = output.Length <= max ? output : output[..(char.IsHighSurrogate(output[max - 1]) ? max - 1 : max)] +
            T("\n…请在桌面查看完整回答。", "\n…See the full answer on the desktop.");
        return new { id = entry.Id, projectID = project, title = entry.Title, status,
            prompt = summary ? "" : entry.Prompt, answer, canStop = live && !runtime.Stopping };
    }

    internal object Request(string path, JsonObject? body)
    {
        if (body == null && path == "/api/state")
        {
            var tasks = new List<object>();
            foreach (var entry in entries.Values.Reverse())
                if (Current(entry) is { } t) tasks.Add(Snapshot(entry, t, true));
            return new { device = Environment.MachineName, platform = "windows",
                projects = new[] { new { id = project, name = T("独立对话", "Independent chat") } }, tasks,
                notice = runtime.Settings.Current() == null ? T("请先在桌面配置模型。", "Set up a model on the desktop first.") : null };
        }
        const string prefix = "/api/tasks/";
        bool create = path == "/api/tasks" && body != null;
        Entry? target = null;
        if (!create)
        {
            var suffix = body == null ? "" : "/stop";
            if (!path.StartsWith(prefix, StringComparison.Ordinal) || !path.EndsWith(suffix, StringComparison.Ordinal) ||
                path.Length != prefix.Length + 36 + suffix.Length ||
                !entries.TryGetValue(path.Substring(prefix.Length, 36), out target))
                throw new WebError(404, "Task unavailable");
            if (body == null) return Snapshot(target, Current(target) ?? throw new WebError(403, "Task unavailable"));
        }
        if (body == null || body.Count != (create ? 3 : 1) ||
            !Guid.TryParseExact(Field(body, "operationID", 36), "D", out var uuid) || uuid == Guid.Empty)
            throw new WebError(400, "Invalid request");
        string op = uuid.ToString("D");
        if (create && Field(body, "projectID", 64) != project) throw new WebError(403, "Project unavailable");
        string text = create ? Field(body, "text", 16384) : "";
        if (operations.TryGetValue(op, out var saved))
        {
            if (saved.Path != path || create && saved.Task.Prompt != text) throw new WebError(409, "Operation conflict");
            return Snapshot(saved.Task, Current(saved.Task) ?? throw new WebError(403, "Task unavailable"));
        }
        if (create)
        {
            if (runtime.Settings.Current() == null) throw new WebError(409, T("请先在桌面配置模型。", "Configure a model on the desktop."));
            if (runtime.Active != null || runtime.Installing) throw new WebError(409, T("电脑正忙，请稍后再试。", "Computer busy. Try again later."));
            if (entries.Count >= 100) throw new WebError(429, "Session limit reached");
            var title = text.Trim().Split('\n')[0].Trim();
            if (title.Length > 56) title = title[..(char.IsHighSurrogate(title[55]) ? 55 : 56)];
            target = new(Store.Uuid(), Store.Uuid(), title, text);
            runtime.StartWeb(new Conversation(target.Id, title, "", "chat", Store.Now), text, target.Run, op);
            entries.Add(target.Id, target);
        }
        else
        {
            if (Current(target!) == null) throw new WebError(403, "Task unavailable");
            if (runtime.Active?.Id != target!.Id || runtime.Active.Run != target.Run || runtime.Stopping)
                throw new WebError(409, "Task is not running");
            if (!runtime.Db.Admit("local-web", op)) throw new WebError(409, "Operation conflict");
            runtime.Stop();
        }
        operations[op] = (path, target);
        return Snapshot(target, Current(target) ?? throw new WebError(403, "Task unavailable"));
    }
}

internal sealed partial class Runtime
{
    internal LocalWeb? Web { get; private set; }
    internal async Task SetWeb(bool enabled)
    {
        if (enabled)
        {
            if (Web != null) return;
            var service = new LocalWeb(this);
            Web = service;
            try { await service.Start(); }
            catch { if (Web == service) Web = null; throw; }
        }
        else if (Web is { } old)
        {
            Web = null;
            await old.DisposeAsync();
        }
    }

    internal void StartWeb(Conversation t, string text, string run, string operation)
    {
        OwnedRun = Run(t, new Message("user", text), run, webOperation: operation);
        if (OwnedRun.IsFaulted) OwnedRun.GetAwaiter().GetResult();
    }
}

internal sealed partial class Store
{
    internal Conversation? WebConversation(string id, string run)
    {
        using var c = Cmd("""
            SELECT t.title,t.updated,t.outcome FROM threads t JOIN web_runs w ON w.owner=t.id AND w.run=t.run
            WHERE t.id=@p0 AND t.run=@p1 AND t.mode='chat' AND t.root=''
            """, id, run);
        using var r = c.ExecuteReader();
        return r.Read() ? new Conversation(id, r.GetString(0), "", "chat", r.GetInt64(1), run, r.GetString(2)) : null;
    }
}
