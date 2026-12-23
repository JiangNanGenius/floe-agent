// SPDX-License-Identifier: MPL-2.0

using System.Text.Json.Nodes;

namespace Floe.Windows.Link.Wire;

/// <summary>
/// The shareable address hints of one endpoint, mirroring
/// <c>FloeDeviceLinkAddress</c> (Swift) and <c>FloeDeviceLinkAddress</c>
/// (Kotlin). Only <see cref="EndpointId"/> authenticates; relay and direct
/// addresses are dial hints. JSON field names are the frozen Swift Codable
/// names: <c>endpointID</c>, <c>relayURL</c> (omitted when null),
/// <c>directAddresses</c>.
/// </summary>
public sealed record LinkAddress(
    string EndpointId,
    string? RelayUrl,
    IReadOnlyList<string> DirectAddresses)
{
    public const int MaximumDirectAddresses = 16;
    public const int MaximumDirectAddressBytes = 256;
    public const int MaximumRelayUrlBytes = 512;
    public const int MaximumEndpointIdBytes = 128;

    internal JsonObject ToJson()
    {
        var obj = new JsonObject
        {
            ["endpointID"] = EndpointId,
            ["directAddresses"] = new JsonArray(DirectAddresses.Select(a => JsonValue.Create(a)).ToArray()),
        };
        if (RelayUrl is not null)
        {
            obj["relayURL"] = RelayUrl;
        }
        return obj;
    }

    internal static LinkAddress FromJson(JsonObject obj, WireError error)
    {
        string id = JsonStrict.RequiredString(obj, "endpointID", error);
        string? relay = JsonStrict.OptionalString(obj, "relayURL", error);
        JsonArray direct = JsonStrict.RequiredArray(obj, "directAddresses", error);
        if (direct.Count > MaximumDirectAddresses)
        {
            throw new WireException(error);
        }
        var addresses = new List<string>(direct.Count);
        for (int i = 0; i < direct.Count; i++)
        {
            addresses.Add(JsonStrict.RequiredString(direct, i, error));
        }
        return new LinkAddress(id, relay, addresses);
    }

    internal void Validate(WireError error)
    {
        if (EndpointId.Length == 0 ||
            System.Text.Encoding.UTF8.GetByteCount(EndpointId) > MaximumEndpointIdBytes)
        {
            throw new WireException(error);
        }
        if (RelayUrl is not null &&
            System.Text.Encoding.UTF8.GetByteCount(RelayUrl) > MaximumRelayUrlBytes)
        {
            throw new WireException(error);
        }
        if (DirectAddresses.Count > MaximumDirectAddresses ||
            DirectAddresses.Any(a => System.Text.Encoding.UTF8.GetByteCount(a) > MaximumDirectAddressBytes))
        {
            throw new WireException(error);
        }
    }

    /// <summary>Validates a dial hint ("ip:port" or "[v6]:port"), mirroring
    /// <c>DeviceLinkAddressRecovery.isValidDirectAddress</c>.</summary>
    internal static bool IsValidDirectAddress(string value)
    {
        if (value.Length == 0 || value.Length > MaximumDirectAddressBytes)
        {
            return false;
        }
        string candidate = value;
        string? host;
        string portText;
        if (candidate.StartsWith('['))
        {
            int close = candidate.IndexOf(']');
            if (close < 0 || close + 1 >= candidate.Length || candidate[close + 1] != ':')
            {
                return false;
            }
            host = candidate.Substring(1, close - 1);
            portText = candidate[(close + 2)..];
        }
        else
        {
            int colon = candidate.LastIndexOf(':');
            if (colon <= 0)
            {
                return false;
            }
            host = candidate.Substring(0, colon);
            portText = candidate[(colon + 1)..];
        }
        return System.Net.IPAddress.TryParse(host, out _) &&
               ushort.TryParse(portText, out _);
    }
}
