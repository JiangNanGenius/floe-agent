// SPDX-License-Identifier: MPL-2.0

using System.Text;
using System.Text.Json.Nodes;
using Floe.Windows.Link.Internal;
using Floe.Windows.Link.Vault;
using Floe.Windows.Link.Wire;
using Xunit;

namespace Floe.Windows.Link.Tests;

/// <summary>
/// End-to-end remote-control hosting over the in-memory loopback transport:
/// real pairing text, real envelope bytes, real broker trust fencing. These
/// run on any OS; only the production native transport and DPAPI vault are
/// Windows-only.
/// </summary>
public class LoopbackEndToEndTests
{
    private static (LinkService service, LoopbackLinkTransport client, List<(string Peer, JsonObject Request)> log)
        CreateService(LoopbackLinkHub hub)
    {
        var log = new List<(string, JsonObject)>();
        Task<JsonObject> Callback(string peer, JsonObject request)
        {
            lock (log)
            {
                log.Add((peer, request));
            }
            return Task.FromResult<JsonObject>(new JsonObject
            {
                ["version"] = 1,
                ["kind"] = "taskList",
                ["tasks"] = new JsonArray(),
            });
        }
        var service = new LinkService(
            new InMemoryVault(),
            _ => new LoopbackLinkTransport(hub),
            Callback);
        return (service, new LoopbackLinkTransport(hub), log);
    }

    private static async Task<(ILinkConnection connection, string clientId)> PairAndConnectAsync(
        LinkService service, LoopbackLinkTransport client)
    {
        string clientTicket = PairingTicket.Encode(
            await client.LocalAddressAsync(includeDirectAddresses: true, CancellationToken.None));
        string clientId = await service.PairAsync(clientTicket);
        Assert.False(service.Peers.Single().Trusted);
        await service.SetTrustedAsync(clientId, true);
        string serviceTicket = await service.PairingTextAsync();
        LinkAddress serviceAddress = PairingTicket.Decode(serviceTicket, client.CanonicalEndpointId);
        ILinkConnection connection = await client.ConnectAsync(serviceAddress, CancellationToken.None);
        return (connection, clientId);
    }

    [Fact]
    public async Task PairingTextProducesV1Ticket()
    {
        var (service, _, _) = CreateService(new LoopbackLinkHub());
        await using (service)
        {
            await service.StartAsync();
            string code = await service.PairingTextAsync();
            Assert.StartsWith("floe-device:", code, StringComparison.Ordinal);
            LinkAddress address = PairingTicket.Decode(
                code, EndpointIdUtil.TryCanonicalManaged);
            Assert.False(string.IsNullOrEmpty(address.EndpointId));
            Assert.NotEmpty(address.DirectAddresses);
        }
    }

    [Fact]
    public async Task TrustedPeerProbesOffersAndDispatchesRemoteControl()
    {
        var (service, client, log) = CreateService(new LoopbackLinkHub());
        await using (service)
        {
            await service.StartAsync();
            (ILinkConnection connection, string clientId) =
                await PairAndConnectAsync(service, client);
            try
            {
                // v1 offers probe: empty catalog, remoteControl granted.
                byte[] offersReplyBytes = await connection.RequestAsync(
                    EnvelopeCodec.EncodeRequest(new EnvelopeRequest { Operation = EnvelopeOperation.Offers }),
                    CancellationToken.None);
                EnvelopeReply offersReply = EnvelopeCodec.DecodeReply(offersReplyBytes);
                Assert.NotNull(offersReply.Offers);
                Assert.Empty(offersReply.Offers!);
                Assert.True(offersReply.RemoteControl);

                // Typed remote-control round trip.
                var typedRequest = JsonNode.Parse("""{"version":1,"operation":"listTasks"}""")!.AsObject();
                byte[] replyBytes = await connection.RequestAsync(
                    EnvelopeCodec.EncodeRequest(new EnvelopeRequest
                    {
                        Operation = EnvelopeOperation.RemoteControl,
                        RemotePayload = Encoding.UTF8.GetBytes(typedRequest.ToJsonString()),
                    }),
                    CancellationToken.None);
                EnvelopeReply reply = EnvelopeCodec.DecodeReply(replyBytes);
                JsonObject typedResponse = JsonNode.Parse(reply.RemotePayload!)!.AsObject();
                Assert.Equal("taskList", typedResponse["kind"]!.GetValue<string>());

                lock (log)
                {
                    (string peer, JsonObject request) = Assert.Single(log);
                    Assert.Equal(clientId, peer);
                    Assert.Equal("listTasks", request["operation"]!.GetValue<string>());
                }
            }
            finally
            {
                await connection.DisposeAsync();
            }
        }
    }

