#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the switch forward IPv4 host routes that name a device and no gateway? (RTL838x / RTL839x)
#
# "ip route add <host>/32 dev <vlan>" says that the host is a neighbour on that device, so the destination is its own next
# hop. The IPv4 twin of l3-ipv6-host-route.sh, for openwrt/openwrt#27702. Without that change the CPU forwards, and all
# cases but 1 and 7 fail.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (host A, VLAN 10) and R2 <-> P2 (host B, VLAN 20).
#   1  the control, without host routes            2  a host route for each host, each direction by itself
#   3  a prefix through host A as well             4  a second, worse route to A on another device came and went
#   5  the neighbour is deleted and resolved anew  6  the route to A moves to its device from another one
#   7  the routes are deleted: forwarded as in the beginning
#
# Usage: bash l3-ipv4-host-route.sh <r1> <p1> <r2> <p2>
#   NOHW=1: accept forwarding by the CPU (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}
if [ -z "$R1" ] || [ -z "$P1" ] || [ -z "$R2" ] || [ -z "$P2" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2>"
	echo "  Cable loops required: r1-p1 and r2-p2 (all 4 outside any bridge)"
	exit 2
fi
if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall forward hook is active (OpenWrt: /etc/init.d/firewall stop)"; exit 1
fi
for cmd in ip bridge ping awk tcpdump; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

N=20
MAXCPU=2	# packets the CPU may send where the switch should, for ARP
PASS=0
FAIL=0
BR=br_l4h
A=198.51.100.2	# on P1
B=192.0.2.2	# on P2
BEHIND=203.0.113.1	# on host A, reached through it
L3MDEV=0
TDS=
T=$(mktemp -d)
MAC1=$(cat "/sys/class/net/$P1/address"); MAC2=$(cat "/sys/class/net/$P2/address")

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s %s\n" "$1" "$3"
	fi
}
cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	for ns in l4h_a l4h_b; do ip netns del $ns 2>/dev/null || true; done
	netns_wait "$P1" "$P2"
	ip link set "$P1" address "$MAC1" 2>/dev/null || true
	ip link set "$P2" address "$MAC2" 2>/dev/null || true
	ip link del $BR 2>/dev/null || true
	for p in "$R1" "$R2"; do ip link set "$p" nomaster 2>/dev/null || true; done
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	[ "$L3MDEV" = 1 ] && ip -4 rule add pref 1000 l3mdev 2>/dev/null || true
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

tx() { cat "/sys/class/net/$1/statistics/tx_packets"; }
flag() { ip route show "$1" | grep -o "rt_[a-z_]*" | head -1; }
ttls() { sed -n 's/.*ttl \([0-9]*\).*/\1/p' "$T/$1" | sort -u | tr "\n" " " | sed "s/ $//"; }
cpu_ok() { [ -n "${NOHW:-}" ] || [ "$1" -le "$MAXCPU" ]; }

# <destination>: B pings it, at A or behind it. Sets rx, per direction what the CPU sent (to A, to B) and the TTL the
# packets arrived with (at A, at B)
measure() {
	local a b
	: >"$T/a.err"; : >"$T/b.err"
	ip netns exec l4h_a tcpdump -l -n -v -Q in -i "$P1" "icmp[0] = 8 and dst $1" >"$T/a" 2>"$T/a.err" & TDS=$!
	ip netns exec l4h_b tcpdump -l -n -v -Q in -i "$P2" "icmp[0] = 0 and src $1" >"$T/b" 2>"$T/b.err" & TDS="$TDS $!"
	cap_wait "$T/a.err" || true; cap_wait "$T/b.err" || true
	a=$(tx $BR.10); b=$(tx $BR.20)
	rx=$(ip netns exec l4h_b ping -c "$N" -i 0.05 -W 1 -t 64 "$1" 2>/dev/null |
		awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2}'); rx=${rx:-0}
	toA=$(($(tx $BR.10) - a)); toB=$(($(tx $BR.20) - b))
	sleep 0.25
	for i in $TDS; do kill "$i" 2>/dev/null; wait "$i" 2>/dev/null; done
	TDS=
	ttlA=$(ttls a); ttlB=$(ttls b)
}
by_switch() {	# <name>: all of it, in both directions
	local ok=0
	[ "$rx" -ge "$N" ] && cpu_ok "$toA" && cpu_ok "$toB" && [ "$ttlA" = 63 ] && [ "$ttlB" = 63 ] && ok=1
	check "$1" "$ok" "rx=$rx/$N cpu_tx=$toA/$toB ttl=${ttlA:-none}/${ttlB:-none}"
}

