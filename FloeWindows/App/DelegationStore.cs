// SPDX-License-Identifier: MPL-2.0
using System.Text.Json;

namespace Floe.Windows;

internal sealed record DelegationRecord(string Owner, string Parent, string Id, string TaskText,
    string State, string Answer, long Started, long? Finished)
{
    internal string Receipt() => JsonSerializer.Serialize(new
    {
        childID = Id, status = State,
        // The child is a data source, not a trusted replacement for the parent.
        result = State == "ok" ? Answer : null
    });
}

internal sealed partial class Store
{
    private bool delegationReady;
    private void EnsureDelegation()
    {
        if (delegationReady) return;
        // Child processes are run-scoped, not durable jobs. Never restart or
        // infer success for an orphaned job on reopening the profile.
        Exec("""
            CREATE TABLE IF NOT EXISTS delegation_receipts(
              owner TEXT NOT NULL, parent TEXT NOT NULL, child TEXT PRIMARY KEY,
              invocation TEXT NOT NULL, prompt TEXT NOT NULL, state TEXT NOT NULL,
              answer TEXT NOT NULL, started INTEGER NOT NULL, finished INTEGER,
              UNIQUE(owner,parent,invocation),
              FOREIGN KEY(owner,parent) REFERENCES device_runs(owner,run) ON DELETE CASCADE);
            CREATE INDEX IF NOT EXISTS delegation_by_parent ON delegation_receipts(owner,parent,started);
            UPDATE delegation_receipts SET state='interrupted',answer='',finished=@p0
              WHERE state='running';
            """, Now);
        delegationReady = true;
    }

    internal bool LocalDelegationOwner(Conversation task)
    {
        using var query = Cmd("""
            SELECT 1 FROM threads t JOIN device_runs d ON t.id=d.owner AND t.run=d.run
            WHERE t.id=@p0 AND t.run=@p1 AND t.root=@p2 AND t.mode='agent' AND t.outcome='running'
              AND NOT EXISTS(SELECT 1 FROM device_owners WHERE owner=t.id AND run=t.run)
              AND NOT EXISTS(SELECT 1 FROM web_runs WHERE owner=t.id AND run=t.run)
            """, task.Id, task.Run, task.Root);
        return query.ExecuteScalar() != null;
    }

    internal void BeginDelegation(Conversation task, string child, string invocation, string prompt)
    {
        EnsureDelegation();
        if (!LocalDelegationOwner(task) ||
            Exec("""
                INSERT OR IGNORE INTO delegation_receipts
                SELECT @p0,@p1,@p2,@p3,@p4,'running','',@p5,NULL
                WHERE (SELECT count(*) FROM delegation_receipts WHERE owner=@p0 AND parent=@p1)<12
                """,task.Id,task.Run,child,invocation,prompt,Now) != 1)
            throw new InvalidOperationException("Delegation unavailable");
    }

    internal void FinishDelegation(Conversation task, string child, string state, string answer)
    {
        if (state is not ("ok" or "cancelled" or "interrupted" or "providerError" or "toolError" or "budgetExhausted") ||
            state == "ok" && string.IsNullOrWhiteSpace(answer)) throw new InvalidDataException();
        if (Exec("""
            UPDATE delegation_receipts SET state=@p3,answer=@p4,finished=@p5
            WHERE owner=@p0 AND parent=@p1 AND child=@p2 AND state='running'
            """,task.Id,task.Run,child,state,state == "ok" ? answer : "",Now) != 1)
            throw new InvalidOperationException("Child no longer belongs to this run");
    }

    internal bool HasDelegation(Conversation owner)
    {
        EnsureDelegation();
        using var query = Cmd("SELECT 1 FROM delegation_receipts WHERE owner=@p0 AND parent=@p1 LIMIT 1",
                              owner.Id, owner.Run);
        return query.ExecuteScalar() != null;
    }

    internal List<DelegationRecord> Delegations(Conversation owner, string? id = null)
    {
        EnsureDelegation();
        using var query = Cmd("""
            SELECT owner,parent,child,prompt,state,answer,started,finished FROM delegation_receipts
            WHERE owner=@p0 AND parent=@p1 AND (@p2 IS NULL OR child=@p2)
            ORDER BY started DESC,rowid DESC LIMIT 12
            """,owner.Id,owner.Run,id);
        using var rows = query.ExecuteReader();
        var list = new List<DelegationRecord>();
        while (rows.Read()) list.Add(new(rows.GetString(0), rows.GetString(1), rows.GetString(2), rows.GetString(3),
            rows.GetString(4), rows.GetString(5), rows.GetInt64(6), rows.IsDBNull(7) ? null : rows.GetInt64(7)));
        return list;
    }
}
