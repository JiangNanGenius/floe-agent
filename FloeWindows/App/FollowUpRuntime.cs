// SPDX-License-Identifier: MPL-2.0
using System.Text.Json.Nodes;
using Floe.Windows.Link;

namespace Floe.Windows;

internal sealed partial class Runtime
{
    internal event Action? FollowUpsChanged;
    private CancellationTokenSource? scan;
    private FollowUp? scanning;
    private Task? currentScan;
    private bool endingFollowUps;

    private void HandleFollowUp(ProjectGrant grant, JsonObject request, JsonObject reply)
    {
        if (!Settings.Executor || !grant.Files || !Db.Authorized(grant)) throw new DeviceFailure("notShared");
        string op = (string)request["operation"]!;
        if (op == "followStatus")
        {
            var plan = Db.SharedFollowUp(grant, (string)request["planID"]!);
            var checks = new JsonArray();
            foreach (var check in Db.FollowUpHistory(plan.Id))
            {
                var row = new JsonObject { ["at"] = check.At, ["outcome"] = check.Outcome };
                if (check.Outcome == "draft") row["draft"] = check.Draft;
                checks.Add(row);
            }
            var detail = new JsonObject
            {
                ["planID"] = plan.Id, ["folder"] = plan.Folder, ["kind"] = plan.Kind,
                ["revision"] = plan.Revision, ["state"] = plan.State, ["checks"] = checks
            };
            if (plan.Once) detail["once"] = true;
            if (plan.Next != null) detail["nextAt"] = plan.Next.Value;
            var cursor = Digest(DeviceProtocol.Encode(detail));
            reply["nextCursor"] = cursor;
            bool changed = (string?)request["after"] != cursor;
            reply["changed"] = changed;
            if (changed) reply["plan"] = detail;
            return;
        }
        string oid = (string)request["operationID"]!;
        var canonical = request.DeepClone().AsObject();
        if (op == "followStart" && (bool?)canonical["once"] == false) canonical.Remove("once");
        string fingerprint = Fingerprint(canonical);
        var prior = Db.Receipt(grant, oid, fingerprint);
        if (prior != null)
        {
            if (prior["planID"] is JsonValue id) Db.SharedFollowUp(grant, id.GetValue<string>());
            reply["receipt"] = prior;
            return;
        }
        if (Installing || endingFollowUps) throw new DeviceFailure("busy");
        if (op == "followStart") CheckFollowFolder(grant, (string)request["folder"]!);
        reply["receipt"] = Db.MutateFollowUp(grant, request, fingerprint, Store.Now / 1000);
        RecheckFollowUp();
        FollowUpsChanged?.Invoke();
    }

    internal bool CanPauseOrResumeFollowUp(ProjectGrant grant) =>
        Settings.Executor && Settings.Bridge && grant.Files && Link?.Peers.Any(p => p.Id == grant.Peer) == true;

    internal void SetLocalFollowUpPaused(FollowUp plan, ProjectGrant grant, bool pause)
    {
        if (Installing || endingFollowUps) throw new DeviceFailure("busy");
        if (!CanPauseOrResumeFollowUp(grant)) throw new DeviceFailure("notShared");
        Db.SetLocalFollowUpPaused(plan, grant, pause);
        RecheckFollowUp();
        FollowUpsChanged?.Invoke();
    }

    internal void StopLocalFollowUp(FollowUp plan)
    {
        Db.StopLocalFollowUp(plan);
        RecheckFollowUp();
        FollowUpsChanged?.Invoke();
    }

    internal void RecheckFollowUp()
    {
        if (scanning is { } active && (!Settings.Executor || !Settings.Bridge ||
            Db.FollowUps(active.Id).SingleOrDefault() is not { State: "active" } live ||
            live.Revision != active.Revision || Db.FollowUpGrant(active)?.Current() != true))
            scan?.Cancel();
    }

    // Only the dispatcher owns SQLite. A paired phone need not have a live route.
    internal Task PollFollowUps(long now, Func<string, bool> paired)
    {
        if (currentScan is { IsCompleted: false }) return currentScan;
        if (endingFollowUps || Installing || !Settings.Executor || !Settings.Bridge) return Task.CompletedTask;
        return currentScan = CheckDueFollowUps(now, paired);
    }

    private async Task CheckDueFollowUps(long now, Func<string, bool> paired)
    {
        foreach (var plan in Db.FollowUps(through: now))
        {
            if (endingFollowUps || Installing || !Settings.Executor || !Settings.Bridge) break;
            if (Db.FollowUps(plan.Id).SingleOrDefault() != plan) continue;
            var grant = Db.FollowUpGrant(plan);
            if (grant == null || !paired(grant.Peer)) continue;
            if (!grant.Current())
            {
                Db.StopLocalFollowUp(plan);
                FollowUpsChanged?.Invoke();
                continue;
            }
            var claim = Db.ClaimFollowUp(plan, now);
            using var cancel = new CancellationTokenSource();
            scan = cancel;
            scanning = plan;
            bool chinese = Settings.Chinese;
            FollowUpResult result;
            try
            {
                result = await Task.Run(() => ReadFollowUp(grant, plan, chinese, cancel.Token), cancel.Token);
                if (endingFollowUps || cancel.IsCancellationRequested || !Settings.Executor || !Settings.Bridge ||
                    !paired(grant.Peer) || !Db.Authorized(grant)) result = new("failed");
            }
            catch (Exception ex) when (ex is not OutOfMemoryException) { result = new("failed"); }
            finally { scanning = null; scan = null; }
            Db.FinishFollowUp(claim, result);
            if (!endingFollowUps) FollowUpsChanged?.Invoke();
        }
    }

    private async Task CloseFollowUps()
    {
        endingFollowUps = true;
        scan?.Cancel();
        if (currentScan != null)
        {
            try { await currentScan; }
            catch (Exception ex) when (ex is not OutOfMemoryException) { /* recovered as failed at startup */ }
        }
    }
}
