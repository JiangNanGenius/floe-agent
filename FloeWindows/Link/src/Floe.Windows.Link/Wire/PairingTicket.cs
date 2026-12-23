// SPDX-License-Identifier: MPL-2.0

using System.Text;
using System.Text.Json.Nodes;

namespace Floe.Windows.Link.Wire;

/// <summary>
/// The text handshake shared with Apple and Android peers:
/// <c>floe-device:</c> + standard padded base64 of the v1 JSON ticket
/// <c>{"version":1,"address":{"endpointID":…,"relayURL":…,"directAddresses":[…]}}</c>.
/// Parsing is strict and mirrors
/// <c>DeviceHistoryPairingTicket.init(code:)</c> /
/// <c>DeviceHistoryPairingTicket.parse</c>.
/// </summary>
public static class PairingTicket
{
    public const string Prefix = "floe-device:";
    public const int MaximumCodeBytes = 8_192;
    private const int WireVersion = 1;

    /// <summary>Encode the local address into the shareable text form.</summary>
    public static string Encode(LinkAddress address)
    {
        var ticket = new JsonObject
        {
            ["version"] = WireVersion,
            ["address"] = address.ToJson(),
        };
        string json = ticket.ToJsonString();
        return Prefix + Convert.ToBase64String(Encoding.UTF8.GetBytes(json));
    }

    /// <summary>
    /// Parse and strictly validate a peer-supplied ticket.
    /// </summary>
    /// <param name="code">The peer-supplied pairing text.</param>
    /// <param name="canonicalize">
    /// Authoritative endpoint-ID canonicalizer (the native binding in
    /// production, a test double in unit tests). Must return the canonical
    /// ID or null when invalid.
    /// </param>
    /// <exception cref="WireException">Thrown with
    /// <see cref="WireError.UnsupportedVersion"/> or
    /// <see cref="WireError.InvalidResponse"/> exactly like the peers.</exception>
    public static LinkAddress Decode(string code, Func<string, string?> canonicalize)
    {
        string trimmed = code.Trim();
        if (Encoding.UTF8.GetByteCount(trimmed) > MaximumCodeBytes ||
            !trimmed.StartsWith(Prefix, StringComparison.Ordinal))
        {
            throw new WireException(WireError.InvalidResponse);
        }

        byte[] payload;
        try
        {
            payload = Convert.FromBase64String(trimmed[Prefix.Length..]);
        }
        catch (FormatException)
        {
            throw new WireException(WireError.InvalidResponse);
        }

        JsonNode? node;
        try
        {
            node = JsonNode.Parse(payload);
        }
        catch (System.Text.Json.JsonException)
        {
            throw new WireException(WireError.InvalidResponse);
        }
        if (node is not JsonObject ticket)
        {
            throw new WireException(WireError.InvalidResponse);
        }

        int version = JsonStrict.RequiredInt32(ticket, "version", WireError.InvalidResponse);
        if (version != WireVersion)
        {
            throw new WireException(WireError.UnsupportedVersion);
        }

        JsonObject addressJson = JsonStrict.RequiredObject(ticket, "address", WireError.InvalidResponse);
        LinkAddress address = LinkAddress.FromJson(addressJson, WireError.InvalidResponse);
        address.Validate(WireError.InvalidResponse);

        string? canonical = canonicalize(address.EndpointId);
        if (canonical is null)
        {
            throw new WireException(WireError.InvalidResponse);
        }
        if (!string.Equals(canonical, address.EndpointId, StringComparison.Ordinal))
        {
            throw new WireException(WireError.InvalidResponse);
        }
        return address;
    }
}
