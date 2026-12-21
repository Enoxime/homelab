# Set up the router

The router runs [OPNsense](https://opnsense.org/), chosen for its stability,
firewall focus, good UI, and built-in support for routing, DHCP, DNS, VPN
(WireGuard), HAProxy, BGP, and more.

Setup was based on [HomeNetworkGuy][hng] guides:

- [Set up a fully functioning home network using OPNsense][hng-setup]
- [Configure a WireGuard VPN server in OPNsense][hng-wireguard]
- [Configure IPv6 with an ISP such as Comcast Xfinity][hng-ipv6]
- [Harden your home network against network intrusions][hng-ids]

> Thank you, HomeNetworkGuy!

## NAT64 and DNS64 for IPv6-only networks

The `k8s00` cluster (VLAN 40) is IPv6-only: Cilium runs with
`ipv4.enabled: false` and Talos nodes only get IPv6 addresses. Because much of
the Internet is still IPv4-only (e.g. `github.com`), NAT64 and DNS64 provide
access to IPv4-only services:

- **DNS64** synthesizes an `AAAA` record for an IPv4-only name by embedding the
  IPv4 address in the NAT64 prefix (for example, `9.9.9.9` becomes
  `64:ff9b::9.9.9.9`).
- **NAT64** ([Tayga][tayga] on OPNsense) translates traffic sent to the NAT64
  prefix to IPv4 using its own IPv4 pool. OPNsense source NAT then handles WAN
  egress.

```mermaid
---
title: NAT64 / DNS64
---
flowchart LR
  client["k8s00 node or pod (IPv6-only)"]>
  dns["OPNsense Unbound"]
  tayga["OPNsense Tayga (DNS64/NAT64)"]
  wan["OPNsense WAN (Source NAT)"]
  client -- "AAAA github.com?" --> dns
  dns -- "64:ff9b::a.b.c.d" --> client
  client -- "IPv6 to 64:ff9b::/96" --> tayga
  tayga -- "IPv4 from 192.168.255.0/24" --> wan
  wan --> internet["IPv4 Internet"]
```

References:

- [OPNsense: Tayga NAT64 how-to][opnsense-tayga]
- [How to run Tayga for an IPv6-only network on OPNsense][syntaxslinger-tayga]

### Design choices

- **NAT64 prefix**: Use the well-known prefix `64:ff9b::/96`
  ([RFC 6052][rfc6052]).
  - Default for Tayga and Unbound.
  - Stable, unlike a /96 derived from the ISP prefix delegation (GUA).
  - Preferred over a ULA prefix, which OPNsense notes can break some hosts
    (especially 464XLAT).
  - Since `os-tayga` 1.5, `wkpf-strict no` allows mapping private IPv4
    addresses. This setup does not rely on that: DNS64 must not synthesize
    private ranges, and internal services must publish their own `AAAA` (ULA)
    records.
- **DNS64 scope**: DNS64 is enabled globally in Unbound. Because all Technitium
  instances forward to Unbound, every VLAN receives synthesized `AAAA` records.
  This means dual-stack clients may reach IPv4-only sites through NAT64 instead
  of native IPv4.

### Install and configure Tayga

Install `os-tayga` from `System -> Firmware -> Plugins`, then configure
`Services -> Tayga`:

- **Enable**: checked.
- **IPv6 Prefix**: `64:ff9b::/96` (default). See
  [Design choices](#design-choices).
- **IPv4 Pool**: `192.168.255.0/24` (default). Must not overlap any VLAN
  subnet. One address is used per IPv6 host.
- **IPv4 Address**: `192.168.255.1` (default). Tayga's own ICMP address; must
  be inside the pool.
- **IPv6 Address**: empty. Derived as `64:ff9b::192.168.255.1`.
- **IPv4 NAT64 Interface Address**: `192.168.254.1` (default). Must be outside
  the pool and unused elsewhere.
- **IPv6 NAT64 Interface Address**: `fdxx:xxxx:xxxx:ffff::1`. **Change the
  default** (`2001:db8:1:ffff::1` is documentation-only). Use an unused /64
  from the homelab ULA.
- **Custom IPv6 Routing**: unchecked. If checked, the plugin will not route the
  prefix to Tayga.

The `/24` pool is sufficient because Cilium masquerades pod traffic behind node
addresses (`bpf.masquerade: true`), so Tayga only sees node addresses.

Click `Apply`. Tayga runs behind a `nat64` tunnel interface and the plugin
routes `64:ff9b::/96` to it.

### Firewall rules

1. `Firewall -> Rules`: add a rule on the `Tayga` interface with `Version` set
   to `any` (IPv4 and IPv6). Save.
2. `Firewall -> NAT -> Source NAT` (`Outbound` on older releases): set mode to
   `Hybrid` and apply.
3. Add a Source NAT rule on `WAN` with `Source address` set to
   `Single host or Network` `192.168.255.0/24` (Tayga pool). Save.
4. On the `k8s00` interface, allow the `k8s00` network (ULA and GUA) to reach
   `64:ff9b::/96`. An existing "k8s00 net to any" rule already covers this.
5. Apply changes.

> [!NOTE]
> The syntaxslinger post adds a `Firewall -> Settings -> Normalization` rule for
> the Tayga interface. This is no longer required; the OPNsense how-to removed
> it.

### Test

From OPNsense, use `Interfaces -> Diagnostics -> Trace Route` to trace
`64:ff9b::9.9.9.9`. It should reach Quad9.

From the `k8s00` cluster:

```bash
kubectl run nat64-test --rm -it --restart=Never \
  --image=docker.io/nicolaka/netshoot -- bash

# DNS64: expect 64:ff9b::c000:aa and 64:ff9b::c000:ab
dig +short AAAA ipv4only.arpa

# DNS64: expect a 64:ff9b:: address (github.com has no AAAA record)
dig +short AAAA github.com

# NAT64
ping -c 3 64:ff9b::9.9.9.9
curl -sSI https://github.com | head -n 1
```

### Limitations

- **Hardcoded IPv4 addresses**: DNS64 cannot help applications that bypass DNS.
  The fix is client-side CLAT (464XLAT, [RFC 6877][rfc6877]). Android and
  Apple devices support it; Talos does not.
- **DNSSEC**: Clients that validate DNSSEC locally will reject synthesized
  `AAAA` records for signed zones.
- **DHCP option 108** ([RFC 8925][rfc8925]) can tell dual-stack clients to drop
  IPv4 on IPv6-mostly networks. It is not used here because `k8s00` has no IPv4
  stack.

[hng]: https://homenetworkguy.com/
[hng-setup]: https://homenetworkguy.com/how-to/set-up-a-fully-functioning-home-network-using-opnsense/
[hng-wireguard]: https://homenetworkguy.com/how-to/configure-wireguard-opnsense/
[hng-ipv6]: https://homenetworkguy.com/how-to/configure-ipv6-opnsense-with-isp-such-as-comcast-xfinity/
[hng-ids]: https://homenetworkguy.com/how-to/configure-intrusion-detection-opnsense/
[tayga]: https://github.com/apalrd/tayga
[opnsense-tayga]: https://docs.opnsense.org/manual/how-tos/tayga.html
[syntaxslinger-tayga]: https://syntaxslinger.com/posts/how-to-run-tayga-for-an-ipv6-only-network-on-opnsense/
[rfc6052]: https://datatracker.ietf.org/doc/html/rfc6052
[rfc6877]: https://datatracker.ietf.org/doc/html/rfc6877
[rfc8925]: https://datatracker.ietf.org/doc/rfc8925/
