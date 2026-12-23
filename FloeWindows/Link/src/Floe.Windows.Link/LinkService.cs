// SPDX-License-Identifier: MPL-2.0

using System.Text.Json.Nodes;
using Floe.Windows.Link.Internal;
using Floe.Windows.Link.Vault;

namespace Floe.Windows.Link;

/// <summary>
/// Windows DeviceLink endpoint hosting the Floe <c>remoteControl</c> v1
/// protocol against existing Apple (iroh-ffi 1.2.0) and Android
/// (iroh-android 1.2.0) peers. No UI; the coordinator implements the remote-control callback.
///
/// <para>Trust model: default denied. An unpaired or untrusted peer is
/// refused at the connection boundary; a trusted peer passes the
/// authenticated endpoint ID to the callback, and every request is
/// re-authorized against the trust set after the callback returns.</para>
///
/// <para>Callback contract (exact wire shape):</para>
/// <list type="bullet">
/// <item><description><c>peerId</c> — the Iroh-authenticated endpoint ID
/// (canonical lowercase base32). Never peer-supplied text.</description></item>
/// <item><description>request — the unwrapped remoteControl v1 request:
/// <c>{"version":1,"operation":"listTasks|listPage|taskDetail|resolveApproval|answerQuestion|cancelQuestion|steer|stop", …}</c>.</description></item>
/// <item><description>response — the unwrapped response:
/// <c>{"version":1,"kind":"taskList|taskPage|taskDetail|approval|question|steer|stop", "&lt;kind&gt;": {…}}</c>;
/// mutation operationIDs must echo the request; encoded size ≤ 900 KiB.</description></item>
/// </list>
/// </summary>
public sealed partial class LinkService : IAsyncDisposable
{
    private readonly LinkEngine _engine;

    /// <summary>
    /// Creates the service. Files under <paramref name="dataDirectory"/>
    /// (identity key, peer table) are DPAPI-protected for the current
    /// Windows user.
    /// </summary>
    /// <param name="dataDirectory">Absolute or relative directory for the
    /// local vault; created on demand.</param>
    /// <param name="handle">Coordinator's remote-control handler. Called with
    /// the authenticated peer ID and the unwrapped v1 request; returns the
    /// unwrapped v1 response. Throwing produces an <c>unavailable</c>
    /// failure reply to the peer.</param>
    /// <param name="relay">LAN only unless the user enables cross-network access.</param>
    public LinkService(
        string dataDirectory,
        Func<string, JsonObject, Task<JsonObject>> handle, RelayPolicy? relay = null)
    {
        ArgumentNullException.ThrowIfNull(handle);
        _engine = new LinkEngine(
            new FileVault(dataDirectory),
            key => NativeLinkTransport.Open(key, relay ?? new RelayPolicy()),
            handle);
    }

    /// <summary>Test constructor: injected vault and transport
    /// (loopback).</summary>
    internal LinkService(
        IVault vault,
        Func<byte[], ILinkTransport> transportFactory,
        Func<string, JsonObject, Task<JsonObject>> handle)
    {
        _engine = new LinkEngine(vault, transportFactory, handle);
    }

    /// <summary>Snapshot of the paired peers.</summary>
    public IReadOnlyList<Peer> Peers => _engine.Peers;

    /// <summary>Bind the endpoint, restore peers and start accepting
    /// connections. Idempotent.</summary>
    public Task StartAsync() => _engine.StartAsync();

    /// <summary>The local <c>floe-device:</c> pairing text, or an empty string
    /// while no relay or direct address is available yet.</summary>
    public Task<string> PairingTextAsync() => _engine.PairingTextAsync();

    /// <summary>Parse a peer's pairing text, store it without granting remote control, and return its
    /// canonical endpoint ID.</summary>
    /// <exception cref="LinkException"><see cref="LinkErrorCode.InvalidPairingText"/>
    /// when the text is not a valid v1 ticket.</exception>
    public Task<string> PairAsync(string peerText) => _engine.PairAsync(peerText);

    /// <summary>Grant or revoke remote-control permission for a paired peer.
    /// Revocation fails in-flight requests closed.</summary>
    public Task SetTrustedAsync(string peerId, bool enabled) =>
        _engine.SetTrustedAsync(peerId, enabled);

    /// <summary>Remove a peer entirely (pairing + permission).</summary>
    public Task RevokeAsync(string peerId) => _engine.RevokeAsync(peerId);

    public ValueTask DisposeAsync() => _engine.DisposeAsync();
}
