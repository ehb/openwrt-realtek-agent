#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the switch route between VLAN uppers of one standalone port, and do the
# routed frames leave tagged?
#
# Routing in hardware into the VLAN of a standalone port's upper (say, R.10)
# depends on table fields that only the VLAN core used to write: the VLAN's
# member and untagged ports. On RTL8380 the untagged ports kept their boot value
# (all ports) once the driver no longer got the uppers' VIDs, so routed frames
# left untagged, until a bridge once used the VID. Run this test first after a
# cold boot: anything that touches VIDs 10 or 20 before hides such a bug.
#
# Runs ON the switch with one cable loop: R <-> P. R is a standalone router port
# with R.10 (to the gateway) and R.20 (to the client); P.10 and P.20 on the other
# end are the gateway and the client, in namespaces of their own. The gateway
# receives a routed frame only if it comes in tagged with VLAN 10.
#
# With another port, which needs no cable: the route also gets into the hardware
# when a bridge had the address of its gateway in VLAN 10 before, as a static
# FDB entry, and gave it up. Nothing reports that, and nothing learns on R.
#
# Usage: bash l3-standalone-vlan-routing.sh <r> <p> [<other port>]
#   DUMP=1: print the driver's route rows after every case (rtl_otto debugfs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R=${1:-}; P=${2:-}; O=${3:-}
if [ -z "$R" ] || [ -z "$P" ]; then
	echo "Usage: $0 <r> <p> [<other port>]"
	echo "  Cable loop required: r-p (both outside any bridge)"
	exit 2
fi

# A firewall (fw4) rejects input and forwarding on ports outside its zones: every case then fails
if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall forward hook is active (OpenWrt: /etc/init.d/firewall stop)"; exit 1
fi
for cmd in ip ping awk; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second and no -b or -M
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R" "$P" ${O:+"$O"}; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

N=50
PASS=0
FAIL=0
DST=203.0.113.1
GWMAC=02:00:00:00:10:01
BR=br_sv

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

echos() { ip netns exec sv_gw awk '/^Icmp:/{if (!h) {split($0, k); h = 1} else {for (i in k) if (k[i] == "InEchos") print $i}}' /proc/net/snmp; }

state() { ip route show 203.0.113.0/24 | grep -o "rt_offload_failed\|rt_offload\|rt_trap" | head -1; }
# The switch has to do the routing, or the test says nothing about it. A driver that offloads no routes leaves no
# flag on them; any other flag than rt_offload means that it does offload routes, but not this one.
need_offload() {
	[ -n "${NOHW:-}" ] && return
	for i in $(seq 1 50); do [ "$(state)" = rt_offload ] && return; sleep 0.2; done
	[ -n "$(state)" ] || { echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0; }
	echo "FAIL: 0. the route is not offloaded: $(state)"
	exit 1
}

cleanup() {
	trap "" INT TERM
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	ip route del 203.0.113.0/24 2>/dev/null || true
	ip link del $BR 2>/dev/null || true
	for ns in sv_cl sv_gw; do ip netns del "$ns" 2>/dev/null || true; done
	for l in "$R.10" "$R.20" "$P.10" "$P.20"; do ip link del "$l" 2>/dev/null || true; done
	[ "${L3MDEV_V4:-0}" = 1 ] && ip -4 rule add pref 1000 l3mdev 2>/dev/null || true
	[ "${L3MDEV_V6:-0}" = 1 ] && ip -6 rule add pref 1000 l3mdev 2>/dev/null || true
}
trap cleanup EXIT
trap "exit 130" INT TERM

