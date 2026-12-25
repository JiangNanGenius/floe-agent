// SPDX-License-Identifier: MPL-2.0
namespace Floe.Windows;

internal sealed record InspectorRun(string Id, long? Start, long? End, string? Outcome,
    List<(string Tool, string State)> Actions);

internal sealed partial class Store
{
    // device_runs also holds local run boundaries. Do not add synthetic dates
    // for old turns, or treat a later rename as the time a run completed.
    private void PrepareInspector() => Exec("""
        CREATE TABLE IF NOT EXISTS inspector_runs(
          owner TEXT NOT NULL, run TEXT NOT NULL, scope TEXT NOT NULL, started INTEGER NOT NULL,
          ended INTEGER, outcome TEXT,
          PRIMARY KEY(owner,run), FOREIGN KEY(owner,run) REFERENCES device_runs(owner,run) ON DELETE CASCADE
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS inspector_order ON device_runs(owner,first_seq DESC);
        CREATE TRIGGER IF NOT EXISTS finish_inspector_run AFTER UPDATE OF outcome ON threads
        WHEN OLD.run=NEW.run AND OLD.outcome='running'
          AND NEW.outcome IN ('completed','cancelled','failed','interrupted','blocked')
        BEGIN
          UPDATE inspector_runs SET outcome=NEW.outcome,
            ended=CASE WHEN NEW.outcome!='interrupted' THEN NEW.updated END
            WHERE owner=NEW.id AND run=NEW.run AND outcome IS NULL;
        END;
        """);

    // Same transaction as the admitted run. Only metadata, never text or tool arguments.
    private void RecordInspectorStart(Conversation task)
    {
        if (!MaySaveDraft(task.Id) || PlanStamp(task.Root) is not long stamp) return;
        Exec("INSERT INTO inspector_runs(owner,run,scope,started) VALUES(@p0,@p1,@p2,@p3)",
            task.Id, task.Run, new DraftScope(task.Root,stamp).Key, task.Updated);
    }

    internal string? InspectorPlanState(Conversation task)
    {
        using var c = Cmd("""
            SELECT state FROM plan_reviews WHERE owner=@p0 AND source=@p1 AND root=@p2
              AND state IN ('pending','confirmed') ORDER BY proposal DESC LIMIT 1
            """, task.Id,task.Run,task.Root);
        return c.ExecuteScalar() as string;
    }

    internal (long,long) InspectorRevision()
    {
        using var changes = Cmd("SELECT total_changes()");
        return ((long)changes.ExecuteScalar()!,ExternalRevision());
    }

    internal DraftScope? InspectorScope(Conversation task, bool requireCompleted = false)
    {
        if (!MaySaveDraft(task.Id) || PlanStamp(task.Root) is not long stamp) return null;
        var scope = new DraftScope(task.Root,stamp);
        using var c = Cmd("""
            SELECT 1 FROM threads t LEFT JOIN inspector_runs r ON r.owner=t.id AND r.run=t.run
            WHERE t.id=@p0 AND t.root=@p1 AND t.run IS @p2
            AND NOT EXISTS(SELECT 1 FROM history_flags WHERE owner=t.id AND kind='archived')
            AND NOT EXISTS(SELECT 1 FROM task_moves WHERE owner=t.id AND (root<>t.root OR stamp<>@p3))
            AND (r.scope IS NULL OR r.scope=@p4 OR EXISTS(SELECT 1 FROM task_moves WHERE owner=t.id))
            AND (@p5=0 OR (t.outcome='completed' AND r.outcome='completed' AND r.scope=@p4))
            """,task.Id,task.Root,task.Run,stamp,scope.Key,requireCompleted ? 1 : 0);
        return c.ExecuteScalar() == null ? null : scope;
    }

    // Keep at most 12 visible actions per run. The extra sequence number is a
    // stable cursor even when the current task adds more steps during review.
    internal (long Count,List<InspectorRun> Runs,Dictionary<string,long> Earlier) InspectorHistory(
        Conversation task, DraftScope scope, IReadOnlyDictionary<string,long> through)
    {
        if (InspectorScope(task) != scope) throw new UnauthorizedAccessException();
        using var count = Cmd("SELECT count(*) FROM device_runs WHERE owner=@p0",task.Id);
        long total = (long)count.ExecuteScalar()!;
        List<InspectorRun> runs = [];
        using (var cmd = Cmd("""
            SELECT d.run,r.started,r.ended,r.outcome FROM device_runs d
            LEFT JOIN inspector_runs r ON r.owner=d.owner AND r.run=d.run AND r.scope=@p1
            WHERE d.owner=@p0 ORDER BY d.first_seq DESC LIMIT 30
            """,task.Id,scope.Key))
        using (var rows = cmd.ExecuteReader())
            while (rows.Read())
            {
                if (rows[0] is not string id || string.IsNullOrEmpty(id)) continue;
                runs.Add(new(id,rows[1] as long?,rows[2] as long?,rows[3] as string,[]));
            }
        var earlier = new Dictionary<string,long>();
        foreach (var run in runs)
        {
            using var cmd = Cmd("""
                SELECT substr(tool,1,64),substr(state,1,24),seq FROM run_steps
                WHERE owner=@p0 AND run=@p1 AND grant_id IS NULL AND seq<=@p2
                  AND ((preview IS NULL AND tool<>'') OR (tool='' AND preview IS NOT NULL AND @p4=1))
                  AND NOT EXISTS(SELECT 1 FROM inspector_runs
                      WHERE owner=@p0 AND run=@p1 AND scope<>@p3)
                ORDER BY seq DESC LIMIT 13
                """,task.Id,run.Id,through.GetValueOrDefault(run.Id,long.MaxValue),scope.Key,run.Start.HasValue ? 1 : 0);
            using var rows = cmd.ExecuteReader();
            while (rows.Read())
            {
                if (run.Actions.Count == 12) { earlier[run.Id] = rows.GetInt64(2); break; }
                run.Actions.Add((rows[0] as string ?? "",rows[1] as string ?? ""));
            }
            run.Actions.Reverse();
        }
        return (total,runs,earlier);
    }
}
