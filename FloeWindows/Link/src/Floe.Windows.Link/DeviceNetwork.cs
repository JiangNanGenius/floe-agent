// SPDX-License-Identifier: MPL-2.0
using System.Text.Json.Nodes;
using System.Net;
using System.Net.Sockets;
using Floe.Windows.Link.Wire;

namespace Floe.Windows.Link;

public sealed record NetworkPolicy(string Name, bool Center, bool Executor, bool Forwarder,
    string? Primary, string? Backup, IReadOnlyCollection<string> Members, IReadOnlyCollection<string> ForwardPeers);
public sealed record DeviceMember(string Name, string EndpointId, bool Executor, bool Center, bool Forwarder, LinkAddress Address);

public sealed partial class LinkService
{
    public IReadOnlyList<DeviceMember> Members => _engine.Discovered;
    public string? ActiveCenter => _engine.ActiveCenter;
    public Task ConfigureNetworkAsync(NetworkPolicy policy, IEnumerable<string>? projectPeers = null)
    {
        var active = (projectPeers ?? []).ToHashSet();
        _engine.HasProject = active.Contains;
        return _engine.ConfigureAsync(policy);
    }
    public void InvalidateAccess() => Interlocked.Increment(ref _engine.AccessGeneration);
    public Task<string> PairMemberAsync(string endpointId) => _engine.PairMemberAsync(endpointId);

    // Iroh 1.x formats public keys as hex. Older tickets can carry the same
    // 32 bytes as unpadded base32. This conversion grants no trust.
    public static string NetworkId(string id)
    {
        if (id.Length == 64 && id.All(Uri.IsHexDigit)) return id.ToLowerInvariant();
        if (id.Length != 52) throw new DeviceFailure("invalidResponse");
        Span<byte> raw = stackalloc byte[32];
        int bits = 0, buf = 0, i = 0;
        foreach (var c in id.ToLowerInvariant())
        {
            int digit = "abcdefghijklmnopqrstuvwxyz234567".IndexOf(c);
            if (digit < 0) throw new DeviceFailure("invalidResponse");
            buf = (buf << 5) | digit;
            bits += 5;
            if (bits >= 8) { bits -= 8; raw[i++] = (byte)(buf >> bits); }
        }
        if ((buf & 15) != 0) throw new DeviceFailure("invalidResponse");
        return Convert.ToHexStringLower(raw);
    }
}

internal sealed class NetworkDirectory(NetworkPolicy policy, IReadOnlyList<string> relays, TimeProvider clock)
{
    private readonly object gate = new();
    private readonly Dictionary<string, (DeviceMember Value, long At)> leases = [];
    private readonly Dictionary<string, Queue<(string From, string Bytes, long At)>> packets = [];
    private readonly HashSet<string> members = policy.Members.Select(LinkService.NetworkId).ToHashSet();
    private readonly HashSet<string> forward = policy.ForwardPeers.Select(LinkService.NetworkId).ToHashSet();
    private bool closed;
    internal DeviceMember[] Snapshot()
    {
        lock (gate) { Expire(); return leases.Values.Select(x => x.Value).ToArray(); }
    }
    internal void Clear()
    {
        lock (gate) { closed = true; leases.Clear(); packets.Clear(); }
    }
    internal void Expire()
    {
        lock (gate)
        {
            foreach (var id in leases.Where(x => clock.GetElapsedTime(x.Value.At).TotalSeconds >= 60).Select(x => x.Key).ToArray()) leases.Remove(id);
            foreach (var q in packets.Values)
                while (q.TryPeek(out var first) && clock.GetElapsedTime(first.At).TotalSeconds >= 3) q.Dequeue();
        }
    }
    internal static string Hex(JsonObject o, string key)
    {
        string s = DeviceProtocol.Text(o, key, 64);
        if (s.Length != 64 || s != LinkService.NetworkId(s)) throw new DeviceFailure("invalidResponse");
        return s;
    }
    internal static bool Flag(JsonObject o, string key) => o[key] is JsonValue v && v.TryGetValue<bool>(out var b) ?
        b : throw new DeviceFailure("invalidResponse");

    internal static bool IsDirectHint(string s)
    {
        if (s.Length > 96 || !LinkAddress.IsValidDirectAddress(s) || !IPEndPoint.TryParse(s, out var ep) || ep.Port == 0)
            return false;
        var address = ep.Address;
        if (address.AddressFamily == AddressFamily.InterNetworkV6)
            return s.StartsWith('[') && !s.Contains('%') && !address.Equals(IPAddress.IPv6Any) &&
                !address.IsIPv6Multicast && (!address.IsIPv4MappedToIPv6 || IsUnicast(address.MapToIPv4()));
        return IsUnicast(address) && s[..s.LastIndexOf(':')] == address.ToString();

        static bool IsUnicast(IPAddress ip) => !ip.Equals(IPAddress.Any) && ip.GetAddressBytes()[0] < 224;
    }

