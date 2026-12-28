#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Verify L3 next-hop conflict handling when two routes or a bridge FDB share
# the same gateway (MAC, VID) across different switch ports (openwrt#27364).
#
# Runs ON the switch with two cable loops: R1 <-> P1 and R2 <-> P2.
# None of the four ports may be in a bridge. Stop the firewall before running.
# Note: removes any leftover l3mdev rule while no VRF exists (re-adds it on
# exit if it was present), because a non-default ip rule disables L3 offload.
#
# Cases covered (all using the same gateway MAC in VID 10):
#   1. Standalone route X (R1.10) vs. standalone route Y (R2.10):
#      X stays rt_offload (all frames in hardware), Y traps (rt_trap), 0 leak.
#   2. Standalone route X (R1.10) vs. static bridge FDB on bridged R2:
#      both orders (FDB added after X, and X added after FDB) -> X traps,
#      bridge FDB stays, all frames via CPU, 0 leak to R2.
#   3. Standalone route X (R1.10) vs. bridge route Y (br0.10 on R2):
#      3a. X first, then bridge route Y -> Y traps (must not reuse X's static
#          standalone next hop), X stays rt_offload.
#      3b. Y's traffic reaches its gateway behind R2 (via the CPU), 0 leak to R1.
#      3c. Y first (dynamic, learnt on R2), then X -> X traps, Y stays offloaded.
#
# Usage: bash nexthop-conflicts.sh <r1> <p1> <r2> <p2>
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
# busybox ping takes no intervals below a second and no -b or -M
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

MG="02:00:00:00:10:02"
N=50
PASS=0
FAIL=0
L3MDEV_V4=0
L3MDEV_V6=0

check() {
	local name=$1 ok=$2 detail=${3:-}
	if [ "$ok" = 1 ]; then
		PASS=$((PASS + 1))
		printf "PASS: %-56s  %s\n" "$name" "$detail"
	else
		FAIL=$((FAIL + 1))
		printf "FAIL: %-56s  %s\n" "$name" "$detail"
	fi
	# DUMP=1: the driver's view after every check (rtl_otto debugfs)
	if [ -n "${DUMP:-}" ]; then
		grep -i -A2 "$MG" /sys/kernel/debug/realtek_otto_fdb/fdb 2>/dev/null | sed 's/^/   fdb: /'
		grep -E '203\.0\.11[34]' /sys/kernel/debug/realtek_otto_l3/routes 2>/dev/null | sed 's/^/   pie: /'
		dmesg | tail -n 3 | sed 's/^/   dmesg: /'
	fi
}

# Both gateways own both destinations, so each counts the requests it gets, also those it should not get
echos() { ip netns exec "$1" awk '/^Icmp:/{if (!h) {split($0, k); h = 1} else {for (i in k) if (k[i] == "InEchos") print $i}}' /proc/net/snmp; }
send() {	# <client namespace> <address>: sets G1 and G2. The gateways do not answer: what they send moves entries.
	local a b
	for a in nh_gw1 nh_gw2; do ip netns exec $a sh -c "echo 1 > /proc/sys/net/ipv4/icmp_echo_ignore_all"; done
	a=$(echos nh_gw1); b=$(echos nh_gw2)
	ip netns exec "$1" ping -c "$N" -i 0.05 -W 1 -q "$2" >/dev/null 2>&1 || true
	sleep 1
	G1=$(($(echos nh_gw1) - a)); G2=$(($(echos nh_gw2) - b))
	for a in nh_gw1 nh_gw2; do ip netns exec $a sh -c "echo 0 > /proc/sys/net/ipv4/icmp_echo_ignore_all"; done
}
hw() { ip route show "$1" | grep -q -w rt_offload; }	# <prefix>: done by the switch? Any other state is the CPU.
await() {	# <command>: until it holds, or for 3 s; then the driver may still have to write the entry
	for _ in $(seq 1 15); do "$@" && break; sleep 0.2; done
	sleep 0.3
}

cleanup() {
	trap "" INT TERM
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	ip route del 203.0.113.0/24 2>/dev/null || true
	ip route del 203.0.114.0/24 2>/dev/null || true
	for ns in nh_cl1 nh_gw1 nh_cl2 nh_gw2; do ip netns del "$ns" 2>/dev/null || true; done
	ip link del br_nh0.10 2>/dev/null || true
	ip link del br_nh0.20 2>/dev/null || true
	ip link del br_nh0 2>/dev/null || true
	for l in "$R1.10" "$R1.20" "$R2.10" "$R2.20" "$P1.10" "$P1.20" "$P2.10" "$P2.20"; do
		ip link del "$l" 2>/dev/null || true
	done
	ip link set "$R2" nomaster 2>/dev/null || true
	[ "$L3MDEV_V4" = 1 ] && ip -4 rule add pref 1000 l3mdev 2>/dev/null || true
	[ "$L3MDEV_V6" = 1 ] && ip -6 rule add pref 1000 l3mdev 2>/dev/null || true
}
trap cleanup EXIT
trap "exit 130" INT TERM

