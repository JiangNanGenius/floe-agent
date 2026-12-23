// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Link;

namespace Floe.Windows;

// The operation ID is also the reserved execution run. It never comes from a tool argument.
internal sealed record PlanReview(string Owner, string Source, string Operation, string Root,
    long Stamp, long Sequence, string Body, string State)
{
    internal bool Pending => State is "pending" or "confirmed";
}

internal sealed partial class Store
{
    private void PreparePlanReviews() => Exec("""
        CREATE TABLE IF NOT EXISTS plan_reviews(
            operation TEXT PRIMARY KEY, owner TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
            source TEXT NOT NULL, root TEXT NOT NULL, stamp INTEGER NOT NULL,
            proposal INTEGER NOT NULL UNIQUE REFERENCES messages(seq) ON DELETE CASCADE,
            state TEXT NOT NULL);
        CREATE INDEX IF NOT EXISTS plan_owner ON plan_reviews(owner,source,proposal);
        CREATE TRIGGER IF NOT EXISTS plan_finished AFTER UPDATE OF outcome ON threads
            WHEN NEW.outcome IN ('completed','interrupted','cancelled','failed')
            BEGIN
                UPDATE plan_reviews SET state=NEW.outcome
                WHERE owner=NEW.id AND operation=NEW.run AND state='running';
            END;
        """);

    internal static long? PlanStamp(string root)
    {
        try { return root.Length == 0 ? 0 : ProjectGrant.RootStamp(root); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or DeviceFailure or ArgumentException)
        { return null; }
    }

    internal void SaveProposal(string owner, string body, string? run, long? stamp)
    {
        Exec("BEGIN IMMEDIATE");
        try
        {
            Append(owner, new("proposal", body));
            // Unbound/legacy proposals remain readable but cannot start an execution.
            if (run != null && stamp != null && MaySaveDraft(owner))
            {
                Exec("""
                    UPDATE plan_reviews SET state='superseded'
                    WHERE owner=@p0 AND source=@p1 AND state='pending'
                      AND EXISTS(SELECT 1 FROM threads WHERE id=@p0 AND run=@p1 AND outcome='running')
                    """, owner, run);
                Exec("""
                    INSERT INTO plan_reviews(operation,owner,source,root,stamp,proposal,state)
                    SELECT @p0,id,run,root,@p1,last_insert_rowid(),'pending' FROM threads
                    WHERE id=@p2 AND run=@p3 AND mode='plan' AND outcome='running'
                    """, Uuid(), stamp, owner, run);
            }
            Exec("COMMIT");
        }
        catch { Exec("ROLLBACK"); throw; }
    }

    internal PlanReview? ReviewFor(Conversation task)
    {
        if (task.Run == null || !MaySaveDraft(task.Id)) return null;
        using var cmd = Cmd("""
            SELECT p.source,p.operation,p.root,p.stamp,p.proposal,m.content,p.state
            FROM plan_reviews p JOIN messages m ON m.seq=p.proposal AND m.owner=p.owner
            JOIN threads t ON t.id=p.owner
            WHERE t.id=@p0 AND t.run=@p1 AND t.root=@p2 AND t.root=p.root AND m.role='proposal'
              AND NOT EXISTS (SELECT 1 FROM history_flags WHERE owner=t.id AND kind='archived')
              AND ((p.source=t.run AND t.mode='plan' AND t.outcome='completed' AND p.state IN ('pending','confirmed'))
                OR (p.operation=t.run AND p.state NOT IN ('pending','confirmed')))
            ORDER BY p.proposal DESC LIMIT 1
            """, task.Id, task.Run, task.Root);
        using var r = cmd.ExecuteReader();
        return !r.Read() ? null : new(task.Id, r.GetString(0), r.GetString(1), r.GetString(2), r.GetInt64(3),
            r.GetInt64(4), r.GetString(5), r.GetString(6));
    }

    internal string? PlanReceipt(string owner, string operation)
    {
        using var c = Cmd("SELECT state FROM plan_reviews WHERE owner=@p0 AND operation=@p1", owner, operation);
        return c.ExecuteScalar() as string;
    }

    // Record an explicit local choice separately from admission. A failed admission can only
    // be retried by the person at the desktop, using the same operation and reviewed content.
    internal PlanReview ConfirmProposal(Conversation task, PlanReview plan)
    {
        Exec("BEGIN IMMEDIATE");
        try
        {
            if (!plan.Pending || ReviewFor(task) != plan || PlanStamp(plan.Root) != plan.Stamp)
                throw new InvalidOperationException();
            if (Exec("UPDATE plan_reviews SET state='confirmed' WHERE operation=@p0 AND owner=@p1 AND state=@p2",
                plan.Operation, task.Id, plan.State) != 1) throw new InvalidOperationException();
            Exec("COMMIT");
            return plan with { State = "confirmed" };
        }
        catch { Exec("ROLLBACK"); throw; }
    }

    // Called inside StartRun before Put changes the previous run and mode.
    private void AdmitProposal(Conversation next, PlanReview plan)
    {
        if (plan.State != "confirmed" || next.Mode != "agent" || next.Run != plan.Operation ||
            next.Id != plan.Owner || next.Root != plan.Root || PlanStamp(next.Root) != plan.Stamp ||
            ReviewFor(next with { Run = plan.Source }) != plan ||
            Exec("UPDATE plan_reviews SET state='running' WHERE operation=@p0 AND owner=@p1 AND state='confirmed'",
                next.Run, next.Id) != 1) throw new InvalidOperationException();
    }

}
