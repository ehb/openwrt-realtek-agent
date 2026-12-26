#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does a gateway stay in hardware while the switch routes to it, if it sends nothing back?
#
# The CPU sees none of the frames the switch routes, so the kernel takes a gateway in use for an idle one and stops
# probing it. If the gateway itself says nothing, its L2 entry ages out, the switch traps the route's frames, and the CPU
# routes them until the kernel has probed the gateway again. The driver has to tell the kernel that the gateway is in
# use. A one-way stream to a host that does not answer (a sink, a gateway that drops) shows it.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (gateway) and R2 <-> P2 (client). R1 and R2 are access ports of a
# VLAN-aware bridge, in VLAN 10 and 20. The gateway does not forward and has no IPv6 traffic of its own: it only answers
# ARP and neighbour solicitations. The client sends about 50 frames a second to an address behind it, for three ageing
# intervals, first IPv4, then IPv6. The kernel neighbour times are shortened, so that a gateway left alone goes stale
# within seconds.
#   1, 4  the switch routes to the gateway                 2, 5  the CPU routed no more than 2 % of the stream
#   3, 6  the gateway lost no more than 1 %
#   NOTE  whether the gateway went stale once the stream stopped (a driver that reads no activity keeps it in use)
#
# Usage: bash l3-gateway-idle.sh <r1> <p1> <r2> <p2>
#   AGE=<s>: ageing time of the bridge (default 20)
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
# A firewall (fw4) rejects input and forwarding on ports outside its zones: every case then fails
if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall forward hook is active (OpenWrt: /etc/init.d/firewall stop)"; exit 1
fi
for cmd in ip bridge ping awk; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

AGE=${AGE:-20}
DUR=$((3 * AGE))
PASS=0
FAIL=0
L3MDEV=
BR=br_idle
GWMAC=02:00:00:00:00:06
P1MAC=$(cat "/sys/class/net/$P1/address"); P2MAC=$(cat "/sys/class/net/$P2/address")
FWD4=$(sysctl -n net.ipv4.ip_forward); FWD6=$(sysctl -n net.ipv6.conf.all.forwarding)

check() {	# <name> <ok> [<detail>]
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-66s %s\n" "$1" "${3:-}"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-66s %s\n" "$1" "${3:-}"
	fi
}

cleanup() {
	trap "" INT TERM
	[ -n "${PP:-}" ] && kill "$PP" 2>/dev/null
	ip route del 203.0.113.0/24 2>/dev/null; ip -6 route del 2001:db8:99::/64 2>/dev/null
	for ns in idle_gw idle_cl; do ip netns del $ns 2>/dev/null; done
	netns_wait "$P1" "$P2"
	ip link set "$P1" address "$P1MAC" 2>/dev/null
	ip link set "$P2" address "$P2MAC" 2>/dev/null
	for p in "$R1" "$R2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	sysctl -qw net.ipv4.ip_forward="$FWD4" net.ipv6.conf.all.forwarding="$FWD6"
	for f in $L3MDEV; do ip "$f" rule add pref 1000 l3mdev 2>/dev/null; done
}
trap cleanup EXIT
trap "exit 130" INT TERM

state() { ip "-$1" route show "$2" | grep -o "rt_offload_failed\|rt_offload\|rt_trap" | head -1; }	# <4 or 6> <prefix>
nud() { ip "-$1" neigh show "$2" dev $BR.10 | awk '{print $NF}'; }	# <4 or 6> <gateway>
rxgw() { ip netns exec idle_gw cat "/sys/class/net/$P1/statistics/rx_packets"; }
txcl() { ip netns exec idle_cl cat "/sys/class/net/$P2/statistics/tx_packets"; }
txcpu() { cat "/sys/class/net/$BR.10/statistics/tx_packets"; }

echo "# l3-gateway-idle on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T')), ageing $AGE s, $DUR s per family"
# with an l3mdev rule the driver offloads no routes
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	for f in -4 -6; do ip $f rule del pref 1000 l3mdev 2>/dev/null && L3MDEV="$L3MDEV $f"; done
fi
sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
# The hosts first, with addresses of their own: the ends of a loop share the switch MAC, and while the far end is still up
# in here it answers for the link-local address of $BR.10, which then fails DAD. Without that address the kernel cannot
# ask for an IPv6 neighbour, and the gateway looks dead
ip netns add idle_gw; ip netns add idle_cl
ip link set "$P1" netns idle_gw; ip link set "$P2" netns idle_cl
ip netns exec idle_gw sysctl -qw net.ipv4.ip_forward=0 net.ipv6.conf.all.forwarding=0 \
	"net.ipv6.conf.$P1.accept_ra=0" "net.ipv6.conf.$P1.router_solicitations=0"
