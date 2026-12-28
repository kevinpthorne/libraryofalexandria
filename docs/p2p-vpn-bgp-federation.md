# P2P VPN BGP Federation Architecture

This guide covers the `apps/p2p-vpn-bgp` gateway and its `apps/loa-federation` consumer. **Cilium and, when required by the workloads, ClusterMesh are assumed to be installed and configured already.** The gateway chart does not install or reconfigure them, own Cilium BGP resources, configure the node fabric, or change host sysctls.

## 1. Separate transport, routing, and service discovery

- **p2p-vpn** supplies authenticated, encrypted IPv4 transport between mesh virtual IPs (VIPs), using libp2p discovery and connectivity. NAT traversal depends on the underlay and reachable bootstrap/relay peers; it is not guaranteed for every firewall. Keep the shared data key, signed node identities, CA trust, and peer allow-list provisioned through the existing Secret/ConfigMap workflow. The federation consumer retains its TLS certificate references, externally delivered data key, and generated bootstrap-peer settings.
- **FRR** exchanges BGP routes and uses zebra to install selected routes into the Linux forwarding information base (FIB) in its network namespace. With the default `hostNetwork: false`, that is the gateway Pod's FIB, not every Kubernetes node's FIB. Opting into `hostNetwork: true` gives FRR access to the selected gateway node's FIB only.
- **Cilium BGP Control Plane advertises local Pod/Service reachability to routers. It does not learn remote routes into the node datapath.** See the [Cilium BGP Control Plane documentation](https://docs.cilium.io/en/stable/network/bgp-control-plane/bgp-control-plane/). An established Cilium/FRR BGP session is not evidence that another node can forward through this gateway.
- **ClusterMesh** exchanges cluster/service/identity information using its existing control plane. It does not install this gateway's missing Linux transit routes. Its [networking prerequisites](https://docs.cilium.io/en/stable/network/clustermesh/setup/index.html) still apply: non-overlapping addressing, appropriate node-to-node connectivity and firewall rules, and pod-to-pod reachability for native routing. Existing Cilium routing, masquerading exclusions, and ClusterMesh configuration must already match the intended topology.

The packet path must exist in both directions: source Pod/node -> local gateway -> encrypted transport -> remote gateway -> destination Pod/node, with a valid return path. In a multi-node cluster, non-gateway nodes need an **existing actual forwarding path** to the gateway for remote prefixes, and the gateway needs routes to local destinations. An existing routed node fabric or separately managed node routers may provide that path. Merely peering all Cilium agents with one FRR sidecar does not provide it. This chart deliberately does not choose or create a node-wide route-distribution mechanism.

## 2. Two explicit route-ownership modes

### Direct L3 VPN mode (federation default)

The standalone gateway chart defaults `p2pVpn.advertise` to `[]`. The federation consumer explicitly sets both `p2pVpn.advertise` and `bgp.localCIDRs` to its existing Service and Pod CIDRs, preserving its previous direct L3 VPN route advertisements. `p2pVpn.masquerade` remains `false`.

These are independent controls:

| Value | Owner and purpose |
| --- | --- |
| `p2pVpn.advertise` | VPN handshake advertisements and prefix dispatch to a peer; empty means mesh VIP transport only. |
| `bgp.localCIDRs` | FRR BGP `network` statements for locally originated prefixes; does not configure a VPN advertisement or create a Linux route. |
| `bgp.vpnPeers` | Concrete, reachable remote FRR neighbor addresses; direct mode may use mesh VIPs when VPN prefix dispatch provides the required transport. |
| `bgp.ciliumPeers` | Concrete source addresses of local Cilium BGP speakers; a peer-group alone establishes no sessions. |

A `bgp.localCIDRs` entry requires a matching reachable route in FRR's local routing information base (RIB) for normal BGP network origination, and an actual usable forwarding path. A declarative Pod/Service aggregate alone is not that path. Do not originate a broad aggregate just to make BGP output look populated or assume Service CIDRs are routable without the existing Service datapath. If Cilium supplies the authoritative node PodCIDR or selected Service advertisements, clear `bgp.localCIDRs` rather than masking those advertisements with synthetic aggregates.

When both VPN advertisements and BGP describe the same prefixes, the VPN remains a separate route owner: BGP withdrawal alone does not remove VPN-owned dispatch. Choose this mode intentionally, not as proof that BGP controls reachability.

### VIP-only VPN with BGP-owned prefixes (optional managed VXLAN)

To make remote workload-prefix reachability depend on BGP instead of VPN subnet advertisements, set **both** `p2pVpn.advertise: []` and `bgp.localCIDRs: []`, and learn actual local prefixes from the existing Cilium speakers. The VPN then transports only mesh VIP traffic. A managed VXLAN overlay carries the inner BGP session and forwarded workload packets between those VIPs:

1. p2p-vpn creates its TUN and local mesh VIP.
2. The FRR startup wrapper waits boundedly for only that local TUN and VIP, adds any configured IPv4 `/32` loopback listener addresses, and creates the optional VXLAN interface.
3. VXLAN uses the mesh VIPs as outer endpoints. `vxlan.remoteVirtualIPs` lists every intended remote outer VIP; zero-MAC flood FDB entries and `nolearning` support multiple peers rather than a single fixed remote endpoint.
4. `vxlan.address` is this gateway's inner IPv4 CIDR. `bgp.vpnPeers` lists the remote **inner** addresses, not their outer VPN VIPs. FRR uses next-hop-self toward VPN BGP peers so the remote learned prefixes resolve through the inner transport.
5. FRR learns local prefixes from concrete Cilium neighbors and installs selected remote routes into its own namespace's FIB. A host-network deployment makes those routes available on the gateway node, subject to the node-fabric preconditions above.

The wrapper never waits for a remote ping or established BGP session before starting FRR; otherwise peers could deadlock waiting for each other. `network.startupTimeoutSeconds` defaults to 90. Local-network probes detect missing/recreated TUN or owned overlay state so FRR can restart and recreate its overlay after a VPN-only restart. Resources are tagged with the owning Pod UID; the wrapper refuses a foreign/stale interface rather than overwriting it and normal shutdown removes only its own additions. Forced termination may leave state requiring operator inspection; this is not HA takeover or fencing.

## 3. Federation overrides and an illustrative topology

`apps/loa-federation/values.yaml` exposes `p2pGateway: {}`. It is merged over the entire computed gateway `valuesObject` using deep copies and `mustMergeOverwrite`: nested maps merge, and lists/scalars replace defaults. For example, `p2pGateway.p2pVpn.advertise: []` really clears the consumer's default list. Unspecified TLS, data-key delivery, bootstrap derivation, peer derivation, and application egress defaults remain intact. A replacement `networkPolicy.extraEgress` list replaces the whole default list; include every rule you still require.

The following is an **operator-configured example, not production inventory or a deployment-ready address assignment**. Replace every address, ASN, node name, and subnet with a collision-free value from your actual network. Gateway A and B use illustrative outer VIPs `10.255.255.1`/`10.255.255.2`, inner VXLAN addresses `10.254.254.1`/`10.254.254.2`, and distinct loopback listeners `10.254.253.1`/`10.254.253.2`. Example A's Cilium speaker uses node source address `10.20.0.11` and is colocated with FRR on the selected node.

Supply this fragment as values to **loa-federation** (when deploying `p2p-vpn-bgp` directly, omit the `p2pGateway` wrapper):

```yaml
p2pGateway:
  hostNetwork: true
  nodeSelector:
    kubernetes.io/hostname: gateway-a # Operator-selected node; not an existing inventory name.
  networkPolicy:
    enabled: false # Required: Pod CiliumNetworkPolicy does not protect hostNetwork.
  p2pVpn:
    address: "10.255.255.1/24"
    tunInterface: tun0
    advertise: []
    masquerade: false
  bgp:
    localAS: 65101
    ciliumPeerAS: 65000
    routerId: "10.255.255.1"
    localCIDRs: []
    ciliumPeers:
      - "10.20.0.11" # Actual Cilium session source, not a Service or guessed peer IP.
    localAddresses:
      - "10.254.253.1/32"
    listenAddresses:
      - "10.254.253.1"
      - "10.254.254.1"
    # Narrow exception: this example accepts a node-local Cilium next hop
    # because Cilium and FRR share the selected node's network namespace.
    allowMartianNextHop: true
    vpnPeers:
      - "10.254.254.2" # Remote INNER FRR endpoint.
  vxlan:
    enabled: true
    interface: pv-vxlan42
    id: 42
    port: 4789
    mtu: 1350
    address: "10.254.254.1/24"
    remoteVirtualIPs:
      - "10.255.255.2" # Remote OUTER mesh VIP.
  network:
    startupTimeoutSeconds: 90
```

Configure B symmetrically with its own node placement, node source IP, loopback, VIP, inner address, and ASN, and A as its remote peer. Add further peers explicitly to both the outer-VIP and inner-BGP lists, with an inner subnet sized for that topology. Maintain the existing authenticated VPN bootstrap/relay configuration; a BGP peer IP is not a libp2p bootstrap multiaddress.

The **existing Cilium configuration** must already point at the reachable FRR listener (the example's loopback), use the matching ASNs, select the intended speakers and advertisements, and originate sessions from the addresses listed in `bgp.ciliumPeers`. The repository's existing generated Cilium configuration is not changed by a gateway override and must not be assumed to match a newly selected listener or export policy. Operator coordination is required; this chart does not emit replacement Cilium CRDs.

`bgp.listenAddresses` restricts FRR's BGP listeners; use real local addresses that exist when FRR starts. In the colocated case, a dedicated loopback listener avoids treating a neighbor at the local node address as FRR itself. `bgp.localAddresses` creates only the explicitly requested IPv4 `/32` loopbacks; it is not a node-address discovery mechanism. **`bgp.allowMartianNextHop` defaults to false.** Enable it only for the narrowly understood colocated Cilium/local-next-hop case shown above, not as a general route-validity workaround. The chart requires host networking and explicit non-wildcard listener addresses for this exception. It does not repair a missing forwarding path.

## 4. Forwarding, source preservation, and MTU

Before enabling host networking or VXLAN, the operator must establish and inspect:

- Local and remote prefix uniqueness, node-fabric transit/return routes, usable Cilium next hops, and the existing ClusterMesh node/pod connectivity requirements. A gateway-node-only success does not prove transit from another worker.
- IPv4 forwarding enabled where packets transit, and reverse-path filtering compatible with the actual symmetric/asymmetric route paths. The wrapper reads local forwarding state and warns when needed; it does **not** set host sysctls or repair node routing.
- Existing host firewall permission for the intended VPN TCP/UDP, FRR BGP, management/metrics, and overlay traffic, without exposing management listeners unnecessarily. VXLAN is carried over the encrypted mesh VIP transport; do not expose its UDP port to untrusted physical networks. Reserve non-conflicting TUN/VXLAN names, VXLAN ID/port, loopbacks, and host listener ports.
- Sufficient MTU for both encryption and VXLAN encapsulation. The managed overlay defaults to MTU 1350; that is a conservative starting point, not universal path-MTU discovery. Align workload/Cilium path MTUs or provide working fragmentation/PMTU behavior, and test large packets as well as small pings across the actual underlay. Adding encapsulation reduces usable payload size.

**Keep `p2pVpn.masquerade: false` for source-preserving ClusterMesh/FRR traffic.** VPN egress NAT is opt-in and is not required by this topology. It can obscure original Pod sources and invalidate return-path or identity/policy assumptions; it is no substitute for correct routing. VPN NAT traversal at the encrypted transport layer is separate from masquerading the inner workload packets. Use an image that supports the chart's daemon options, including the opt-in masquerade flag.

`hostNetwork` defaults to false and is never selected automatically by the federation consumer. With `hostNetwork: true`, the chart uses `ClusterFirstWithHostNet` DNS policy. Its Pod CiliumNetworkPolicy does not protect host-network traffic: the chart rejects `hostNetwork: true` with `networkPolicy.enabled: true`. Explicitly disable that policy only after arranging suitable **existing host-firewall controls**. This is a security-boundary change, not merely a networking optimization.

In ordinary Pod mode, bootstrap egress rules use each configured multiaddress's
**remote** TCP/UDP port, not the gateway's local listen port; IPv6 hosts receive
`/128` rules. These fixed bootstrap rules do not discover or authorize every
direct/hole-punch candidate. Configure `networkPolicy.extraEgress` for the actual
negotiated underlay addresses/ports or multiaddresses without a fixed IP/DNS
TCP/UDP endpoint. Do not assume a bootstrap-only policy permits NAT traversal.

The dashboard/API controls privileged VPN operations; TLS encrypts the connection but is **not authentication**. With `p2pVpn.guiHost: ""` (the default), the daemon binds the GUI to `127.0.0.1` in host-network mode and `0.0.0.0` in ordinary Pod mode. Host-network operators should use an authorized Pod port-forward, or explicitly choose `p2pVpn.guiHost` only with external authentication and suitable network controls. The existing GUI Service/gateway cannot reach a host-loopback-only listener, and this chart does not automatically reconfigure that access path. Do not widen the listener just to restore a dashboard endpoint without protecting its API.

Changing namespace, listener addresses, or overlay ownership is a rollout/migration operation. Check for foreign or stale host resources before starting; do not overwrite another process's interface or adopt it by name. Supplied identity Secrets still require private writable runtime/profile storage; enabling a supplied identity does not make a read-only Secret a writable data directory.

## 5. Validation boundaries and services

The reference two-kind/Cilium test exercises a deliberately small, one-node-per-side, host-network/VIP-only/VXLAN topology: actual Cilium-advertised node PodCIDRs, FRR RIB/FIB entries, bidirectional traffic, source addresses, policy drops, large-packet behavior, and BGP withdrawal/recovery without VPN subnet advertisements. Those are the relevant routing checks, rather than a successful Helm render or an established session alone.

That topology is **not** proof of multi-node transit, production firewall/MTU readiness, ClusterMesh identity federation, global-Service semantics, failover time, or HA/fencing. Validate each of those separately in the target environment, including traffic originating on non-gateway workers and return traffic after route withdrawal and gateway restart.

With the pre-existing ClusterMesh control plane and complete datapath reachability, operators can use Cilium's [cross-cluster service load balancing](https://docs.cilium.io/en/stable/network/clustermesh/load-balancing/) according to its documented selection/sharing semantics. A global-Service annotation is not public BGP anycast, a single-writer election, or a guarantee of active-standby failover. In particular, excluding a cluster's endpoints from sharing does not automatically promote them on a remote failure. Stateful workloads still need their own tested replication, leader election, health checks, and fencing; neither BGP nor this VPN prevents split brain.

Public ingress is separate: an already provisioned edge/VPS can proxy to reachable cluster endpoints over the mesh, but it needs its own routing configuration (FRR if it is to participate in BGP), firewall, and health checks. Installing p2p-vpn alone does not make that VPS a BGP speaker. Cloudflare Tunnels can also provide existing HTTP/HTTPS ingress without advertising residential public prefixes; their health/steering behavior is independent of this gateway's routing guarantees.
