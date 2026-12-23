// SPDX-License-Identifier: MPL-2.0
using System.Diagnostics;
using System.Text.Json.Nodes;
using Floe.Windows.Link;
using Floe.Windows.Link.Internal;
using Floe.Windows.Link.Vault;
using Floe.Windows.Link.Wire;

sealed class Routes : IAsyncDisposable
{
    readonly LinkEngine engine;
    NativeLinkTransport transport = null!;
    string Id => engine.Self;
    Routes()
    {
        engine = new LinkEngine(new InMemoryVault(), key => transport = (NativeLinkTransport)NativeLinkTransport.Open(key, new(), true),
            (_, _) => throw new InvalidOperationException());
    }
    string Ticket => PairingTicket.Encode(new LinkAddress(Id, null, [$"127.0.0.1:{transport.Port}"]));
    async Task Pair(Routes other)
    {
        await engine.PairAsync(other.Ticket);
        await other.engine.PairAsync(Ticket);
    }
    static async Task Until(Func<bool> check, string name)
    {
        var t = Stopwatch.StartNew();
        while (!check())
        {
            if (t.Elapsed.TotalSeconds > 15) throw new TimeoutException(name);
            await Task.Delay(10);
        }
    }

    public static async Task Verify()
    {
        ThreadPool.SetMinThreads(48, 48);
        await using var a = new Routes(); await using var b = new Routes();
        await using var first = new Routes(); await using var spare = new Routes();
        foreach (var n in new[] { a, b, first, spare }) await n.engine.StartAsync();
        await a.Pair(b);
        foreach (var h in new[] { first, spare })
        {
            await h.Pair(a); await h.Pair(b);
            await h.engine.ConfigureAsync(new("center", true, false, true, null, null, [a.Id, b.Id], [a.Id, b.Id]));
        }
        foreach (var n in new[] { a, b })
            await n.engine.ConfigureAsync(new(n == a ? "phone" : "desktop", false, true, false, first.Id, spare.Id, [],
                [first.Id, spare.Id, n == a ? b.Id : a.Id]));
        await Until(() => a.engine.Online(first.Id) && a.engine.Online(spare.Id) &&
            b.engine.Online(first.Id) && b.engine.Online(spare.Id) && a.engine.Discovered.Count == 1, "registration");
        Console.WriteLine("PASS dual registration and discovery");
        await Until(() => a.engine.ForwardHint(first.Id, b.Id) != null && b.engine.ForwardHint(first.Id, a.Id) != null, "forwarding paths");
        using var stop = new CancellationTokenSource(TimeSpan.FromMinutes(3));
        var hint = a.engine.ForwardHint(first.Id, b.Id)!;
        if (hint.RelayUrl != null || !hint.DirectAddresses.Single().StartsWith("127.0.0.1:")) throw new InvalidOperationException();
        await using var inner = await a.transport.ConnectAsync(hint, stop.Token);
        if (inner.RemoteEndpointId != b.Id) throw new InvalidOperationException();
        var query = EnvelopeCodec.EncodeRequest(new() { Operation = EnvelopeOperation.Offers });
        async Task Validate(ILinkConnection connection)
        {
            var caps = EnvelopeCodec.DecodeReply(await connection.RequestAsync(query, stop.Token));
            if (caps.NetworkVersion != 2 || caps.RemoteControl != false) throw new InvalidOperationException();
        }
        await Validate(inner);
        await using var direct = await a.engine.OpenPeer(b.Id, stop.Token);
        await Validate(direct);
        await Until(() => a.engine.ForwardHint(spare.Id, b.Id) != null && b.engine.ForwardHint(spare.Id, a.Id) != null, "standby forwarding");
        await using var alternate = await a.transport.ConnectAsync(a.engine.ForwardHint(spare.Id, b.Id)!, stop.Token);
        if (alternate.RemoteEndpointId != b.Id) throw new InvalidOperationException();
        await Validate(alternate);
        var list = EnvelopeCodec.EncodeRequest(new()
        {
            Operation = EnvelopeOperation.RemoteControl,
            RemotePayload = """{"version":1,"operation":"listTasks"}"""u8.ToArray()
        });
        try
        {
            EnvelopeCodec.DecodeReply(await inner.RequestAsync(list, stop.Token));
            throw new InvalidOperationException("Forwarding granted global control");
        }
        catch (WireException e) when (e.Error == WireError.NotShared) { }
        Console.WriteLine("PASS inner authenticated Iroh via exchange, no direct target hint or relay, no control grant");
        for (int i = 1; i <= 20; i++)
        {
            await Until(() => a.engine.ActiveCenter == first.Id && a.engine.Online(spare.Id), "primary recovered");
            var timing = Stopwatch.StartNew();
            await first.engine.DisconnectPeerAsync(a.Id);
            await Until(() => a.engine.ActiveCenter == spare.Id, "standby");
            await Validate(direct);
            await Validate(alternate);
            var elapsed = timing.ElapsedMilliseconds;
            if (!a.engine.Discovered.Any(x => x.Name == "desktop")) throw new InvalidOperationException("missing executor");
            await Until(() => a.engine.ActiveCenter == first.Id, "restored");
            if (timing.ElapsedMilliseconds > 15000) throw new TimeoutException();
            Console.WriteLine($"round {i} standby_ms={elapsed} restored_ms={timing.ElapsedMilliseconds}");
        }
        await first.engine.ConfigureAsync(new("center", true, false, true, null, null, [b.Id], [a.Id, b.Id]));
        await Until(() => !a.engine.Online(first.Id), "primary withdrew membership");
        if (a.engine.ActiveCenter != null || !a.engine.Online(spare.Id) || a.engine.Discovered.Count != 0)
            throw new InvalidOperationException("Switched after denial");
        await Validate(direct);
        Console.WriteLine("PASS primary refused, backup still live, no failover, independent connection healthy");
    }
    public ValueTask DisposeAsync() => engine.DisposeAsync();
}
