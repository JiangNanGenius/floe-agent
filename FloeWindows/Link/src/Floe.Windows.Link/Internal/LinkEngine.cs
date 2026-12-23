// SPDX-License-Identifier: MPL-2.0

using System.Collections.Concurrent;
using System.Text.Json.Nodes;
using Floe.Windows.Link.Vault;
using Floe.Windows.Link.Wire;

namespace Floe.Windows.Link.Internal;

/// <summary>
/// Owns the endpoint lifecycle, the pairing/trust store, the listener and
/// per-connection serve loops. Default-deny: an authenticated but untrusted
/// peer is refused at the connection boundary and again per request.
/// </summary>
internal sealed partial class LinkEngine : IAsyncDisposable
{
    private static readonly TimeSpan AcceptRetryDelay = TimeSpan.FromMilliseconds(100);
    private static readonly TimeSpan OnlineWait = TimeSpan.FromSeconds(15);

    private readonly IVault _vault;
    private readonly Func<byte[], ILinkTransport> _transportFactory;
    private readonly RemoteControlBroker _broker;
    private readonly object _gate = new();
    private readonly ConcurrentDictionary<ILinkConnection, string> _sessions = new();
    private List<StoredPeer> _peers = new();
    private ILinkTransport? _transport;
    private Task? _listener;
    private CancellationTokenSource? _stopping;
    private bool _started;
    private bool _disposed;

    public LinkEngine(
        IVault vault,
        Func<byte[], ILinkTransport> transportFactory,
        Func<string, JsonObject, Task<JsonObject>> handle)
    {
        _vault = vault;
        _transportFactory = transportFactory;
        _broker = new RemoteControlBroker(handle);
    }

    public IReadOnlyList<Peer> Peers
    {
        get
        {
            lock (_gate)
            {
                return _peers
                    .Select(p => new Peer(p.Id, p.Name, p.Trusted))
                    .ToList();
            }
        }
    }

