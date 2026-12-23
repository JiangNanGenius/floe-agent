// SPDX-License-Identifier: MPL-2.0

namespace Floe.Windows.Link;

/// <summary>
/// One paired Floe device. <see cref="Id"/> is the peer's Iroh endpoint ID
/// (canonical lowercase base32); it is the authenticated identity seen on the
/// wire, never a self-reported name. <see cref="Trusted"/> gates remote
/// control: a paired-but-untrusted peer may open a connection but every
/// request is refused with <c>notShared</c> until trust is granted.
/// </summary>
public sealed record Peer(string Id, string Name, bool Trusted);
