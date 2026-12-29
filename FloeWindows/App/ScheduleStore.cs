// SPDX-License-Identifier: MPL-2.0
using System.Text.Json;
using System.Security.Cryptography;

namespace Floe.Windows;

internal enum ScheduleKind { Once, Daily, Weekly, Interval, AfterSuccess }

internal sealed record SchedulePattern(ScheduleKind Kind, DateTime Wall, string Zone, int Hours, string? Upstream)
{
    // Calendar schedules retain the chosen civil time even if the computer changes zones.
    // Use the first valid minute in a gap and only the earlier instant in a fold.
    internal static long Resolve(DateTime wall, TimeZoneInfo zone)
    {
        var local = DateTime.SpecifyKind(wall, DateTimeKind.Unspecified);
        for (int i = 0; zone.IsInvalidTime(local); i++)
        {
            if (i >= 1440) throw new InvalidDataException();
            local = local.AddMinutes(1);
        }
        var offset = zone.IsAmbiguousTime(local) ? zone.GetAmbiguousTimeOffsets(local).Max() : zone.GetUtcOffset(local);
        return new DateTimeOffset(local, offset).ToUnixTimeMilliseconds();
    }

    internal long? Next(long after)
    {
        if (Kind == ScheduleKind.AfterSuccess) return null;
        var zone = TimeZoneInfo.FindSystemTimeZoneById(Zone);
        long first = Resolve(Wall, zone);
        if (first > after) return first;
        if (Kind == ScheduleKind.Once) return null;
        if (Kind == ScheduleKind.Interval)
        {
            if (Hours is < 1 or > 168) throw new InvalidDataException();
            long step = Hours * 3600000L;
            return checked(first + ((after - first) / step + 1) * step);
        }
        if (Kind is not (ScheduleKind.Daily or ScheduleKind.Weekly)) throw new InvalidDataException();
        int days = Kind == ScheduleKind.Weekly ? 7 : 1;
        var local = TimeZoneInfo.ConvertTime(DateTimeOffset.FromUnixTimeMilliseconds(after), zone);
        var candidate = Wall.AddDays(Math.Max(0, (local.Date - Wall.Date).Days / days) * days);
        for (int i = 0; i < 3; i++, candidate = candidate.AddDays(days))
        {
            long utc = Resolve(candidate, zone);
            if (utc > after) return utc;
        }
        throw new InvalidDataException();
    }
}

internal sealed record SchedulePlan(string Title, string Prompt, SchedulePattern Pattern, string Root, long Stamp,
    string Mode, string ModelName, string ModelStamp)
{
    // ModelProfile contains no key. Persist a fingerprint, never an endpoint or credentials.
    internal static string Fingerprint(ModelProfile m) => Convert.ToHexString(SHA256.HashData(
        JsonSerializer.SerializeToUtf8Bytes(new { m.Id, m.BaseUrl, m.Model, m.Provider, m.Tools, m.Vision })));
    internal static long FolderStamp(string path) => path.Length == 0 ? 0 : ProjectGrant.RootStamp(path);
}

internal sealed record ScheduleEntry(string Id, string Owner, SchedulePlan Plan, long? Due,
    string State = "enabled", int Revision = 0);
internal sealed record ScheduleReceipt(string Run, long? Due, long Started, long? Ended, string State, string Kind, string Plan, string Slot);

internal sealed partial class Store
{
    internal void PrepareSchedules()
    {
        Exec("""
            CREATE TABLE IF NOT EXISTS schedule_plans(
              id TEXT PRIMARY KEY, owner TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
              plan TEXT NOT NULL, due INTEGER, state TEXT NOT NULL, revision INTEGER NOT NULL);
            CREATE INDEX IF NOT EXISTS schedule_due ON schedule_plans(state,due);
            CREATE TABLE IF NOT EXISTS schedule_runs(
              run TEXT PRIMARY KEY, plan TEXT NOT NULL REFERENCES schedule_plans(id) ON DELETE CASCADE,
              slot TEXT NOT NULL, due INTEGER, started INTEGER NOT NULL, ended INTEGER, state TEXT NOT NULL, kind TEXT NOT NULL,
              UNIQUE(plan,slot));
            CREATE INDEX IF NOT EXISTS schedule_history ON schedule_runs(plan,started);
            CREATE UNIQUE INDEX IF NOT EXISTS schedule_active ON schedule_runs(plan) WHERE state='running';
            CREATE TRIGGER IF NOT EXISTS schedule_terminal AFTER UPDATE OF outcome ON threads
            WHEN NEW.outcome IN ('completed','cancelled','failed')
            BEGIN
              UPDATE schedule_runs SET state=NEW.outcome, ended=NEW.updated
              WHERE run=NEW.run AND state='running' AND plan IN (SELECT id FROM schedule_plans WHERE owner=NEW.id);
            END;
            """);
    }

