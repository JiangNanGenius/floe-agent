// SPDX-License-Identifier: MPL-2.0
using System.Collections.Concurrent;
using System.Text.Json.Nodes;
using Floe.Windows.Link.Wire;

namespace Floe.Windows.Link.Internal;

internal sealed partial class LinkEngine
{
    private readonly SemaphoreSlim configuring = new(1);
    private CancellationTokenSource? networkStop;
    private Task? workers;
    private NetworkDirectory? network;
    private volatile NetworkPolicy? policy;
    private readonly ConcurrentDictionary<string, DeviceMember[]> rosters = new();
    private readonly ConcurrentDictionary<string, bool> health = new();
    private readonly ConcurrentDictionary<string, DatagramBridge> routes = new();
    internal LinkAddress? ForwardHint(string center, string peer) =>
        routes.TryGetValue(center, out var bridge) && IsPairedPeer(peer) ? bridge.Hint(peer) : null;
    internal bool Online(string id) => health.GetValueOrDefault(id);
    // Missing means transport loss. False means authorization or protocol
    // negotiation has not succeeded and must never select another directory.
    internal string? ActiveCenter => SelectCenter(policy, health);
    internal static string? SelectCenter(NetworkPolicy? p, IReadOnlyDictionary<string, bool> available) =>
        p?.Primary is { } a && available.TryGetValue(a, out var allowed) ? (allowed ? a : null) :
        p?.Backup is { } b && available.GetValueOrDefault(b) ? b : null;
    internal IReadOnlyList<DeviceMember> Discovered
    {
        get
        {
            var local = network?.Snapshot() ?? [];
            return (ActiveCenter is { } id && rosters.TryGetValue(id, out var remote) ? local.Concat(remote) : local)
                .Where(m => m.EndpointId != LinkService.NetworkId(Self)).DistinctBy(m => m.EndpointId).ToArray();
        }
    }

    internal Task<string> PairMemberAsync(string endpointId)
    {
        var member = Discovered.SingleOrDefault(m => m.EndpointId == endpointId) ?? throw new DeviceFailure("notShared");
        var canonical = Canonicalize(RequireStarted(), member.EndpointId);
        if (IsPairedPeer(canonical)) throw new DeviceFailure("conflict");
        return PairAsync(PairingTicket.Encode(member.Address with { EndpointId = canonical }));
    }

    internal async Task ConfigureAsync(NetworkPolicy? next)
    {
        await configuring.WaitAsync().ConfigureAwait(false);
        try
        {
            Interlocked.Increment(ref AccessGeneration);
            NetworkHost = null;
            network?.Clear(); network = null;
            if (networkStop != null)
            {
                await networkStop.CancelAsync().ConfigureAwait(false);
                try { if (workers != null) await workers.ConfigureAwait(false); }
                catch (OperationCanceledException) { }
                finally { networkStop.Dispose(); networkStop = null; }
            }
            health.Clear(); rosters.Clear(); policy = null;
            if (next == null || _disposed) return;
            var transport = RequireStarted();
            var paired = Peers.Select(p => p.Id).ToHashSet();
            var centers = new[] { next.Primary, next.Backup }.OfType<string>().ToArray();
            if (centers.Distinct().Count() != centers.Length || centers.Any(x => !paired.Contains(x))) throw new DeviceFailure("notShared");
            var forward = next.ForwardPeers.Where(paired.Contains).Distinct().Take(128).ToArray();
            int port = transport is NativeLinkTransport native ? native.Port : 0;
            var p = next with
            {
                Members = next.Members.Where(paired.Contains).Distinct().Take(128).ToArray(),
                ForwardPeers = forward,
                Forwarder = next.Forwarder && port != 0
            };
            var directory = new NetworkDirectory(p, transport.RelayUrls, TimeProvider.System);
            network = directory; policy = p;
            NetworkHost = (peer, r) => Task.FromResult(directory.Handle(peer, r, _broker.IsTrusted(peer) || HasProject(peer)));
            networkStop = CancellationTokenSource.CreateLinkedTokenSource(_stopping!.Token);
            var token = networkStop.Token;
            var tasks = new List<Task> { Task.Run(async ()=>{
                using var timer=new PeriodicTimer(TimeSpan.FromSeconds(1));
                while(await timer.WaitForNextTickAsync(token)) directory.Expire();
            }) };
            foreach (var center in centers)
            {
                health[center] = false;
                tasks.Add(Task.Run(() => Watch(center, p, null, token)));
                if (port != 0 && forward.Contains(center))
                    tasks.Add(Task.Run(() => Watch(center, p, new DatagramBridge(port, forward.Where(x => x != center)), token)));
            }
            workers = Task.WhenAll(tasks);
        }
        finally { configuring.Release(); }
    }
    internal Func<string, bool> HasProject { get; set; } = _ => false;
    private static JsonObject Query(string operation) => new() { ["version"] = 2, ["operation"] = operation };
    internal static async Task<JsonObject> Request(ILinkConnection c, JsonObject body, CancellationToken token)
    {
        var encoded = EnvelopeCodec.EncodeRequest(new() { Operation = EnvelopeOperation.DeviceNetwork, RemotePayload = DeviceProtocol.Encode(body) });
        var response = EnvelopeCodec.DecodeReply(await c.RequestAsync(encoded, token).ConfigureAwait(false));
        var answer = DeviceProtocol.Decode(response.RemotePayload ?? throw new DeviceFailure("invalidResponse"));
        if ((string?)answer["operation"] != (string?)body["operation"]) throw new DeviceFailure("invalidResponse");
        return answer;
    }
    internal async Task<ILinkConnection> OpenPeer(string id, CancellationToken token)
    {
        var transport = RequireStarted();
        LinkAddress addr;
        lock (_gate) addr = _peers.SingleOrDefault(p => p.Id == id)?.Address ?? throw new DeviceFailure("notShared");
        if (ActiveCenter is { } center && center != id && rosters.TryGetValue(center, out var roster) &&
            roster.FirstOrDefault(m => m.EndpointId == LinkService.NetworkId(id)) is { } member)
            addr = member.Address with { EndpointId = id };
        var c = await transport.ConnectAsync(addr, token).ConfigureAwait(false);
        if (c.RemoteEndpointId != id || !IsPairedPeer(id))
        {
            await c.DisposeAsync().ConfigureAwait(false);
            throw new DeviceFailure("notShared");
        }
        return c;
    }

