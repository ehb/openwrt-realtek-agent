#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Multiple spanning trees (MST): does an instance block its own VLANs in its own bridge, and nothing else?
# (RTL838x / RTL839x / RTL93xx)
#
# In Linux each bridge says for itself which instance a VLAN belongs to, and only a bridge with MST does. A switch with
# one VLAN table keeps the instance once for all bridges. If one bridge moves a VLAN to an instance, the same VLAN of
# another bridge gets there as well, and that bridge never says in which state its ports are in it.
#
# Runs ON the switch with three cable loops: r1-p1, r2-p2 and r3-p3. Frames go from P1 to P2 in VLAN 3001, without a tag,
# and in the VLANs 3010 and 3020. R1 and R2 are in bridge B, R3 is in bridge A. 3001 takes the place of VLAN 1, in which every
# bridge starts: a driver that fails would cut off the LAN bridge of the switch as well, until the next reboot.
#
#   1  B alone, with MST: VLAN 3010 in instance 1, blocked at R2. It stops, the other VLANs do not; then it forwards
#   2  A has MST and moves VLAN 3010 to instance 1. B, without MST, has VLAN 3010 as well: it goes on forwarding
#   3  the same with VLAN 3001, the one without a tag
#   4  as 2 and 3, but B comes second
#   5  then R2 is disabled, as without MST: every VLAN of B stops, and all are back when it forwards
#   6  then A goes away: B goes on forwarding
#   7  both have MST, VLAN 3010 is in instance 1 of A and in instance 2 of B. The switch may refuse the second one, but what
#      it takes has to work: R2 blocked and forwarding in it, and A can still set the state in its own instance
#   8  both use instance 1, A for VLAN 3010 and B for VLAN 3020: R2 blocked in it stops VLAN 3020 only. Then B moves VLAN 3010 there
#      as well, and it stops too. What A sets in its instance 1 changes nothing for B
#   9  a LAG with R3 is in B in place of R2, and its instance 1 forwards. Then R2 joins the LAG and R3 leaves it: the bridge
#      has set the state of the LAG before R2 came
#
# Usage: bash bridge-mst.sh <r1> <p1> <r2> <p2> <r3> <p3>       Needs iproute2 6.11 (bridge mst)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

