// SPDX-License-Identifier: MPL-2.0

using System.Text;
using System.Text.Json;
using Floe.Windows.Link.Wire;

namespace Floe.Windows.Link.Internal;

/// <summary>
/// Production transport over <c>floe_link_native.dll</c> (iroh 1.2.0 QUIC,
/// ALPN <c>floe/device-link/1</c>). Blocking FFI calls run on thread-pool
/// threads; cancellation unblocks them by freeing the endpoint/connection
/// handles, matching how the Apple peer closes to unblock.
/// </summary>
internal sealed class NativeLinkTransport : ILinkTransport
{

    private const ulong IoTimeoutMs = 3_000;
    private const ulong HeartbeatMs = 1_000;
    private const int NativeUnavailable = -1;
    private const int NativeTimedOut = -13;

    private readonly NativeMethods.EndpointHandle _handle;
    private string? _localEndpointId;
    private IReadOnlyList<string>? _relayUrls;

    private NativeLinkTransport(IntPtr handle)
    {
        _handle = new(handle);
    }

    public static ILinkTransport Factory(byte[] identity) => Open(identity, new RelayPolicy());
    internal static ILinkTransport Open(byte[] identity, RelayPolicy relay, bool loopbackOnly=false)
    {
        relay.Validate();
        try
        {
            NativeMethods.Check(
                NativeMethods.FloeEndpointCreate(
                    identity, (nuint)identity.Length, relay.Mode,
                    customRelayUrl: relay.Custom, bindAddress: loopbackOnly ? "127.0.0.1:0" : null, out IntPtr handle),
                () => "Bind device link endpoint");
            return new NativeLinkTransport(handle);
        }
        catch (DllNotFoundException e)
        {
            throw new LinkException(
                LinkErrorCode.NativeUnavailable,
                "floe_link_native.dll was not found. Build native/floe-link-native " +
                $"(see FloeWindows/Link/README.md) and place the x64 DLL next to the assembly. {e.Message}");
        }
    }

    internal int Port
    {
        get
        {
            NativeMethods.Check(NativeMethods.FloeEndpointListeningPort(_handle,out var port),()=>"Read UDP port");
            return port;
        }
    }

    public string LocalEndpointId
    {
        get
        {
            if (_localEndpointId is null)
            {
                NativeMethods.Check(
                    NativeMethods.FloeEndpointId(_handle, out IntPtr ptr),
                    () => "Read endpoint ID");
                _localEndpointId = JsonSerializer.Deserialize<string>(NativeMethods.ReadStringAndFree(ptr)) ?? throw new InvalidDataException();
            }
            return _localEndpointId;
        }
    }

    public IReadOnlyList<string> RelayUrls
    {
        get
        {
            if (_relayUrls is null)
            {
                NativeMethods.Check(
                    NativeMethods.FloeEndpointRelayUrls(_handle, out IntPtr ptr),
                    () => "Read relay URLs");
                string json = NativeMethods.ReadStringAndFree(ptr);
                _relayUrls = JsonSerializer.Deserialize<List<string>>(json) ?? new List<string>();
            }
            return _relayUrls;
        }
    }

    public string CanonicalEndpointId(string value)
    {
        if (value.Contains('\0')) throw new LinkException(LinkErrorCode.InvalidPairingText, "Invalid ID");
        NativeMethods.Check(
            NativeMethods.FloeCanonicalEndpointId(value, out IntPtr ptr),
            () => "Canonicalize endpoint ID");
        return JsonSerializer.Deserialize<string>(NativeMethods.ReadStringAndFree(ptr)) ?? throw new InvalidDataException();
    }

