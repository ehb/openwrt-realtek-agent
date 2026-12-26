#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does a route let go of a gateway address that Linux no longer knows?
#
# A route is put into hardware with the MAC address of its gateway. When the kernel drops that neighbour, the route has to
# go through the CPU, which asks for the address again. Nothing may bring it back to the old address: the frames would go
# to a host that is not the gateway, and as the CPU sees none of them, it would never find out.
#
# One way back is a route that waits: the kernel knows the gateway, but the switch has not learnt its address yet. The
# driver looks for it from time to time, and must stop when the neighbour goes.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (gateway) and R2 <-> P2 (client). R1 and R2 are access ports of a
# VLAN-aware bridge, in VLAN 10 and 20.
#
# Usage: bash l3-gateway-gone.sh <r1> <p1> <r2> <p2>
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
for cmd in ip bridge ping awk mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

N=20
PASS=0
FAIL=0
L3MDEV=
BR=br_gone
GW=198.51.100.2
GWMAC=02:00:00:00:00:06
# Two other hosts behind the gateway's port, a fresh address for each case
HOST2=02:00:00:00:00:99
HOST3=02:00:00:00:00:98
P1MAC=$(cat "/sys/class/net/$P1/address"); P2MAC=$(cat "/sys/class/net/$P2/address")
FWD4=$(sysctl -n net.ipv4.ip_forward)

check() {	# <name> <ok> [<detail>]
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-66s %s\n" "$1" "${3:-}"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-66s %s\n" "$1" "${3:-}"
	fi
}

cleanup() {
	trap "" INT TERM
	ip route del 203.0.113.0/24 2>/dev/null
	for ns in gone_gw gone_cl; do ip netns del $ns 2>/dev/null; done
	netns_wait "$P1" "$P2"
	ip link set "$P1" address "$P1MAC" 2>/dev/null
	ip link set "$P2" address "$P2MAC" 2>/dev/null
	for p in "$R1" "$R2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	sysctl -qw net.ipv4.ip_forward="$FWD4"
	for f in $L3MDEV; do ip "$f" rule add pref 1000 l3mdev 2>/dev/null; done
}
trap cleanup EXIT
trap "exit 130" INT TERM

state() { ip route show 203.0.113.0/24 | grep -o "rt_offload_failed\|rt_offload\|rt_trap" | head -1; }
echos() { ip netns exec gone_gw awk '/^Icmp:/{if (!h) {split($0, k); h = 1} else {for (i in k) if (k[i] == "InEchos") print $i}}' /proc/net/snmp; }
tx() { cat "/sys/class/net/$BR.10/statistics/tx_packets"; }
send() {	# N echo requests, sets GOT (at the gateway) and CPU (what the CPU sent there)
	local e0 c0
	e0=$(echos); c0=$(tx)
	ip netns exec gone_cl ping -c $N -i 0.05 -W 1 -q 203.0.113.1 >/dev/null 2>&1
	sleep 0.5
	GOT=$(($(echos) - e0)); CPU=$(($(tx) - c0))
}
hw() { [ "$GOT" -ge $N ] && { [ -n "${NOHW:-}" ] || [ "$CPU" -le 5 ]; }; }
wait_hw() {	# <seconds>: until the switch routes, sets T
	local t0; t0=$(date +%s)
	while :; do
		send; T=$(($(date +%s) - t0))
		hw && return 0
		[ "$T" -ge "$1" ] && return 1
	done
}
# Another host says something, so that the switch learns its address behind the gateway's port
speaks() {	# <MAC address>
	ip netns exec gone_gw mausezahn "$P1" -q -c 3 -a "$1" -b bcast -t udp "sp=9,dp=9" -A 198.51.100.99 -B 198.51.100.255 >/dev/null 2>&1
}