    // StartRun and execution may have been separated by termination. Never resubmit a claim.
    internal void RecoverSchedules(long now)
    {
        ScheduleTransaction(() =>
        {
            Exec("""
                UPDATE schedule_plans SET state='review',revision=revision+1
                WHERE id IN (SELECT plan FROM schedule_runs WHERE state='running');
                """);
            Exec("UPDATE schedule_runs SET state='interrupted',ended=@p0 WHERE state='running'", now);
        });
    }

    private void ScheduleTransaction(Action action)
    {
        Exec("BEGIN IMMEDIATE");
        try { action(); Exec("COMMIT"); }
        catch { Exec("ROLLBACK"); throw; }
    }

    internal Conversation? ScheduleOwner(string id)
    {
        using var command = Cmd("""
            SELECT * FROM threads WHERE id=@p0
              AND NOT EXISTS(SELECT 1 FROM device_origins WHERE owner=@p0)
              AND NOT EXISTS(SELECT 1 FROM device_owners WHERE owner=@p0)
              AND NOT EXISTS(SELECT 1 FROM web_runs WHERE owner=@p0)
            """, id);
        using var r = command.ExecuteReader();
        if (!r.Read()) return null;
        return new(r.GetString(0), r.GetString(1), r.GetString(2), r.GetString(3), r.GetInt64(4),
            r.IsDBNull(5) ? null : r.GetString(5), r.IsDBNull(6) ? null : r.GetString(6));
    }

    internal List<ScheduleEntry> ScheduleEntries(long? through = null)
    {
        using var c = Cmd("""
            SELECT id,owner,plan,due,state,revision FROM schedule_plans
            WHERE @p0 IS NULL OR (state='enabled' AND (due IS NULL OR due<=@p0)
                AND NOT EXISTS (SELECT 1 FROM schedule_runs r WHERE r.plan=schedule_plans.id AND r.state='running'))
            ORDER BY state='enabled' DESC,due IS NULL,due,id
            """, through);
        using var r = c.ExecuteReader();
        List<ScheduleEntry> rows = [];
        while (r.Read())
        {
            string state = r.GetString(4);
            long? due = r.IsDBNull(3) ? null : r.GetInt64(3);
            SchedulePlan plan;
            try
            {
                plan = JsonSerializer.Deserialize<SchedulePlan>(r.GetString(2)) ?? throw new JsonException();
                if (plan.Pattern is not { } timing || !Enum.IsDefined(timing.Kind) || string.IsNullOrEmpty(timing.Zone) ||
                    timing.Hours is < 1 or > 168 || string.IsNullOrWhiteSpace(plan.Prompt) || plan.Root == null ||
                    (state == "enabled" && timing.Kind != ScheduleKind.AfterSuccess && due == null) ||
                    (timing.Kind == ScheduleKind.AfterSuccess && (due != null || timing.Upstream == null)))
                    throw new JsonException();
                if (due.HasValue) _ = DateTimeOffset.FromUnixTimeMilliseconds(due.Value);
            }
            catch (Exception ex) when (ex is JsonException or ArgumentOutOfRangeException)
            {
                // Keep the damaged row for review or explicit removal. Do not execute or rewrite it.
                if (through.HasValue) continue;
                state = "damaged";
                due = null;
                plan = new("", "", new(ScheduleKind.Once, default, "UTC", 1, null), "", 0, "", "", "");
            }
            rows.Add(new(r.GetString(0), r.GetString(1), plan, due, state, r.GetInt32(5)));
        }
        return rows;
    }

    internal List<ScheduleReceipt> ScheduleHistory(string? id, int count = 50, string? origin = null)
        => ScheduleHistory(id,count,origin,null);