ip -n idle_gw link set "$P1" address $GWMAC up; ip -n idle_cl link set "$P2" address 02:00:00:00:00:07 up
ip -n idle_gw addr add 198.51.100.2/24 dev "$P1"; ip -n idle_gw addr add 2001:db8:10::2/64 dev "$P1" nodad
ip -n idle_cl addr add 192.0.2.2/24 dev "$P2"; ip -n idle_cl addr add 2001:db8:20::2/64 dev "$P2" nodad
ip -n idle_cl route add default via 192.0.2.1; ip -n idle_cl -6 route add default via 2001:db8:20::1
ip link add $BR address "$(cat "/sys/class/net/$R1/address")" type bridge vlan_filtering 1 vlan_default_pvid 0 \
	ageing_time $((AGE * 100)) mcast_snooping 0
for p in "$R1" "$R2"; do ip link set "$p" master $BR; ip link set "$p" up; done
ip link set $BR up
bridge vlan add dev "$R1" vid 10 pvid untagged; bridge vlan add dev "$R2" vid 20 pvid untagged
for v in 10 20; do bridge vlan add dev $BR vid $v self; ip link add link $BR name $BR.$v type vlan id $v; ip link set $BR.$v up; done
ip addr add 198.51.100.1/24 dev $BR.10; ip addr add 192.0.2.1/24 dev $BR.20
ip addr add 2001:db8:10::1/64 dev $BR.10 nodad; ip addr add 2001:db8:20::1/64 dev $BR.20 nodad
# A neighbour left alone goes stale after 2.5 to 7.5 s; one in use is probed 2 s after its first use
for f in 4 6; do
	echo 5000 >"/proc/sys/net/ipv$f/neigh/$BR.10/base_reachable_time_ms"	# sysctl takes the dot for a separator
	echo 2 >"/proc/sys/net/ipv$f/neigh/$BR.10/delay_first_probe_time"
done
need_link "$R1" "$R2" "idle_gw:$P1" "idle_cl:$P2"
for _ in $(seq 1 30); do	# until DAD is done with the link-local address
	ip -6 addr show dev $BR.10 scope link | grep inet6 | grep -qv "tentative\|dadfailed" && break
	sleep 0.1
done
ping -c 1 -W 1 198.51.100.2 >/dev/null ||
	ping -c 3 -W 1 198.51.100.2 >/dev/null ||
	{ echo "ABORT: the router does not reach the gateway"; exit 1; }
ping -6 -c 1 -W 1 2001:db8:10::2 >/dev/null ||
	ping -6 -c 3 -W 1 2001:db8:10::2 >/dev/null ||
	{ echo "ABORT: the router does not reach the gateway over IPv6"; exit 1; }
ip -6 addr show dev $BR.10 scope link | grep inet6 | grep -qv "tentative\|dadfailed" ||
	{ echo "ABORT: $BR.10 has no link-local address to ask for neighbours with"; exit 1; }
ip route add 203.0.113.0/24 via 198.51.100.2 dev $BR.10
ip -6 route add 2001:db8:99::/64 via 2001:db8:10::2 dev $BR.10

stream() {	# <4 or 6> <first case number> <prefix> <destination> <gateway>
	local f=$1 n=$2 i s h0 g0 c0 sent got cpu ran=0
	for i in $(seq 1 100); do [ -n "${NOHW:-}" ] || [ "$(state "$f" "$3")" = rt_offload ] && break; sleep 0.2; done
	s=$(state "$f" "$3")
	if [ -z "${NOHW:-}" ] && [ -z "$s" ]; then
		echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0
	fi
	check "$n. the switch routes to the gateway (IPv$f)" "$([ -n "${NOHW:-}" ] || [ "$s" = rt_offload ] && echo 1 || echo 0)" \
		"route=${s:-none}"
	h0=$(txcl); g0=$(rxgw); c0=$(txcpu)
	ip netns exec idle_cl ping "-$f" -i 0.02 -w "$DUR" -q "$4" >/dev/null 2>&1 & PP=$!
	wait $PP; PP=
	sleep 4	# RTL931x reads its counters every 3 s
	sent=$(($(txcl) - h0)); got=$(($(rxgw) - g0)); cpu=$(($(txcpu) - c0))
	# ping ends at the first ICMP error, and a short stream proves nothing about ageing. RTL8380 sends 33 per second
	[ "$sent" -ge $((DUR * 20)) ] && ran=1
	check "$((n + 1)). the CPU routed no more than 2 % of the stream (IPv$f)" \
		"$([ $ran = 1 ] && { [ -n "${NOHW:-}" ] || [ $((cpu * 50)) -le "$sent" ]; } && echo 1 || echo 0)" "sent=$sent cpu=$cpu"
	# Both counts hold a few ARP or neighbour messages beside the stream
	check "$((n + 2)). the gateway lost no more than 1 % (IPv$f)" "$([ $ran = 1 ] && [ $((got * 100)) -ge $((sent * 99)) ] && echo 1 || echo 0)" \
		"sent=$sent got=$got"
	for i in $(seq 1 15); do [ "$(nud "$f" "$5")" = STALE ] && break; sleep 1; done
	echo "NOTE: IPv$f gateway $(nud "$f" "$5") ${i} s after the stream (STALE: in use only while the switch routes to it)"
}
stream 4 1 203.0.113.0/24 203.0.113.99 198.51.100.2
stream 6 4 2001:db8:99::/64 2001:db8:99::99 2001:db8:10::2

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
