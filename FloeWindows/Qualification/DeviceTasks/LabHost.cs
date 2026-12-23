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
        var settings = new Preferences { Executor = true, Selected = "fixture", Models = [new("fixture", "Fixture", url, "fixture", "chat", true)] };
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
        db.Grant(peer, Directory.CreateDirectory(Path.Combine(dir, "Project")).FullName, true);
        link.SetTaskHost(true, (id, r) => Send(() => app.DeviceTask(id, r, () => id == peer)));
        await Console.Out.WriteLineAsync(PairingTicket.Encode(new LinkAddress(native.LocalEndpointId, null, [$"127.0.0.1:{native.Port}"])));
        await Console.Out.FlushAsync();
        while (!File.Exists(Path.Combine(dir, "result-verified"))) await Task.Delay(40);
        link.InvalidateAccess();
        db.Withdraw(peer);
        if (File.Exists(Path.Combine(dir, "Project", "review.txt")) || db.Threads().Count != 1 || db.Threads().Single().Outcome != "completed") throw new InvalidDataException("Unexpected task state");
        Console.Error.WriteLine("Windows task service: one completed run, project withdrawn, pairing retained");
        for (int i = 0; i < 650 && !File.Exists(Path.Combine(dir, "client-ended")); i++) await Task.Delay(100);
    }
}
