// SPDX-License-Identifier: MPL-2.0

using Floe.Windows.Link.Wire;

namespace Floe.Windows.Link.Vault;

/// <summary>A persisted peer entry (public data only — the identity key is
/// stored separately and DPAPI-protected).</summary>
public sealed record StoredPeer(
    string Id,
    string Name,
    bool Trusted,
    LinkAddress Address);
