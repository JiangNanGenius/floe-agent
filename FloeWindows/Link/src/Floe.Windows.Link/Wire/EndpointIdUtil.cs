// SPDX-License-Identifier: MPL-2.0

using System.Text.RegularExpressions;

namespace Floe.Windows.Link.Wire;

/// <summary>
/// Canonicalization helpers for Iroh endpoint IDs. The authoritative check
/// round-trips through the native library (same as
/// <c>EndpointId.fromString</c> on the peers); the managed path validates
/// the well-known base32 shape so vault/loopback code stays native-free.
/// </summary>
internal static partial class EndpointIdUtil
{
    // Iroh PublicKey: 52 lowercase base32 characters, no padding.
    [GeneratedRegex("^[a-z2-7]{52}$")]
    private static partial Regex CanonicalPattern();

    /// <summary>Returns the canonical form or null when malformed.</summary>
    public static string? TryCanonicalManaged(string value)
    {
        if (value.Length != 52)
        {
            return null;
        }
        string lowered = value.ToLowerInvariant();
        return CanonicalPattern().IsMatch(lowered) ? lowered : null;
    }
}