    private List<ScheduleReceipt> ScheduleHistory(string? id, int count, string? origin, string? run)
    {
        const string fields = "SELECT run,due,started,ended,state,kind,plan,slot FROM schedule_runs ";
        const string order = " ORDER BY started DESC,rowid DESC LIMIT @p1";
        using var c = run != null
            ? Cmd(fields + "WHERE plan=@p0 AND run=@p1", id, run)
            : id != null
            ? Cmd(fields + "WHERE plan=@p0" + order, id, count)
            : Cmd(fields + "WHERE @p0 IS NULL OR plan IN (SELECT id FROM schedule_plans WHERE owner=@p0)" + order,
                origin, count);
        using var r = c.ExecuteReader();
        List<ScheduleReceipt> rows = [];
        while (r.Read())
            rows.Add(new(r.GetString(0), r.IsDBNull(1) ? null : r.GetInt64(1), r.GetInt64(2),
                r.IsDBNull(3) ? null : r.GetInt64(3), r.GetString(4), r.GetString(5), r.GetString(6), r.GetString(7)));
        return rows;
    }

    // Run now closes the dialog before the caller resumes. A reservation can
    // fail before StartRun, and the owner can already have a different turn.
    internal Conversation? ScheduleLaunchOwner(ScheduleEntry clicked, string run)
    {
        var receipt = ScheduleHistory(clicked.Id,1,null,run).SingleOrDefault();
        if (receipt == null || receipt.Kind is not ("manual" or "timer") || clicked.Revision == int.MaxValue) return null;
        // RecordSchedule advances the plan exactly once in the claim transaction.
        var claimed = clicked with { Revision = checked(clicked.Revision + 1) };
        return ScheduleDestination(claimed,receipt) is { } target && target.Chat.Run == run
            ? target.Chat : null;
    }

    // A schedule slot may be reserved but never admitted. Only the actual
    // owner/run boundary can identify a result, even when prompts repeat.
    internal (Conversation Chat,long Sequence)? ScheduleDestination(ScheduleEntry row, ScheduleReceipt? receipt)
    {
        if (row.State == "damaged" || ScheduleOwner(row.Owner) is not { } owner ||
            owner.Root != row.Plan.Root || InspectorScope(owner) is not { } scope ||
            scope.Stamp != row.Plan.Stamp) return null;
        using var plan = Cmd("SELECT 1 FROM schedule_plans WHERE id=@p0 AND owner=@p1 AND revision=@p2",
            row.Id,row.Owner,row.Revision);
        if (plan.ExecuteScalar() == null) return null;
        if (receipt == null) return (owner,0);
        if (receipt.Plan != row.Id || receipt.State is not ("running" or "completed" or "cancelled" or "failed" or "interrupted" or "upstream"))
            return null;
        string run = receipt.Run;
        if (receipt.State == "upstream")
        {
            // The follow-up never ran. Only its persisted slot names the original turn.
            // Editing the plan or starting a new turn must not retarget this receipt.
            const string prefix = "upstream:";
            if (receipt.Kind != "follow" || receipt.Due != null || receipt.Ended != receipt.Started ||
                !receipt.Slot.StartsWith(prefix, StringComparison.Ordinal)) return null;
            run = receipt.Slot[prefix.Length..];
            if (!Guid.TryParseExact(run, "D", out _) || run == receipt.Run) return null;
        }
        using var target = Cmd("""
            SELECT COALESCE((
                SELECT COALESCE(
                    MAX(CASE WHEN i.outcome IN ('failed','interrupted') AND m.role='error' THEN m.seq END),
                    MAX(m.seq))
                FROM messages m WHERE m.owner=d.owner AND m.seq>=d.first_seq
                AND m.seq<COALESCE((SELECT MIN(n.first_seq) FROM device_runs n
                    WHERE n.owner=d.owner AND n.first_seq>d.first_seq),9223372036854775807)
                AND m.role IN ('assistant','error','proposal')
            ),d.first_seq)
            FROM schedule_runs s
            JOIN device_runs d ON d.run=@p6 AND d.owner=@p0
            JOIN inspector_runs i ON i.run=d.run AND i.owner=d.owner AND i.scope=@p1
            JOIN messages first ON first.seq=d.first_seq AND first.owner=d.owner AND first.role='user'
            WHERE s.plan=@p2 AND s.run=@p3 AND s.started=@p4 AND s.state=@p5
              AND s.slot=@p7 AND s.kind=@p8 AND s.due IS @p9 AND s.ended IS @p10
              AND ((s.state='upstream' AND i.outcome IN ('failed','cancelled','interrupted','blocked'))
                OR (s.state<>'upstream' AND s.run=d.run AND
                    (i.outcome=s.state OR (s.state='running' AND i.outcome IS NULL AND s.run=@p11))))
            """, owner.Id,scope.Key,row.Id,receipt.Run,receipt.Started,receipt.State,run,
                receipt.Slot,receipt.Kind,receipt.Due,receipt.Ended,owner.Run);
        return target.ExecuteScalar() is long sequence ? (owner,sequence) : null;
    }

