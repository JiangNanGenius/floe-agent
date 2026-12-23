// SPDX-License-Identifier: MPL-2.0
using System.Net;
using System.Net.Sockets;
using System.Text.Json.Nodes;
using Floe.Windows.Link.Wire;

namespace Floe.Windows.Link.Internal;

// One connected loopback socket per inner peer and outer forwarding path.
// The OS filters the UDP source to the local Iroh socket. No peer ever
// supplies a local IP/port. The inner QUIC handshake remains authoritative.
internal sealed class DatagramBridge : IDisposable
{
    readonly Dictionary<string, Socket> sockets = new();
    readonly byte[] scratch = new byte[2049];
    internal DatagramBridge(int port, IEnumerable<string> authorized)
    {
        if (port is < 1 or > 65535) throw new ArgumentOutOfRangeException(nameof(port));
        try
        {
            foreach (string peer in authorized)
            {
                string id = LinkService.NetworkId(peer);
                if (sockets.ContainsKey(id)) continue;
                var socket = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
                sockets.Add(id, socket);
                socket.Bind(new IPEndPoint(IPAddress.Loopback, 0));
                socket.Connect(new IPEndPoint(IPAddress.Loopback, port));
                socket.Blocking = false;
            }
        }
        catch { Dispose(); throw; }
    }
    internal LinkAddress Hint(string peer) => new(peer, null, [sockets[LinkService.NetworkId(peer)].LocalEndPoint!.ToString()!]);
    private JsonArray Drain()
    {
        var packets = new JsonArray();
        foreach (var (to, socket) in sockets)
        {
            while (packets.Count < 32 && socket.Poll(0, SelectMode.SelectRead))
            {
                try
                {
                    var n = socket.Receive(scratch);
                    if (n is > 0 and <= 2048) packets.Add(new JsonObject { ["to"] = to, ["bytes"] = Convert.ToBase64String(scratch, 0, n) });
                }
                catch (SocketException e) when (e.SocketErrorCode is SocketError.WouldBlock or SocketError.MessageSize or SocketError.ConnectionReset) { break; }
            }
        }
        return packets;
    }
    internal void Reset()
    {
        // Ports from a failed path must not carry delayed packets to a new lease.
        foreach (var socket in sockets.Values)
            for (int i = 0; i < 128 && socket.Available > 0; i++)
                try { socket.Receive(scratch); } catch (SocketException) { break; }
    }
    internal async Task Pump(ILinkConnection channel, CancellationToken token)
    {
        int idle = 0;
        while (!token.IsCancellationRequested)
        {
            var outgoing = Drain();
            var request = new JsonObject { ["version"] = 2, ["operation"] = "exchange", ["packets"] = outgoing };
            var answer = await LinkEngine.Request(channel, request, token).ConfigureAwait(false);
            token.ThrowIfCancellationRequested();
            var received = NetworkDirectory.ParsePackets(answer, "from");
            foreach (var (from, bytes) in received)
            {
                if (!sockets.TryGetValue(from, out var target)) continue;
                try { target.Send(Convert.FromBase64String(bytes)); }
                catch (SocketException e) when (e.SocketErrorCode is SocketError.WouldBlock or SocketError.NoBufferSpaceAvailable) { }
            }
            idle = outgoing.Count + received.Count > 0 ? 0 : Math.Min(20, idle + 1);
            await Task.Delay(idle > 10 ? 180 : idle > 2 ? 35 : 5, token).ConfigureAwait(false);
        }
    }
    public void Dispose()
    {
        foreach (var s in sockets.Values) s.Dispose();
        sockets.Clear();
    }
}
