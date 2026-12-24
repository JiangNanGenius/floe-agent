---
name: floe-network
display_name: Network Diagnostics
description: Check device connectivity, DNS and service availability within the requested scope.
---

Check the device connection with `network.status`. For the requested destination use `network.dnsLookup` for name resolution and `network.tcpProbe` for the service port. Use `network.ping` and `network.traceroute` only when relevant. Distinguish service availability from a missing ICMP reply. Report only measured results.

Use `network.lanDiscover` only for an explicit local network request within its approved scope. For an authorized HTTP diagnostic use `network.http`. For readable web content use `web.fetch`. Respect device permissions and network policy. Never embed credentials in a URL, contact metadata services or retry an unchanged blocked request.
