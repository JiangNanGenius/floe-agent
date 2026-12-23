// SPDX-License-Identifier: MPL-2.0

using System.Text.Json.Nodes;
using Floe.Windows.Link.Wire;

namespace Floe.Windows.Link.Internal;

/// <summary>
/// Server-side per-peer authorization broker, mirroring
/// `DeviceRemoteControlBroker` on the Apple peer. Every request checks trust
/// before entering the coordinator callback and re-checks the same grant
/// revision after the callback returns, so revoking a peer fails an
/// in-flight request closed.
/// </summary>
internal sealed class RemoteControlBroker
{
    private readonly object _gate = new();
    private readonly Func<string, JsonObject, Task<JsonObject>> _handle;
    private readonly HashSet<string> _trusted = new(StringComparer.Ordinal);
    private ulong _revision;
    private bool _stopped;

    public RemoteControlBroker(Func<string, JsonObject, Task<JsonObject>> handle)
    {
        _handle = handle;
    }

    public bool IsTrusted(string peerId)
    {
        lock (_gate)
        {
            return !_stopped && _trusted.Contains(peerId);
        }
    }

    /// <summary>Replace the trusted set; any change bumps the revision so
    /// open requests re-fence.</summary>
    public void SetTrusted(IEnumerable<string> trustedPeerIds)
    {
        var next = new HashSet<string>(trustedPeerIds, StringComparer.Ordinal);
        lock (_gate)
        {
            if (!_trusted.SetEquals(next))
            {
                _trusted.Clear();
                _trusted.UnionWith(next);
                unchecked
                {
                    _revision++;
                }
            }
        }
    }

    public void Stop()
    {
        lock (_gate)
        {
            _stopped = true;
            _trusted.Clear();
            unchecked
            {
                _revision++;
            }
        }
    }

    /// <summary>
    /// Authorize, invoke, revalidate, and encode one typed remote-control
    /// exchange. Wire failures surface as <see cref="WireException"/>; the
    /// serve loop turns them into typed failure replies.
    /// </summary>
    public async Task<byte[]> HandleAsync(string peerId, byte[] payload)
    {
        JsonObject request = RemoteControlCodec.DecodeRequest(payload);
        ulong revision = Authorize(peerId);
        JsonObject response = await _handle(peerId, request).ConfigureAwait(false);
        Revalidate(peerId, revision);
        return RemoteControlCodec.EncodeValidatedResponse(response, request);
    }

    private ulong Authorize(string peerId)
    {
        lock (_gate)
        {
            if (_stopped)
            {
                throw new WireException(WireError.UnsupportedVersion);
            }
            if (!_trusted.Contains(peerId))
            {
                throw new WireException(WireError.NotShared);
            }
            return _revision;
        }
    }

    private void Revalidate(string peerId, ulong revision)
    {
        lock (_gate)
        {
            if (_stopped || _revision != revision || !_trusted.Contains(peerId))
            {
                throw new WireException(WireError.NotShared);
            }
        }
    }
}
