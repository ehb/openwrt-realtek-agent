#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Verify L3 routing across port-isolation boundaries on RTL838x / RTL839x / RTL93xx.
#
# On RTL838x and RTL839x, hardware L3 forwarding still obeys PORT_ISO_CTRL. If a
# route offloaded for standalone port R1 matches traffic arriving from another
# standalone port R2 (or a bridge on R2) without restricting the PIE source port
# mask, the switch drops the routed frames with PORT_ISOLATION_DROP (black hole).
#
# Runs ON the switch with two cable loops: R1 <-> P1 and R2 <-> P2.
# Tests three cases against the same offloaded route 203.0.113.0/24 via R1.10:
#   1. Standalone R2 -> standalone R1.10: must deliver N/N (trapped to CPU, 0 iso drops)
#   2. Bridge br0 (R2) -> standalone R1.10: must deliver N/N (trapped to CPU, 0 iso drops)
#   3. Same-port R1.20 -> R1.10: must deliver N/N in hardware (0 CPU TX on R1.10)
#
# Usage: bash l3-isolation.sh <r1> <p1> <r2> <p2>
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
for cmd in ip ping; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second and no -b or -M
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

DROPS=/sys/kernel/debug/realtek_otto_stats/drop_counters
P2MAC=$(cat "/sys/class/net/$P2/address")
N=50
PASS=0
FAIL=0
L3MDEV_V4=0
L3MDEV_V6=0

check() {
	local name=$1 ok=$2 detail=${3:-}
	if [ "$ok" = 1 ]; then
		PASS=$((PASS + 1))
		printf "PASS: %-56s %s\n" "$name" "$detail"
	else
		FAIL=$((FAIL + 1))
		printf "FAIL: %-56s %s\n" "$name" "$detail"
	fi
	# DUMP=1: the driver's view after every check (rtl_otto debugfs)
	if [ -n "${DUMP:-}" ]; then
		grep -E '203\.0\.113' /sys/kernel/debug/realtek_otto_l3/routes 2>/dev/null | sed 's/^/   pie: /'
		grep -v ': 0$' /sys/kernel/debug/realtek_otto_stats/drop_counters 2>/dev/null | sed 's/^/   drop: /'
	fi
}

# Echo requests only: the kernel also checks now and then that the gateway is still there, which is one more frame
echos() { ip netns exec iso_gw1 awk '/^Icmp:/{if (!h) {split($0, k); h = 1} else {for (i in k) if (k[i] == "InEchos") print $i}}' /proc/net/snmp; }
state() { ip route show 203.0.113.0/24 | grep -o "rt_offload_failed\|rt_offload\|rt_trap" | head -1; }
tx_pkt() { cat "/sys/class/net/$1/statistics/tx_packets"; }
iso_drops() {
	[ -r "$DROPS" ] || { echo 0; return; }
	awk -F': *' '$1 ~ /^PORT_ISOLATION(_DROP)?$/ {print $2; exit}' "$DROPS"	# the RTL838x name has the _DROP
}

cleanup() {
	trap "" INT TERM
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	ip route del 203.0.113.0/24 2>/dev/null || true
	for ns in iso_cl1 iso_gw1 iso_cl2; do ip netns del "$ns" 2>/dev/null || true; done
	netns_wait "$P1" "$P2"
	ip link set "$P2" address "$P2MAC" 2>/dev/null || true
	ip link del br_iso0 2>/dev/null || true
	for l in "$R1.10" "$R1.20" "$P1.10" "$P1.20"; do ip link del "$l" 2>/dev/null || true; done
	ip addr del 192.0.3.1/24 dev "$R2" 2>/dev/null || true
	ip link set "$R2" nomaster 2>/dev/null || true
	[ "$L3MDEV_V4" = 1 ] && ip -4 rule add pref 1000 l3mdev 2>/dev/null || true
	[ "$L3MDEV_V6" = 1 ] && ip -6 rule add pref 1000 l3mdev 2>/dev/null || true
}
trap cleanup EXIT
trap "exit 130" INT TERM

