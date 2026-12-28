#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the driver let go of a route it takes for the default route, or for one it does not care about?
#
# VPN clients send all traffic into a tunnel with 0.0.0.0/1 and 128.0.0.0/1. A driver that looks at the address only takes the
# first one for the default route. If it keeps an entry for one kind of route and skips another before it looks for that entry,
# it misses that the first was replaced. It then holds the old route and its device, and deleting the device never returns:
#	unregister_netdevice: waiting for tun0 to become free
#
# Each case adds a route of a kind that needs the CPU through a device of its own, replaces it by a plain one, deletes that,
# and then the device. 0.0.0.0/8 stands for 0.0.0.0/1 here, so that nobody loses the ssh session.
#   1  control: 198.18.0.0/15    2  0.0.0.0/8    3  127.77.0.0/16
#   a  a multipath route    b  one through a nexthop object    c  one with an MTU of its own
#
# Usage: bash l3-zero-prefix.sh     no cables needed. Runs on any Linux as well: all cases pass there
#   A driver that fails here holds a device until the next reboot.
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

ip -V 2>&1 | grep -q iproute2 || { echo "ABORT: needs ip from iproute2 (ip-full)"; exit 1; }
PASS=0
FAIL=0
HELD=0
T=$(mktemp -d)
cleanup() {
	trap "" INT TERM
	ip nexthop del id 7701 2>/dev/null
	for d in /sys/class/net/zp_*; do [ -e "$d" ] && ip link del "${d##*/}" 2>/dev/null & done
	sleep 1
	[ "$HELD" = 0 ] || echo "NOTE: the driver still holds $HELD device(s). Reboot before the next test"
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

GW=198.51.100.2
flags() { ip route show "$1" | awk '{for (i = 1; i <= NF; i++) if ($i ~ /^rt_/) f = $i} END {print f ? f : "no flag"}'; }
run() {	# <case> <prefix> <kind> <name>
	local dev=zp_$1 pid i ok=0 flag
	ip link add "$dev" type bridge && ip addr add 198.51.100.1/24 dev "$dev" && ip link set "$dev" up ||
		{ echo "ABORT: no device $dev"; exit 1; }
	case $3 in
		multipath) ip route add "$2" nexthop via $GW dev "$dev" onlink nexthop via 198.51.100.3 dev "$dev" onlink ;;
		object) ip nexthop add id 7701 via $GW dev "$dev" onlink && ip route add "$2" nhid 7701 ;;
		mtu) ip route add "$2" via $GW dev "$dev" onlink mtu 1400 ;;
	esac 2>"$T/err" || {
		echo "SKIP: $1. $4: $(head -1 "$T/err")"
		ip link del "$dev"; return
	}
	sleep 0.4; flag=$(flags "$2")	# the driver does its part in a work
	ip route replace "$2" via $GW dev "$dev" onlink || { echo "ABORT: $1. the plain route is refused"; exit 1; }
	sleep 0.4; flag="$flag, then $(flags "$2")"
	ip route del "$2"; ip nexthop del id 7701 2>/dev/null
	sleep 0.4
	ip link del "$dev" & pid=$!
	for i in $(seq 1 50); do kill -0 $pid 2>/dev/null || { ok=1; break; }; sleep 0.1; done
	if [ $ok = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "$1. $4" "$flag"
	else
		FAIL=$((FAIL + 1)); HELD=$((HELD + 1)); printf "FAIL: %-58s  %s\n" "$1. $4" "its device cannot be deleted, $flag"
	fi
}

echo "# l3-zero-prefix ($(uname -r), $(date '+%F %T'))"
n=0
for net in 198.18.0.0/15 0.0.0.0/8 127.77.0.0/16; do
	n=$((n + 1)); c=$([ $n = 1 ] && echo "control: ")
	run ${n}a $net multipath "$c$net, multipath, then plain"
	run ${n}b $net object "$c$net, nexthop object, then plain"
	run ${n}c $net mtu "$c$net, with an MTU, then plain"
done
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
