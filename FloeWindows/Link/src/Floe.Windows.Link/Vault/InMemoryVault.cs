// SPDX-License-Identifier: MPL-2.0

using System.Security.Cryptography;

namespace Floe.Windows.Link.Vault;

/// <summary>Non-persisting vault for tests and ephemeral hosts.</summary>
public sealed class InMemoryVault : IVault
{
    private readonly object _gate = new();
    private byte[]? _identity;
    private List<StoredPeer> _peers = new();

    public byte[] LoadOrCreateIdentity()
    {
        lock (_gate)
        {
            _identity ??= RandomNumberGenerator.GetBytes(32);
            return _identity.ToArray();
        }
    }

    public IReadOnlyList<StoredPeer> LoadPeers()
    {
        lock (_gate)
        {
            return _peers.ToList();
        }
    }

    public void SavePeers(IReadOnlyList<StoredPeer> peers)
    {
        lock (_gate)
        {
            _peers = peers.ToList();
        }
    }
}