echo "# nexthop-conflicts on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T'))"
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	ip -4 rule | grep -q l3mdev && { L3MDEV_V4=1; while ip -4 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
	ip -6 rule | grep -q l3mdev && { L3MDEV_V6=1; while ip -6 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
fi
if [ "$(ip -4 rule | grep -c -v -E 'lookup (local|main|default)')" != 0 ]; then
	echo "ABORT: non-default IPv4 policy rules active (disables L3 offload)"
	ip -4 rule
	exit 1
fi

FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1
for p in "$R1" "$P1" "$R2" "$P2"; do ip link set "$p" up; done
need_link "$R1" "$P1" "$R2" "$P2"

# Standalone routed port R1 (VID 20 client, VID 10 gateway)
ip link add link "$R1" name "$R1.10" type vlan id 10
ip link add link "$R1" name "$R1.20" type vlan id 20
ip addr add 198.51.100.1/24 dev "$R1.10"
ip addr add 192.0.2.1/24 dev "$R1.20"
ip link set "$R1.10" up; ip link set "$R1.20" up

# Peer namespaces behind P1 (looped to R1)
ip netns add nh_cl1; ip netns add nh_gw1
ip link add link "$P1" name "$P1.20" address 02:00:00:00:20:01 type vlan id 20
ip link add link "$P1" name "$P1.10" address "$MG" type vlan id 10
ip link set "$P1.20" netns nh_cl1; ip link set "$P1.10" netns nh_gw1
ip -n nh_cl1 link set lo up; ip -n nh_cl1 addr add 192.0.2.2/24 dev "$P1.20"
ip -n nh_cl1 link set "$P1.20" up; ip -n nh_cl1 route add default via 192.0.2.1
ip -n nh_gw1 link set lo up; ip netns exec nh_gw1 sysctl -qw net.ipv4.ip_forward=0
# Both gateways share one MAC: one that sends on its own (IPv6 RS, MLD) moves the hardware's L2
# entry to its port and makes a case depend on timing. Only ARP and the measured traffic may move it.
ip netns exec nh_gw1 sh -c "echo 1 > /proc/sys/net/ipv6/conf/$P1.10/disable_ipv6"
ip -n nh_gw1 addr add 198.51.100.2/24 dev "$P1.10"; ip -n nh_gw1 link set "$P1.10" up
ip -n nh_gw1 route add default via 198.51.100.1

# Peer namespaces behind P2 (looped to R2) with SAME gateway MAC $MG in VID 10
ip netns add nh_cl2; ip netns add nh_gw2
ip link add link "$P2" name "$P2.20" address 02:00:00:00:20:02 type vlan id 20
ip link add link "$P2" name "$P2.10" address "$MG" type vlan id 10
ip link set "$P2.20" netns nh_cl2; ip link set "$P2.10" netns nh_gw2
ip -n nh_cl2 link set lo up; ip -n nh_cl2 addr add 192.0.3.2/24 dev "$P2.20"
ip -n nh_cl2 link set "$P2.20" up; ip -n nh_cl2 route add default via 192.0.3.1
ip -n nh_gw2 link set lo up; ip netns exec nh_gw2 sysctl -qw net.ipv4.ip_forward=0
ip netns exec nh_gw2 sh -c "echo 1 > /proc/sys/net/ipv6/conf/$P2.10/disable_ipv6"
ip -n nh_gw2 addr add 198.51.101.2/24 dev "$P2.10"; ip -n nh_gw2 link set "$P2.10" up
ip -n nh_gw2 route add default via 198.51.101.1
for n in nh_gw1 nh_gw2; do ip -n $n addr add 203.0.113.1/32 dev lo; ip -n $n addr add 203.0.114.1/32 dev lo; done

# --- Case 1: Standalone route X (R1.10) vs. standalone route Y (R2.10) ---
ip link add link "$R2" name "$R2.10" type vlan id 10
ip addr add 198.51.101.1/24 dev "$R2.10"; ip link set "$R2.10" up
ip route add 203.0.113.0/24 via 198.51.100.2 dev "$R1.10"
ping -c 1 -W 1 198.51.100.2 >/dev/null || ping -c 3 -W 1 198.51.100.2 >/dev/null
ip netns exec nh_cl1 ping -c 1 -W 1 192.0.2.1 >/dev/null || ip netns exec nh_cl1 ping -c 3 -W 1 192.0.2.1 >/dev/null
await hw 203.0.113.0/24

ip route show 203.0.113.0/24 | grep -q "rt_offload\|rt_trap" || { echo "SKIP: the driver offloads no routes"; exit 0; }
hw 203.0.113.0/24 && ok=1 || ok=0
check "1a. standalone route X offloaded" "$ok" "$(ip route show 203.0.113.0/24)"

ip neigh replace 198.51.101.2 lladdr "$MG" dev "$R2.10" nud permanent
ip route add 203.0.114.0/24 via 198.51.101.2 dev "$R2.10"
sleep 2
hw 203.0.113.0/24 && ! hw 203.0.114.0/24 && ok=1 || ok=0
check "1b. conflicting standalone route Y traps, X stays offloaded" "$ok"

send nh_cl1 203.0.113.1
[ "$G1" -ge "$N" ] && [ "$G2" -eq 0 ] && ok=1 || ok=0
check "1c. X traffic reaches gw1, 0 leak to gw2" "$ok" "gw1=$G1/$N gw2=$G2"

ip route del 203.0.114.0/24; ip neigh del 198.51.101.2 dev "$R2.10"; ip link del "$R2.10"

# --- Case 2: Standalone route X vs. static bridge FDB on bridged R2 ---
ip link add br_nh0 type bridge vlan_filtering 1
ip link set br_nh0 up
ip link set "$R2" master br_nh0
bridge vlan add dev "$R2" vid 10 master; bridge vlan add dev "$R2" vid 20 master
bridge vlan add dev br_nh0 vid 10 self; bridge vlan add dev br_nh0 vid 20 self
ip link add link br_nh0 name br_nh0.10 type vlan id 10
ip link add link br_nh0 name br_nh0.20 type vlan id 20
ip addr add 198.51.101.1/24 dev br_nh0.10; ip addr add 192.0.3.1/24 dev br_nh0.20
ip link set br_nh0.10 up; ip link set br_nh0.20 up
sleep 2

bridge fdb add "$MG" dev "$R2" master static vlan 10
await eval "! hw 203.0.113.0/24"
! hw 203.0.113.0/24 && ok=1 || ok=0
check "2a. static bridge FDB on R2 sends standalone X to the CPU" "$ok" "$(ip route show 203.0.113.0/24)"

send nh_cl1 203.0.113.1
[ "$G1" -ge "$N" ] && [ "$G2" -eq 0 ] && ok=1 || ok=0
check "2b. X via CPU reaches gw1, 0 leak to bridge" "$ok" "gw1=$G1/$N gw2=$G2"

ip route del 203.0.113.0/24; sleep 1
ip route add 203.0.113.0/24 via 198.51.100.2 dev "$R1.10"
sleep 2
! hw 203.0.113.0/24 && ok=1 || ok=0
check "2c. re-adding X while bridge FDB exists keeps it there" "$ok"
bridge fdb del "$MG" dev "$R2" master vlan 10
sleep 2

# --- Case 3a: Standalone X first, then bridge route Y (same MAC+VID) ---
ip route del 203.0.113.0/24; sleep 1
ip route add 203.0.113.0/24 via 198.51.100.2 dev "$R1.10"
ping -c 1 -W 1 198.51.100.2 >/dev/null || ping -c 3 -W 1 198.51.100.2 >/dev/null
await hw 203.0.113.0/24
ip neigh replace 198.51.101.2 lladdr "$MG" dev br_nh0.10 nud permanent
ip route add 203.0.114.0/24 via 198.51.101.2 dev br_nh0.10
ip netns exec nh_cl2 ping -c 1 -W 1 192.0.3.1 >/dev/null || ip netns exec nh_cl2 ping -c 3 -W 1 192.0.3.1 >/dev/null
sleep 2

hw 203.0.113.0/24 && ! hw 203.0.114.0/24 && ok=1 || ok=0
check "3a. bridge route Y traps instead of reusing standalone X entry" "$ok"

send nh_cl2 203.0.114.1
[ "$G1" -eq 0 ] && [ "$G2" -ge "$N" ] && ok=1 || ok=0
check "3b. Y traffic reaches gw2, 0 leak to gw1" "$ok" "gw2=$G2/$N gw1=$G1"

# --- Case 3c: Bridge route Y first (learnt on R2), then standalone X ---
ip route del 203.0.113.0/24; ip route del 203.0.114.0/24; ip neigh del 198.51.101.2 dev br_nh0.10
sleep 2
ping -c 1 -W 1 198.51.101.2 >/dev/null || ping -c 3 -W 1 198.51.101.2 >/dev/null
ip route add 203.0.114.0/24 via 198.51.101.2 dev br_nh0.10
await hw 203.0.114.0/24
ip route add 203.0.113.0/24 via 198.51.100.2 dev "$R1.10"
ping -c 1 -W 1 198.51.100.2 >/dev/null || ping -c 3 -W 1 198.51.100.2 >/dev/null
sleep 2
hw 203.0.114.0/24 && ! hw 203.0.113.0/24 && ok=1 || ok=0
check "3c. standalone X traps when bridge route Y holds learnt entry" "$ok"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