echo "# l3-gateway-gone on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T'))"
# with an l3mdev rule the driver offloads no routes
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	for f in -4 -6; do ip $f rule del pref 1000 l3mdev 2>/dev/null && L3MDEV="$L3MDEV $f"; done
fi
sysctl -qw net.ipv4.ip_forward=1
ip link add $BR address "$(cat "/sys/class/net/$R1/address")" type bridge vlan_filtering 1 vlan_default_pvid 0
for p in "$R1" "$R2"; do ip link set "$p" master $BR; ip link set "$p" up; done
ip link set $BR up
bridge vlan add dev "$R1" vid 10 pvid untagged; bridge vlan add dev "$R2" vid 20 pvid untagged
for v in 10 20; do bridge vlan add dev $BR vid $v self; ip link add link $BR name $BR.$v type vlan id $v; ip link set $BR.$v up; done
ip addr add 198.51.100.1/24 dev $BR.10; ip addr add 192.0.2.1/24 dev $BR.20
ip netns add gone_gw; ip netns add gone_cl
ip link set "$P1" netns gone_gw; ip link set "$P2" netns gone_cl
ip -n gone_gw link set "$P1" address $GWMAC up; ip -n gone_cl link set "$P2" address 02:00:00:00:00:07 up
ip -n gone_gw link set lo up
ip -n gone_gw addr add $GW/24 dev "$P1"; ip -n gone_gw addr add 203.0.113.1/32 dev lo
ip -n gone_gw route add default via 198.51.100.1
ip -n gone_cl addr add 192.0.2.2/24 dev "$P2"; ip -n gone_cl route add default via 192.0.2.1
need_link "$R1" "$R2" "gone_gw:$P1" "gone_cl:$P2"
sleep 0.3
ping -c 1 -W 1 $GW >/dev/null || ping -c 3 -W 1 $GW >/dev/null || { echo "ABORT: the router does not reach the gateway"; exit 1; }
ip route add 203.0.113.0/24 via $GW dev $BR.10
for _ in $(seq 1 15); do	# until the driver has said something about it, or for 3 s
	[ -n "${NOHW:-}" ] || [ -n "$(state)" ] && break
	sleep 0.2
done
sleep 0.3
if [ -z "${NOHW:-}" ] && [ -z "$(state)" ]; then
	echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0
fi
wait_hw 10 && ok=1 || ok=0
check "1. the switch routes" $ok "gw=$GOT/$N cpu=$CPU"
[ $ok = 1 ] || exit 1

# 2: the kernel takes another address for the gateway, which the switch has not learnt: the route waits. Once the switch
# learns it, the route goes back into hardware without any event from the kernel
ip neigh replace $GW lladdr $HOST2 dev $BR.10 nud permanent
for _ in $(seq 1 15); do [ -n "${NOHW:-}" ] || [ "$(state)" = rt_trap ] && break; sleep 0.2; done
sleep 0.3
s=$(state); speaks $HOST2
for i in $(seq 1 20); do [ "$(state)" = rt_offload ] && break; sleep 1; done
{ [ -n "${NOHW:-}" ] || { [ "$s" = rt_trap ] && [ "$(state)" = rt_offload ]; }; } && ok=1 || ok=0
check "2. a route waits until the switch learns its gateway" $ok "before=${s:-none} after=$(state) ($i s)"

# 3: the same, but the neighbour goes while the route waits. What the other host says then must not count. The route may
# be in hardware again by now, if the kernel has resolved the gateway anew: what counts is who gets the frames
ip neigh replace $GW lladdr $GWMAC dev $BR.10 nud reachable; sleep 0.3; wait_hw 10
ip neigh replace $GW lladdr $HOST3 dev $BR.10 nud reachable; sleep 0.5
s=$(state)
ip neigh del $GW dev $BR.10
speaks $HOST3
sleep 12	# the driver looks after 1, 3, 7 and 15 s at most
m=$(state)
send
{ [ -n "${NOHW:-}" ] || [ "$s" = rt_trap ]; } && [ "$GOT" -ge $N ] && ok=1 || ok=0
check "3. a gateway that is gone does not come back with its old address" $ok "gw=$GOT/$N cpu=$CPU route before=${s:-none} after=${m:-none}"
wait_hw 40 && ok=1 || ok=0
check "4. the switch routes to the gateway again" $ok "after $T s gw=$GOT/$N cpu=$CPU"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
