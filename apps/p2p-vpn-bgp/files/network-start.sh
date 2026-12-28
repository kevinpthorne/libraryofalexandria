#!/bin/sh
# Only local network prerequisites belong here: never wait for remote peers/BGP.
set -u
umask 077

state=/run/p2p-vpn-network
mode=${1:-}
POD_UID=${POD_UID:-}
P2PVPN_TUN_INTERFACE=${P2PVPN_TUN_INTERFACE:-tun0}
P2PVPN_VIP=${P2PVPN_VIP:-}
P2PVPN_STARTUP_TIMEOUT=${P2PVPN_STARTUP_TIMEOUT:-90}
P2PVPN_LOCAL_ADDRESSES=${P2PVPN_LOCAL_ADDRESSES:-}
P2PVPN_VXLAN_ENABLED=${P2PVPN_VXLAN_ENABLED:-false}
P2PVPN_VXLAN_INTERFACE=${P2PVPN_VXLAN_INTERFACE:-pv-vxlan42}
P2PVPN_VXLAN_ID=${P2PVPN_VXLAN_ID:-42}
P2PVPN_VXLAN_PORT=${P2PVPN_VXLAN_PORT:-4789}
P2PVPN_VXLAN_MTU=${P2PVPN_VXLAN_MTU:-1350}
P2PVPN_VXLAN_ADDRESS=${P2PVPN_VXLAN_ADDRESS:-}
P2PVPN_VXLAN_PEERS=${P2PVPN_VXLAN_PEERS:-}

fail() { printf 'p2p-vpn-network: %s\n' "$*" >&2; exit 1; }
warn() { printf 'p2p-vpn-network: %s\n' "$*" >&2; }

[ -z "$mode" ] || [ "$mode" = --check ] || fail "unsupported argument: $mode"
[ "$#" -le 1 ] || fail 'expected no arguments or --check'
case "$POD_UID" in ''|*[!a-zA-Z0-9-]*) fail 'POD_UID must be a nonempty Pod UID';; esac
[ -n "$P2PVPN_VIP" ] || fail 'P2PVPN_VIP is required'
case "$P2PVPN_STARTUP_TIMEOUT" in ''|*[!0-9]*) fail 'startup timeout must be a positive integer';; esac
[ "$P2PVPN_STARTUP_TIMEOUT" -gt 0 ] || fail 'startup timeout must be positive'
case "$P2PVPN_VXLAN_ENABLED" in true|false) ;; *) fail 'VXLAN enabled must be true or false';; esac
owner="p2p-vpn-network:$POD_UID"
# Linux IPv4 labels have IFNAMSIZ (15 usable bytes); the full UID lives in state.
label="lo:pv-$(printf '%.9s' "$POD_UID")"
child_pid=
pending_loopback=
pending_overlay_index=

ifindex() {
    IFS= read -r index < "/sys/class/net/$1/ifindex" || return 1
    printf '%s\n' "$index"
}

# Match parsed fields, not prefix substrings (10.0.0.1 must not match .10).
has_address() {
    addresses=$(ip -o -4 address show dev "$1") || return 1
    while read -r index device family cidr rest; do
        [ "$family" = inet ] || continue
        if [ "$3" = host ]; then
            [ "${cidr%/*}" = "$2" ] && return 0
        else
            [ "$cidr" = "$2" ] && return 0
        fi
    done <<EOF
$addresses
EOF
    return 1
}

address_exists_anywhere() {
    addresses=$(ip -o -4 address show) || return 2
    while read -r index device family cidr rest; do
        [ "$family" = inet ] || continue
        [ "${cidr%/*}" = "${1%/*}" ] && return 0
    done <<EOF
$addresses
EOF
    return 1
}

owned_loopback() {
    [ "$(ifindex lo)" = "$loopback_index" ] || return 1
    addresses=$(ip -o -4 address show dev lo label "$label") || return 1
    while read -r index device family cidr rest; do
        [ "$family" = inet ] && [ "$cidr" = "$1" ] && return 0
    done <<EOF
$addresses
EOF
    return 1
}

owned_overlay() {
    if [ -n "$pending_overlay_index" ]; then
        expected_index=$pending_overlay_index
    else
        IFS= read -r expected_index < "$state/vxlan-index" || return 1
    fi
    [ "$(ifindex "$P2PVPN_VXLAN_INTERFACE")" = "$expected_index" ] || return 1
    alias=$(cat "/sys/class/net/$P2PVPN_VXLAN_INTERFACE/ifalias") || return 1
    # A just-created, unpublished device is still ours if assigning its alias
    # failed. Never apply this exception to an established ownership record.
    [ "$alias" = "$owner" ] || { [ -n "$pending_overlay_index" ] && [ -z "$alias" ]; }
}

