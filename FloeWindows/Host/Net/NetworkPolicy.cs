// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host — public network target policy (SSRF guard).
//
// web.fetch / web.search / network.download may only reach public internet
// targets by default: HTTPS only, no credential URLs, no loopback, link-local,
// private or otherwise non-public address ranges, no metadata endpoints. A
// localNetwork=true argument opts into plain-HTTP LAN diagnostics for a
// user-requested target, and only then. DNS is resolved before connecting and
// every resolved address is re-checked, so DNS rebinding cannot widen the
// boundary; redirects are revalidated hop by hop by the callers.

using System.Net;
using System.Net.Sockets;

namespace Floe.Windows.Host;

public static class NetworkPolicy
{
    /// <summary>Thrown target description never includes credentials.</summary>
    public static async Task ValidatePublicTargetAsync(Uri url, bool allowLocal, CancellationToken token)
    {
        ValidateSchemeAndShape(url, allowLocal);

        var host = url.Host;
        if (host.EndsWith(".local", StringComparison.OrdinalIgnoreCase)
            || host.EndsWith(".internal", StringComparison.OrdinalIgnoreCase)
            || host.Equals("localhost", StringComparison.OrdinalIgnoreCase))
        {
            throw Blocked(url, "local hostnames are not public targets");
        }

        if (IPAddress.TryParse(host, out var literal))
        {
            if (!IsPublicAddress(literal))
            {
                throw Blocked(url, "address is loopback, link-local, private or reserved");
            }
            return;
        }

        IPAddress[] addresses;
        try
        {
            addresses = await Dns.GetHostAddressesAsync(host, token).ConfigureAwait(false);
        }
        catch (SocketException ex)
        {
            throw new HostToolException(HostErrorCode.NetworkBlocked,
                $"cannot resolve host {host}: {ex.Message}");
        }
        if (addresses.Length == 0)
        {
            throw Blocked(url, "host resolved to no addresses");
        }
        foreach (var address in addresses)
        {
            if (!IsPublicAddress(address))
            {
                throw Blocked(url, $"host resolves to a non-public address ({address})");
            }
        }
    }

    private static void ValidateSchemeAndShape(Uri url, bool allowLocal)
    {
        if (!url.IsAbsoluteUri)
        {
            throw HostToolException.Validation("url must be an absolute URL");
        }
        var scheme = url.Scheme;
        if (allowLocal)
        {
            if (scheme != Uri.UriSchemeHttp && scheme != Uri.UriSchemeHttps)
            {
                throw HostToolException.Validation(
                    "url must be http or https (localNetwork diagnostics only)");
            }
        }
        else if (scheme != Uri.UriSchemeHttps)
        {
            throw new HostToolException(HostErrorCode.NetworkBlocked,
                "public targets require HTTPS; set localNetwork=true only for a user-requested LAN diagnostic");
        }
        if (!string.IsNullOrEmpty(url.UserInfo))
        {
            throw new HostToolException(HostErrorCode.NetworkBlocked,
                "URLs with embedded credentials are blocked");
        }
        if (string.IsNullOrEmpty(url.Host))
        {
            throw HostToolException.Validation("url has no host");
        }
    }

    public static bool IsPublicAddress(IPAddress address)
    {
        if (address.AddressFamily == AddressFamily.InterNetworkV6)
        {
            if (IPAddress.IPv6Loopback.Equals(address) || address.IsIPv6LinkLocal || address.IsIPv6SiteLocal)
            {
                return false;
            }
            // Unique local fc00::/7.
            var bytes = address.GetAddressBytes();
            return (bytes[0] & 0xFE) != 0xFC;
        }

        var b = address.GetAddressBytes();
        if (b.Length != 4)
        {
            return false;
        }
        var first = b[0];
        var second = b[1];
        if (first == 0) return false;                     // 0.0.0.0/8
        if (first == 10) return false;                    // 10.0.0.0/8
        if (first == 127) return false;                   // loopback
        if (first == 169 && second == 254) return false;  // link-local + metadata
        if (first == 172 && second >= 16 && second <= 31) return false; // 172.16/12
        if (first == 192 && second == 168) return false;  // 192.168/16
        if (first == 192 && second == 0 && b[2] == 0) return false;     // IETF protocol ranges
        if (first == 192 && second == 0 && b[2] == 2) return false;     // 192.0.2/24 TEST-NET
        if (first == 198 && (second == 18 || second == 19)) return false; // benchmarking 198.18/15
        if (first == 198 && second == 51 && b[2] == 100) return false;  // 198.51.100/24
        if (first == 203 && second == 0 && b[2] == 113) return false;   // 203.0.113/24
        if (first >= 224) return false;                   // multicast + reserved + broadcast
        if (first == 100 && second >= 64 && second <= 127) return false; // CGNAT 100.64/10
        if (first == 192 && second == 88 && b[2] == 99) return false;   // 192.88.99/24
        if (first == 192 && second == 31 && b[2] == 196) return false;  // AS112 192.31.196/24
        if (first == 192 && second == 175 && b[2] == 48) return false;  // 192.175.48/24
        return true;
    }

    public static HostToolException Blocked(Uri url, string reason)
    {
        var display = url.GetLeftPart(UriPartial.Path);
        if (display.Length > 200)
        {
            display = display.Substring(0, 197) + "...";
        }
        return new HostToolException(HostErrorCode.NetworkBlocked,
            $"network target blocked: {display}: {reason}");
    }
}
