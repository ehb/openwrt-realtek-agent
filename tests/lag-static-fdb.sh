#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the switch know a static FDB entry on a bond, and does it follow the members?
#
# "bridge fdb add <mac> dev bond0 master static" is for the bond, whichever member works. A DSA driver gets it through
# lag_fdb_add(), not port_fdb_add(). Without that callback DSA drops the entry, and the switch floods the frames, which looks
# right until the bond takes no unknown ones ("flood off"). A switch may also name one member port in its entry: when that one
# leaves the trunk, the driver has to move the entry along.
#
# Runs ON the switch with three cable loops: R1 <-> P1 and R2 <-> P2 are the bond, R3 <-> P3 the client. The bond is set to
# "flood off" and the station behind it is silent, so what arrives there came through the static entry.
#   0  no entry (control): nothing arrives
#   1  the entry: all frames arrive once
#   2  the first member goes down on the switch, 3 it comes back
#   4  the second one loses its link, 5 it comes back
#   6  the first member leaves the bond, 7 it joins again
#   8  the second one leaves, 9 it joins again
#   10 "bridge fdb replace" moves the entry to the client's port: nothing arrives
#   11 and back to the bond: all frames arrive once
#   12 the entry is deleted: nothing arrives
#   13 the bond is removed: no warning in the kernel log
#
# 11 and 13 need more than the driver. The bridge (Linux 7.5 and before) does not report that an entry the user moves leaves its
# old port. DSA counts the members that asked for it and goes on taking the bond for its place.
#
# Usage: bash lag-static-fdb.sh <r1> <p1> <r2> <p2> <r3> <p3>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}; R3=${5:-}; P3=${6:-}
if [ -z "$P3" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2> <r3> <p3>"
	echo "  Cable loops required: r1-p1, r2-p2 and r3-p3 (all 6 outside any bridge)"
	exit 2
fi
for cmd in ip bridge tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge or bond"; exit 1; }
done

BR=br_lsf
STATION=02:00:00:00:5f:02
N=32	# sixteen flows, two frames each
PASS=0
FAIL=0
T=$(mktemp -d); TDS=

cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	for ns in lsf_pe lsf_cl; do ip netns del $ns 2>/dev/null; done
	netns_wait "$P1" "$P2" "$P3"
	ip link del lsf_bond 2>/dev/null
	ip link set "$R3" nomaster 2>/dev/null
	ip link del $BR 2>/dev/null
	for p in "$R1" "$R2"; do ip link set "$p" up 2>/dev/null; done	# a bond leaves its members down
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

frames() {	# the client sends N frames to the station; sets A and B, what arrives at P1 and P2
	: >"$T/e1"; : >"$T/e2"	# the last ones say "listening" as well
	ip netns exec lsf_pe tcpdump -l -nn -i "$P1" -Q in "udp and ether dst $STATION" >"$T/c1" 2>"$T/e1" & TDS=$!
	ip netns exec lsf_pe tcpdump -l -nn -i "$P2" -Q in "udp and ether dst $STATION" >"$T/c2" 2>"$T/e2" & TDS="$TDS $!"
	# without a link there is nothing to listen to
	for f in e1 e2; do cap_wait "$T/$f" "listening\|not up" || true; done
	ip netns exec lsf_cl mausezahn "$P3" -q -c 2 -a 02:00:00:00:5f:03 -b $STATION -A 192.0.2.3 -B 192.0.2.2 -t udp "sp=2000-2015,dp=9" >/dev/null 2>"$T/err" ||
		{ echo "ABORT: not sent: $(head -1 "$T/err")"; exit 1; }
	sleep 0.25
	# shellcheck disable=SC2086
	kill $TDS 2>/dev/null; wait $TDS 2>/dev/null; TDS=
	A=$(grep -c UDP "$T/c1"); B=$(grep -c UDP "$T/c2")
}
round() {	# <name> <frames wanted in all> <at P1, or - for any> <at P2>
	local ok=0
	frames
	[ $((A + B)) = "$2" ] && { [ "$3" = - ] || [ "$A" = "$3" ]; } && { [ "$4" = - ] || [ "$B" = "$4" ]; } && ok=1
	if [ $ok = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-54s %s\n" "$1" "$P1=$A $P2=$B of $N"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-54s %s\n" "$1" "$P1=$A $P2=$B of $N, want $2"
	fi
}
wait_link() { need_link "$R1" "$R2" "$R3" "lsf_pe:$P1" "lsf_pe:$P2" "lsf_cl:$P3"; bond_ready lsf_bond; }
rejoin() { ip link set "$1" master lsf_bond || { echo "ABORT: $1 does not join the bond again"; exit 1; }; ip link set "$1" up; wait_link; }

echo "# lag-static-fdb on $R1-$P1 / $R2-$P2 / $R3-$P3 ($(uname -r), $(date '+%F %T'))"
for p in "$R1" "$R2"; do ip link set "$p" down; done	# a bond takes only ports that are down
ip link add lsf_bond type bond mode balance-xor miimon 100 xmit_hash_policy layer2+3 ||
	{ echo "ABORT: cannot create a bond (kmod-bonding)"; exit 1; }
for p in "$R1" "$R2"; do
	ip link set "$p" master lsf_bond 2>>"$T/join" || { echo "ABORT: $p does not join the bond: $(tail -1 "$T/join")"; exit 1; }
done
if [ -z "${NOHW:-}" ] && grep -qi "not supported" "$T/join"; then
	echo "SKIP: the driver leaves this bond to the CPU: $(grep -i "not supported" "$T/join" | head -1 | cut -c1-90)"; exit 0
fi
ip link add $BR type bridge vlan_filtering 0 mcast_snooping 0
ip link set lsf_bond master $BR; ip link set "$R3" master $BR
for p in "$R1" "$R2" "$R3" lsf_bond $BR; do ip link set "$p" up; done
for ns in lsf_pe lsf_cl; do
	ip netns add $ns
	ip netns exec $ns sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
done
for p in "$P1" "$P2"; do ip link set "$p" netns lsf_pe; ip -n lsf_pe link set "$p" up; done
ip link set "$P3" netns lsf_cl; ip -n lsf_cl link set "$P3" up
wait_link
bridge link set dev lsf_bond flood off 2>/dev/null || { echo "SKIP: the driver refuses \"flood off\" on a bond"; exit 0; }
sleep 0.4

frames
[ $((A + B)) = 0 ] || { echo "SKIP: frames to unknown addresses arrive in spite of \"flood off\", $((A + B)) of $N"; exit 0; }
PASS=$((PASS + 1)); echo "PASS: 0. no entry (control): nothing arrives"
bridge fdb add $STATION dev lsf_bond master static || { echo "ABORT: no static entry on the bond"; exit 1; }
sleep 0.4	# DSA passes it on in the background

round "1. a static entry on the bond" $N - -
ip link set "$R1" down
for _ in $(seq 1 30); do [ "$(grep -c "MII Status: up" /proc/net/bonding/lsf_bond)" -le 2 ] && break; sleep 0.1; done; sleep 0.2
round "2. $R1 down: everything through $R2" $N 0 $N
ip link set "$R1" up; wait_link
round "3. $R1 up again" $N - -
ip -n lsf_pe link set "$P2" down
for _ in $(seq 1 30); do [ "$(grep -c "MII Status: up" /proc/net/bonding/lsf_bond)" -le 2 ] && break; sleep 0.1; done; sleep 0.2
round "4. $R2 has no link: everything through $R1" $N $N 0
ip -n lsf_pe link set "$P2" up; wait_link
round "5. $R2 has a link again" $N - -
ip link set "$R1" nomaster; ip link set "$R1" down
for _ in $(seq 1 30); do [ "$(grep -c "MII Status: up" /proc/net/bonding/lsf_bond)" -le 2 ] && break; sleep 0.1; done; sleep 0.2
round "6. $R1 left the bond: everything through $R2" $N 0 $N
rejoin "$R1"
round "7. $R1 joined again" $N - -
ip link set "$R2" nomaster; ip link set "$R2" down
for _ in $(seq 1 30); do [ "$(grep -c "MII Status: up" /proc/net/bonding/lsf_bond)" -le 2 ] && break; sleep 0.1; done; sleep 0.2
round "8. $R2 left the bond: everything through $R1" $N $N 0
rejoin "$R2"
round "9. $R2 joined again" $N - -
bridge fdb replace $STATION dev "$R3" master static; sleep 0.4
round "10. the entry moved to $R3: nothing arrives" 0 0 0
bridge fdb replace $STATION dev lsf_bond master static; sleep 0.4
round "11. and back to the bond" $N - -
bridge fdb del $STATION dev lsf_bond master static; sleep 0.4
round "12. the entry deleted: nothing arrives" 0 0 0

warnings() { dmesg | grep -c "WARNING:.*net/dsa/"; }
W=$(warnings)
ip link del lsf_bond; sleep 0.4
W=$(($(warnings) - W))
if [ $W = 0 ]; then
	PASS=$((PASS + 1)); echo "PASS: 13. the bond removed: no warning in the kernel log"
else
	FAIL=$((FAIL + 1)); echo "FAIL: 13. the bond removed: $W warnings in the kernel log, $(dmesg | grep "WARNING:.*net/dsa/" | tail -1 | sed 's/.*WARNING: //' | cut -c1-70)"
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
