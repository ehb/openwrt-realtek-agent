#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does a hardware route follow its gateway from one port to another of its bridge?
#
# The switch learns a gateway that moves on its new port by itself, and nothing
# tells the driver or the neighbour table: no link change, the neighbour stays
# REACHABLE. Where the hardware route leaves out ingress ports by port isolation
# (RTL838x/RTL839x: PORT_ISO_CTRL applies to routed frames as well), a route
# computed for the old port black-holes the frames that isolation keeps from the
# new one. Such a route must leave out every ingress port that cannot reach some
# port of the bridge, and the CPU routes from those.
#
# Runs ON the switch with three cable loops: R1 <-> P1 (host), R2 <-> P2 and
# R3 <-> P3 (gateway, first on P2, then on P3 with the same MAC and address).
# R1, R2 and R3 are ports of a VLAN-aware bridge; R1 and R3 are isolated
# (BR_ISOLATED), R2 is not. Every leg is untagged, so that it runs on a driver
# whose standalone ports drop tagged frames as well.
#
# Usage: bash l3-gateway-move.sh <r1> <p1> <r2> <p2> <r3> <p3>
#   DUMP=1: print the driver's route rows after every case (rtl_otto debugfs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}; R3=${5:-}; P3=${6:-}
if [ -z "$R1" ] || [ -z "$P1" ] || [ -z "$R2" ] || [ -z "$P2" ] || [ -z "$R3" ] || [ -z "$P3" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2> <r3> <p3>"
	echo "  Cable loops required: r1-p1, r2-p2 and r3-p3 (all 6 outside any bridge)"
	exit 2
fi
PORTS="$R1 $P1 $R2 $P2 $R3 $P3"

# A firewall (fw4) rejects input and forwarding on ports outside its zones: every case then fails
if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall forward hook is active (OpenWrt: /etc/init.d/firewall stop)"; exit 1
fi
for cmd in ip bridge ping awk; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second and no -b or -M
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in $PORTS; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

N=100
PASS=0
FAIL=0
BR=br_move
DST=203.0.113.1
GWMAC=02:00:00:00:00:06
RMAC=$(cat "/sys/class/net/$R1/address")
P1MAC=$(cat "/sys/class/net/$P1/address")
P2MAC=$(cat "/sys/class/net/$P2/address")
P3MAC=$(cat "/sys/class/net/$P3/address")

check() {
	local name=$1 ok=$2 detail=${3:-}
	if [ "$ok" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-50s %s\n" "$name" "$detail"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-50s %s\n" "$name" "$detail"
	fi
	if [ -n "${DUMP:-}" ]; then
		grep -E '203\.0\.113' /sys/kernel/debug/realtek_otto_l3/routes 2>/dev/null | sed 's/^/   pie: /'
	fi
}

echos() { ip netns exec mv_gw awk '/^Icmp:/{if (!h) {split($0, k); h = 1} else {for (i in k) if (k[i] == "InEchos") print $i}}' /proc/net/snmp; }
state() { ip route show 203.0.113.0/24 | grep -o "rt_offload_failed\|rt_offload\|rt_trap" | head -1; }

# The switch has to do the routing, or the test says nothing about it. A driver that offloads no routes leaves no
# flag on them; any other flag than rt_offload means that it does offload routes, but not this one.
need_offload() {
	[ -n "${NOHW:-}" ] && return
	for i in $(seq 1 10); do [ "$(state)" = rt_offload ] && return; sleep 1; done
	[ -n "$(state)" ] || { echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0; }
	echo "FAIL: 0. the route is not offloaded: $(state)"
	exit 1
}

send() {	# N echo requests from the host, sets GOT and CPU
	local e0 c0
	e0=$(echos); c0=$(cat "/sys/class/net/$BR.30/statistics/tx_packets")
	ip netns exec mv_host ping -c "$N" -i 0.05 -W 1 -q $DST >/dev/null 2>&1 || true
	sleep 1
	GOT=$(($(echos) - e0)); CPU=$(($(cat "/sys/class/net/$BR.30/statistics/tx_packets") - c0))
}


cleanup() {
	trap "" INT TERM
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	ip route del 203.0.113.0/24 2>/dev/null || true
	for ns in mv_host mv_gw; do ip netns del "$ns" 2>/dev/null || true; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$P1" ] && [ -d "/sys/class/net/$P2" ] && [ -d "/sys/class/net/$P3" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	ip link set "$P1" address "$P1MAC" 2>/dev/null || true
	ip link set "$P2" address "$P2MAC" 2>/dev/null || true
	ip link set "$P3" address "$P3MAC" 2>/dev/null || true
	ip link del $BR 2>/dev/null || true
	[ "${L3MDEV_V4:-0}" = 1 ] && ip -4 rule add pref 1000 l3mdev 2>/dev/null || true
	[ "${L3MDEV_V6:-0}" = 1 ] && ip -6 rule add pref 1000 l3mdev 2>/dev/null || true
}
trap cleanup EXIT
trap "exit 130" INT TERM

echo "# l3-gateway-move on $R1-$P1 / $R2-$P2 / $R3-$P3 ($(uname -r), $(date '+%F %T'))"
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	ip -4 rule | grep -q l3mdev && { L3MDEV_V4=1; while ip -4 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
	ip -6 rule | grep -q l3mdev && { L3MDEV_V6=1; while ip -6 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
fi
if [ "$(ip -4 rule | grep -c -v -E 'lookup (local|main|default)')" != 0 ]; then
	echo "ABORT: non-default IPv4 policy rules active (disables L3 offload)"; exit 1
fi
FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1
for p in $PORTS; do ip link set "$p" up; done
need_link "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"

ip netns add mv_host; ip netns add mv_gw
ip link set "$P1" address 02:00:00:00:00:04; ip link set "$P1" netns mv_host
ip link set "$P2" address $GWMAC; ip link set "$P2" netns mv_gw
ip link set "$P3" address $GWMAC; ip link set "$P3" netns mv_gw
for d in lo "$P1"; do ip -n mv_host link set "$d" up; done
ip -n mv_gw link set lo up
# P3 is up from the start, so that the move changes no link, but must not send before: no IPv6, no address
for d in "$P2" "$P3"; do
	ip netns exec mv_gw sh -c "echo 1 > /proc/sys/net/ipv6/conf/$d/disable_ipv6"
	ip -n mv_gw link set "$d" up
done

ip link add $BR address "$RMAC" type bridge vlan_filtering 1 vlan_default_pvid 0
for p in "$R1" "$R2" "$R3"; do ip link set "$p" master $BR; done
bridge vlan add dev "$R1" vid 10 pvid untagged
for p in "$R2" "$R3"; do bridge vlan add dev "$p" vid 30 pvid untagged; done
bridge vlan add dev $BR vid 10 self; bridge vlan add dev $BR vid 30 self
bridge link set dev "$R1" isolated on; bridge link set dev "$R3" isolated on
ip link set $BR up
for v in 10 30; do ip link add link $BR name $BR.$v type vlan id $v; ip link set $BR.$v up; done
# Keep the neighbour REACHABLE over the whole test: no neighbour update announces the move
sysctl -qw "net.ipv4.neigh.$BR/30.base_reachable_time_ms=600000" 2>/dev/null ||
	echo 600000 > "/proc/sys/net/ipv4/neigh/$BR.30/base_reachable_time_ms"
ip addr add 192.0.2.1/24 dev $BR.10; ip addr add 198.51.100.1/24 dev $BR.30
ip -n mv_host addr add 192.0.2.2/24 dev "$P1"; ip -n mv_host route add default via 192.0.2.1
ip -n mv_gw addr add $DST/32 dev lo; ip -n mv_gw addr add 198.51.100.2/24 dev "$P2"
ip -n mv_gw route add default via 198.51.100.1
need_link "$R1" "$R2" "$R3" "mv_host:$P1" "mv_gw:$P2" "mv_gw:$P3"
sleep 2
ip route add 203.0.113.0/24 via 198.51.100.2 dev $BR.30
ip netns exec mv_host ping -c 3 -W 1 192.0.2.1 >/dev/null || { echo "ABORT: the host on $P1 does not reach the router"; exit 1; }
ip netns exec mv_gw ping -c 3 -W 1 198.51.100.1 >/dev/null || { echo "ABORT: the gateway on $P2 does not reach the router"; exit 1; }
sleep 2

need_offload
send
[ "$GOT" -ge "$N" ] && ok=1 || ok=0
check "1. gateway on $R2" "$ok" "gw=$GOT/$N cpu_tx=$CPU route=$(state)"

# The move: same MAC and address on P3. Only the gateway sends; the router asks nothing.
NUD=$(ip neigh show 198.51.100.2 dev $BR.30)
ip -n mv_gw addr del 198.51.100.2/24 dev "$P2"
ip -n mv_gw addr add 198.51.100.2/24 dev "$P3"
ip -n mv_gw route replace default via 198.51.100.1
ip netns exec mv_gw ping -c 1 -W 1 198.51.100.1 >/dev/null
[ "$(cat "/sys/class/net/$R2/carrier")$(cat "/sys/class/net/$R3/carrier")" = 11 ] ||
	echo "NOTE: a gateway port lost its link, case 2 does not test a silent move"
[ "$(ip neigh show 198.51.100.2 dev $BR.30)" = "$NUD" ] ||
	echo "NOTE: the neighbour changed state ($(ip neigh show 198.51.100.2 dev $BR.30)), case 2 does not test a silent move"
send
[ "$GOT" -ge "$N" ] && ok=1 || ok=0
check "2. gateway moved to isolated $R3, nothing announced" "$ok" "gw=$GOT/$N cpu_tx=$CPU route=$(state)"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
