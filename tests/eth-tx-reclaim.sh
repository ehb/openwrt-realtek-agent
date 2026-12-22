#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the ethernet driver let go of sent frames when nothing is received?
#
# A frame counts against the send buffer of its socket until the driver frees it. A driver that frees only when it
# receives something, or when the place in the ring is needed again, holds the frames of a quiet switch for good, and a
# program with a small send buffer, like ping, stops after a few of them (found by l0rdg3x on RTL839x: 12 of 20).
#
# Runs ON the switch with one cable loop: R1 <-> P1. P1 sends to a host that does not exist. R1 is in a bridge; with the
# bridge down the switch drops the frames where they come in, and nothing reaches the CPU.
#
#   1  control: with a large send buffer every frame is sent
#   2  with ping's own buffer, which takes hardly more than a frame, as well
#   3  a namespace goes away soon after something in it has sent: a frame that is held keeps its socket, and that the
#      namespace with the port in it
#
# Other traffic to the CPU hides the fault: unplug what talks to the switch, or run it several times.
# Usage: bash eth-tx-reclaim.sh <r1> <p1>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}
[ -n "$R1" ] && [ -n "$P1" ] || { echo "Usage: $0 <r1> <p1>   (a cable loop, both outside any bridge)"; exit 2; }
for cmd in ip ping awk ethtool; do command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }; done
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

N=40
PASS=0
FAIL=0
BR=br_txr

cleanup() {
	trap "" INT TERM
	ip netns del txr 2>/dev/null
	for _ in 1 2 3 4 5 6 7 8 9 10; do [ -d "/sys/class/net/$P1" ] && break; sleep 1; done	# it comes back from the namespace
	sleep 1
	ip link set "$R1" nomaster 2>/dev/null
	ip link del $BR 2>/dev/null
}
trap cleanup EXIT
trap "exit 130" INT TERM

# What was handed to the port, at once: the first counters of ethtool are those of DSA. The statistics of the port come
# from the switch and are read only every few seconds
sent() {
	local n
	n=$(ip netns exec txr ethtool -S "$P1" 2>/dev/null | awk '$1 == "tx_packets:" {print $2; exit}')
	echo "${n:-$(ip netns exec txr cat "/sys/class/net/$P1/statistics/tx_packets")}"
}
run() {	# <name> [ping options]: sends N frames that nobody answers
	local name=$1 s t n
	shift
	s=$(sent); t=$(awk '{print int($1 * 10)}' /proc/uptime)
	ip netns exec txr ping "$@" -c $N -i 0.05 -W 1 -q 192.0.2.2 >/dev/null 2>&1
	t=$(($(awk '{print int($1 * 10)}' /proc/uptime) - t)); n=$(($(sent) - s))
	if [ "$n" -ge $N ]; then
		PASS=$((PASS + 1)); printf "PASS: %-52s sent=%s/%s in %s.%s s\n" "$name" "$n" $N $((t / 10)) $((t % 10))
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-52s sent=%s/%s in %s.%s s\n" "$name" "$n" $N $((t / 10)) $((t % 10))
	fi
}

echo "# eth-tx-reclaim on $R1-$P1 ($(uname -r), $(date '+%F %T'))"
ip link add $BR type bridge mcast_snooping 0
ip link set "$R1" master $BR; ip link set "$R1" up; ip link set $BR up
ip netns add txr; ip link set "$P1" netns txr
ip netns exec txr sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
ip -n txr addr add 192.0.2.1/24 dev "$P1"; ip -n txr link set "$P1" up
ip -n txr neigh replace 192.0.2.2 lladdr 02:00:00:00:00:77 dev "$P1" nud permanent
need_link "$R1" "txr:$P1"
sleep 2
ip link set $BR down; sleep 2

run "1. nobody answers, large send buffer (control)" -S 200000
run "2. nobody answers, the send buffer of ping"

ip netns exec txr ping -c 5 -i 0.05 -W 1 -q 192.0.2.2 >/dev/null 2>&1
ip netns del txr; t=0
while [ ! -d "/sys/class/net/$P1" ] && [ $t -lt 30 ]; do sleep 1; t=$((t + 1)); done
if [ $t -le 3 ]; then
	PASS=$((PASS + 1)); printf "PASS: %-52s after %s s\n" "3. the port comes back from a deleted namespace" $t
else
	FAIL=$((FAIL + 1)); printf "FAIL: %-52s after %s s\n" "3. the port comes back from a deleted namespace" "$([ $t -ge 30 ] && echo "more than ")$t"
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
