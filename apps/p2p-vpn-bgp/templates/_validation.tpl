{{- define "p2p-vpn-bgp.ipv4" -}}
{{- $parts := splitList "." (toString .) -}}
{{- $valid := eq (len $parts) 4 -}}
{{- range $part := $parts -}}
{{- if or (not (regexMatch "^(0|[1-9][0-9]{0,2})$" $part)) (gt (int $part) 255) -}}
{{- $valid = false -}}
{{- end -}}
{{- end -}}
{{- if $valid -}}true{{- end -}}
{{- end -}}

{{- define "p2p-vpn-bgp.ipv4CIDR" -}}
{{- $parts := splitList "/" (toString .) -}}
{{- if eq (len $parts) 2 -}}
{{- $bits := index $parts 1 -}}
{{- if and (eq (include "p2p-vpn-bgp.ipv4" (index $parts 0)) "true") (regexMatch "^(0|[1-9][0-9]?)$" $bits) (le (int $bits) 32) -}}true{{- end -}}
{{- end -}}
{{- end -}}

{{- define "p2p-vpn-bgp.validate" -}}
{{- if ne (int .Values.replicaCount) 1 -}}
{{- fail "one gateway identity/VIP requires replicaCount=1; deploy separately configured gateways for additional replicas" -}}
{{- end -}}
{{- if and .Values.hostNetwork .Values.networkPolicy.enabled -}}
{{- fail "Pod CiliumNetworkPolicy does not protect hostNetwork: explicitly set networkPolicy.enabled=false and provide existing host firewall/routing controls" -}}
{{- end -}}
{{- if ne (include "p2p-vpn-bgp.ipv4CIDR" .Values.p2pVpn.address) "true" -}}
{{- fail "p2pVpn.address must be an IPv4 CIDR" -}}
{{- end -}}
{{- if not (regexMatch "^[a-zA-Z0-9_.-]{1,15}$" .Values.p2pVpn.tunInterface) -}}
{{- fail "p2pVpn.tunInterface must be a Linux interface name (the daemon currently uses tun0)" -}}
{{- end -}}
{{- range $name, $number := dict "network.startupTimeoutSeconds" .Values.network.startupTimeoutSeconds "p2pVpn.p2pPort" .Values.p2pVpn.p2pPort -}}
{{- if or (not (regexMatch "^[1-9][0-9]*$" (toString $number))) (gt (int $number) 65535) -}}
{{- fail (printf "%s must be a positive integer at most 65535" $name) -}}
{{- end -}}
{{- end -}}
{{- if gt (int .Values.network.startupTimeoutSeconds) 600 -}}
{{- fail "network.startupTimeoutSeconds must be at most 600" -}}
{{- end -}}
{{- range $name, $addresses := dict "bgp.ciliumPeers" .Values.bgp.ciliumPeers "bgp.listenAddresses" .Values.bgp.listenAddresses "bgp.vpnPeers" .Values.bgp.vpnPeers "vxlan.remoteVirtualIPs" .Values.vxlan.remoteVirtualIPs -}}
{{- range $address := $addresses -}}
{{- if ne (include "p2p-vpn-bgp.ipv4" $address) "true" -}}
{{- fail (printf "%s contains a non-IPv4 address: %v" $name $address) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- range $name, $prefixes := dict "p2pVpn.advertise" .Values.p2pVpn.advertise "bgp.localCIDRs" .Values.bgp.localCIDRs "bgp.localAddresses" .Values.bgp.localAddresses -}}
{{- range $prefix := $prefixes -}}
{{- if ne (include "p2p-vpn-bgp.ipv4CIDR" $prefix) "true" -}}
{{- fail (printf "%s contains an invalid IPv4 CIDR: %v" $name $prefix) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- range .Values.bgp.localAddresses -}}
{{- if not (hasSuffix "/32" .) -}}{{- fail "bgp.localAddresses must contain only explicit /32 loopback listeners" -}}{{- end -}}
{{- end -}}
{{- if and .Values.p2pVpn.masquerade (eq (len .Values.p2pVpn.advertise) 0) -}}
{{- fail "p2pVpn.masquerade requires explicitly advertised IPv4 subnets; leave it false for source-preserving VXLAN/BGP" -}}
{{- end -}}
{{- if .Values.bgp.allowMartianNextHop -}}
{{- if or (not .Values.hostNetwork) (eq (len .Values.bgp.listenAddresses) 0) (eq (len .Values.bgp.ciliumPeers) 0) (has "0.0.0.0" .Values.bgp.listenAddresses) -}}
{{- fail "bgp.allowMartianNextHop is only for explicitly configured colocated Cilium peers: require hostNetwork, concrete ciliumPeers, and non-wildcard listenAddresses" -}}
{{- end -}}
{{- end -}}
{{- if .Values.vxlan.enabled -}}
{{- if ne (include "p2p-vpn-bgp.ipv4CIDR" .Values.vxlan.address) "true" -}}{{- fail "vxlan.address must be an explicit inner IPv4 CIDR" -}}{{- end -}}
{{- if or (not (regexMatch "^[a-zA-Z0-9_.-]{1,15}$" .Values.vxlan.interface)) (eq .Values.vxlan.interface .Values.p2pVpn.tunInterface) (eq .Values.vxlan.interface "lo") -}}
{{- fail "vxlan.interface must be a distinct Linux interface name" -}}
{{- end -}}
{{- range $name, $setting := dict "id" (dict "value" .Values.vxlan.id "min" 1 "max" 16777215) "port" (dict "value" .Values.vxlan.port "min" 1 "max" 65535) "mtu" (dict "value" .Values.vxlan.mtu "min" 68 "max" 65535) -}}
{{- $value := $setting.value -}}
{{- if or (not (regexMatch "^[1-9][0-9]*$" (toString $value))) (lt (int $value) (int $setting.min)) (gt (int $value) (int $setting.max)) -}}
{{- fail (printf "vxlan.%s must be an integer between %v and %v" $name $setting.min $setting.max) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
