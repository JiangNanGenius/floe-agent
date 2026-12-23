// SPDX-License-Identifier: MPL-2.0

using System.Text;
using System.Text.Json.Nodes;
using Floe.Windows.Link.Wire;
using Xunit;

namespace Floe.Windows.Link.Tests;

public class PairingTicketTests
{
    private const string ValidEndpointId =
        "abcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcd"; // 13 x "abcd" = 52 chars

    private static readonly LinkAddress Address = new(
        EndpointId: ValidEndpointId,
        RelayUrl: "https://relay.example.com",
        DirectAddresses: new[] { "192.168.20.169:11204", "[fd00::1]:11204" });

    private static string Canonical(string value) =>
        EndpointIdUtil.TryCanonicalManaged(value)
        ?? throw new InvalidOperationException("test canonicalizer rejected value");

    [Fact]
    public void RoundTrips()
    {
        string code = PairingTicket.Encode(Address);
        Assert.StartsWith("floe-device:", code, StringComparison.Ordinal);
        LinkAddress parsed = PairingTicket.Decode(code, Canonical);
        Assert.Equal(Address.EndpointId, parsed.EndpointId);
        Assert.Equal(Address.RelayUrl, parsed.RelayUrl);
        Assert.Equal(Address.DirectAddresses, parsed.DirectAddresses);
    }

    [Fact]
    public void OmitsNullRelayUrl()
    {
        var localOnly = new LinkAddress(Address.EndpointId, null, Array.Empty<string>());
        string code = PairingTicket.Encode(localOnly);
        LinkAddress parsed = PairingTicket.Decode(code, Canonical);
        Assert.Null(parsed.RelayUrl);
        Assert.Empty(parsed.DirectAddresses);
        // The JSON must omit the key entirely (Swift synthesized Codable).
        string json = Encoding.UTF8.GetString(
            Convert.FromBase64String(code.Substring(PairingTicket.Prefix.Length)));
        Assert.Null(JsonNode.Parse(json)!["address"]!["relayURL"]);
    }

    [Fact]
    public void RejectsBadPrefixAndBadBase64()
    {
        Assert.Throws<WireException>(() => PairingTicket.Decode("garbage", Canonical));
        Assert.Throws<WireException>(() => PairingTicket.Decode("floe-device:!!!not-base64!!!", Canonical));
    }

    [Fact]
    public void RejectsFutureVersion()
    {
        var ticket = new JsonObject
        {
            ["version"] = 2,
            ["address"] = Address.ToJson(),
        };
        string code = PairingTicket.Prefix + Convert.ToBase64String(
            Encoding.UTF8.GetBytes(ticket.ToJsonString()));
        WireException error = Assert.Throws<WireException>(() => PairingTicket.Decode(code, Canonical));
        Assert.Equal(WireError.UnsupportedVersion, error.Error);
    }

    [Fact]
    public void RejectsNonCanonicalEndpointId()
    {
        var tampered = new LinkAddress(
            Address.EndpointId.ToUpperInvariant(), Address.RelayUrl, Address.DirectAddresses);
        string code = PairingTicket.Encode(tampered);
        Assert.Throws<WireException>(() => PairingTicket.Decode(code, Canonical));
    }

    [Fact]
    public void RejectsTooManyDirectAddresses()
    {
        var wide = new LinkAddress(
            Address.EndpointId, null, Enumerable.Repeat("127.0.0.1:1", 17).ToArray());
        string code = PairingTicket.Encode(wide);
        Assert.Throws<WireException>(() => PairingTicket.Decode(code, Canonical));
    }
}