    [Fact]
    public async Task UntrustedPeerSeesRemoteControlFalseAndNotSharedFailure()
    {
        var (service, client, _) = CreateService(new LoopbackLinkHub());
        await using (service)
        {
            await service.StartAsync();
            // Paired (transport allowed) but the remote-control grant is off.
            (ILinkConnection connection, string clientId) =
                await PairAndConnectAsync(service, client);
            await service.SetTrustedAsync(clientId, enabled: false);
            try
            {
                byte[] offersReplyBytes = await connection.RequestAsync(
                    EnvelopeCodec.EncodeRequest(new EnvelopeRequest { Operation = EnvelopeOperation.Offers }),
                    CancellationToken.None);
                EnvelopeReply offersReply = EnvelopeCodec.DecodeReply(offersReplyBytes);
                Assert.False(offersReply.RemoteControl);

                var typedRequest = JsonNode.Parse("""{"version":1,"operation":"listTasks"}""")!.AsObject();
                byte[] replyBytes = await connection.RequestAsync(
                    EnvelopeCodec.EncodeRequest(new EnvelopeRequest
                    {
                        Operation = EnvelopeOperation.RemoteControl,
                        RemotePayload = Encoding.UTF8.GetBytes(typedRequest.ToJsonString()),
                    }),
                    CancellationToken.None);
                WireException failure = Assert.Throws<WireException>(
                    () => EnvelopeCodec.DecodeReply(replyBytes));
                Assert.Equal(WireError.NotShared, failure.Error);
            }
            finally
            {
                await connection.DisposeAsync();
            }
        }
    }

    [Fact]
    public async Task RevokingTrustFailsRequestsClosed()
    {
        var (service, client, _) = CreateService(new LoopbackLinkHub());
        await using (service)
        {
            await service.StartAsync();
            (ILinkConnection connection, string clientId) =
                await PairAndConnectAsync(service, client);
            try
            {
                await service.SetTrustedAsync(clientId, enabled: false);

                var typedRequest = JsonNode.Parse("""{"version":1,"operation":"listTasks"}""")!.AsObject();
                byte[] replyBytes = await connection.RequestAsync(
                    EnvelopeCodec.EncodeRequest(new EnvelopeRequest
                    {
                        Operation = EnvelopeOperation.RemoteControl,
                        RemotePayload = Encoding.UTF8.GetBytes(typedRequest.ToJsonString()),
                    }),
                    CancellationToken.None);
                WireException failure = Assert.Throws<WireException>(
                    () => EnvelopeCodec.DecodeReply(replyBytes));
                Assert.Equal(WireError.NotShared, failure.Error);

                await service.SetTrustedAsync(clientId, enabled: true);
                byte[] restored = await connection.RequestAsync(
                    EnvelopeCodec.EncodeRequest(new EnvelopeRequest
                    {
                        Operation = EnvelopeOperation.RemoteControl,
                        RemotePayload = Encoding.UTF8.GetBytes(typedRequest.ToJsonString()),
                    }),
                    CancellationToken.None);
                EnvelopeCodec.DecodeReply(restored);
            }
            finally
            {
                await connection.DisposeAsync();
            }
        }
    }

    [Fact]
    public async Task RevokeAsyncRemovesPeerFromStore()
    {
        var (service, client, _) = CreateService(new LoopbackLinkHub());
        await using (service)
        {
            await service.StartAsync();
            (ILinkConnection connection, string clientId) =
                await PairAndConnectAsync(service, client);
            try
            {
                Assert.Single(service.Peers);
                await service.RevokeAsync(clientId);
                Assert.Empty(service.Peers);
                await Assert.ThrowsAsync<LinkException>(
                    () => service.SetTrustedAsync(clientId, enabled: true));
            }
            finally
            {
                await connection.DisposeAsync();
            }
        }
    }

    [Fact]
    public async Task UnpairedPeerIsRefusedAtConnectionBoundary()
    {
        var (service, client, log) = CreateService(new LoopbackLinkHub());
        await using (service)
        {
            await service.StartAsync();
            string serviceTicket = await service.PairingTextAsync();
            LinkAddress serviceAddress = PairingTicket.Decode(serviceTicket, client.CanonicalEndpointId);
            ILinkConnection connection = await client.ConnectAsync(serviceAddress, CancellationToken.None);
            try
            {
                // The engine closes untrusted connections: any request attempt
                // fails instead of reaching the coordinator.
                await Assert.ThrowsAnyAsync<Exception>(async () =>
                {
                    using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
                    await connection.RequestAsync(
                        EnvelopeCodec.EncodeRequest(new EnvelopeRequest { Operation = EnvelopeOperation.Offers }),
                        timeout.Token);
                });
                lock (log)
                {
                    Assert.Empty(log);
                }
            }
            finally
            {
                await connection.DisposeAsync();
            }
        }
    }
}