local_ready() {
    [ -r "/sys/class/net/$P2PVPN_TUN_INTERFACE/tun_flags" ] &&
        has_address "$P2PVPN_TUN_INTERFACE" "$P2PVPN_VIP" host
}

# Each record is written only after adding an address. Labels + the loopback
# ifindex prevent deleting a replacement address/interface on normal cleanup.
cleanup_loopback() {
    if owned_loopback "$1"; then
        ip -4 address del "$1" dev lo || return 1
    else
        address_exists_anywhere "$1"
        exists=$?
        [ "$exists" -eq 1 ] || {
            warn "refusing to remove missing/replaced ownership for loopback $1"
            return 1
        }
    fi
}

cleanup() {
    cleanup_status=0
    rm -f "$state/ready" || cleanup_status=1
    if [ -f "$state/vxlan-index" ] || [ -n "$pending_overlay_index" ]; then
        if [ -e "/sys/class/net/$P2PVPN_VXLAN_INTERFACE" ]; then
            if owned_overlay; then
                if ip link delete dev "$P2PVPN_VXLAN_INTERFACE"; then
                    rm -f "$state/vxlan-index" || cleanup_status=1
                    pending_overlay_index=
                else
                    warn "failed to delete owned VXLAN $P2PVPN_VXLAN_INTERFACE"
                    cleanup_status=1
                fi
            else
                warn "refusing to delete foreign/replaced interface $P2PVPN_VXLAN_INTERFACE"
                cleanup_status=1
            fi
        else
            rm -f "$state/vxlan-index" || cleanup_status=1
            pending_overlay_index=
        fi
    fi
    if [ -n "$pending_loopback" ]; then
        cleanup_loopback "$pending_loopback" || cleanup_status=1
    fi
    for record in "$state"/loopbacks/*; do
        [ -f "$record" ] || continue
        if IFS= read -r address < "$record" && cleanup_loopback "$address"; then
            rm -f "$record" || cleanup_status=1
        else
            warn "failed to clean owned loopback record $record"
            cleanup_status=1
        fi
    done
    return "$cleanup_status"
}

check() {
    IFS= read -r recorded_owner < "$state/owner" || fail 'network ownership state is absent'
    [ "$recorded_owner" = "$owner" ] || fail 'network state belongs to a different Pod UID'
    [ -f "$state/ready" ] || fail 'local network setup is incomplete'
    IFS= read -r tun_index < "$state/tun-index" || fail 'TUN identity state is absent'
    [ "$(ifindex "$P2PVPN_TUN_INTERFACE")" = "$tun_index" ] || fail 'local TUN was removed or recreated'
    local_ready || fail 'local TUN or mesh VIP is absent'
    IFS= read -r loopback_index < "$state/lo-index" || fail 'loopback identity state is absent'
    for address in $P2PVPN_LOCAL_ADDRESSES; do
        [ -f "$state/loopbacks/${address%/*}" ] && owned_loopback "$address" ||
            fail "owned loopback $address is absent or replaced"
    done
    if [ "$P2PVPN_VXLAN_ENABLED" = true ]; then
        owned_overlay || fail 'owned VXLAN is absent or replaced'
        has_address "$P2PVPN_VXLAN_INTERFACE" "$P2PVPN_VXLAN_ADDRESS" prefix ||
            fail 'owned VXLAN address is absent'
    fi
}

if [ "$mode" = --check ]; then
    check
    exit 0
fi

mkdir -p "$state/loopbacks" || fail 'cannot create private network state directory'
if [ -e "$state/owner" ]; then
    IFS= read -r recorded_owner < "$state/owner" || fail 'cannot read network state owner'
    [ "$recorded_owner" = "$owner" ] || fail 'refusing state left by a different Pod UID'
else
    printf '%s\n' "$owner" > "$state/owner" || fail 'cannot record network state owner'
fi
loopback_index=$(ifindex lo) || fail 'cannot read loopback identity'
if [ -e "$state/lo-index" ]; then
    IFS= read -r loopback_index < "$state/lo-index" || fail 'cannot read prior loopback identity'
fi

on_exit() {
    result=$?
    trap - EXIT TERM INT
    if ! cleanup; then
        warn 'network cleanup failed; retained ownership records require operator attention'
        [ "$result" -ne 0 ] || result=1
    fi
    exit "$result"
}
terminate() {
    trap '' TERM INT
    if [ -n "$child_pid" ]; then
        # tini -g also signals FRR's process group; wait for its real exit before
        # tearing down network resources that it may still be using.
        kill -s "$1" "$child_pid" 2>/dev/null || :
        wait "$child_pid"
        result=$?
        child_pid=
        exit "$result"
    fi
    case "$1" in TERM) exit 143;; INT) exit 130;; esac
}
trap on_exit EXIT
trap 'terminate TERM' TERM
trap 'terminate INT' INT

# Container restarts retain emptyDir. Remove only recorded resources belonging
# to this exact Pod before rebuilding against the current TUN generation.
cleanup || fail 'cannot safely clean previous local network setup'
loopback_index=$(ifindex lo) || fail 'cannot read loopback identity'
printf '%s\n' "$loopback_index" > "$state/lo-index" || fail 'cannot record loopback identity'
elapsed=0
until local_ready; do
    [ "$elapsed" -lt "$P2PVPN_STARTUP_TIMEOUT" ] ||
        fail "timed out after ${P2PVPN_STARTUP_TIMEOUT}s waiting for local TUN $P2PVPN_TUN_INTERFACE and VIP $P2PVPN_VIP"
    sleep 1 || fail 'local network wait was interrupted'
    elapsed=$((elapsed + 1))
done
tun_index=$(ifindex "$P2PVPN_TUN_INTERFACE") || fail 'local TUN disappeared during setup'
printf '%s\n' "$tun_index" > "$state/tun-index" || fail 'cannot record TUN identity'

for address in $P2PVPN_LOCAL_ADDRESSES; do
    case "$address" in */32) ;; *) fail "managed loopback must be an IPv4 /32: $address";; esac
    address_exists_anywhere "$address"
    exists=$?
    [ "$exists" -eq 1 ] || fail "refusing pre-existing address $address (or address inspection failed)"
    ip -4 address add "$address" dev lo label "$label" || fail "cannot add local listener $address"
    pending_loopback=$address
    printf '%s\n' "$address" > "$state/loopbacks/${address%/*}" || fail "cannot record ownership of $address"
    pending_loopback=
