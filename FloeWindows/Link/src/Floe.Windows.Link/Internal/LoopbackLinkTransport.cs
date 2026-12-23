// SPDX-License-Identifier: MPL-2.0

using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using Floe.Windows.Link.Wire;

namespace Floe.Windows.Link.Internal;

/// <summary>
/// In-memory transport used by the self-tests. Two loopback endpoints speak
/// the real envelope bytes over in-process queues, so end-to-end tests
/// exercise the exact wire contract without the native library. Endpoint IDs
/// are real 52-character lowercase base32 strings so the managed
/// canonicalizer path is identical to production.
/// </summary>
internal sealed class LoopbackLinkHub
{
    private readonly object _gate = new();
    private readonly Dictionary<string, LoopbackLinkTransport> _nodes = new(StringComparer.Ordinal);

    public void Register(LoopbackLinkTransport node)
    {
        lock (_gate)
        {
            _nodes[node.LocalEndpointId] = node;
        }
    }

    public void Unregister(string endpointId)
    {
        lock (_gate)
        {
            _nodes.Remove(endpointId);
        }
    }

    public bool TryDial(string endpointId, out LoopbackLinkTransport? node)
    {
        lock (_gate)
        {
            return _nodes.TryGetValue(endpointId, out node);
        }
    }
}

internal sealed class LoopbackLinkTransport : ILinkTransport
{
    private readonly LoopbackLinkHub _hub;
    private readonly int _fakePort;
    private readonly BlockingCollection<ILinkConnection> _incoming = new();
    private static int _nextPort = 49_152;

    public LoopbackLinkTransport(LoopbackLinkHub hub)
    {
        _hub = hub;
        LocalEndpointId = GenerateEndpointId();
        _fakePort = Interlocked.Increment(ref _nextPort);
        hub.Register(this);
    }

    public string LocalEndpointId { get; }

    public IReadOnlyList<string> RelayUrls => Array.Empty<string>();

    public string CanonicalEndpointId(string value) =>
        EndpointIdUtil.TryCanonicalManaged(value)
        ?? throw new LinkException(LinkErrorCode.InvalidPairingText, $"Invalid endpoint ID: {value}");

    public Task<LinkAddress> LocalAddressAsync(bool includeDirectAddresses, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        IReadOnlyList<string> direct = includeDirectAddresses
            ? new[] { $"127.0.0.1:{_fakePort}" }
            : Array.Empty<string>();
        return Task.FromResult(new LinkAddress(LocalEndpointId, RelayUrl: null, direct));
    }

    public Task WaitOnlineAsync(CancellationToken cancellationToken)
    {
        // Relay-less LAN semantics (like the Android default); nothing to do.
        cancellationToken.ThrowIfCancellationRequested();
        return Task.CompletedTask;
    }

    public Task<ILinkConnection> AcceptAsync(CancellationToken cancellationToken)
    {
        // Handed connections are pushed by ConnectAsync; block until then.
        return Task.FromResult(_incoming.Take(cancellationToken));
    }

    public Task<ILinkConnection> ConnectAsync(LinkAddress peer, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (string.Equals(peer.EndpointId, LocalEndpointId, StringComparison.Ordinal))
        {
            throw new LinkException(LinkErrorCode.SelfConnection, "Cannot connect to self.");
        }
        if (!_hub.TryDial(peer.EndpointId, out LoopbackLinkTransport? target) || target is null)
        {
            throw new LinkException(LinkErrorCode.Unavailable, $"Peer {peer.EndpointId} is offline.");
        }
        var client = new LoopbackLinkConnection(LocalEndpointId, target.LocalEndpointId);
        var server = new LoopbackLinkConnection(target.LocalEndpointId, LocalEndpointId);
        LoopbackLinkConnection.Pair(client, server);
        target._incoming.Add(server, cancellationToken);
        return Task.FromResult<ILinkConnection>(client);
    }

    public ValueTask DisposeAsync()
    {
        _hub.Unregister(LocalEndpointId);
        return ValueTask.CompletedTask;
    }

    private static string GenerateEndpointId()
    {
        // RFC 4648 base32 lowercase, no padding: 32 bytes -> 52 chars, the
        // exact shape of an Iroh PublicKey.
        const string alphabet = "abcdefghijklmnopqrstuvwxyz234567";
        byte[] bytes = RandomNumberGenerator.GetBytes(32);
        var builder = new StringBuilder(52);
        int buffer = 0, bitsLeft = 0;
        foreach (byte b in bytes)
        {
            buffer = (buffer << 8) | b;
            bitsLeft += 8;
            while (bitsLeft >= 5)
            {
                bitsLeft -= 5;
                builder.Append(alphabet[(buffer >> bitsLeft) & 31]);
            }
        }
        if (bitsLeft > 0)
        {
            builder.Append(alphabet[(buffer << (5 - bitsLeft)) & 31]);
        }
        return builder.ToString(0, 52);
    }

    private sealed class LoopbackLinkConnection : ILinkConnection
    {
        private readonly BlockingCollection<byte[]> _requests = new();
        private readonly BlockingCollection<byte[]> _responses = new();
        private volatile bool _open = true;

        private LoopbackLinkConnection? _peer;

        public LoopbackLinkConnection(string localEndpointId, string remoteEndpointId)
        {
            LocalEndpointId = localEndpointId;
            RemoteEndpointId = remoteEndpointId;
        }

        public string LocalEndpointId { get; }
        public string RemoteEndpointId { get; }

        public static void Pair(LoopbackLinkConnection client, LoopbackLinkConnection server)
        {
            client._peer = server;
            server._peer = client;
        }

        public Task<byte[]> ReceiveRequestAsync(CancellationToken cancellationToken)
        {
            if (!_open)
            {
                throw new LinkException(LinkErrorCode.EndpointClosed, "Connection closed.");
            }
            // Blocks until the peer sends a request; cancellation unblocks.
            return Task.FromResult(_requests.Take(cancellationToken));
        }

        public Task RespondAsync(byte[] payload, CancellationToken cancellationToken)
        {
            if (!_open || _peer is null)
            {
                throw new LinkException(LinkErrorCode.EndpointClosed, "Connection closed.");
            }
            _peer._responses.Add(payload, cancellationToken);
            return Task.CompletedTask;
        }

        public Task<byte[]> RequestAsync(byte[] payload, CancellationToken cancellationToken)
        {
            if (!_open || _peer is null)
            {
                throw new LinkException(LinkErrorCode.EndpointClosed, "Connection closed.");
            }
            _peer._requests.Add(payload, cancellationToken);
            return Task.FromResult(_responses.Take(cancellationToken));
        }

        public ValueTask DisposeAsync()
        {
            _open = false;
            _requests.CompleteAdding();
            _responses.CompleteAdding();
            return ValueTask.CompletedTask;
        }
    }
}
