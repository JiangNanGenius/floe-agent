// SPDX-License-Identifier: MPL-2.0
using System.Text;
using System.Text.Json.Nodes;

namespace Floe.Windows;

// A fresh listener never imports grants or tasks from a previous activation.
internal sealed class WebTasks(Runtime runtime)
{
    private sealed record Entry(string Id, string Run, string Title, string Prompt, string Operation, WebProject? Grant);
    private readonly Dictionary<string, WebProject> grants = new(WorkspaceFolder.Paths);
    internal bool Owns(WebProject grant) => grants.GetValueOrDefault(grant.Root) == grant && grant.Current(runtime.Db);

    private void Revoke(WebProject grant)
    {
        grant.Revoke();
        grants.Remove(grant.Root);
        if (runtime.Active is { } active && entries.TryGetValue(active.Id, out var entry) &&
            entry.Grant == grant && entry.Run == active.Run) runtime.Stop();
    }

    internal WebProject? Access(string root)
    {
        if (!grants.TryGetValue(root, out var grant)) return null;
        if (grant.Current(runtime.Db)) return grant;
        Revoke(grant);
        return null;
    }

    internal bool Change(string root, long? stamp, WebProject? expected, bool enabled, bool files)
    {
        if (runtime.Web?.Tasks != this || Access(root) != expected || stamp == null ||
            runtime.Db.WebStamp(root) != stamp) return false;
        if (expected != null) Revoke(expected);
        if (enabled) grants[root] = new(root, stamp.Value, files);
        return true;
    }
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

    private Conversation? Current(Entry entry) =>
        (entry.Grant == null || Owns(entry.Grant)) &&
        runtime.Db.WebRunMatches(entry.Id, entry.Run, entry.Operation, entry.Grant)
            ? runtime.Db.WebConversation(entry.Id, entry.Run) : null;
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
        return new { id = entry.Id, projectID = entry.Grant?.Id ?? project, title = entry.Title, status,
            prompt = summary ? "" : entry.Prompt, answer, canStop = live && !runtime.Stopping };
    }

    internal Dictionary<string, string> PublicNames()
    {
        var result = new Dictionary<string, string>(WorkspaceFolder.Paths);
        foreach (var root in grants.Keys.ToArray())
        {
            if (Access(root) == null) continue;
            var label = runtime.Db.WorkspaceName(root);
            result[root] = string.IsNullOrWhiteSpace(label) || label.Any(char.IsControl) ||
                label.IndexOfAny(['/', '\\', ':']) >= 0 ? Path.GetFileName(root) : label;
        }
        // A parent directory can identify the account. Only number shared duplicates.
        var used = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { T("独立对话", "Independent chat") };
        foreach (var group in result.GroupBy(x => x.Value, StringComparer.OrdinalIgnoreCase).OrderBy(g => g.Count()).ToArray())
        {
            int n = 0;
            foreach (var item in group.OrderBy(x => x.Key, WorkspaceFolder.Paths))
            {
                if (group.Count() == 1 && used.Add(item.Value)) continue;
                string numbered;
                do { numbered = $"{++n} · {item.Value}"; } while (!used.Add(numbered));
                result[item.Key] = numbered;
            }
        }
        return result;
    }

    internal object Request(string path, JsonObject? body)
    {
        if (body == null && path == "/api/state")
        {
            var projects = new List<object> { new { id = project, name = T("独立对话", "Independent chat") } };
            if (grants.Count != 0)
            {
                var names = PublicNames();
                foreach (var root in grants.Keys.ToArray())
                    if (Access(root) is { } item && names.TryGetValue(root, out var name))
                        projects.Add(new { id = item.Id, name });
            }
            var tasks = new List<object>();
            foreach (var entry in entries.Values.Reverse())
                if (Current(entry) is { } t) tasks.Add(Snapshot(entry, t, true));
            return new { device = Environment.MachineName, platform = "windows",
                projects, tasks,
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
        var requested = create ? Field(body, "projectID", 64) : project;
        WebProject? grant = null;
        if (requested != project)
        {
            grant = grants.Values.FirstOrDefault(g => g.Id == requested);
            if (grant == null || Access(grant.Root) != grant) throw new WebError(403, "Project unavailable");
        }
        string text = create ? Field(body, "text", 16384) : "";
        if (operations.TryGetValue(op, out var saved))
        {
            if (saved.Path != path || create && (saved.Task.Prompt != text || saved.Task.Grant != grant)) throw new WebError(409, "Operation conflict");
            return Snapshot(saved.Task, Current(saved.Task) ?? throw new WebError(403, "Task unavailable"));
        }
        if (create)
        {
            if (runtime.Settings.Current() == null) throw new WebError(409, T("请先在桌面配置模型。", "Configure a model on the desktop."));
            if (runtime.Active != null || runtime.Installing) throw new WebError(409, T("电脑正忙，请稍后再试。", "Computer busy. Try again later."));
            if (entries.Count >= 100) throw new WebError(429, "Session limit reached");
            var title = text.Trim().Split('\n')[0].Trim();
            if (title.Length > 56) title = title[..(char.IsHighSurrogate(title[55]) ? 55 : 56)];
            target = new(Store.Uuid(), Store.Uuid(), title, text, op, grant);
            runtime.StartWeb(new Conversation(target.Id, title, grant?.Root ?? "", grant?.Files == true ? "agent" : "chat",
                Store.Now), text, target.Run, op, grant);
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

    internal void StartWeb(Conversation t, string text, string run, string operation, WebProject? grant)
    {
        OwnedRun = Run(t, new Message("user", text), run, webOperation: operation, webProject: grant);
        if (OwnedRun.IsFaulted) OwnedRun.GetAwaiter().GetResult();
    }
}

internal sealed partial class Store
{
    internal Conversation? WebConversation(string id, string run)
    {
        using var c = Cmd("""
            SELECT t.title,t.updated,t.outcome,t.root,t.mode FROM threads t JOIN web_runs w ON w.owner=t.id AND w.run=t.run
            WHERE t.id=@p0 AND t.run=@p1
            """, id, run);
        using var r = c.ExecuteReader();
        return r.Read() ? new Conversation(id, r.GetString(0), r.GetString(3), r.GetString(4), r.GetInt64(1), run, r.GetString(2)) : null;
    }
}
