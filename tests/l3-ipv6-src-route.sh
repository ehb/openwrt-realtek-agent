#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the driver let go of an IPv6 route that a source-specific route joins?
#
# The switch matches the destination alone, so a route with a source ("from") makes the driver trap the whole
# destination in one row, which then stands for every route to it. A row that trapped for a single route before may
# hold a reference to that route. If it keeps it once it stands for several, the route outlives its deletion, and with
# it the network device the route pointed at: removing that device never finishes, and the kernel repeats
# "unregister_netdevice: waiting for <device> to become free".
#
# Runs ON the switch, without any cable loop: two bridges without ports, a VLAN device on the first.
#
# Usage: bash l3-ipv6-src-route.sh
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

for cmd in ip awk; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done

PASS=0
FAIL=0
BR=br_src1
BR2=br_src2
DST=2001:db8:99::/48
SRC=2001:db8:31::/64
DEL=

check() {	# <name> <ok> [<detail>]
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-62s  %s\n" "$1" "${3:-}"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-62s  %s\n" "$1" "${3:-}"
	fi
}

cleanup() {
	trap "" INT TERM
	ip -6 route del $DST from $SRC dev $BR2 2>/dev/null	# first: a device held by the driver goes only after it
	ip -6 route del $DST dev $BR.30 2>/dev/null
	[ -n "$DEL" ] && wait "$DEL" 2>/dev/null
	ip link del $BR.30 2>/dev/null
	ip link del $BR 2>/dev/null
	ip link del $BR2 2>/dev/null
}
trap cleanup EXIT
trap "exit 130" INT TERM

plain() { ip -6 route show $DST | grep -v " from "; }
flag() { plain | grep -o "rt_offload_failed\|rt_offload\|rt_trap" | head -1; }

# <name>: the device of the plain route goes, while the source-specific one stays
remove_device() {
	local i
	ip link del $BR.30 & DEL=$!
	for i in $(seq 1 8); do kill -0 "$DEL" 2>/dev/null || break; sleep 1; done
	if kill -0 "$DEL" 2>/dev/null; then
		check "$1" 0 "still waiting after ${i} s"
		ip -6 route del $DST from $SRC dev $BR2
	else
		check "$1" 1 "after $((i - 1)) s"
	fi
	wait "$DEL"; DEL=
}

device() {
	ip link add link $BR name $BR.30 type vlan id 30
	ip link set $BR.30 up
	ip -6 addr add 2001:db8:30::1/64 dev $BR.30 nodad
}

echo "# l3-ipv6-src-route ($(uname -r), $(date '+%F %T'))"
ip link add $BR type bridge; ip link add $BR2 type bridge
ip link set $BR up; ip link set $BR2 up
ip -6 addr add 2001:db8:31::1/64 dev $BR2 nodad
device
if ! ip -6 route add $DST from $SRC via 2001:db8:31::2 dev $BR2 2>/dev/null; then
	echo "SKIP: the kernel takes no source-specific routes (CONFIG_IPV6_SUBTREES)"; exit 0
fi
ip -6 route del $DST from $SRC dev $BR2

# 1 and 2: the plain route comes first and goes first
ip -6 route add $DST via 2001:db8:30::2 dev $BR.30
sleep 1
before=$(flag)
ip -6 route add $DST from $SRC via 2001:db8:31::2 dev $BR2
sleep 1
echo "NOTE: 1. flag of the plain route: ${before:-none}, next to a source-specific one: $(flag | grep . || echo none)"
[ -n "$(plain)" ] && ok=1 || ok=0
check "1. the plain route stays next to a source-specific one" $ok
ip -6 route del $DST dev $BR.30
sleep 1
remove_device "2. plain route deleted, then its device removed"

# 3: the same, but the plain route goes with its device
device
ip -6 route del $DST from $SRC dev $BR2 2>/dev/null
ip -6 route add $DST via 2001:db8:30::2 dev $BR.30
sleep 1
ip -6 route add $DST from $SRC via 2001:db8:31::2 dev $BR2
sleep 1
remove_device "3. the device removed together with its plain route"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