    // Keep two independent, authenticated sessions warm. The preferred
    // directory is never used as a replacement task executor.
    private async Task Watch(string id, NetworkPolicy p, DatagramBridge? bridge, CancellationToken token)
    {
        using var owned = bridge;
        while (!token.IsCancellationRequested && IsPairedPeer(id))
        {
            bool denied = false;
            try
            {
                await using var c = await OpenPeer(id, token).ConfigureAwait(false);
                var caps = EnvelopeCodec.DecodeReply(await c.RequestAsync(EnvelopeCodec.EncodeRequest(
                    new() { Operation = EnvelopeOperation.Offers }), token).ConfigureAwait(false));
                if (caps.NetworkVersion != 2) throw new DeviceFailure("unsupportedVersion");
                var roles = await Request(c, Query("roles"), token);
                if (!NetworkDirectory.Flag(roles, bridge == null ? "center" : "forwarder")) throw new DeviceFailure("notShared");
                if (bridge != null)
                {
                    routes[id] = bridge;
                    await bridge.Pump(c, token).ConfigureAwait(false);
                }
                else await MaintainLease(id, p, c, token).ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
            catch (Exception e) when (IsTransportFailure(e)) { }
            catch (Exception e) when (e is DeviceFailure or WireException or LinkException or InvalidOperationException or FormatException or InvalidDataException)
            { denied = true; }
            finally
            {
                if (bridge != null)
                {
                    routes.TryRemove(id, out _);
                    bridge.Reset();
                }
                if (bridge == null)
                {
                    if (denied) health[id] = false; else health.TryRemove(id, out _);
                    rosters.TryRemove(id, out _);
                }
            }
            if (denied) return;
            await Task.Delay(500, token).ConfigureAwait(false);
        }
    }
    internal static bool IsTransportFailure(Exception e) => e is
        LinkException
        {
            Code: LinkErrorCode.Unavailable or LinkErrorCode.EndpointClosed or LinkErrorCode.RelayUnavailable
            or LinkErrorCode.MissingAddress or LinkErrorCode.TimedOut
        } or
        IOException or System.Net.Sockets.SocketException or TimeoutException;

    private async Task MaintainLease(string center, NetworkPolicy p, ILinkConnection c, CancellationToken token)
    {
        long renew = 0;
        while (!token.IsCancellationRequested)
        {
            if (Environment.TickCount64 >= renew)
            {
                var addr = await RequireStarted().LocalAddressAsync(true, token);
                var registration = NetworkDirectory.Describe(new(p.Name, LinkService.NetworkId(Self), p.Executor, p.Center, p.Forwarder, addr));
                registration.Remove("endpointID");
                registration["version"] = 2; registration["operation"] = "register";
                var lease = await Request(c, registration, token);
                if ((int?)lease["leaseSeconds"] != 60) throw new DeviceFailure("invalidResponse");
                renew = Environment.TickCount64 + 20000;
            }
            var reply = await Request(c, Query("members"), token);
            if (reply["members"] is not JsonArray rows || rows.Count > 128) throw new DeviceFailure("invalidResponse");
            var valid = new List<DeviceMember>();
            foreach (var row in rows)
            {
                if (row is not JsonObject o) throw new DeviceFailure("invalidResponse");
                var key = NetworkDirectory.Hex(o, "endpointID");
                if (key == LinkService.NetworkId(Self)) continue;
                var member = NetworkDirectory.Member(o, key, RequireStarted().RelayUrls);
                if (valid.Any(m => m.EndpointId == key)) throw new DeviceFailure("invalidResponse");
                valid.Add(member);
            }
            token.ThrowIfCancellationRequested();
            rosters[center] = valid.ToArray(); health[center] = true;
            await Task.Delay(2500, token).ConfigureAwait(false);
        }
    }
}
