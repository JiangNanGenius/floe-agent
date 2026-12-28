// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Link;
using System.Text.Json.Nodes;

namespace Floe.Windows;

internal sealed record FollowUp(string Id, string GrantId, string Folder, string Kind, bool Once,
    int Revision, string State, long? Next, string? Baseline, string? Binding);
internal sealed record FollowUpCheck(long At, string Outcome, string? Draft);
internal sealed record FollowUpClaim(FollowUp Plan, long Check);

internal sealed partial class Store
{
    private void InitializeFollowUps()
    {
        // Ownership cascades only from the exact file grant. Operation tombstones
        // intentionally outlive it. No thread, model, tool or global control grant.
        Exec("""
            CREATE TABLE IF NOT EXISTS follow_ups(
                id TEXT PRIMARY KEY,grant_id TEXT NOT NULL REFERENCES device_grants(grant_id) ON DELETE CASCADE,
                folder TEXT NOT NULL,kind TEXT NOT NULL,once_only INTEGER NOT NULL,
                revision INTEGER NOT NULL,state TEXT NOT NULL,due INTEGER,baseline TEXT);
            CREATE TABLE IF NOT EXISTS follow_directories(
                plan TEXT PRIMARY KEY REFERENCES follow_ups(id) ON DELETE CASCADE, binding TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS follow_ups_due ON follow_ups(state,due);
            CREATE TABLE IF NOT EXISTS follow_checks(
                seq INTEGER PRIMARY KEY,plan TEXT NOT NULL REFERENCES follow_ups(id) ON DELETE CASCADE,
                at INTEGER NOT NULL,outcome TEXT NOT NULL,draft TEXT);
            CREATE INDEX IF NOT EXISTS follow_history ON follow_checks(plan,seq);
            CREATE TRIGGER IF NOT EXISTS trim_follow_checks AFTER INSERT ON follow_checks
            BEGIN
                DELETE FROM follow_checks WHERE plan=NEW.plan AND seq NOT IN
                    (SELECT seq FROM follow_checks WHERE plan=NEW.plan ORDER BY seq DESC LIMIT 7);
            END;
            """);
        ScheduleTransaction(() =>
        {
            // Never enroll today's directory on behalf of an older plan. Keep all prior drafts.
            Exec("""
                INSERT INTO follow_directories(plan,binding)
                SELECT id,'' FROM follow_ups WHERE state IN ('active','paused')
                  AND NOT EXISTS (SELECT 1 FROM follow_directories WHERE plan=follow_ups.id);
                UPDATE follow_ups SET state='stopped',due=NULL,revision=revision+1
                  WHERE state IN ('active','paused') AND id IN (SELECT plan FROM follow_directories WHERE binding='');
                """);
            Exec("""
                UPDATE follow_ups SET state='stopped',due=NULL WHERE once_only=1
                    AND id IN (SELECT plan FROM follow_checks WHERE outcome='checking')
                """);
            Exec("UPDATE follow_checks SET outcome='failed' WHERE outcome='checking'");
        });
    }

    internal List<FollowUp> FollowUps(string? id = null, long? through = null)
    {
        using var cmd = Cmd("""
            SELECT id,grant_id,folder,kind,once_only,revision,state,due,baseline,
                (SELECT binding FROM follow_directories WHERE plan=follow_ups.id) FROM follow_ups
            WHERE (@p0 IS NULL OR id=@p0) AND (@p1 IS NULL OR (state='active' AND due<=@p1))
            ORDER BY due IS NULL,due,rowid DESC
            """, id, through);
        using var r = cmd.ExecuteReader();
        List<FollowUp> plans = [];
        while (r.Read())
            plans.Add(new(r.GetString(0), r.GetString(1), r.GetString(2), r.GetString(3), r.GetBoolean(4),
                r.GetInt32(5), r.GetString(6), r.IsDBNull(7) ? null : r.GetInt64(7), r.IsDBNull(8) ? null : r.GetString(8),
                r.IsDBNull(9) ? null : r.GetString(9)));
        return plans;
    }

    internal List<FollowUpCheck> FollowUpHistory(string plan)
    {
        using var cmd = Cmd("""
            SELECT at,outcome,draft FROM follow_checks WHERE plan=@p0 AND outcome<>'checking' ORDER BY at,seq
            """, plan);
        using var r = cmd.ExecuteReader();
        List<FollowUpCheck> result = [];
        while (r.Read()) result.Add(new(r.GetInt64(0), r.GetString(1), r.IsDBNull(2) ? null : r.GetString(2)));
        return result;
    }

