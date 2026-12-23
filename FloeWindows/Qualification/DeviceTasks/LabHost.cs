// SPDX-License-Identifier: MPL-2.0
using System.Collections.Concurrent;
using System.Net;
using System.Text.Json.Nodes;
using Floe.Windows;
using Floe.Windows.Link;
using Floe.Windows.Link.Internal;
using Floe.Windows.Link.Vault;
using Floe.Windows.Link.Wire;

// Console analogue of the UI dispatcher. Serializes all SQLite operations
// and Swift process callbacks while letting wire requests run concurrently.
sealed class LabHost : SynchronizationContext
{
    readonly BlockingCollection<Action> queue = new();
    public override void Post(SendOrPostCallback d, object? state) => queue.Add(() => d(state));
    Task<T> Send<T>(Func<Task<T>> fn)
    {
        var done = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        queue.Add(async () => { try { done.SetResult(await fn()); } catch (Exception e) { done.SetException(e); } });
        return done.Task;
    }
    internal static Task Run(string url)
    {
        var context = new LabHost();
        SetSynchronizationContext(context);
        var host = context.Serve(url);
        while (!host.IsCompleted)
            if (context.queue.TryTake(out var next, 100)) next();
        SetSynchronizationContext(null);
        return host;
    }
    async Task Serve(string url)
    {
        var dir = Environment.GetEnvironmentVariable("FLOE_V2_LAB") ?? throw new InvalidOperationException();
        if (!Path.IsPathFullyQualified(dir) || !Uri.TryCreate(url, UriKind.Absolute, out var model) ||
            model.Host != "127.0.0.1" || model.Scheme != "http") throw new InvalidOperationException();
        bool follow = Environment.GetEnvironmentVariable("FLOE_V2_FOLLOW") == "1";
        var settings = new Preferences { Executor = true, Bridge = follow, Chinese = true, Selected = "fixture", Models = [new("fixture", "Fixture", url, "fixture", "chat", true)] };
        using var db = new Store(Path.Combine(dir, "Data"));
        var app = new Runtime(db, settings);
        NativeLinkTransport? native = null;
        await using var link = new LinkService(new InMemoryVault(),
            key => native = (NativeLinkTransport)NativeLinkTransport.Open(key, new(), true),
            (_, _) => throw new UnauthorizedAccessException());
        await link.StartAsync();
        var input = await Console.In.ReadLineAsync();
        var address = PairingTicket.Decode(input!, native!.CanonicalEndpointId);
        if (address.RelayUrl != null || address.DirectAddresses.Count != 1 ||
           !IPEndPoint.TryParse(address.DirectAddresses.Single(), out var target) ||
           !IPAddress.IsLoopback(target.Address) || target.Port == 0) throw new InvalidDataException("Expected local client");
        var peer = await link.PairAsync(input!);
        var root = Directory.CreateDirectory(Path.Combine(dir, "Project")).FullName;
        var csv = Path.Combine(root, "offers.csv");
        var brief = Path.Combine(root, "notes", "brief.md");
        const string quote = "项目,数量,单价\n支架,3,14\n";
        const string note = "交期周五";
        if (follow)
        {
            Directory.CreateDirectory(Path.Combine(root, "notes"));
            if (File.Exists(csv) || File.Exists(brief)) throw new InvalidDataException();
            File.WriteAllText(csv, quote);
            File.WriteAllText(brief, note);
        }
        db.Grant(peer, root, true);
        link.SetTaskHost(true, (id, r) => Send(() => app.DeviceTask(id, r, () => id == peer)));
        await Console.Out.WriteLineAsync(PairingTicket.Encode(new LinkAddress(native.LocalEndpointId, null, [$"127.0.0.1:{native.Port}"])));
        await Console.Out.FlushAsync();
        while (!File.Exists(Path.Combine(dir, "result-verified")))
        {
            if (follow) await app.PollFollowUps(Store.Now / 1000, id => id == peer && link.Peers.Any(p => p.Id == id));
            await Task.Delay(40);
        }
        if (follow)
        {
            var rows = db.FollowUps();
            var daily = rows.Single(p => !p.Once);
            var once = rows.Single(p => p.Once);
            var checks = db.FollowUpHistory(daily.Id);
            if (daily.State != "stopped" || once.State != "stopped" || daily.Revision != 4 || once.Revision != 1 ||
                checks.Count(c => c.Outcome == "draft" && c.Draft!.Contains("支架") && c.Draft.Contains("42")) != 1 ||
                !checks.Any(c => c.Outcome == "unchanged") ||
                db.FollowUpHistory(once.Id).Single().Draft?.Contains(note) != true ||
                File.ReadAllText(csv) != quote || File.ReadAllText(brief) != note || db.Threads().Count != 0)
                throw new InvalidDataException("Unexpected follow-up state");
        }
        link.InvalidateAccess();
        db.Withdraw(peer);
        if (follow)
        {
            if (db.FollowUps().Count != 0) throw new InvalidDataException();
            Console.Error.WriteLine("PASS Windows C1 host: subtotal 42, unchanged, pause/resume/stop, once, originals unchanged, access removed");
        }
        else if (File.Exists(Path.Combine(dir, "Project", "review.txt")) || db.Threads().Count != 1 || db.Threads().Single().Outcome != "completed") throw new InvalidDataException("Unexpected task state");
        else Console.Error.WriteLine("Windows task service: one completed run, project withdrawn, pairing retained");
        for (int i = 0; i < 650 && !File.Exists(Path.Combine(dir, "client-ended")); i++) await Task.Delay(100);
    }
}
