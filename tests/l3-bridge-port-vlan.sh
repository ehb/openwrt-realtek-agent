#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does routing work between VLAN devices on top of a bridge port (S1.10 and S1.20, with S1 in a bridge)?
#
# Linux takes a frame with the tag of such a VLAN device out of the port before the bridge sees it, so S1.10 is a router port of
# its own, whatever the bridge does with the other frames of S1. In a VLAN-aware bridge DSA makes the port a member of the VLAN.
# On an RTL8393M with OpenWrt of early December 2026 the router got the packets of the client on S1.20 but never reached the
# gateway on S1.10 (openwrt/openwrt#27364).
# S1 gets a MAC of its own, as on many boards: RTL83xx trap the frames for the one base address of the switch, any other has to
# be in the L2 table for the VLAN. RTL838x route only with that base address, so there the CPU forwards here (rt_trap).
#
# Runs ON the switch with two cable loops: H1 <-> S1 and S2 <-> H2. S1 and S2 are in one bridge. H1.10 is the gateway and H1.20
# the client, in namespaces of their own; H2 is a station of the bridge. All of it with a VLAN-aware (1) and a VLAN-unaware (2)
# bridge, and with the VLAN devices on a bond in the VLAN-aware bridge, which has S1 as its only member (3).
#   a  the router reaches both hosts       b  the client gets through to the network behind the gateway
#   c  an untagged frame still crosses the bridge
#   d  frames of VLAN 10 do not cross it (VLAN-unaware: only noted, no DSA driver in Linux 6.18 is told of the VLAN device)
# Who forwards does not matter here: a route through such a device may well stay with the CPU. The result says so.
#
# Usage: bash l3-bridge-port-vlan.sh <h1> <s1> <s2> <h2>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

H1=${1:-}; S1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$H2" ]; then
	echo "Usage: $0 <h1> <s1> <s2> <h2>"
	echo "  Cable loops required: h1-s1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall forward hook is active (OpenWrt: /etc/init.d/firewall stop)"; exit 1
fi
for cmd in ip bridge ping awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$H1" "$S1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_bpv
BOND=bpv_bond
U=$S1	# the bridge port that carries the VLAN devices
N=20
DST=203.0.113.1
SMAC=02:00:00:00:b1:05
OLDS=$(cat "/sys/class/net/$S1/address")
PASS=0
FAIL=0
T=$(mktemp -d); TD=
L3MDEV=

cleanup() {
	trap "" INT TERM
	[ -n "$TD" ] && kill "$TD" 2>/dev/null
	ip route del 203.0.113.0/24 2>/dev/null
	for ns in bpv_gw bpv_cl bpv_h1 bpv_h2; do ip netns del $ns 2>/dev/null; done
	netns_wait "$H1" "$H2"
	for v in 10 20; do ip link del "$U.$v" 2>/dev/null; done
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BOND 2>/dev/null
	ip link del $BR 2>/dev/null
	ip link set "$S1" down; ip link set "$S1" address "$OLDS" 2>/dev/null; ip link set "$S1" up
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	[ -n "$L3MDEV" ] && ip -4 rule add pref 1000 l3mdev 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-62s  %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-62s  %s\n" "$1" "$3"
	fi
}
answers() { awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2 + 0; f = 1} END{if (!f) print 0}'; }
# <VLAN tag or ->: three broadcast frames from H1; sets RX, how many reach H2
cross() {
	local tag=
	[ "$1" = - ] || tag="81:00 00:$(printf %02x "$1") "
	: >"$T/err"	# the last one says "listening" as well
	ip netns exec bpv_h2 tcpdump -l -nn -e -i "$H2" -Q in >"$T/cap" 2>"$T/err" & TD=$!
	cap_wait "$T/err"
	ip netns exec bpv_h1 mausezahn "$H1" -q -c 3 "ff:ff:ff:ff:ff:ff 02:00:00:00:b1:01 ${tag}88:b5 $(printf '42:%.0s' $(seq 1 63))42" >/dev/null 2>&1 ||
		{ echo "ABORT: mausezahn failed"; exit 1; }
	sleep 0.2; cap_end "$TD" "$T/err"; TD=
	RX=$(grep -c "02:00:00:00:b1:01 > ff" "$T/cap")
}
uppers() {	# the VLAN devices of the router on $U
	local v
	for v in 10 20; do
		ip link add link "$U" name "$U.$v" type vlan id $v || { echo "ABORT: no VLAN device on $U"; exit 1; }
		ip link set "$U.$v" up
	done
	ip addr add 198.51.100.1/24 dev "$U.10"; ip addr add 192.0.20.1/24 dev "$U.20"
}
run() {	# <vlan_filtering> <name>
	local gw cl rx c0 c1 flag
	ip link set $BR type bridge vlan_filtering "$1" || { echo "SKIP: $2: vlan_filtering $1 refused"; return; }
	sleep 3
	ip neigh flush dev "$U.10"; ip neigh flush dev "$U.20"
	gw=$(ping -c 5 -i 0.2 -W 1 -I "$U.10" 198.51.100.2 2>&1 | answers)
	cl=$(ping -c 5 -i 0.2 -W 1 -I "$U.20" 192.0.20.2 2>&1 | answers)
	[ "$gw" -ge 4 ] && [ "$cl" -ge 4 ] && ok=1 || ok=0
	check "$2 a. the router reaches gateway and client" $ok "gateway $gw/5, client $cl/5"
	ip neigh flush dev "$U.10"; sleep 1	# as after a boot: the first packet has to find the gateway
	c0=$(cat "/sys/class/net/$U.10/statistics/tx_packets")
	rx=$(ip netns exec bpv_cl ping -c $N -i 0.2 -W 1 $DST 2>&1 | answers)
	c1=$(cat "/sys/class/net/$U.10/statistics/tx_packets")
	flag=$(ip route show 203.0.113.0/24 | grep -o "rt_[a-z_]*" | head -1)
	[ "$rx" -ge $((N - 1)) ] && ok=1 || ok=0
	check "$2 b. routed from $U.20 to $U.10" $ok "answers $rx/$N, the CPU sent $((c1 - c0)) to the gateway, ${flag:-no flag}"
	cross -
	[ "$RX" = 3 ] && ok=1 || ok=0
	check "$2 c. an untagged frame crosses the bridge" $ok "$RX of 3 at $H2"
	cross 10
	if [ "$1" = 1 ]; then
		[ "$RX" = 0 ] && ok=1 || ok=0
		check "$2 d. frames of VLAN 10 do not" $ok "$RX of 3 at $H2"
	else
		[ "$RX" = 0 ] || echo "NOTE: $2 d. frames of VLAN 10 cross the bridge as well, $RX of 3 at $H2; Linux keeps them for $U.10"
	fi
}