echo "# l3-standalone-vlan-routing on $R-$P ($(uname -r), $(date '+%F %T'), up $(cut -d. -f1 /proc/uptime) s)"
[ "$(cut -d. -f1 /proc/uptime)" -lt 600 ] ||
	echo "NOTE: not run right after a boot: anything that used VIDs 10 or 20 before can hide a missing table setup"
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	ip -4 rule | grep -q l3mdev && { L3MDEV_V4=1; while ip -4 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
	ip -6 rule | grep -q l3mdev && { L3MDEV_V6=1; while ip -6 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
fi
if [ "$(ip -4 rule | grep -c -v -E 'lookup (local|main|default)')" != 0 ]; then
	echo "ABORT: non-default IPv4 policy rules active (disables L3 offload)"; exit 1
fi
FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1
for p in "$R" "$P"; do ip link set "$p" up; done
need_link "$R" "$P"

for v in 10 20; do ip link add link "$R" name "$R.$v" type vlan id $v; ip link set "$R.$v" up; done
ip addr add 198.51.100.1/24 dev "$R.10"; ip addr add 192.0.2.1/24 dev "$R.20"
ip netns add sv_cl; ip netns add sv_gw
# MACs of their own: both ends of the loop share the switch's L2 table
ip link add link "$P" name "$P.20" address 02:00:00:00:20:01 type vlan id 20
ip link add link "$P" name "$P.10" address $GWMAC type vlan id 10
ip link set "$P.20" netns sv_cl; ip link set "$P.10" netns sv_gw
ip -n sv_cl link set lo up; ip -n sv_cl addr add 192.0.2.2/24 dev "$P.20"; ip -n sv_cl link set "$P.20" up
ip -n sv_cl route add default via 192.0.2.1
ip -n sv_gw link set lo up; ip -n sv_gw addr add $DST/32 dev lo
ip -n sv_gw addr add 198.51.100.2/24 dev "$P.10"; ip -n sv_gw link set "$P.10" up
ip -n sv_gw route add default via 198.51.100.1
sleep 0.3
ping -c 1 -W 1 198.51.100.2 >/dev/null ||
	ping -c 3 -W 1 198.51.100.2 >/dev/null ||
	{ echo "ABORT: the router does not reach the gateway on $P.10: standalone ports that filter by VLAN drop its tagged frames (dot1dTpPortInDiscards)"; exit 1; }
ip netns exec sv_cl ping -c 1 -W 1 192.0.2.1 >/dev/null ||
	ip netns exec sv_cl ping -c 3 -W 1 192.0.2.1 >/dev/null ||
	{ echo "ABORT: the client on $P.20 does not reach the router"; exit 1; }
ip route add 203.0.113.0/24 via 198.51.100.2 dev "$R.10"
need_offload
sleep 0.5	# the flag may come before the entry is written

measure() {	# sets GOT, CPU and STATE
	local e0 c0
	e0=$(echos); c0=$(cat "/sys/class/net/$R.10/statistics/tx_packets")
	ip netns exec sv_cl ping -c "$N" -i 0.05 -W 1 -q $DST >/dev/null 2>&1 || true
	sleep 0.3
	GOT=$(($(echos) - e0)); CPU=$(($(cat "/sys/class/net/$R.10/statistics/tx_packets") - c0))
	STATE=$(state)
}
measure
[ "$GOT" -ge "$N" ] && ok=1 || ok=0
check "1. $R.20 -> $R.10, received tagged in VLAN 10" "$ok" "gw=$GOT/$N cpu_tx=$CPU route=${STATE:-none}"
if [ -z "${NOHW:-}" ]; then
	[ "$STATE" = rt_offload ] && [ "$CPU" -le 2 ] && ok=1 || ok=0
	check "2. offloaded route routes in hardware" "$ok" "cpu_tx=$CPU"
fi
if [ -n "$O" ]; then
	ip route del 203.0.113.0/24
	ip link add $BR type bridge vlan_filtering 1 mcast_snooping 0; ip link set "$O" master $BR; ip link set $BR up; ip link set "$O" up
	bridge vlan add dev "$O" vid 10 && bridge fdb add $GWMAC dev "$O" master static vlan 10 || { echo "ABORT: no static entry on $O"; exit 1; }
	ip neigh replace 198.51.100.2 lladdr $GWMAC nud permanent dev "$R.10"
	ip route add 203.0.113.0/24 via 198.51.100.2 dev "$R.10"
	for _ in $(seq 1 15); do [ -n "${NOHW:-}" ] || [ -n "$(state)" ] && break; sleep 0.2; done
	sleep 0.5; first=$(state)
	bridge fdb del $GWMAC dev "$O" master static vlan 10
	for t in $(seq 1 20); do [ -n "${NOHW:-}" ] || [ "$(state)" = rt_offload ] && break; sleep 1; done
	measure
	[ "$GOT" -ge "$N" ] && { [ -n "${NOHW:-}" ] || { [ "$STATE" = rt_offload ] && [ "$CPU" -le 2 ]; }; } && ok=1 || ok=0
	check "3. a bridge had the address of the gateway before" "$ok" \
		"gw=$GOT/$N cpu_tx=$CPU route=${first:-none}, $t s later ${STATE:-none}"
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
