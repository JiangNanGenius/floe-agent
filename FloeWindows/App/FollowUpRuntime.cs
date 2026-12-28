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

    // Only a previously bound child can lose visibility independently of its grant.
    // Check the root component of the existing directory key, including its Windows file ID.
    private static IDisposable PinControlRoot(ProjectGrant grant, FollowUp plan)
    {
        if (plan.Folder == "." || string.IsNullOrEmpty(plan.Binding)) throw new DeviceFailure("notShared");
        var root = BindFollowFolder(grant, ".", out var key);
        try
        {
            var prior = plan.Binding.Split(':');
            var live = key.Split(':');
            bool same = prior.Length == live.Length && prior[0] == live[0] &&
                prior.Skip(1).Select((part, i) => part.Length == live[i + 1].Length &&
                    part.All(char.IsAsciiHexDigitUpper)).All(valid => valid) && (live[0] switch
            {
                "win" when live.Length == 7 => prior[1] == live[1] && prior[2] == live[2] && prior[5] == live[5],
                "compat" when live.Length == 3 => prior[1] == live[1],
                _ => false
            });
            if (!same) throw new DeviceFailure("notShared");
            return root;
        }
        catch { root.Dispose(); throw; }
    }

    private void HandleFollowUp(ProjectGrant grant, JsonObject request, JsonObject reply, Func<ProjectGrant> current)
    {
        if (!Settings.Executor || !grant.Files || !Db.Authorized(grant)) throw new DeviceFailure("notShared");
        string op = (string)request["operation"]!;
        if (op == "followStatus")
        {
            var plan = Db.SharedFollowUp(grant, (string)request["planID"]!);
            var checks = new JsonArray();
            bool readable;
            using (var first = PinFollowFolder(grant, plan))
            {
                readable = first != null;
                if (readable)
                {
                    foreach (var check in Db.FollowUpHistory(plan.Id))
                    {
                        var row = new JsonObject { ["at"] = check.At, ["outcome"] = check.Outcome };
                        if (check.Outcome == "draft") row["draft"] = check.Draft;
                        checks.Add(row);
                    }
                }
            }
            if (current() != grant || !Settings.Executor) throw new DeviceFailure("notShared");
            if (Db.SharedFollowUp(grant, plan.Id) != plan) throw new DeviceFailure("conflict");
            using var directory = readable ? PinFollowFolder(grant, plan) : null;
            using var root = directory == null ? PinControlRoot(grant, plan) : null;
            if (directory == null) checks.Clear();
            var detail = new JsonObject
            {
                ["planID"] = plan.Id, ["folder"] = plan.Folder, ["kind"] = plan.Kind,
                ["revision"] = plan.Revision, ["state"] = plan.State, ["checks"] = checks
            };
            if (plan.Once) detail["once"] = true;
            if (plan.Next != null) detail["nextAt"] = plan.Next.Value;
            // Domain-separate control-only snapshots even when the readable history was empty.
            var payload = DeviceProtocol.Encode(detail);
            var cursor = directory == null ? Digest([0, .. payload]) : Digest(payload);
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
        bool ReplayReceipt()
        {
            var prior = Db.Receipt(grant, oid, fingerprint);
            if (prior == null) return false;
            if (prior["planID"] is JsonValue id) Db.SharedFollowUp(grant, id.GetValue<string>());
            reply["receipt"] = prior;
            return true;
        }
        if (ReplayReceipt()) return;
        if (Installing || endingFollowUps) throw new DeviceFailure("busy");
        try { reply["receipt"] = Db.MutateFollowUp(grant, request, fingerprint, Store.Now / 1000); }
        catch (DeviceFailure e) when (e.Code == "notShared" && op == "followControl" &&
                                       (string?)request["action"] == "resume")
        {
            if (current() != grant || !Settings.Executor) throw;
            if (Fingerprint(request) != fingerprint) throw new DeviceFailure("conflict");
            if (ReplayReceipt()) return;
            var plan = Db.SharedFollowUp(grant, (string)request["planID"]!);
            using var root = PinControlRoot(grant, plan);
            if (plan.State != "paused" || plan.Revision != (int)request["revision"]!)
                throw new DeviceFailure("conflict");
            // Confirm loss of child access while the original project root is pinned.
            using var restored = PinFollowFolder(grant, plan);
            if (restored == null && !plan.Once)
                Db.RejectFolderResume(grant, plan, oid, fingerprint);
            throw new DeviceFailure("conflict");
        }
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
            // Reject replaced directories before a recurring claim can evict old history.
            // A one-shot with a missing child still records its single failed check.
            bool valid = grant.Current();
            if (valid && !plan.Once)
            {
                using var directory = PinFollowFolder(grant, plan);
                valid = directory != null;
            }
            if (!valid)
            {
                Db.RetireFollowFolder(plan);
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