V0=3001; V1=3010; V2=3020
R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}; R3=${5:-}; P3=${6:-}
if [ -z "$R1" ] || [ -z "$P1" ] || [ -z "$R2" ] || [ -z "$P2" ] || [ -z "$R3" ] || [ -z "$P3" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2> <r3> <p3>"
	echo "  Cable loops required: r1-p1, r2-p2 and r3-p3 (all 6 outside any bridge)"
	exit 2
fi
for cmd in ip bridge awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
bridge mst help 2>&1 | grep -q "bridge mst set" || { echo "ABORT: this bridge command does not know mst"; exit 1; }
if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall is active (hook forward)"; exit 1
fi
if bridge vlan show | grep -qwE "$V0|$V1|$V2"; then
	echo "ABORT: a bridge here uses one of the VLANs $V0, $V1 and $V2, and could be cut off"; exit 1
fi
for p in "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

N=10
PASS=0
FAIL=0
A=br_msta
B=br_mstb
L=ms_lag
FROM=02:00:00:00:78:aa
TO=02:00:00:00:78:01	# nobody has it: the frames are flooded
T=$(mktemp -d); TD=

cleanup() {
	trap "" INT TERM
	[ -z "$TD" ] || kill "$TD" 2>/dev/null
	for n in ms_1 ms_2; do ip netns del $n 2>/dev/null || true; done
	netns_wait "$P1" "$P2"
	for b in $A $B $L; do ip link del $b 2>/dev/null || true; done
	for p in "$R2" "$R3"; do ip link set "$p" up 2>/dev/null || true; done	# a bond leaves its members down
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

must() { "$@" || { echo "ABORT: failed: $*"; exit 1; }; }
mk() {	# <bridge> <mst_enabled> <port> ...: a bridge whose ports have VLAN V0 without a tag, and V1 and V2 with one
	local b=$1 m=$2 p
	shift 2
	must ip link add "$b" type bridge vlan_filtering 1 vlan_default_pvid $V0 mcast_snooping 0
	[ "$m" = 0 ] || must ip link set "$b" type bridge mst_enabled 1
	for p in "$@"; do
		must ip link set "$p" master "$b"
		must bridge vlan add dev "$p" vid $V1; must bridge vlan add dev "$p" vid $V2
	done
	ip link set "$b" up
}
msti() { bridge vlan global set dev "$1" vid "$2" msti "$3"; }	# <bridge> <VLAN> <instance>
state() { bridge mst set dev "$1" msti "$2" state "$3"; }	# <port> <instance> <state>
sent() {	# <VLAN>
	local tag=
	[ "$1" = $V0 ] || tag="81:00 $(printf %02x:%02x $(($1 >> 8)) $(($1 & 255)))"
	ip netns exec ms_1 mausezahn "$P1" -q -c $N "$TO $FROM $tag 88:b5 4d:53:54" >/dev/null 2>&1 || echo "$CASE" >>"$T/failed"
}
arrive() {	# <when> <frames in VLAN V0> <in V1> <in V2>
	local v g want i=0
	sleep 0.3
	: >"$T/err"
	ip netns exec ms_2 tcpdump -l -n -e -i "$P2" -Q in "ether src $FROM" >"$T/cap" 2>"$T/err" & TD=$!
	need_cap "$T/err"
	for v in $V0 $V1 $V2; do sent $v; done
	cap_end "$TD" "$T/err"; TD=
	for v in $V0 $V1 $V2; do
		i=$((i + 1)); shift
		want=$1
		[ $v = $V0 ] && g=$(grep "$FROM > $TO" "$T/cap" | grep -vc "vlan ") || g=$(grep "$FROM > $TO" "$T/cap" | grep -c "vlan $v,")
		CHECKS=$((CHECKS + 1))
		[ "$g" -eq "$want" ] || BAD="$BAD      - $WHEN: VLAN $v: $g of $N arrived, not $want\n"
	done
}
look() { WHEN=$1; arrive "$@"; }
begin() { CASE=$1; BAD=; CHECKS=0; }
result() {
	if [ -z "$BAD" ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "$CASE" "$CHECKS checks${1:+, $1}"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "$CASE" "$(printf "$BAD" | wc -l) of $CHECKS checks failed${1:+, $1}"
		printf "$BAD"
	fi
}

echo "# bridge-mst on $R1-$P1 / $R2-$P2 / $R3-$P3 ($(uname -r), $(date '+%F %T'))"
: >"$T/failed"
for n in 1 2; do
	p=P$n
	ip netns add ms_$n; ip link set "${!p}" netns ms_$n
	ip netns exec ms_$n sh -c 'echo 1 > /proc/sys/net/ipv6/conf/all/disable_ipv6; echo 1 > /proc/sys/net/ipv6/conf/default/disable_ipv6'
	ip -n ms_$n link set "${!p}" up
done
for p in "$R1" "$R2" "$R3" "$P3"; do ip link set "$p" up; done
need_link "$R1" "$R2" "$R3" "ms_1:$P1" "ms_2:$P2"

begin "1. an instance blocks its own VLANs"
mk $B 1 "$R1" "$R2"
look "before" $N $N $N
must msti $B $V1 1; must state "$R1" 1 forwarding; must state "$R2" 1 blocking
look "instance 1 blocked at $R2" $N 0 $N
must state "$R2" 1 forwarding
look "forwarding again" $N $N $N
result
ip link del $B

begin "2. a bridge without MST, the other moves VLAN 3010"
mk $A 1 "$R3"; mk $B 0 "$R1" "$R2"
look "before" $N $N $N
must msti $A $V1 1
look "after" $N $N $N
must state "$R3" 1 forwarding
look "the other bridge forwards in it" $N $N $N
result

begin "3. the same with the VLAN without a tag"
must msti $A $V0 1
look "after" $N $N $N
result

begin "4. the bridge without MST comes second"
ip link del $B
mk $B 0 "$R1" "$R2"
look "after" $N $N $N
result

begin "5. its port is disabled, and forwards again"
must bridge link set dev "$R2" state 0	# without STP the bridge does not keep a blocked port as it is
look "disabled" 0 0 0
must bridge link set dev "$R2" state 3
look "forwarding" $N $N $N
result

begin "6. the bridge with MST goes away"
ip link del $A
look "after" $N $N $N
result
ip link del $B

begin "7. both have MST, VLAN 3010 in different instances"
mk $A 1 "$R3"; mk $B 1 "$R1" "$R2"
must msti $A $V1 1
look "the other bridge is in instance 1" $N $N $N
if msti $B $V1 2 2>"$T/no"; then
	NOTE="taken"
	must state "$R1" 2 forwarding; must state "$R2" 2 blocking
	look "instance 2 blocked at $R2" $N 0 $N
	must state "$R2" 2 forwarding
	look "forwarding again" $N $N $N
else
	NOTE="refused: $(head -1 "$T/no" | sed 's/^RTNETLINK answers: //')"
	look "refused" $N $N $N
fi
CHECKS=$((CHECKS + 1))
state "$R3" 1 blocking 2>"$T/no" || BAD="$BAD      - the other bridge cannot set the state in its instance: $(head -1 "$T/no")\n"
result "$NOTE"
ip link del $A; ip link del $B

begin "8. both use instance 1, for different VLANs, then for one"
mk $A 1 "$R3"; mk $B 1 "$R1" "$R2"
must msti $A $V1 1; must msti $B $V2 1
must state "$R1" 1 forwarding; must state "$R2" 1 blocking
look "instance 1 of the second bridge blocked at $R2" $N $N 0
must msti $B $V1 1
look "with VLAN 3010 in it as well" $N 0 0
must state "$R2" 1 forwarding; must state "$R3" 1 blocking
look "forwarding, and blocked in the other bridge" $N $N $N
result
ip link del $A; ip link del $B

begin "9. a port joins a LAG whose instance forwards"
if ip link add $L type bond mode balance-xor miimon 100 xmit_hash_policy layer2+3 2>/dev/null; then
	ip link set "$R2" down; ip link set "$R3" down
	must ip link set "$R3" master $L; ip link set $L up
	mk $B 1 "$R1" $L
	must msti $B $V1 1; must state "$R1" 1 forwarding; must state $L 1 forwarding
	must ip link set "$R2" master $L
	must ip link set "$R3" nomaster
	need_link "$R2"; bond_ready $L || echo "NOTE: 9. the LAG is not up"
	look "only the new port is left" $N $N $N
	result
else
	echo "NOTE: 9. left out, no bond (kmod-bonding)"
fi

[ -s "$T/failed" ] && { echo "ABORT: not everything was sent, the result above does not count:"; sort "$T/failed" | uniq -c; FAIL=$((FAIL + 1)); }
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