    internal static DeviceMember Member(JsonObject o, string id, IReadOnlyList<string> permitted)
    {
        string name = DeviceProtocol.Text(o, "name", 128);
        if (name.Any(char.IsControl) || o["directAddresses"] is not JsonArray a || a.Count > 16) throw new DeviceFailure("invalidResponse");
        var addresses = new List<string>();
        foreach (var item in a)
        {
            if (item is not JsonValue v || !v.TryGetValue<string>(out var s) || !IsDirectHint(s))
                throw new DeviceFailure("invalidResponse");
            addresses.Add(s);
        }
        string? relay = o.ContainsKey("relayURL") ? DeviceProtocol.Text(o, "relayURL", 512) : null;
        if (relay != null && (!permitted.Contains(relay) || !relay.StartsWith("https://", StringComparison.OrdinalIgnoreCase)))
            throw new DeviceFailure("notShared");
        return new(name, id, Flag(o, "executor"), Flag(o, "center"), Flag(o, "forwarder"), new(id, relay, addresses));
    }

    internal static JsonObject Describe(DeviceMember member)
    {
        var o = member.Address.ToJson();
        o["name"] = member.Name; o["center"] = member.Center; o["executor"] = member.Executor; o["forwarder"] = member.Forwarder;
        return o;
    }

    internal static List<(string Id, string Bytes)> ParsePackets(JsonObject r, string key)
    {
        if (r["packets"] is not JsonArray a || a.Count > 32) throw new DeviceFailure("invalidResponse");
        var result = new List<(string, string)>();
        foreach (var entry in a)
        {
            if (entry is not JsonObject p || p.Count != 2) throw new DeviceFailure("invalidResponse");
            var id = Hex(p, key);
            string bytes = DeviceProtocol.Text(p, "bytes", 2732);
            Span<byte> buffer = new byte[2048];
            if (!Convert.TryFromBase64String(bytes, buffer, out var n) || n < 1 || Convert.ToBase64String(buffer[..n]) != bytes)
                throw new DeviceFailure("invalidResponse");
            result.Add((id, bytes));
        }
        return result;
    }

    internal JsonObject Handle(string authenticated, JsonObject r, bool executor)
    {
        string peer = LinkService.NetworkId(authenticated);
        string op = DeviceProtocol.Text(r, "operation", 32);
        var reply = new JsonObject { ["version"] = 2, ["operation"] = op };
        lock (gate)
        {
            if (closed) throw new DeviceFailure("notShared");
            bool center = policy.Center && members.Contains(peer);
            bool relay = policy.Forwarder && forward.Contains(peer);
            Expire();
            switch (op)
            {
                case "roles" when r.Count == 2:
                    reply["center"] = center; reply["executor"] = policy.Executor && executor; reply["forwarder"] = relay;
                    break;
                case "register":
                    if (!center) throw new DeviceFailure("notShared");
                    if (r.Count != (r.ContainsKey("relayURL") ? 8 : 7) || r.ContainsKey("endpointID")) throw new DeviceFailure("invalidResponse");
                    if (leases.Count >= 128 && !leases.ContainsKey(peer)) throw new DeviceFailure("busy");
                    leases[peer] = (Member(r, peer, relays), clock.GetTimestamp());
                    reply["leaseSeconds"] = 60;
                    break;
                case "members" when r.Count == 2:
                    if (!center) throw new DeviceFailure("notShared");
                    reply["members"] = new JsonArray(leases.Where(p => p.Key != peer).Select(p => Describe(p.Value.Value)).ToArray());
                    break;
                case "exchange" when r.Count == 3:
                    if (!relay) throw new DeviceFailure("notShared");
                    var batch = ParsePackets(r, "to");
                    if (batch.Any(p => p.Id == peer || !forward.Contains(p.Id))) throw new DeviceFailure("notShared");
                    foreach (var (to, bytes) in batch)
                    {
                        if (!packets.TryGetValue(to, out var q)) packets[to] = q = new();
                        if (q.Count >= 128) q.Dequeue();
                        q.Enqueue((peer, bytes, clock.GetTimestamp()));
                    }
                    var result = new JsonArray();
                    if (packets.TryGetValue(peer, out var inbox))
                        while (result.Count < 32 && inbox.TryDequeue(out var item))
                            result.Add(new JsonObject { ["from"] = item.From, ["bytes"] = item.Bytes });
                    reply["packets"] = result;
                    break;
                default: throw new DeviceFailure("invalidResponse");
            }
            return reply;
        }
    }
}
