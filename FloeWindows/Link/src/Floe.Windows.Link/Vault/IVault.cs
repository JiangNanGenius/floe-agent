// SPDX-License-Identifier: MPL-2.0

namespace Floe.Windows.Link.Vault;

/// <summary>
/// Local secret store. The production implementation is <see cref="FileVault"/>
/// (DPAPI-protected files under the service data directory); unit tests use
/// <see cref="InMemoryVault"/>.
/// </summary>
public interface IVault
{
    /// <summary>Load the 32-byte endpoint identity key, generating and
    /// persisting a new one on first use. The bytes are secret: callers must
    /// not log or persist them elsewhere.</summary>
    byte[] LoadOrCreateIdentity();

    IReadOnlyList<StoredPeer> LoadPeers();

    void SavePeers(IReadOnlyList<StoredPeer> peers);
}
