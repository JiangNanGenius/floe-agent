// SPDX-License-Identifier: MPL-2.0
using System.Text.Json.Nodes;
using Floe.Windows.Link.Internal;
using Floe.Windows.Link.Wire;
using Xunit;

namespace Floe.Windows.Link.Tests;

public class NetworkPolicyTests
{
    private static readonly string A = new('a', 64), B = new('b', 64), C = new('c', 64);
    private static NetworkPolicy Policy => new("host", true, true, true, A, B, [A, B], [A, B]);
    private sealed class Clock : TimeProvider
    {
        public long Seconds;
        public override long TimestampFrequency => 1;
        public override long GetTimestamp() => Seconds;
    }
    private static JsonObject Query(string op) => new() { ["version"] = 2, ["operation"] = op };
    private static JsonObject Register()
    {
        var request = Query("register");
        request["name"] = "Desktop";
        request["directAddresses"] = new JsonArray("127.0.0.1:12345");
        request["executor"] = true;
        request["center"] = false; request["forwarder"] = false;
        return request;
    }
    private static JsonObject Exchange(string? target = null)
    {
        var request = Query("exchange");
        var packets = new JsonArray();
        if (target != null) packets.Add(new JsonObject { ["to"] = target, ["bytes"] = "AQ==" });
        request["packets"] = packets;
        return request;
    }

    [Fact]
    public void DisabledOrDeniedPrimaryNeverSelectsStandby()
    {
        var states = new Dictionary<string, bool> { [A] = true, [B] = true };
        Assert.Equal(A, LinkEngine.SelectCenter(Policy, states));
        states[A] = false;
        Assert.Null(LinkEngine.SelectCenter(Policy, states));
        states.Remove(A);
        Assert.Equal(B, LinkEngine.SelectCenter(Policy, states));
        Assert.True(LinkEngine.IsTransportFailure(new LinkException(LinkErrorCode.TimedOut, "timeout")));
        foreach (var code in new[] { LinkErrorCode.PeerNotAuthorized, LinkErrorCode.UnsupportedVersion,
                                     LinkErrorCode.RelayNotAllowed, LinkErrorCode.InvalidResponse })
            Assert.False(LinkEngine.IsTransportFailure(new LinkException(code, "refused")));
        Assert.False(LinkEngine.IsTransportFailure(new WireException(WireError.NotShared)));
    }

    [Fact]
    public void RegistrationUsesAuthenticatedIdentityAndExpires()
    {
        var clock = new Clock();
        var directory = new NetworkDirectory(Policy, [], clock);
        JsonObject Run(string who, JsonObject r) => directory.Handle(who, r, false);
        Assert.False((bool)Run(A, Query("roles"))["executor"]!);
        Assert.Throws<DeviceFailure>(() => Run(C, Register()));
        foreach (var bad in new[] { "0.0.0.0:1", "224.0.0.1:3", "[::]:1", "[ff02::1]:5", "127.0.0.1:0", "127.1:10" })
            Assert.False(NetworkDirectory.IsDirectHint(bad));
        Assert.True(NetworkDirectory.IsDirectHint("[::1]:1234"));
        var forged = Register();
        forged["endpointID"] = B;
        Assert.Throws<DeviceFailure>(() => Run(A, forged));
        var relay = Register();
        relay["relayURL"] = "https://unknown.example/";
        Assert.Throws<DeviceFailure>(() => Run(A, relay));
        Assert.Equal(60, (int)Run(A, Register())["leaseSeconds"]!);
        Assert.Empty(Run(A, Query("members"))["members"]!.AsArray());
        clock.Seconds = 59;
        Assert.Equal(A, (string?)Run(B, Query("members"))["members"]![0]!["endpointID"]);
        clock.Seconds++;
        Assert.Empty(directory.Snapshot());
    }

    [Fact]
    public void ForwarderRequiresBothGrantsAndPurgesExpiredPackets()
    {
        var clock = new Clock();
        var d = new NetworkDirectory(Policy with { Center = false }, [], clock);
        JsonObject Run(string who, JsonObject r) => d.Handle(who, r, false);
        Assert.Throws<DeviceFailure>(() => Run(A, Register()));
        Assert.Throws<DeviceFailure>(() => Run(A, Exchange(C)));
        Assert.Throws<DeviceFailure>(() => Run(C, Exchange(A)));
        Assert.Throws<DeviceFailure>(() => Run(A, Exchange(A)));
        var forged = Exchange(B);
        forged["packets"]![0]!["from"] = C;
        Assert.Throws<DeviceFailure>(() => Run(A, forged));
        var huge = Exchange(B);
        huge["packets"]![0]!["bytes"] = Convert.ToBase64String(new byte[2049]);
        Assert.Throws<DeviceFailure>(() => Run(A, huge));
        Run(A, Exchange(B));
        Assert.Equal(A, (string?)Run(B, Exchange())["packets"]![0]!["from"]);
        Run(A, Exchange(B));
        clock.Seconds = 3;
        Assert.Empty(Run(B, Exchange())["packets"]!.AsArray());
        Run(A, Exchange(B));
        d.Clear();
        Assert.Throws<DeviceFailure>(() => Run(B, Exchange()));
    }

    [Fact]
    public void IdentityAndPayloadMustBeUnambiguous()
    {
        Assert.Equal(new string('0', 64), LinkService.NetworkId(new string('a', 52)));
        Assert.Throws<DeviceFailure>(() => LinkService.NetworkId(new string('a', 51) + "b"));
        Assert.Throws<DeviceFailure>(() => DeviceProtocol.Decode(
            """{"version":2,"operation":"roles","operation":"register"}"""u8.ToArray()));
        Assert.Throws<DeviceFailure>(() => DeviceProtocol.Decode(new byte[DeviceProtocol.Limit + 1]));
    }
}
