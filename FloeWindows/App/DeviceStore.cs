// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Link;
using Microsoft.Data.Sqlite;
using Floe.Windows.Host;
using System.Text.Json.Nodes;

namespace Floe.Windows;

internal sealed record ProjectGrant(string Peer, string Project, string Id, string Root, long Stamp, bool Files)
{
    internal string Name => Path.GetFileName(Root);
    internal static long RootStamp(string root)
    {
        if (!Path.IsPathFullyQualified(root) || root.StartsWith(@"\\") ||
            Path.GetPathRoot(root) == root || !Directory.Exists(root))
            throw new DeviceFailure("notShared");
        for (var d = new DirectoryInfo(root); d != null; d = d.Parent)
            if ((d.Attributes & FileAttributes.ReparsePoint) != 0) throw new DeviceFailure("notShared");
        return Directory.GetCreationTimeUtc(root).Ticks;
    }
    internal bool Current()
    {
        try { return Stamp == RootStamp(Root); }
        catch (Exception e) when (e is DeviceFailure or IOException or UnauthorizedAccessException) { return false; }
    }
}

internal sealed partial class Store
{
    internal static string Uuid() => Guid.NewGuid().ToString("D").ToUpperInvariant();

    internal bool Owns(Conversation t, ProjectGrant grant)
    {
        using var c = Cmd("SELECT 1 FROM device_owners WHERE owner=@p0 AND run=@p1 AND peer=@p2 AND project=@p3",
            t.Id, t.Run, grant.Peer, grant.Project);
        return c.ExecuteScalar() != null;
    }

    internal bool Authorized(ProjectGrant g) =>
        g.Current() && Grants(g.Peer).Any(current => current == g);

    internal void StartRun(Conversation t, Message prompt, ProjectGrant? source, string? creation = null, string? webOperation = null, ComposerDraft? consumedDraft = null, PlanReview? plan = null, GoalTurn? goal = null, WebProject? webProject = null,
        bool localEditor = false, RunEffort? effort = null, Action<bool>? goalReceipt = null)
    {
        if (goalReceipt != null && goal is not { Previous: null, Verify: false })
            throw new InvalidOperationException();
        bool committing = false;
        try { Exec("BEGIN IMMEDIATE"); }
        catch (SqliteException e) when (goalReceipt != null && e.SqliteErrorCode is 5 or 6)
        {
            // SQLITE_BUSY / SQLITE_LOCKED at BEGIN cannot have consumed the draft.
            goalReceipt(false);
            throw;
        }
        try
        {
            if (goal != null && (source != null || creation != null || webOperation != null || plan != null))
                throw new InvalidOperationException();
            if (webProject != null && webOperation == null) throw new UnauthorizedAccessException();
            if (webOperation != null)
            {
                if (source != null || creation != null || webProject != null && (!IsNewReviewOwner(t) ||
                    !webProject.Current(this) || webProject.Root != t.Root ||
                    t.Mode != (webProject.Files ? "agent" : "chat"))) throw new UnauthorizedAccessException();
            }
            AdmitGoal(t, goal);
            if (plan != null)
            {
                if (source != null || creation != null || webOperation != null || consumedDraft != null)
                    throw new InvalidOperationException();
                AdmitProposal(t, plan);
            }
            Exec("UPDATE plan_reviews SET state='superseded' WHERE owner=@p0 AND state IN ('pending','confirmed')", t.Id);
            bool newChat = effort != null && t.Mode == "chat" && IsNewReviewOwner(t);
            bool adopt = source == null && webOperation == null && (t.Mode is "agent" or "plan" or "goal") && t.Root.Length != 0 &&
                IsNewReviewOwner(t);
            var policy = adopt ? ReviewPolicy(null,t.Root) : null;
            Put(t);
            BindRunEffort(t,newChat,effort);
            if (goal != null) SaveGoal(t, goal);
            if (policy.HasValue)
            {
                ChoosePolicy(t.Id,t.Root,policy.Value);
                ClearReview(ReviewSlot(null,t.Root));
            }
            // A host-initiated check is an activity, not another instruction from the user.
            Append(t.Id, goal?.Verify == true ? new("activity", "goal.verify") : prompt);
            Exec("INSERT INTO device_runs VALUES(@p0,@p1,last_insert_rowid())", t.Id, t.Run);
            if (webOperation != null)
            {
                if (!Admit("local-web", webOperation)) throw new WebError(409, "Operation conflict");
                Exec("INSERT INTO web_runs VALUES(@p0,@p1)", t.Id, t.Run);
                Exec("INSERT INTO web_bindings VALUES(@p0,@p1,@p2,@p3,@p4,@p5,@p6)", t.Id, t.Run,
                    webOperation, webProject?.Id ?? "", t.Root, webProject?.Stamp ?? 0, webProject?.Files == true ? 1 : 0);
            }
            if (source != null) RecordOrigin(t, source, creation);
            else if (webOperation == null) RecordInspectorStart(t);
            Exec("DELETE FROM local_prompt_sources WHERE owner=@p0", t.Id);
            if (localEditor && source == null && creation == null && webOperation == null && webProject == null &&
                consumedDraft != null && plan == null && goal == null)
                BindPromptSource(t, prompt);
            if (consumedDraft != null)
            {
                if (source != null || webOperation != null ||
                    (consumedDraft.Slot != ComposerDraft.Home && consumedDraft.Slot != t.Id))
                    throw new InvalidOperationException();
                WriteDraft(consumedDraft);
            }
            committing = true;
            Exec("COMMIT");
        }
        catch
        {
            try { Exec("ROLLBACK"); }
            catch
            {
                // A lost COMMIT reply cannot be resolved from the writer's own uncommitted view.
                if (!committing || goalReceipt == null || goal == null || !CommittedGoal(t, goal)) throw;
                goalReceipt(true);
                // No model request has started yet. Only the current owner may continue this first call.
                if (PlanStamp(t.Root) != goal.Stamp || !CanControlGoal(t.Id)) throw;
                return;
            }
            // Only a proven rollback of this new owner permits another explicit attempt.
            if (goalReceipt != null && IsNewReviewOwner(t)) goalReceipt(false);
            throw;
        }
        goalReceipt?.Invoke(true);
    }

