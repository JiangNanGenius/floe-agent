// SPDX-License-Identifier: MPL-2.0
namespace Floe.Windows;

internal sealed record GoalSpec(string Objective, string Criteria)
{
    internal string[] Items => Criteria.Split('\n', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries);
    internal bool Valid => !string.IsNullOrWhiteSpace(Objective) && Objective.Length <= 4096 && Criteria.Length <= 4096 &&
        Items.Length is > 0 and <= 8 && !Objective.Contains('\0') && !Criteria.Contains('\0');
}

internal sealed record Goal(string Owner, string Root, long Stamp, string Run, long Revision, GoalSpec Spec, string State)
{
    internal bool Live => State is "working" or "checking";
    internal bool Closed => State is "completed" or "stopped";
}

internal sealed record GoalTurn(GoalSpec Spec, long Stamp, Goal? Previous, bool Verify = false);

internal sealed partial class Store
{
    private void PrepareGoals() => Exec("""
        CREATE TABLE IF NOT EXISTS local_goals(
            owner TEXT PRIMARY KEY REFERENCES threads(id) ON DELETE CASCADE, root TEXT NOT NULL,
            stamp INTEGER NOT NULL, run TEXT NOT NULL, revision INTEGER NOT NULL, objective TEXT NOT NULL,
            criteria TEXT NOT NULL, state TEXT NOT NULL);
        UPDATE local_goals SET state='interrupted', revision=revision+1
            WHERE state IN ('working','checking','due');
        """);

    internal Goal? GoalFor(Conversation task)
    {
        if (task.Run == null) return null;
        using var cmd = Cmd("""
            SELECT g.stamp,g.revision,g.objective,g.criteria,g.state FROM local_goals g
            JOIN threads t ON t.id=g.owner AND t.run=g.run AND t.root=g.root
            WHERE t.mode='goal' AND t.id=@p0 AND t.run=@p1 AND t.root=@p2
            """, task.Id, task.Run, task.Root);
        using var r = cmd.ExecuteReader();
        return r.Read() ? new(task.Id, task.Root, r.GetInt64(0), task.Run, r.GetInt64(1),
            new(r.GetString(2),r.GetString(3)), r.GetString(4)) : null;
    }

    private bool CanControlGoal(string id)
    {
        using var cmd = Cmd("SELECT 1 FROM history_flags WHERE owner=@p0 AND kind='archived'", id);
        return cmd.ExecuteScalar() == null && MaySaveDraft(id);
    }

    // Inside StartRun, before replacing the previous thread/run. Only the desktop constructs a turn.
    private void AdmitGoal(Conversation next, GoalTurn? turn)
    {
        using var exists = Cmd("SELECT run FROM local_goals WHERE owner=@p0", next.Id);
        var prior = exists.ExecuteScalar() as string;
        if (turn == null)
        {
            if (prior != null || next.Mode == "goal") throw new InvalidOperationException();
            return;
        }
        if (next.Mode != "goal" || next.Run == null || !turn.Spec.Valid || PlanStamp(next.Root) != turn.Stamp)
            throw new InvalidOperationException();
        if (turn.Previous is { } g)
        {
            if (!CanControlGoal(g.Owner) || g.Run != prior || g.Run == next.Run || turn.Stamp != g.Stamp || turn.Spec != g.Spec ||
                GoalFor(next with { Run = prior }) != g ||
                !(turn.Verify ? g.State == "due" : g.State is "paused" or "blocked" or "interrupted" or "review"))
                throw new InvalidOperationException();
        }
        else if (prior != null || turn.Verify || !IsNewReviewOwner(next)) throw new InvalidOperationException();
    }

    // Same transaction as the admitted message and consumed draft, after creating the FK owner.
    private void SaveGoal(Conversation next, GoalTurn turn)
    {
        if (!MaySaveDraft(next.Id) || Exec("""
            INSERT INTO local_goals VALUES(@p0,@p1,@p2,@p3,1,@p4,@p5,@p6)
            ON CONFLICT(owner) DO UPDATE SET run=excluded.run,revision=revision+1,state=excluded.state
            WHERE revision=@p7 AND run=@p8
            """, next.Id, next.Root, turn.Stamp, next.Run, turn.Spec.Objective, turn.Spec.Criteria,
                turn.Verify ? "checking" : "working", turn.Previous?.Revision, turn.Previous?.Run) != 1)
            throw new InvalidOperationException();
    }

    internal void FinishGoal(Conversation task, string answer)
    {
        Exec("BEGIN IMMEDIATE");
        try
        {
            if (answer.Length > 0) Append(task.Id, new("assistant", answer));
            Put(task);
            // A manual pause/stop wins even if the last model event was already in flight.
            Exec("""
                UPDATE local_goals SET revision=revision+1,state=CASE
                    WHEN @p2='cancelled' THEN 'stopped'
                    WHEN @p2!='completed' OR @p3=0 THEN 'blocked'
                    WHEN state='checking' THEN 'review' ELSE 'due' END
                WHERE owner=@p0 AND run=@p1 AND state IN ('working','checking')
                """, task.Id, task.Run, task.Outcome, !string.IsNullOrWhiteSpace(answer));
            Exec("COMMIT");
        }
        catch { Exec("ROLLBACK"); throw; }
    }

    // Only an edit with a confirmed rollback and the same writable revision can be retried.
    internal bool ChangeGoal(Conversation task, Goal g, string action, GoalSpec? edit = null, bool[]? accepted = null)
    {
        Exec("BEGIN IMMEDIATE");
        try
        {
            if (GoalFor(task) != g || !CanControlGoal(task.Id) || g.Closed && action != "remove")
                throw new InvalidOperationException();
            if (action == "remove" && !g.Live)
            {
                Exec("DELETE FROM local_goals WHERE owner=@p0", g.Owner);
                Exec("UPDATE threads SET mode='agent' WHERE id=@p0", g.Owner);
            }
            else
            {
                var state = action switch
                {
                    "pause" when g.Live || g.State == "due" => "paused",
                    "edit" when !g.Live && edit?.Valid == true && PlanStamp(g.Root) == g.Stamp => "paused",
                    "stop" => "stopped",
                    "accept" when g.State == "review" && accepted?.Length == g.Spec.Items.Length &&
                        accepted.All(b => b) && PlanStamp(g.Root) == g.Stamp &&
                        !string.IsNullOrWhiteSpace(RunAnswer(task)) => "completed",
                    _ => throw new InvalidOperationException()
                };
                var spec = action == "edit" ? edit! : g.Spec;
                var changed = Exec("UPDATE local_goals SET state=@p0,objective=@p1,criteria=@p2,revision=revision+1 WHERE owner=@p3",
                    state, spec.Objective, spec.Criteria, g.Owner);
                if (action == "edit" && changed != 1) throw new InvalidOperationException();
            }
            Exec("COMMIT");
        }
        catch (Exception e)
        {
            Exec("ROLLBACK");
            if (action == "edit" && (e is Microsoft.Data.Sqlite.SqliteException or InvalidOperationException) &&
                !g.Live && !g.Closed && edit?.Valid == true && PlanStamp(g.Root) == g.Stamp &&
                CanControlGoal(task.Id) && GoalFor(task) == g) return false;
            throw;
        }
        return true;
    }
}
