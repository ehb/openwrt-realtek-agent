#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Do VLAN-unaware bridges isolate their FDBs and preserve VLAN tags? (RTL838x / RTL839x / RTL93xx)
#
# Each offloaded VLAN-unaware bridge needs its own hardware FDB (reserved VID at
# the top of the range) so two unaware bridges learning the same MAC do not
# overwrite each other's FDB entry. It must also forward tagged frames with
# their original 802.1Q tag intact (tag-keep) and never expose its internal
# reserved VID (>= 4080) via `bridge fdb show`.
#
# Runs ON the switch with two cable loops: P1 <-> P2 and P3 <-> P4.
#   Case 1-2: two VLAN-unaware bridges (br_u1: P1, br_u2: P3) with peers P2/P4
#             sharing the EXACT same MAC address (02:00:00:00:55:01) in separate
#             namespaces -> both bridges must keep reaching their own peer and
#             the hardware FDB must not leak any VID >= 4080.
#   Case 3:   tagged frames (VID 77) forwarded across a 2-port VLAN-unaware
#             bridge (P1, P3; peers P2.77 <-> P4.77) must arrive tagged with
#             VID 77 intact.
#
# Usage: bash bridge-unaware-isolation.sh <p1> <p2> <p3> <p4>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

P1=${1:-}; P2=${2:-}; P3=${3:-}; P4=${4:-}
if [ -z "$P1" ] || [ -z "$P2" ] || [ -z "$P3" ] || [ -z "$P4" ]; then
	echo "Usage: $0 <p1> <p2> <p3> <p4>"
	echo "  Cable loops required: p1-p2 and p3-p4 (all 4 outside any bridge)"
	exit 2
fi

if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall forward hook is active (OpenWrt: /etc/init.d/firewall stop)"; exit 1
fi
for cmd in ip bridge ping awk; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second and no -b or -M
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$P1" "$P2" "$P3" "$P4"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

PASS=0
FAIL=0
SHARED_MAC="02:00:00:00:55:01"
P2MAC=$(cat "/sys/class/net/$P2/address")
P4MAC=$(cat "/sys/class/net/$P4/address")

check() {
	local name=$1 ok=$2 detail=$3
	if [ "$ok" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-56s %s\n" "$name" "$detail"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-56s %s\n" "$name" "$detail"
	fi
}

cleanup() {
	trap "" INT TERM
	for ns in bu_n1 bu_n2; do ip netns del "$ns" 2>/dev/null || true; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$P2" ] && [ -d "/sys/class/net/$P4" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	ip link set "$P2" address "$P2MAC" 2>/dev/null || true
	ip link set "$P4" address "$P4MAC" 2>/dev/null || true
	for b in br_u1 br_u2; do ip link del "$b" 2>/dev/null || true; done
	for p in "$P1" "$P3"; do ip link set "$p" nomaster 2>/dev/null || true; done
}
trap cleanup EXIT
trap "exit 130" INT TERM


echo "# bridge-unaware-isolation on $P1-$P2 / $P3-$P4 ($(uname -r), $(date '+%F %T'))"

# --- Part 1: Two VLAN-unaware bridges with identical peer MAC ---
ip link add br_u1 type bridge vlan_filtering 0
ip link add br_u2 type bridge vlan_filtering 0
ip link set "$P1" master br_u1
ip link set "$P3" master br_u2
ip addr add 198.51.101.1/24 dev br_u1
ip addr add 198.51.102.1/24 dev br_u2
for p in "$P1" "$P2" "$P3" "$P4" br_u1 br_u2; do ip link set "$p" up; done

ip netns add bu_n1; ip link set "$P2" netns bu_n1
ip -n bu_n1 link set lo up
ip -n bu_n1 link set "$P2" address "$SHARED_MAC"
ip -n bu_n1 link set "$P2" up
ip -n bu_n1 addr add 198.51.101.2/24 dev "$P2"

ip netns add bu_n2; ip link set "$P4" netns bu_n2
ip -n bu_n2 link set lo up
ip -n bu_n2 link set "$P4" address "$SHARED_MAC"
ip -n bu_n2 link set "$P4" up
ip -n bu_n2 addr add 198.51.102.2/24 dev "$P4"

need_link "$P1" "$P3" "bu_n1:$P2" "bu_n2:$P4"
sleep 2

# Learn SHARED_MAC on br_u1, then on br_u2, then ping both back-to-back
ping -c 3 -i 0.1 -W 1 -q 198.51.101.2 >/dev/null 2>&1 || true
ping -c 3 -i 0.1 -W 1 -q 198.51.102.2 >/dev/null 2>&1 || true

rx1=$(ping -c 10 -i 0.05 -W 1 198.51.101.2 2>/dev/null | awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2}')
rx2=$(ping -c 10 -i 0.05 -W 1 198.51.102.2 2>/dev/null | awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2}')
rx1=${rx1:-0}; rx2=${rx2:-0}
[ "$rx1" -ge 10 ] && [ "$rx2" -ge 10 ] && ok=1 || ok=0
check "1. two unaware bridges with same peer MAC ($SHARED_MAC)" "$ok" "br_u1=$rx1/10 br_u2=$rx2/10"

# The pings go from the CPU to a port and back, which works with one table for both bridges too. What the switch has
# learnt says more: with a table each, the address is on both ports at the same time.
hw() { bridge fdb show dev "$1" | grep -i "^$SHARED_MAC " | grep -c self; }
a=$(hw "$P1"); b=$(hw "$P3")
if [ "$((a + b))" -eq 0 ]; then
	echo "SKIP: 1b. the driver does not show what the switch has learnt"
else
	[ "$a" -ge 1 ] && [ "$b" -ge 1 ] && ok=1 || ok=0
	check "1b. the switch holds the address on both ports" "$ok" "$P1=$a $P3=$b (want 1 each)"
fi

# Whatever range the driver takes them from: the only VID these bridges know is their default PVID, 1
leaked=$(for d in "$P1" "$P3" br_u1 br_u2; do bridge fdb show dev "$d"; done 2>/dev/null |
	awk '{for (i=1;i<NF;i++) if ($i=="vlan" && $(i+1)+0 != 1) print $(i+1)}' | wc -l)
[ "$leaked" -eq 0 ] && ok=1 || ok=0
check "2. bridge fdb show leaks no VID of the driver" "$ok" "leaked=$leaked"

# --- Part 2: Tag preservation across a 2-port VLAN-unaware bridge ---
ip link set "$P3" nomaster
ip link del br_u2
ip addr flush dev br_u1
ip link set "$P3" master br_u1

ip -n bu_n1 link set "$P2" address 02:00:00:00:55:11
ip -n bu_n2 link set "$P4" address 02:00:00:00:55:22
ip -n bu_n1 link add link "$P2" name "$P2.77" type vlan id 77
ip -n bu_n2 link add link "$P4" name "$P4.77" type vlan id 77
ip -n bu_n1 addr add 198.51.107.1/24 dev "$P2.77"
ip -n bu_n2 addr add 198.51.107.2/24 dev "$P4.77"
ip -n bu_n1 link set "$P2.77" up
ip -n bu_n2 link set "$P4.77" up
sleep 3

rx_tag=$(ip netns exec bu_n1 ping -c 10 -i 0.05 -W 1 198.51.107.2 2>/dev/null | awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2}')
rx_tag=${rx_tag:-0}
[ "$rx_tag" -ge 10 ] && ok=1 || ok=0
check "3. VLAN-unaware bridge preserves 802.1Q tag (VID 77)" "$ok" "rx=$rx_tag/10"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