    internal bool DeviceStartPending(Conversation task)
    {
        using var command = Cmd("SELECT 1 FROM threads WHERE id=@p0 AND run=@p1 AND outcome='running'",
            task.Id, task.Run);
        return command.ExecuteScalar() != null;
    }

    // StartRun has already committed the receipt. Only close that exact, not-yet-started
    // device run. Retain local history even if the grant was withdrawn during refresh.
    internal bool FailDeviceRefresh(Conversation task, string reason)
    {
        bool closed = false;
        ScheduleTransaction(() =>
        {
            closed = Exec("""
                UPDATE threads SET outcome='failed',updated=@p2
                WHERE id=@p0 AND run=@p1 AND outcome='running'
                  AND EXISTS(SELECT 1 FROM device_origins WHERE owner=@p0 AND run=@p1)
                """, task.Id, task.Run, task.Updated) == 1;
            if (closed) Append(task.Id, new("error", reason));
        });
        return closed;
    }

    private bool CommittedGoal(Conversation task, GoalTurn turn)
    {
        using var read = new SqliteConnection(new SqliteConnectionStringBuilder
        {
            DataSource = Path.Combine(DirectoryPath, "desktop.sqlite"), Mode = SqliteOpenMode.ReadOnly,
            Pooling = false, DefaultTimeout = 1
        }.ToString());
        read.Open();
        using var cmd = read.CreateCommand();
        cmd.CommandText = """
            SELECT 1 FROM threads t
            JOIN local_goals g ON g.owner=t.id AND g.root=t.root AND g.run=t.run
            JOIN device_runs r ON r.owner=t.id AND r.run=t.run
            JOIN messages m ON m.seq=r.first_seq AND m.owner=t.id AND m.role='user'
            WHERE t.id=$id AND t.root=$root AND t.run=$run AND t.mode='goal'
                AND g.stamp=$stamp AND g.revision=1 AND g.state='working'
                AND t.outcome='running' AND g.objective=$objective AND g.criteria=$criteria
            """;
        cmd.Parameters.AddWithValue("$id", task.Id);
        cmd.Parameters.AddWithValue("$root", task.Root);
        cmd.Parameters.AddWithValue("$run", task.Run!);
        cmd.Parameters.AddWithValue("$stamp", turn.Stamp);
        cmd.Parameters.AddWithValue("$objective", turn.Spec.Objective);
        cmd.Parameters.AddWithValue("$criteria", turn.Spec.Criteria);
        return cmd.ExecuteScalar() != null;
    }

    // Older desktop profiles have no run boundaries. Do not return their
    // previous assistant message as a result of a later, failed run.
    internal string? RunAnswer(Conversation t)
    {
        if (t.Outcome != "completed" || t.Run == null) return null;
        using var c = Cmd("""
            SELECT content FROM messages m JOIN device_runs r ON m.owner=r.owner
            WHERE m.owner=@p0 AND r.run=@p1 AND m.seq>r.first_seq AND m.role='assistant'
            AND NOT EXISTS(SELECT 1 FROM device_runs newer WHERE newer.owner=r.owner AND newer.first_seq>r.first_seq)
            ORDER BY m.seq DESC LIMIT 1
            """, t.Id, t.Run);
        return c.ExecuteScalar() as string;
    }