echo "# l3-bridge-port-vlan on $H1-$S1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
# The rule of a VRF that is gone keeps the driver from offloading
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	ip -4 rule | grep -q l3mdev && { L3MDEV=1; while ip -4 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
fi
FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1
for ns in bpv_h1 bpv_h2 bpv_gw bpv_cl; do
	ip netns add $ns; ip -n $ns link set lo up
	ip netns exec $ns sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
done
ip link set "$H1" netns bpv_h1; ip -n bpv_h1 link set "$H1" up
ip link set "$H2" netns bpv_h2; ip -n bpv_h2 link set "$H2" up
ip link set "$S1" down; ip link set "$S1" address $SMAC || { echo "ABORT: $S1 takes no other MAC address"; exit 1; }
ip link add $BR type bridge vlan_filtering 1 mcast_snooping 0
for p in "$S1" "$S2"; do ip link set "$p" master $BR; ip link set "$p" up; done
ip link set $BR up
uppers
# MACs of their own: both ends of the loop share the L2 table of the switch
ip -n bpv_h1 link add link "$H1" name "$H1.10" address 02:00:00:00:b1:10 type vlan id 10
ip -n bpv_h1 link add link "$H1" name "$H1.20" address 02:00:00:00:b1:20 type vlan id 20
ip -n bpv_h1 link set "$H1.10" netns bpv_gw; ip -n bpv_h1 link set "$H1.20" netns bpv_cl
ip -n bpv_gw link set "$H1.10" up; ip -n bpv_gw addr add 198.51.100.2/24 dev "$H1.10"; ip -n bpv_gw addr add $DST/32 dev lo
ip -n bpv_gw route add default via 198.51.100.1
ip -n bpv_cl link set "$H1.20" up; ip -n bpv_cl addr add 192.0.20.2/24 dev "$H1.20"; ip -n bpv_cl route add default via 192.0.20.1
need_link "$S1" "$S2" "bpv_h1:$H1" "bpv_h2:$H2"
sleep 0.5
ip route add 203.0.113.0/24 via 198.51.100.2 dev "$U.10"

run 1 "1. VLAN-aware bridge:"
run 0 "2. VLAN-unaware bridge:"

for v in 10 20; do ip link del "$S1.$v"; done
ip link set "$S1" nomaster; ip link set "$S1" down	# a bond takes only ports that are down
ip link set $BR type bridge vlan_filtering 1
if ip link add $BOND type bond mode balance-xor miimon 100 xmit_hash_policy layer2+3 2>/dev/null; then
	U=$BOND
	ip link set "$S1" master $BOND && ip link set $BOND master $BR || { echo "ABORT: $S1 does not join a bond in $BR"; exit 1; }
	ip link set $BOND up
	need_link "bpv_h1:$H1"; bond_ready $BOND || { echo "ABORT: no link on $BOND"; exit 1; }
	uppers
	ip route add 203.0.113.0/24 via 198.51.100.2 dev "$U.10"
	run 1 "3. bond in a VLAN-aware bridge:"
else
	echo "SKIP: 3. no bond (kmod-bonding)"
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
