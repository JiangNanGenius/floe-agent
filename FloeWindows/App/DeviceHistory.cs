// SPDX-License-Identifier: MPL-2.0
using System.Text.Json.Nodes;

namespace Floe.Windows;

// Local presentation only. Neither this label nor a receipt is an access grant.
internal sealed record DeviceOrigin(string Device, string Run, bool Revoked, bool Uncertain, string? Peer, bool Files);
internal sealed record UnresolvedOperation(string Device, string Project);

internal sealed partial class Store
{
    private void InitializeDeviceHistory()
    {
        Exec("""
            CREATE TABLE IF NOT EXISTS device_origins(
                owner TEXT PRIMARY KEY REFERENCES threads(id) ON DELETE CASCADE,
                run TEXT NOT NULL, device TEXT NOT NULL);
            INSERT OR IGNORE INTO device_origins(owner,run,device)
                SELECT owner,run,CASE WHEN length(peer)>16
                    THEN substr(peer,1,8)||'…'||substr(peer,-6) ELSE peer END FROM device_owners;
            """);
    }

    internal static string DeviceLabel(string peer) =>
        peer.Length > 16 ? peer[..8] + "…" + peer[^6..] : peer;

    internal Dictionary<string, DeviceOrigin> DeviceOrigins(out HashSet<UnresolvedOperation> unresolved)
    {
        using var cmd = Cmd("""
            SELECT h.owner,h.run,h.device,g.grant_id IS NULL,o.peer,coalesce(g.files,0) FROM device_origins h
            LEFT JOIN device_owners o ON o.owner=h.owner AND o.run=h.run
            LEFT JOIN device_grants g ON g.peer=o.peer AND g.project=o.project
            """);
        Dictionary<string, DeviceOrigin> result = [];
        using (var r = cmd.ExecuteReader())
            while (r.Read()) result.Add(r.GetString(0), new(r.GetString(2), r.GetString(1), r.GetBoolean(3),
                false, r.IsDBNull(4) ? null : r.GetString(4), r.GetBoolean(5)));

        // Old pending operations may have no target. Never guess which thread to attach.
        unresolved = [];
        using var pending = Cmd("""
            SELECT r.op,r.reply,r.peer,g.root FROM device_receipts r
            JOIN device_grants g ON g.grant_id=r.grant_id AND g.peer=r.peer AND g.project=r.project
            """);
        using var rows = pending.ExecuteReader();
        while (rows.Read())
        {
            var data = ReadReceipt(rows.GetString(0), rows.IsDBNull(1) ? null : rows.GetString(1));
            if ((string?)data["state"] != "pending") continue;
            string peer = rows.GetString(2);
            unresolved.Add(new(DeviceLabel(peer), Path.GetFileName(rows.GetString(3))));
            if ((string?)data["conversationID"] is { } id && result.TryGetValue(id, out var item) &&
                item.Peer == peer && item.Run == (string?)data["runID"])
                result[id] = item with { Uncertain = true };
        }
        return result;
    }

    private void RecordOrigin(Conversation t, ProjectGrant source, string? creation)
    {
        Exec("INSERT INTO device_owners VALUES(@p0,@p1,@p2,@p3)", t.Id, t.Run, source.Peer, source.Project);
        Exec("INSERT INTO device_origins(owner,run,device) VALUES(@p0,@p1,@p2)", t.Id, t.Run, DeviceLabel(source.Peer));
        if (creation == null) return;
        // This transaction commits before the provider process can start. If
        // the host exits here, recovery can identify the exact interrupted run.
        Finish(source, creation, new JsonObject
        {
            ["state"] = "accepted", ["operationID"] = creation,
            ["conversationID"] = t.Id, ["runID"] = t.Run
        });
    }
}
