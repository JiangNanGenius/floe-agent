// SPDX-License-Identifier: MPL-2.0

using System.Text;
using System.Text.Json.Nodes;
using Floe.Windows.Link.Internal;
using Floe.Windows.Link.Vault;
using Floe.Windows.Link.Wire;
using Xunit;

namespace Floe.Windows.Link.Tests;

public class BrokerAndVaultTests
{
    private static byte[] Bytes(JsonObject obj) => Encoding.UTF8.GetBytes(obj.ToJsonString());

    [Fact]
    public async Task BrokerRejectsUntrustedPeer()
    {
        var broker = new RemoteControlBroker((_, _) =>
            Task.FromResult<JsonObject>(new JsonObject { ["version"] = 1, ["kind"] = "taskList", ["tasks"] = new JsonArray() }));
        broker.SetTrusted(Array.Empty<string>());
        WireException error = await Assert.ThrowsAsync<WireException>(() =>
            broker.HandleAsync("db3e8e19a57a34f14f9cbc4a1a3c7f8d2e4a6b9c1d3e5f7abcde",
                Bytes(JsonNode.Parse("""{"version":1,"operation":"listTasks"}""")!.AsObject())));
        Assert.Equal(WireError.NotShared, error.Error);
    }

    [Fact]
    public async Task BrokerRevalidationFailsClosedRequestsAfterRevocation()
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var broker = new RemoteControlBroker(async (_, _) =>
        {
            entered.TrySetResult();
            await release.Task;
            return new JsonObject { ["version"] = 1, ["kind"] = "taskList", ["tasks"] = new JsonArray() };
        });
        string peer = "db3e8e19a57a34f14f9cbc4a1a3c7f8d2e4a6b9c1d3e5f7abcde";
        broker.SetTrusted(new[] { peer });

        Task<byte[]> pending = broker.HandleAsync(
            peer, Bytes(JsonNode.Parse("""{"version":1,"operation":"listTasks"}""")!.AsObject()));
        await entered.Task;
        broker.SetTrusted(Array.Empty<string>());
        release.TrySetResult();

        WireException error = await Assert.ThrowsAsync<WireException>(() => pending);
        Assert.Equal(WireError.NotShared, error.Error);
    }

    [Fact]
    public async Task BrokerSurfacesCallbackFailureAsUnavailableShape()
    {
        var broker = new RemoteControlBroker((_, _) =>
            throw new InvalidOperationException("coordinator exploded"));
        string peer = "db3e8e19a57a34f14f9cbc4a1a3c7f8d2e4a6b9c1d3e5f7abcde";
        broker.SetTrusted(new[] { peer });
        await Assert.ThrowsAsync<InvalidOperationException>(() => broker.HandleAsync(
            peer, Bytes(JsonNode.Parse("""{"version":1,"operation":"listTasks"}""")!.AsObject())));
    }

    [Fact]
    public async Task BrokerValidatesResponseShape()
    {
        var broker = new RemoteControlBroker((_, _) =>
            Task.FromResult<JsonObject>(JsonNode.Parse(
                """{"version":1,"kind":"question","question":{"operationID":"x","accepted":true,"alreadySettled":false}}""")!.AsObject()));
        string peer = "db3e8e19a57a34f14f9cbc4a1a3c7f8d2e4a6b9c1d3e5f7abcde";
        broker.SetTrusted(new[] { peer });
        WireException error = await Assert.ThrowsAsync<WireException>(() => broker.HandleAsync(
            peer, Bytes(JsonNode.Parse("""{"version":1,"operation":"listTasks"}""")!.AsObject())));
        Assert.Equal(WireError.InvalidResponse, error.Error);
    }

    [Fact]
    public void InMemoryVaultPersistsIdentityAndPeers()
    {
        var vault = new InMemoryVault();
        byte[] identity = vault.LoadOrCreateIdentity();
        Assert.Equal(32, identity.Length);
        Assert.Equal(identity, vault.LoadOrCreateIdentity());

        var address = new LinkAddress(
            "db3e8e19a57a34f14f9cbc4a1a3c7f8d2e4a6b9c1d3e5f7abcde", null,
            new[] { "127.0.0.1:49152" });
        vault.SavePeers(new[] { new StoredPeer(address.EndpointId, "Mac", true, address) });
        StoredPeer peer = Assert.Single(vault.LoadPeers());
        Assert.Equal("Mac", peer.Name);
        Assert.True(peer.Trusted);
        Assert.Equal(address, peer.Address);
    }

    [Fact]
    public void FileVaultIsWindowsOnlyOnThisPlatform()
    {
        var vault = new FileVault(Path.Combine(Path.GetTempPath(), "floe-link-vault-test"));
        if (OperatingSystem.IsWindows())
        {
            byte[] identity = vault.LoadOrCreateIdentity();
            Assert.Equal(32, identity.Length);
            Assert.Equal(identity, vault.LoadOrCreateIdentity());
            vault.SavePeers(Array.Empty<StoredPeer>());
            Assert.Empty(vault.LoadPeers());
        }
        else
        {
            Assert.Throws<PlatformNotSupportedException>(() => vault.LoadOrCreateIdentity());
        }
    }
}