    public async Task StartAsync()
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        lock (_gate)
        {
            if (_started)
            {
                return;
            }
            _started = true;
        }
        _peers = _vault.LoadPeers().ToList();
        _broker.SetTrusted(_peers.Where(p => p.Trusted).Select(p => p.Id));
        byte[] identity = await Task.Run(_vault.LoadOrCreateIdentity).ConfigureAwait(false);
        _transport = _transportFactory(identity);
        _stopping = new CancellationTokenSource();
        _listener = Task.Run(() => ListenLoopAsync(_stopping.Token));
    }

    public async Task<string> PairingTextAsync()
    {
        ILinkTransport transport = RequireStarted();
        LinkAddress address = await transport
            .LocalAddressAsync(includeDirectAddresses: true, CancellationToken.None)
            .ConfigureAwait(false);
        if (address.DirectAddresses.Count == 0 && address.RelayUrl is null)
        {
            using var timeout = new CancellationTokenSource(OnlineWait);
            try
            {
                await transport.WaitOnlineAsync(timeout.Token).ConfigureAwait(false);
            }
            catch (Exception)
            {
                // Relay registration is best-effort for the pairing text; LAN
                // direct addresses may still be present.
            }
            address = await transport
                .LocalAddressAsync(includeDirectAddresses: true, CancellationToken.None)
                .ConfigureAwait(false);
        }
        if (address.DirectAddresses.Count == 0 && address.RelayUrl is null)
        {
            return string.Empty;
        }
        return PairingTicket.Encode(address);
    }

    public Task<string> PairAsync(string peerText)
    {
        ILinkTransport transport = RequireStarted();
        LinkAddress address = PairingTicket.Decode(peerText, CanonicalizeOrNull(transport));
        string id = address.EndpointId;
        if (string.Equals(id, transport.LocalEndpointId, StringComparison.Ordinal))
        {
            throw new LinkException(LinkErrorCode.SelfConnection, "Cannot pair with this device itself.");
        }
        lock (_gate)
        {
            _peers.RemoveAll(p => string.Equals(p.Id, id, StringComparison.Ordinal));
            _peers.Add(new StoredPeer(id, Name: string.Empty, Trusted: false, address));
            PersistLocked();
        }
        RefreshBrokerTrust();
        return Task.FromResult(id);
    }

    public Task SetTrustedAsync(string peerId, bool enabled)
    {
        ILinkTransport transport = RequireStarted();
        string id = Canonicalize(transport, peerId);
        lock (_gate)
        {
            int index = _peers.FindIndex(p => string.Equals(p.Id, id, StringComparison.Ordinal));
            if (index < 0)
            {
                throw new LinkException(LinkErrorCode.PeerNotFound, $"Peer {id} is not paired.");
            }
            _peers[index] = _peers[index] with { Trusted = enabled };
            PersistLocked();
        }
        RefreshBrokerTrust();
        return Task.CompletedTask;
    }

    public async Task RevokeAsync(string peerId)
    {
        ILinkTransport transport = RequireStarted();
        string id = Canonicalize(transport, peerId);
        lock (_gate)
        {
            int removed = _peers.RemoveAll(p => string.Equals(p.Id, id, StringComparison.Ordinal));
            if (removed == 0)
            {
                throw new LinkException(LinkErrorCode.PeerNotFound, $"Peer {id} is not paired.");
            }
            PersistLocked();
        }
        RefreshBrokerTrust();
        await ConfigureAsync(null).ConfigureAwait(false);
        await DisconnectPeerAsync(id).ConfigureAwait(false);
    }

    internal async Task DisconnectPeerAsync(string id)
    {
        foreach (KeyValuePair<ILinkConnection, string> session in _sessions)
        {
            if (string.Equals(session.Value, id, StringComparison.Ordinal))
            {
                await session.Key.DisposeAsync().ConfigureAwait(false);
            }
        }
    }

    public async ValueTask DisposeAsync()
    {
        if (_disposed)
        {
            return;
        }
        _disposed = true;
        _broker.Stop();
        await ConfigureAsync(null).ConfigureAwait(false);
        if (_stopping is not null)
        {
            await _stopping.CancelAsync().ConfigureAwait(false);
        }
        if (_listener is not null)
        {
            try
            {
                await _listener.ConfigureAwait(false);
            }
            catch (Exception)
            {
                // Listener teardown is best-effort.
            }
        }
        foreach (ILinkConnection connection in _sessions.Keys)
        {
            await connection.DisposeAsync().ConfigureAwait(false);
        }
        if (_transport is not null)
        {
            await _transport.DisposeAsync().ConfigureAwait(false);
        }
        _stopping?.Dispose();
    }

    private async Task ListenLoopAsync(CancellationToken cancellationToken)
    {
        ILinkTransport transport = _transport!;
        while (!cancellationToken.IsCancellationRequested)
        {
            ILinkConnection connection;
            try
            {
                connection = await transport.AcceptAsync(cancellationToken).ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                return;
            }
            catch (LinkException)
            {
                // Authentication/transport failures never enter the request
                // handler; keep listening like the Apple/Android peers.
                if (cancellationToken.IsCancellationRequested)
                {
                    return;
                }
                await Task.Delay(AcceptRetryDelay, cancellationToken).ConfigureAwait(false);
                continue;
            }
            catch (Exception)
            {
                if (cancellationToken.IsCancellationRequested)
                {
                    return;
                }
                await Task.Delay(AcceptRetryDelay, CancellationToken.None).ConfigureAwait(false);
                continue;
            }

            if (!IsPairedPeer(connection.RemoteEndpointId))
            {
                // Default denied until explicit pairing: unpaired peers are
                // closed without ever entering the request handler. Paired
                // but untrusted peers stay connected (they receive
                // remoteControl:false) and are fenced per request.
                await connection.DisposeAsync().ConfigureAwait(false);
                continue;
            }
            _sessions[connection] = connection.RemoteEndpointId;
            _ = Task.Run(async () =>
            {
                try
                {
                    await ServeConnectionAsync(connection, cancellationToken).ConfigureAwait(false);
                }
                catch (Exception)
                {
                    // One failed connection never retires the listener.
                }
                finally
                {
                    _sessions.TryRemove(connection, out _);
                    await connection.DisposeAsync().ConfigureAwait(false);
                }
            });
        }
    }

    private async Task ServeConnectionAsync(ILinkConnection connection, CancellationToken cancellationToken)
    {
        string peerId = connection.RemoteEndpointId;
        while (!cancellationToken.IsCancellationRequested)
        {
            byte[] payload;
            try
            {
                payload = await connection.ReceiveRequestAsync(cancellationToken).ConfigureAwait(false);
            }
            catch (Exception)
            {
                return;
            }

            EnvelopeReply reply;
            try
            {
                EnvelopeRequest request = EnvelopeCodec.DecodeRequest(payload);
                reply = await DispatchAsync(peerId, request).ConfigureAwait(false);
            }
            catch (DeviceFailure e)
            {
                reply = EnvelopeReply.Failed(e.Code);
            }
            catch (WireException e) when (e.Error == WireError.MalformedRequest)
            {
                // Undecodable request: end the serve loop without a failure
                // reply, exactly like the Apple and Android peers.
                return;
            }
            catch (WireException e)
            {
                reply = EnvelopeReply.Failed(e.FailureWireValue);
            }
            catch (Exception)
            {
                reply = EnvelopeReply.Failed("unavailable");
            }

            try
            {
                await connection.RespondAsync(EnvelopeCodec.EncodeReply(reply), cancellationToken)
                    .ConfigureAwait(false);
            }
            catch (Exception)
            {
                return;
            }
        }
    }

    private Task<EnvelopeReply> DispatchAsync(string peerId, EnvelopeRequest request)
    {
        switch (request.Operation)
        {
            case EnvelopeOperation.Offers:
                // This host never shares history or files: the catalog is
                // always empty; remote control reports the trust decision.
                return Task.FromResult(new EnvelopeReply
                {
                    Offers = new JsonArray(),
                    RemoteControl = ExecutionEnabled && _broker.IsTrusted(peerId),
                    TaskVersion = ExecutionEnabled && TaskHost != null ? 2 : null,
                    NetworkVersion = NetworkHost != null ? 2 : null,
                });
            case EnvelopeOperation.DeviceTask:
            case EnvelopeOperation.DeviceNetwork:
                return DispatchDeviceAsync(peerId, request);
            case EnvelopeOperation.RemoteControl:
                if (!ExecutionEnabled) return Task.FromResult(EnvelopeReply.Failed("notShared"));
                return DispatchRemoteControlAsync(peerId, request);
            case EnvelopeOperation.ProjectDraft:
                // Draft hosting is a Mac-host feature; refuse like a peer
                // without the capability.
                return Task.FromResult(EnvelopeReply.Failed("unsupportedVersion"));
            default:
                // Every history/workspace/attachment/route operation requires
                // a shared conversation; this host shares none.
                return Task.FromResult(EnvelopeReply.Failed("notShared"));
        }
    }

    private async Task<EnvelopeReply> DispatchRemoteControlAsync(string peerId, EnvelopeRequest request)
    {
        if (request.HasTaskId || request.RemotePayload is null)
        {
            return EnvelopeReply.Failed("invalidResponse");
        }
        try
        {
            byte[] response = await _broker.HandleAsync(peerId, request.RemotePayload).ConfigureAwait(false);
            return new EnvelopeReply { RemotePayload = response };
        }
        catch (WireException e)
        {
            return EnvelopeReply.Failed(e.FailureWireValue);
        }
        catch (Exception)
        {
            // A throwing coordinator callback surfaces as `unavailable`,
            // mirroring the Apple peer's serve loop.
            return EnvelopeReply.Failed("unavailable");
        }
    }

    private bool IsPairedPeer(string peerId) =>
        Peers.Any(p => string.Equals(p.Id, peerId, StringComparison.Ordinal));

    private ILinkTransport RequireStarted() =>
        _transport ?? throw new LinkException(
            LinkErrorCode.Unavailable, "LinkService is not started; call StartAsync first.");

    private void RefreshBrokerTrust()
    {
        lock (_gate)
        {
            _broker.SetTrusted(_peers.Where(p => p.Trusted).Select(p => p.Id));
        }
    }

    private void PersistLocked()
    {
        Interlocked.Increment(ref AccessGeneration);
        _vault.SavePeers(_peers);
    }

    private static string Canonicalize(ILinkTransport transport, string peerId)
    {
        string? canonical = CanonicalizeOrNull(transport)(peerId);
        if (canonical is null)
        {
            throw new LinkException(
                LinkErrorCode.InvalidPairingText, $"Invalid endpoint ID: {peerId}");
        }
        return canonical;
    }

    private static Func<string, string?> CanonicalizeOrNull(ILinkTransport transport) =>
        value =>
        {
            try
            {
                return transport.CanonicalEndpointId(value);
            }
            catch (LinkException)
            {
                return null;
            }
        };
}
