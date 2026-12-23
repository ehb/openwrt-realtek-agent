#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Do frames that the conduit (eth0) sends for itself stay out of the ports of the switch?
#
# The conduit only connects the CPU to the switch, but to Linux it is a device like any other: it gets an IPv6 link-local
# address and announces its groups (MLD), and an LLDP daemon sends on it. None of these frames is for a port, and none carries
# a DSA tag. A driver that leaves the tag of an earlier frame in the TX descriptor sends them out of the port that frame went
# to, past VLANs and bridges; without any tag the switch floods them to all ports.
#
# Runs ON the switch with two cable loops: H1 <-> S1 and S2 <-> H2, the hosts in namespaces, all ports in no bridge. Frames are
# sent through S1 first, more than the TX rings hold, then the same number on the conduit.
#   1  control: what S1 sends arrives at H1
#   2  what the conduit sends arrives nowhere
#   3  S1 and S2 still send where they should
#
# Usage: bash conduit-frames.sh <h1> <s1> <s2> <h2>
#   CONDUIT=<device>: another one than that of S1. veth pairs have none, and the test skips there: "veth.sh 3" with
#   CONDUIT=r3 passes, with CONDUIT=r1 case 2 has to fail
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

H1=${1:-}; S1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$H2" ]; then
	echo "Usage: $0 <h1> <s1> <s2> <h2>"
	echo "  Cable loops required: h1-s1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
for cmd in ip awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$H1" "$S1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done
CON=${CONDUIT:-}
[ -n "$CON" ] || CON=$(ip -o -d link show "$S1" | sed -n 's/.*conduit \([^ ]*\).*/\1/p')	# "dsa conduit eth0"
[ -n "$CON" ] || CON=$(ip -o -d link show "$S1" | grep -w dsa | sed -n 's/^[0-9]*: [^@]*@\([^:]*\):.*/\1/p')
[ -n "$CON" ] || { echo "SKIP: $S1 has no DSA conduit"; exit 0; }
[ -z "${CONDUIT:-}" ] || ip link set "$CON" up

N=80	# sixteen flows, five frames each
PASS=0
FAIL=0
T=$(mktemp -d); TDS=

cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	for n in 1 2; do ip netns del cof_$n 2>/dev/null; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$H1" ] && [ -d "/sys/class/net/$H2" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

send() {	# <device> <UDP destination port, tells the rounds apart>
	# Sixteen source ports, so that both TX rings are used
	mausezahn "$1" -q -c 5 -a 02:00:00:00:c0:01 -b ff:ff:ff:ff:ff:ff -A 192.0.2.1 -B 192.0.2.255 -t udp "sp=2000-2015,dp=$2" >/dev/null 2>"$T/err" ||
		{ echo "ABORT: not sent on $1: $(head -1 "$T/err")"; exit 1; }
}
got() { tcpdump -nn -r "$T/cap$1" "udp dst port $2" 2>/dev/null | wc -l; }	# <host> <port>
check() {	# <name> <port> <wanted at H1> <wanted at H2>
	local a b
	a=$(got 1 "$2"); b=$(got 2 "$2")
	if [ "$a" = "$3" ] && [ "$b" = "$4" ]; then
		PASS=$((PASS + 1)); printf "PASS: %-52s %s\n" "$1" "$H1=$a $H2=$b"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-52s %s\n" "$1" "$H1=$a $H2=$b (want $3, $4)"
	fi
}

echo "# conduit-frames on $H1-$S1 / $S2-$H2, conduit $CON ($(uname -r), $(date '+%F %T'))"
for x in "1 $H1" "2 $H2"; do
	n=${x%% *}; d=${x#* }
	ip netns add cof_$n; ip link set "$d" netns cof_$n
	ip netns exec cof_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n cof_$n link set "$d" up
done
for p in "$S1" "$S2"; do ip link set "$p" up; done
need_link "$S1" "$S2" "cof_1:$H1" "cof_2:$H2"
for x in "1 $H1" "2 $H2"; do
	n=${x%% *}
	: >"$T/err$n"	# the last one says "listening" as well
	ip netns exec cof_$n tcpdump -i "${x#* }" -Q in -w "$T/cap$n" "udp and ether src 02:00:00:00:c0:01" 2>"$T/err$n" & TDS="$TDS $!"
done
for n in 1 2; do
	for _ in $(seq 1 15); do grep -q listening "$T/err$n" && break; sleep 1; done
	grep -q listening "$T/err$n" || { echo "ABORT: no capture at host $n: $(head -1 "$T/err$n")"; exit 1; }
done

send "$S1" 1001
send "$CON" 1002
send "$S1" 1003
send "$S2" 1004
sleep 2
# shellcheck disable=SC2086
kill $TDS; wait $TDS 2>/dev/null; TDS=
[ "$(got 1 1001)" -gt 0 ] || { echo "ABORT: nothing that $S1 sends arrives at $H1"; exit 1; }

check "1. $S1 sends (control)" 1001 $N 0
check "2. $CON sends for itself: for no port" 1002 0 0
check "3a. $S1 sends again" 1003 $N 0
check "3b. $S2 sends" 1004 0 $N

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