    public Task<LinkAddress> LocalAddressAsync(bool includeDirectAddresses, CancellationToken cancellationToken) =>
        Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            NativeMethods.Check(
                NativeMethods.FloeEndpointAddress(_handle, includeDirectAddresses ? 1 : 0, out IntPtr ptr),
                () => "Read endpoint address");
            string json = NativeMethods.ReadStringAndFree(ptr);
            return LinkAddress.FromJson(
                JsonStrict.ParseObject(Encoding.UTF8.GetBytes(json)),
                WireError.InvalidResponse);
        }, cancellationToken);

    public Task WaitOnlineAsync(CancellationToken cancellationToken) =>
        Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            NativeMethods.Check(
                NativeMethods.FloeEndpointWaitOnline(_handle, 15_000),
                () => "Wait for relay registration");
        }, cancellationToken);

    public async Task<ILinkConnection> AcceptAsync(CancellationToken cancellationToken)
    {
        while (true)
        {
            cancellationToken.ThrowIfCancellationRequested();
            IntPtr conn = default;
            int code = await Task.Run(
                () => NativeMethods.FloeEndpointAccept(_handle, HeartbeatMs, out conn),
                cancellationToken).ConfigureAwait(false);
            if (code == 0)
            {
                return new NativeLinkConnection(conn);
            }
            if (code == NativeTimedOut || code == NativeUnavailable)
            {
                continue;
            }
            NativeMethods.Check(code, () => "Accept connection");
        }
    }

    public async Task<ILinkConnection> ConnectAsync(LinkAddress peer, CancellationToken cancellationToken)
    {
        string json = Encoding.UTF8.GetString(JsonSerializer.SerializeToUtf8Bytes(peer.ToJson()));
        IntPtr conn = default;
        int code = await Task.Run(
            () => NativeMethods.FloeEndpointConnect(_handle, json, IoTimeoutMs, out conn),
            cancellationToken).ConfigureAwait(false);
        NativeMethods.Check(code, () => $"Connect to {peer.EndpointId}");
        return new NativeLinkConnection(conn);
    }

    public ValueTask DisposeAsync()
    {
        _handle.Dispose();
        return ValueTask.CompletedTask;
    }

    private sealed class NativeLinkConnection : ILinkConnection
    {
        private readonly NativeMethods.ConnectionHandle _handle;
        private int _disposed;

        public NativeLinkConnection(IntPtr handle)
        {
            _handle = new(handle);
            NativeMethods.Check(
                NativeMethods.FloeConnectionRemoteId(_handle, out IntPtr ptr),
                () => "Read remote ID");
            RemoteEndpointId = JsonSerializer.Deserialize<string>(NativeMethods.ReadStringAndFree(ptr)) ?? throw new InvalidDataException();
        }

        public string RemoteEndpointId { get; }

        public async Task<byte[]> ReceiveRequestAsync(CancellationToken cancellationToken)
        {
            while (true)
            {
                cancellationToken.ThrowIfCancellationRequested();
                IntPtr payload = default;
                nuint len = default;
                int code = await Task.Run(
                    () => NativeMethods.FloeConnectionAcceptRequest(
                        _handle, HeartbeatMs, out payload, out len),
                    cancellationToken).ConfigureAwait(false);
                if (code == 0)
                {
                    return NativeMethods.ReadBufferAndFree(payload, len);
                }
                if (code == NativeTimedOut)
                {
                    continue;
                }
                NativeMethods.Check(code, () => "Accept request");
            }
        }

        public Task RespondAsync(byte[] payload, CancellationToken cancellationToken) =>
            Task.Run(() =>
            {
                cancellationToken.ThrowIfCancellationRequested();
                NativeMethods.Check(
                    NativeMethods.FloeConnectionRespond(_handle, payload, (nuint)payload.Length),
                    () => "Respond");
            }, cancellationToken);

        public async Task<byte[]> RequestAsync(byte[] payload, CancellationToken cancellationToken)
        {
            IntPtr response = default;
            nuint len = default;
            int code = await Task.Run(
                () => NativeMethods.FloeConnectionRequest(
                    _handle, payload, (nuint)payload.Length, IoTimeoutMs, out response, out len),
                cancellationToken).ConfigureAwait(false);
            NativeMethods.Check(code, () => "Request");
            return NativeMethods.ReadBufferAndFree(response, len);
        }

        public ValueTask DisposeAsync()
        {
            if (Interlocked.Exchange(ref _disposed, 1) == 0)
            {
                _handle.Dispose();
            }
            return ValueTask.CompletedTask;
        }
    }
}