done

if [ "$P2PVPN_VXLAN_ENABLED" = true ]; then
    [ -n "$P2PVPN_VXLAN_ADDRESS" ] || fail 'VXLAN inner address is required'
    address_exists_anywhere "$P2PVPN_VXLAN_ADDRESS"
    exists=$?
    [ "$exists" -eq 1 ] || fail 'refusing pre-existing VXLAN inner address (or address inspection failed)'
    [ ! -e "/sys/class/net/$P2PVPN_VXLAN_INTERFACE" ] ||
        fail "refusing pre-existing interface $P2PVPN_VXLAN_INTERFACE without this Pod's ownership record"
    # No 'remote' here: that would install an implicit flood FDB entry. Append
    # one explicit zero-MAC entry per peer for multipoint flooding instead.
    ip link add name "$P2PVPN_VXLAN_INTERFACE" type vxlan \
        id "$P2PVPN_VXLAN_ID" dev "$P2PVPN_TUN_INTERFACE" local "$P2PVPN_VIP" \
        dstport "$P2PVPN_VXLAN_PORT" nolearning || fail 'cannot create owned VXLAN'
    pending_overlay_index=$(ifindex "$P2PVPN_VXLAN_INTERFACE") || fail 'cannot read created VXLAN identity'
    ip link set dev "$P2PVPN_VXLAN_INTERFACE" alias "$owner" || fail 'cannot mark owned VXLAN'
    printf '%s\n' "$pending_overlay_index" > "$state/vxlan-index" || fail 'cannot record VXLAN identity'
    pending_overlay_index=
    ip -4 address add "$P2PVPN_VXLAN_ADDRESS" dev "$P2PVPN_VXLAN_INTERFACE" || fail 'cannot add VXLAN inner address'
    ip link set dev "$P2PVPN_VXLAN_INTERFACE" mtu "$P2PVPN_VXLAN_MTU" up || fail 'cannot bring VXLAN up'
    for peer in $P2PVPN_VXLAN_PEERS; do
        bridge fdb append 00:00:00:00:00:00 dev "$P2PVPN_VXLAN_INTERFACE" dst "$peer" ||
            fail "cannot append VXLAN flood destination $peer"
    done
fi

if forwarding=$(cat /proc/sys/net/ipv4/ip_forward); then
    [ "$forwarding" = 1 ] || warn 'IPv4 forwarding is disabled; an operator must provide the existing forwarding path'
else
    warn 'cannot inspect IPv4 forwarding; an operator must verify the existing forwarding path'
fi
for interface in all "$P2PVPN_TUN_INTERFACE"; do
    if filtering=$(cat "/proc/sys/net/ipv4/conf/$interface/rp_filter"); then
        [ "$filtering" != 1 ] || warn "strict reverse-path filtering on $interface can reject asymmetric traffic; verify node network policy"
    else
        warn "cannot inspect reverse-path filtering on $interface"
    fi
done

# Detect a VPN-only restart during setup, before publishing local readiness.
[ "$(ifindex "$P2PVPN_TUN_INTERFACE")" = "$tun_index" ] && local_ready ||
    fail 'local TUN changed during setup'
: > "$state/ready" || fail 'cannot publish local network readiness'
/usr/lib/frr/docker-start &
child_pid=$!
wait "$child_pid"
result=$?
child_pid=
exit "$result"