    internal List<ProjectGrant> Grants(string peer)
    {
        using var cmd = Cmd("SELECT * FROM device_grants WHERE peer=@p0 ORDER BY root LIMIT 512", peer);
        using var r = cmd.ExecuteReader();
        List<ProjectGrant> items = [];
        while (r.Read()) items.Add(new(peer, r.GetString(1), r.GetString(2), r.GetString(3), r.GetInt64(4), r.GetBoolean(5)));
        return items;
    }
    internal ProjectGrant Grant(string peer, string path, bool files)
    {
        var root = new WorkspaceGuard(path).Root;
        long stamp = ProjectGrant.RootStamp(root);
        var all = Grants(peer);
        var prior = all.FirstOrDefault(x => StringComparer.OrdinalIgnoreCase.Equals(x.Root, root));
        if (prior == null && all.Count >= 512) throw new DeviceFailure("tooLarge");
        var grant = new ProjectGrant(peer, prior?.Project ?? Uuid(), Uuid(), root, stamp, files);
        Exec("BEGIN IMMEDIATE");
        try
        {
            if (prior != null) Withdraw(peer, prior.Project);
            Exec("INSERT INTO device_grants VALUES(@p0,@p1,@p2,@p3,@p4,@p5)",
                peer, grant.Project, grant.Id, root, stamp, files);
            Exec("COMMIT");
            return grant;
        }
        catch { Exec("ROLLBACK"); throw; }
    }
    internal void Withdraw(string peer, string? project = null) =>
        Exec("DELETE FROM device_grants WHERE peer=@p0 AND (@p1 IS NULL OR project=@p1)", peer, project);

    internal JsonObject? Receipt(ProjectGrant g, string id, string? fingerprint)
    {
        using var c = Cmd("SELECT project,grant_id,fingerprint,reply FROM device_receipts WHERE peer=@p0 AND op=@p1", g.Peer, id);
        using var r = c.ExecuteReader();
        if (!r.Read()) return null;
        if (r.GetString(0) != g.Project || r.GetString(1) != g.Id ||
            fingerprint != null && r.GetString(2) != fingerprint) throw new DeviceFailure("conflict");
        return ReadReceipt(id, r.IsDBNull(3) ? null : r.GetString(3));
    }

    // A damaged or partial legacy receipt is not proof that an operation
    // never ran. Preserve its tombstone and report uncertainty to both UIs.
    private static JsonObject ReadReceipt(string id, string? json)
    {
        try
        {
            if (json != null && JsonNode.Parse(json, documentOptions: new() { AllowDuplicateProperties = false }) is JsonObject data
                && DeviceProtocol.Id(data, "operationID") == id)
            {
                if ((string?)data["state"] == "rejected") return data;
                if ((string?)data["state"] == "accepted" && data.ContainsKey("planID"))
                {
                    if (data.Count != 3) throw new InvalidOperationException();
                    DeviceProtocol.Id(data, "planID");
                    return data;
                }
                if ((string?)data["state"] is "accepted" or "pending")
                {
                    if (data["conversationID"] != null || (string?)data["state"] == "accepted")
                        DeviceProtocol.Id(data, "conversationID");
                    if (data["runID"] != null) DeviceProtocol.Id(data, "runID");
                    return data;
                }
            }
        }
        catch (Exception e) when (e is System.Text.Json.JsonException or InvalidOperationException or Floe.Windows.Link.DeviceFailure) { }
        return new JsonObject { ["state"] = "pending", ["operationID"] = id };
    }

    internal void Reserve(ProjectGrant g, string id, string fingerprint, Conversation? target = null)
    {
        // Both protocols share the operation tombstone. Keep it on revocation,
        // while deleting the grant-specific receipt and any response body.
        Exec("BEGIN IMMEDIATE");
        try
        {
            if (!Admit(g.Peer, id.ToLowerInvariant())) throw new DeviceFailure("conflict");
            var pending = new JsonObject { ["state"] = "pending", ["operationID"] = id };
            if (target != null)
            {
                pending["conversationID"] = target.Id;
                pending["runID"] = target.Run;
            }
            Exec("INSERT INTO device_receipts VALUES(@p0,@p1,@p2,@p3,@p4,@p5)",
                g.Peer, id, g.Project, g.Id, fingerprint, pending.ToJsonString());
            Exec("COMMIT");
        }
        catch { Exec("ROLLBACK"); throw; }
    }
    internal void Finish(ProjectGrant g, string id, JsonObject receipt)
    {
        if (Exec("UPDATE device_receipts SET reply=@p0 WHERE peer=@p1 AND op=@p2 AND grant_id=@p3",
            receipt.ToJsonString(), g.Peer, id, g.Id) != 1) throw new DeviceFailure("notShared");
    }
}