    internal ProjectGrant? FollowUpGrant(FollowUp plan)
    {
        using var cmd = Cmd("SELECT peer,project,grant_id,root,stamp,files FROM device_grants WHERE grant_id=@p0 AND files=1", plan.GrantId);
        using var r = cmd.ExecuteReader();
        return r.Read() ? new(r.GetString(0), r.GetString(1), r.GetString(2), r.GetString(3), r.GetInt64(4), true) : null;
    }

    internal FollowUp SharedFollowUp(ProjectGrant g, string id)
    {
        var plan = FollowUps(id).SingleOrDefault();
        if (!g.Files || plan == null || plan.GrantId != g.Id || !Authorized(g)) throw new DeviceFailure("notShared");
        return plan;
    }

    // Reserve the operation, mutate the schedule and record acceptance atomically.
    internal JsonObject MutateFollowUp(ProjectGrant grant, JsonObject request, string fingerprint, long now)
    {
        string op = (string)request["operationID"]!;
        string plan = (string?)request["planID"] ?? op;
        string key = "";
        using var resume = (string?)request["operation"] == "followControl" && (string?)request["action"] == "resume"
            ? PinResume(grant, SharedFollowUp(grant, plan), (int)request["revision"]!) : null;
        using var binding = (string?)request["operation"] == "followStart"
            ? Runtime.BindFollowFolder(grant, (string)request["folder"]!, out key) : null;
        var receipt = new JsonObject { ["operationID"] = op, ["state"] = "accepted", ["planID"] = plan };
        ScheduleTransaction(() =>
        {
            if (!grant.Files || !Authorized(grant)) throw new DeviceFailure("notShared");
            if (!Admit(grant.Peer, op.ToLowerInvariant())) throw new DeviceFailure("conflict");
            if ((string?)request["operation"] == "followStart")
            {
                string folder = (string)request["folder"]!, kind = (string)request["kind"]!;
                bool once = (bool?)request["once"] ?? false;
                var existing = FollowUps();
                if (existing.Any(p => p.Id == plan || p.GrantId == grant.Id && p.State != "stopped" &&
                    WorkspaceFolder.Paths.Equals(folder, p.Folder) && p.Kind == kind))
                    throw new DeviceFailure("conflict");
                if (existing.Count(p => p.GrantId == grant.Id && p.State != "stopped") >= 64)
                    throw new DeviceFailure("tooLarge");
                Exec("INSERT INTO follow_ups VALUES(@p0,@p1,@p2,@p3,@p4,1,'active',@p5,NULL)",
                    plan, grant.Id, folder, kind, once, now);
                Exec("INSERT INTO follow_directories(plan,binding) VALUES(@p0,@p1)", plan, key);
            }
            else
            {
                var prior = SharedFollowUp(grant, plan);
                if (prior.Revision != (int)request["revision"]!) throw new DeviceFailure("conflict");
                ChangeFollowUp(prior, (string)request["action"]!, now);
            }
            Exec("INSERT INTO device_receipts VALUES(@p0,@p1,@p2,@p3,@p4,@p5)",
                grant.Peer, op, grant.Project, grant.Id, fingerprint, receipt.ToJsonString());
        });
        return receipt;
    }

    // Only a remote resume denied for the bound child reaches this transaction.
    // Commit the tombstone and the minimal receipt together before reporting conflict.
    internal void RejectFolderResume(ProjectGrant grant, FollowUp plan, string operation, string fingerprint)
    {
        ScheduleTransaction(() =>
        {
            var current = SharedFollowUp(grant, plan.Id);
            if (current != plan || current.State != "paused" || current.Once ||
                !Admit(grant.Peer, operation.ToLowerInvariant())) throw new DeviceFailure("conflict");
            var receipt = new JsonObject { ["operationID"] = operation, ["state"] = "rejected" };
            if (Exec("INSERT INTO device_receipts VALUES(@p0,@p1,@p2,@p3,@p4,@p5)",
                grant.Peer, operation, grant.Project, grant.Id, fingerprint, receipt.ToJsonString()) != 1)
                throw new InvalidOperationException("Follow-up receipt was not recorded.");
        });
    }

    private static IDisposable PinResume(ProjectGrant grant, FollowUp plan, int revision)
    {
        if (plan.State != "paused" || plan.Revision != revision) throw new DeviceFailure("conflict");
        return Runtime.PinFollowFolder(grant, plan) ?? throw new DeviceFailure("notShared");
    }

