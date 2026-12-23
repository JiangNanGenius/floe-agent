// SPDX-License-Identifier: MPL-2.0

using Floe.Windows.Link.Wire;

namespace Floe.Windows.Link.Internal;

/// <summary>
/// Transport seam. Production uses the native iroh library; tests use the
/// in-memory loopback. Semantics mirror `FloeDeviceLink` +
/// `FloeDeviceLinkConnection`: mutually authenticated QUIC, one bounded
/// request/response per bi stream, no uni streams.
/// </summary>
internal interface ILinkTransport : IAsyncDisposable
{
    string LocalEndpointId { get; }

    /// <summary>Relay URLs this endpoint is allowed to contact (empty when
    /// relay-less LAN mode).</summary>
    IReadOnlyList<string> RelayUrls { get; }

    /// <summary>Authoritative endpoint-ID canonicalization (round-trip parse
    /// like `EndpointId.fromString`).</summary>
    /// <exception cref="LinkException">Invalid ID.</exception>
    string CanonicalEndpointId(string value);

    Task<LinkAddress> LocalAddressAsync(bool includeDirectAddresses, CancellationToken cancellationToken);

    Task WaitOnlineAsync(CancellationToken cancellationToken);

    Task<ILinkConnection> AcceptAsync(CancellationToken cancellationToken);

    Task<ILinkConnection> ConnectAsync(LinkAddress peer, CancellationToken cancellationToken);
}

internal interface ILinkConnection : IAsyncDisposable
{
    /// <summary>The authenticated peer identity (never self-reported).</summary>
    string RemoteEndpointId { get; }

    /// <summary>Server side: accept the next request payload. The matching
    /// response goes to <see cref="RespondAsync"/>.</summary>
    Task<byte[]> ReceiveRequestAsync(CancellationToken cancellationToken);

    Task RespondAsync(byte[] payload, CancellationToken cancellationToken);

    /// <summary>Client side: one request/response exchange.</summary>
    Task<byte[]> RequestAsync(byte[] payload, CancellationToken cancellationToken);
}
