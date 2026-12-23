// SPDX-License-Identifier: MPL-2.0
using System.Security.Cryptography;
using System.Text.Json.Nodes;
using Floe.Windows.Link;
using Floe.Windows.Link.Internal;
using Floe.Windows.Link.Wire;

if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException();
var root = Directory.CreateTempSubdirectory("floe-quic-");
using var timeout = new CancellationTokenSource(TimeSpan.FromMinutes(2));
var token = timeout.Token;
try
{
    await using var peer = NativeLinkTransport.Factory(RandomNumberGenerator.GetBytes(32));
    int calls = 0;
    Task<JsonObject> List(string id, JsonObject request)
    {
        if (id != peer.LocalEndpointId || (string?)request["operation"] != "listTasks")
            throw new InvalidOperationException("Unexpected authenticated operation");
        Interlocked.Increment(ref calls);
        return Task.FromResult(new JsonObject { ["version"] = 1, ["kind"] = "taskList", ["tasks"] = new JsonArray() });
    }
    var host = new LinkService(root.FullName, List);
    string hostId;
    await using (host)
    {
        await host.StartAsync().WaitAsync(token);
        var ticket = PairingTicket.Encode(await peer.LocalAddressAsync(true, token));
        var peerId = await host.PairAsync(ticket);
        var address = PairingTicket.Decode(await host.PairingTextAsync(), peer.CanonicalEndpointId);
        hostId = address.EndpointId;
        if (host.Peers.Single().Trusted || peerId != peer.LocalEndpointId) throw new Exception("Unexpected initial trust");
        async Task Probe(bool enabled)
        {
            await using var stream = await peer.ConnectAsync(address, token);
            if (stream.RemoteEndpointId != hostId) throw new Exception("Wrong host");
            var reply = EnvelopeCodec.DecodeReply(await stream.RequestAsync(EnvelopeCodec.EncodeRequest(
                new EnvelopeRequest { Operation = EnvelopeOperation.Offers }), token));
            if (reply.RemoteControl != enabled) throw new Exception("Incorrect capability");
            if (!enabled) return;
            var response = EnvelopeCodec.DecodeReply(await stream.RequestAsync(EnvelopeCodec.EncodeRequest(
                new EnvelopeRequest { Operation = EnvelopeOperation.RemoteControl,
                    RemotePayload = """{"version":1,"operation":"listTasks"}"""u8.ToArray() }), token));
            if ((string?)JsonNode.Parse(response.RemotePayload!)?["kind"] != "taskList")
                throw new Exception("Missing authenticated task response");
        }
        await Probe(false);
        await host.SetTrustedAsync(peerId, true);
        await Probe(true);
        await host.SetTrustedAsync(peerId, false);
        await Probe(false);
        await host.RevokeAsync(peerId);
        if (host.Peers.Count != 0 || calls != 1) throw new Exception("Incorrect dispatch count or revocation");
    }
    await using var restarted = new LinkService(root.FullName, List);
    await restarted.StartAsync().WaitAsync(token);
    var restored = PairingTicket.Decode(await restarted.PairingTextAsync(), peer.CanonicalEndpointId);
    if (restored.EndpointId != hostId || restarted.Peers.Count != 0)
        throw new Exception("Identity or revocation lost across restart");
    Console.WriteLine("Windows native QUIC, trust, task list, revocation and DPAPI restart verified.");
}
finally { root.Delete(true); }