    internal void SetLocalFollowUpPaused(FollowUp plan, ProjectGrant grant, bool pause)
    {
        using var resume = pause ? null : PinResume(grant, SharedFollowUp(grant, plan.Id), plan.Revision);
        ScheduleTransaction(() =>
        {
            var current = SharedFollowUp(grant, plan.Id);
            // A check can advance the due time and baseline without changing the plan.
            if (current != (plan with { Next = current.Next, Baseline = current.Baseline }))
                throw new DeviceFailure("conflict");
            ChangeFollowUp(current, pause ? "pause" : "resume", Now / 1000);
        });
    }

    internal void StopLocalFollowUp(FollowUp plan) =>
        ScheduleTransaction(() => ChangeFollowUp(plan, "stop", 0));

    internal void RetireFollowFolder(FollowUp plan) => ScheduleTransaction(() =>
    {
        ChangeFollowUp(plan, "stop", 0);
        Exec("INSERT OR REPLACE INTO follow_directories(plan,binding) VALUES(@p0,'')", plan.Id);
    });

    private void ChangeFollowUp(FollowUp plan, string action, long now)
    {
        string state = (action, plan.State) switch
        {
            ("pause", "active") when !plan.Once => "paused",
            ("resume", "paused") when !plan.Once => "active",
            ("stop", "active" or "paused") => "stopped",
            _ => throw new DeviceFailure("conflict")
        };
        if (Exec("""
            UPDATE follow_ups SET state=@p0,due=@p1,revision=revision+1
            WHERE id=@p2 AND revision=@p3 AND state=@p4 AND grant_id=@p5
            """, state, state == "active" ? now : null, plan.Id, plan.Revision, plan.State, plan.GrantId) != 1)
            throw new DeviceFailure("conflict");
        Exec("UPDATE follow_checks SET outcome='failed' WHERE plan=@p0 AND outcome='checking'", plan.Id);
    }

    // Claim before reading. On restart or cancellation an unfinished check is
    // recorded as failed. A delayed wake coalesces all overdue slots into one.
    internal FollowUpClaim ClaimFollowUp(FollowUp plan, long now)
    {
        if (plan.Next is not long slot || slot > now || plan.State != "active") throw new InvalidOperationException();
        long check = 0;
        ScheduleTransaction(() =>
        {
            if (Exec("""
                UPDATE follow_ups SET due=@p0 WHERE id=@p1 AND due=@p2 AND state='active' AND revision=@p3
                    AND NOT EXISTS(SELECT 1 FROM follow_checks WHERE plan=@p1 AND outcome='checking')
                """, checked(now + 86400), plan.Id, slot, plan.Revision) != 1) throw new DeviceFailure("conflict");
            Exec("INSERT INTO follow_checks(plan,at,outcome) VALUES(@p0,@p1,'checking')", plan.Id, now);
            using var cmd = Cmd("SELECT last_insert_rowid()");
            check = (long)cmd.ExecuteScalar()!;
        });
        return new(plan, check);
    }

    internal void FinishFollowUp(FollowUpClaim claim, FollowUpResult result)
    {
        var plan = claim.Plan;
        // A read can finish before the dispatcher receives it. Pin the original directory
        // again through COMMIT. Never retire a replacement plan on a stale completion.
        var current = FollowUps(plan.Id).SingleOrDefault();
        if (current == null || current != (plan with { Next = current.Next })) return;
        using (var pending = Cmd("SELECT 1 FROM follow_checks WHERE seq=@p0 AND plan=@p1 AND outcome='checking'", claim.Check, plan.Id))
            if (pending.ExecuteScalar() == null) return;
        if (FollowUpGrant(plan) is not { } grant) return;
        using var delivery = Runtime.PinFollowFolder(grant, plan);
        if (delivery == null) { RetireFollowFolder(plan); return; }
        ScheduleTransaction(() =>
        {
            if (Exec("""
                UPDATE follow_checks SET outcome=@p0,draft=@p1 WHERE seq=@p2 AND plan=@p3 AND outcome='checking'
                """, result.Outcome, result.Draft, claim.Check, plan.Id) == 0) return;
            if (Exec("""
                UPDATE follow_ups SET baseline=coalesce(@p0,baseline),
                    state=CASE WHEN once_only=1 THEN 'stopped' ELSE state END,
                    due=CASE WHEN once_only=1 THEN NULL ELSE due END
                WHERE id=@p1 AND revision=@p2 AND state='active'
                """, result.Baseline, plan.Id, plan.Revision) != 1) throw new InvalidOperationException();
        });
    }
}