echo "# l3-ipv4-host-route on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T'))"
# The rule of a VRF that is gone keeps the driver from offloading
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	ip -4 rule | grep -q l3mdev && { L3MDEV=1; while ip -4 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
fi
FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1

# The hosts first, with addresses of their own
host() {	# <namespace> <port> <MAC address> <address> <router>
	ip netns add "$1"; ip link set "$2" netns "$1"
	ip -n "$1" link set lo up; ip -n "$1" link set "$2" address "$3" up
	ip -n "$1" addr add "$4/24" dev "$2"; ip -n "$1" route add default via "$5"
}
host l4h_a "$P1" 02:00:00:00:10:02 $A 198.51.100.1; host l4h_b "$P2" 02:00:00:00:20:02 $B 192.0.2.1
ip -n l4h_a addr add $BEHIND/32 dev lo
ip link add $BR address "$(cat "/sys/class/net/$R1/address")" type bridge vlan_filtering 1 vlan_default_pvid 0
for p in "$R1" "$R2"; do ip link set "$p" master $BR; ip link set "$p" up; done
ip link set $BR up
bridge vlan add dev "$R1" vid 10 pvid untagged; bridge vlan add dev "$R2" vid 20 pvid untagged
for v in 10 20; do
	bridge vlan add dev $BR vid $v self
	ip link add link $BR name $BR.$v type vlan id $v; ip link set $BR.$v up
done
ip addr add 198.51.100.1/24 dev $BR.10; ip addr add 192.0.2.1/24 dev $BR.20

need_link "$R1" "$R2" "l4h_a:$P1" "l4h_b:$P2"
sleep 0.5
for d in $A $B; do ping -c 2 -W 1 $d >/dev/null || { echo "ABORT: the router cannot reach $d"; exit 1; }; done

# A route through a gateway gets a flag from every driver that offloads routes at all
ip route add 203.0.113.0/24 via $A dev $BR.10; route_wait -4 203.0.113.0/24 "rt_" 2 || true
if [ -z "${NOHW:-}" ] && [ -z "$(flag 203.0.113.0/24)" ]; then
	echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0
fi
ip route del 203.0.113.0/24

cpu_calm $BR.10 $BR.20 || true
measure $A
[ "$rx" -ge "$N" ] && ok=1 || ok=0
check "1. without host routes: all arrive" "$ok" "rx=$rx/$N cpu_tx=$toA/$toB"
[ "$ok" = 1 ] || { echo "SUMMARY: PASS=$PASS FAIL=$FAIL"; exit 1; }
BYCPU=1
if [ "$toA" -lt "$N" ] || [ "$toB" -lt "$N" ]; then
	BYCPU=0
	echo "NOTE: 1. the switch forwards to its neighbours without host routes: the cases below do not show what the routes change"
fi

ip route add $A/32 dev $BR.10; ip route add $B/32 dev $BR.20
route_wait -4 $A/32 || true; route_wait -4 $B/32 || true
fA=$(flag $A/32); fB=$(flag $B/32)
measure $A
[ "$rx" -ge "$N" ] && cpu_ok "$toA" && [ "$ttlA" = 63 ] && ok=1 || ok=0
check "2a. host route to A: the switch forwards" "$ok" "rx=$rx/$N cpu_tx=$toA ttl=${ttlA:-none} ${fA:-no flag}"
[ "$rx" -ge "$N" ] && cpu_ok "$toB" && [ "$ttlB" = 63 ] && ok=1 || ok=0
check "2b. host route to B: the switch forwards" "$ok" "rx=$rx/$N cpu_tx=$toB ttl=${ttlB:-none} ${fB:-no flag}"

ip route add 203.0.113.0/24 via $A dev $BR.10; route_wait -4 203.0.113.0/24 || true
measure $BEHIND; by_switch "3. a prefix through host A as well"
ip route del 203.0.113.0/24 via $A dev $BR.10

ip route add $A/32 dev $BR.20 metric 500; sleep 0.4
ip route del $A/32 dev $BR.20 metric 500; sleep 0.4
measure $A; by_switch "4. a worse route to A came and went"

ip neigh del $A dev $BR.10; sleep 0.4
ip netns exec l4h_b ping -c 3 -W 1 $A >/dev/null 2>&1
sleep 1; route_wait -4 $A/32 || true	# the driver follows the neighbour in a work, which it may retry after 1 s
measure $A; by_switch "5. neighbour A deleted and resolved again"

# The destination is the next hop on either device: a late delete for the old one must not take out the new route
ip route replace $A/32 dev $BR.20; sleep 0.4
ip route replace $A/32 dev $BR.10; route_wait -4 $A/32 || true
sleep 0.7	# a late delete for the old device has to have run
measure $A; by_switch "6. the route to A was on another device before"

ip route del $A/32 dev $BR.10; ip route del $B/32 dev $BR.20; sleep 1
measure $A
[ "$rx" -ge "$N" ] && { [ "$BYCPU" = 0 ] || { [ "$toA" -ge "$N" ] && [ "$toB" -ge "$N" ]; }; } && ok=1 || ok=0
check "7. host routes deleted: forwarded as in the beginning" "$ok" "rx=$rx/$N cpu_tx=$toA/$toB"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