    internal void CreateSchedule(ScheduleEntry entry, Conversation? create)
    {
        ScheduleTransaction(() =>
        {
            if (create != null)
            {
                if (create.Id != entry.Owner || create.Run != null) throw new InvalidOperationException();
                Exec("INSERT INTO threads(id,title,root,mode,updated) VALUES(@p0,@p1,@p2,@p3,@p4)",
                    create.Id, create.Title, create.Root, create.Mode, create.Updated);
            }
            if (ScheduleOwner(entry.Owner) is not { } owner || owner.Root != entry.Plan.Root || owner.Mode != entry.Plan.Mode)
                throw new InvalidOperationException();
            Exec("INSERT INTO schedule_plans VALUES(@p0,@p1,@p2,@p3,@p4,0)",
                entry.Id, entry.Owner, JsonSerializer.Serialize(entry.Plan), entry.Due, entry.State);
        });
    }

    internal void UpdateSchedule(ScheduleEntry entry)
    {
        if (Exec("""
            UPDATE schedule_plans SET plan=@p0,due=@p1,state=@p2,revision=revision+1
            WHERE id=@p3 AND owner=@p4 AND revision=@p5
              AND NOT EXISTS(SELECT 1 FROM schedule_runs WHERE plan=@p3 AND state='running')
            """, JsonSerializer.Serialize(entry.Plan), entry.Due, entry.State, entry.Id, entry.Owner, entry.Revision) != 1)
            throw new InvalidOperationException();
    }

    internal void RemoveSchedule(ScheduleEntry entry)
    {
        if (Exec("""
            DELETE FROM schedule_plans WHERE id=@p0 AND revision=@p1
            AND NOT EXISTS(SELECT 1 FROM schedule_runs WHERE plan=@p0 AND state='running')
            """, entry.Id, entry.Revision) != 1) throw new InvalidOperationException();
    }

    // Consume the due slot and persist its reserved runtime id in the same transaction.
    internal string RecordSchedule(ScheduleEntry entry, long now, string result, bool manual = false)
    {
        var pattern = entry.Plan.Pattern;
        var run = Uuid();
        string slot = manual ? "manual:" + run : pattern.Kind == ScheduleKind.AfterSuccess
            ? "upstream:" + pattern.Upstream : "due:" + entry.Due!.Value.ToString(System.Globalization.CultureInfo.InvariantCulture);
        var next = manual ? entry.Due : pattern.Next(Math.Max(now, entry.Due ?? now));
        var state = manual ? entry.State : next == null ? "ended" : "enabled";
        ScheduleTransaction(() =>
        {
            UpdateSchedule(entry with { Due = next, State = state });
            Exec("INSERT INTO schedule_runs VALUES(@p0,@p1,@p2,@p3,@p4,@p5,@p6,@p7)",
                run, entry.Id, slot, manual ? null : entry.Due, now, result == "running" ? null : now,
                result, manual ? "manual" : pattern.Kind == ScheduleKind.AfterSuccess ? "follow" : "timer");
        });
        return run;
    }

    internal void ScheduleLaunchFailed(string run, long now)
    {
        ScheduleTransaction(() =>
        {
            Exec("""
                UPDATE schedule_plans SET state='review',revision=revision+1
                WHERE id IN (SELECT plan FROM schedule_runs WHERE run=@p0 AND state='running')
                """, run);
            Exec("UPDATE schedule_runs SET state='failed',ended=@p1 WHERE run=@p0 AND state='running'", run, now);
        });
    }
}