echo "# l3-isolation on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T'))"
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	ip -4 rule | grep -q l3mdev && { L3MDEV_V4=1; while ip -4 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
	ip -6 rule | grep -q l3mdev && { L3MDEV_V6=1; while ip -6 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
fi
if [ "$(ip -4 rule | grep -c -v -E 'lookup (local|main|default)')" != 0 ]; then
	echo "ABORT: non-default IPv4 policy rules active (disables L3 offload)"
	exit 1
fi

FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1
for p in "$R1" "$P1" "$R2" "$P2"; do ip link set "$p" up; done
need_link "$R1" "$P1" "$R2" "$P2"

ip link add link "$R1" name "$R1.10" type vlan id 10
ip link add link "$R1" name "$R1.20" type vlan id 20
ip addr add 198.51.100.1/24 dev "$R1.10"
ip addr add 192.0.2.1/24 dev "$R1.20"
ip addr add 192.0.3.1/24 dev "$R2"
ip link set "$R1.10" up; ip link set "$R1.20" up

ip netns add iso_cl1; ip netns add iso_gw1; ip netns add iso_cl2
ip link add link "$P1" name "$P1.20" address 02:00:00:00:20:01 type vlan id 20
ip link add link "$P1" name "$P1.10" address 02:00:00:00:10:01 type vlan id 10
ip link set "$P1.20" netns iso_cl1; ip link set "$P1.10" netns iso_gw1
ip link set "$P2" netns iso_cl2

ip -n iso_cl1 link set lo up; ip -n iso_cl1 addr add 192.0.2.2/24 dev "$P1.20"
ip -n iso_cl1 link set "$P1.20" up; ip -n iso_cl1 route add default via 192.0.2.1
ip -n iso_gw1 link set lo up; ip netns exec iso_gw1 sysctl -qw net.ipv4.ip_forward=0
ip -n iso_gw1 addr add 198.51.100.2/24 dev "$P1.10"; ip -n iso_gw1 link set "$P1.10" up
ip -n iso_gw1 addr add 203.0.113.1/32 dev lo; ip -n iso_gw1 route add default via 198.51.100.1
ip -n iso_cl2 link set lo up; ip -n iso_cl2 link set "$P2" address 02:00:00:00:04:02
ip -n iso_cl2 addr add 192.0.3.2/24 dev "$P2"; ip -n iso_cl2 link set "$P2" up
ip -n iso_cl2 route add default via 192.0.3.1

need_link "$R2" "iso_cl2:$P2"
sleep 0.3
ip route add 203.0.113.0/24 via 198.51.100.2 dev "$R1.10"
ping -c 1 -W 1 198.51.100.2 >/dev/null || ping -c 3 -W 1 198.51.100.2 >/dev/null
ip netns exec iso_cl1 ping -c 1 -W 1 192.0.2.1 >/dev/null || ip netns exec iso_cl1 ping -c 3 -W 1 192.0.2.1 >/dev/null
ip netns exec iso_cl2 ping -c 1 -W 1 192.0.3.1 >/dev/null ||
	ip netns exec iso_cl2 ping -c 3 -W 1 192.0.3.1 >/dev/null ||
	echo "WARN: client on $P2 does not reach 192.0.3.1, case below measures nothing"
# The gateway counts the requests and stays silent: its answers would take the same way back through the CPU
ip netns exec iso_gw1 sh -c "echo 1 > /proc/sys/net/ipv4/icmp_echo_ignore_all"
for _ in $(seq 1 15); do	# until the route is in the switch, or for 3 s
	[ -n "${NOHW:-}" ] || [ "$(state)" = rt_offload ] && break
	sleep 0.2
done
sleep 0.3	# the flag may come before the entry is written

[ -n "$(state)" ] || [ -n "${NOHW:-}" ] || { echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0; }
{ [ "$(state)" = rt_offload ] || [ -n "${NOHW:-}" ]; } && ok=1 || ok=0
check "0. route 203.0.113.0/24 via $R1.10 is rt_offload" "$ok" "$(ip route show 203.0.113.0/24)"

# 1. Standalone R2 -> standalone R1.10
[ -r "$DROPS" ] && cat "$DROPS" >/dev/null
g0=$(echos); c0=$(tx_pkt "$R1.10")
ip netns exec iso_cl2 ping -c "$N" -i 0.05 -W 1 -q 203.0.113.1 >/dev/null 2>&1 || true
sleep 0.3	# nobody answers, so ping has already waited a second
g1=$(echos); c1=$(tx_pkt "$R1.10"); dr=$(iso_drops)
[ "$((g1 - g0))" -ge "$N" ] && [ "${dr:-0}" -eq 0 ] && ok=1 || ok=0
check "1. standalone $R2 -> standalone $R1.10 (no black hole)" "$ok" "gw=$((g1 - g0))/$N cpu_tx=$((c1 - c0)) iso_drop=$dr"

# 2. Bridge br_iso0 (R2) -> standalone R1.10
ip addr del 192.0.3.1/24 dev "$R2"
ip link add br_iso0 type bridge vlan_filtering 1
ip addr add 192.0.3.1/24 dev br_iso0
ip link set br_iso0 up; ip link set "$R2" master br_iso0
sleep 3
ip netns exec iso_cl2 ping -c 1 -W 1 192.0.3.1 >/dev/null ||
	ip netns exec iso_cl2 ping -c 3 -W 1 192.0.3.1 >/dev/null ||
	echo "WARN: client on $P2 does not reach 192.0.3.1, case below measures nothing"
[ -r "$DROPS" ] && cat "$DROPS" >/dev/null
g0=$(echos); c0=$(tx_pkt "$R1.10")
ip netns exec iso_cl2 ping -c "$N" -i 0.05 -W 1 -q 203.0.113.1 >/dev/null 2>&1 || true
sleep 0.3	# nobody answers, so ping has already waited a second
g1=$(echos); c1=$(tx_pkt "$R1.10"); dr=$(iso_drops)
[ "$((g1 - g0))" -ge "$N" ] && [ "${dr:-0}" -eq 0 ] && ok=1 || ok=0
check "2. bridge ($R2) -> standalone $R1.10 (no black hole)" "$ok" "gw=$((g1 - g0))/$N cpu_tx=$((c1 - c0)) iso_drop=$dr"

# 3. Same-port R1.20 -> R1.10 (hardware offload)
[ -r "$DROPS" ] && cat "$DROPS" >/dev/null
g0=$(echos); c0=$(tx_pkt "$R1.10")
ip netns exec iso_cl1 ping -c "$N" -i 0.05 -W 1 -q 203.0.113.1 >/dev/null 2>&1 || true
sleep 0.3	# nobody answers, so ping has already waited a second
g1=$(echos); c1=$(tx_pkt "$R1.10"); dr=$(iso_drops)
[ "$((g1 - g0))" -ge "$N" ] && { [ -n "${NOHW:-}" ] || [ "$((c1 - c0))" -le 2 ]; } && [ "${dr:-0}" -eq 0 ] && ok=1 || ok=0
check "3. same-port $R1.20 -> $R1.10 stays in hardware" "$ok" "gw=$((g1 - g0))/$N cpu_tx=$((c1 - c0)) iso_drop=$dr"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
