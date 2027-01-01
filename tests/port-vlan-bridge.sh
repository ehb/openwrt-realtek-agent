#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the switch forward between S1.10 and S2.10, which are in a bridge of their own, without its other ports getting the frames?
#
# S1, S2 and S3 are in a bridge without VLAN filtering, say br-lan. S1.10 and S2.10 are in a second one, say br-guest, as with
# two access points that send the guests with a tag. Linux takes the frames with that tag out before br-lan sees them and
# forwards them in br-guest. A switch that does not know that forwards them in br-lan: S3 gets broadcasts of the guests, and
# S2 gets them twice, from the switch and from Linux. One that leaves them all to the CPU is right, but slow.
#
# Runs ON the switch with three cable loops: S1 <-> H1, S2 <-> H2, S3 <-> H3. H1 to H3 are the hosts, A is a station behind H1,
# B one behind H2. Counted are the frames at the hosts and those the CPU gets.
# 1  VLAN 10: broadcast, multicast and unknown unicast arrive at H2 once, with the tag, and not at H3. What A and B send each other
#    does not take the CPU's time (1b, 1c)
# 2  without a tag, in the lower bridge: once at H2 and at H3
# 3  S1.20 and S2.20 are in a third bridge, where A is behind H2: each bridge finds its own
# 4  A moves to a port of the second bridge that is none of the switch, such as a WLAN, and back; then without a broadcast, which
#    the switch must not keep to itself: the CPU has frames for A as well
# 5  S1.10 and S2.10 are isolated: nothing between them, all to and from S3.10, which is not (5e to 5i, say the port of the router).
#    That takes none of the CPU's time either. 5j: the ports below are isolated, which is no matter of VLAN 10
# 6  S2.10 is in STP state listening, 7 it is down, 8 it has left the bridge: nothing of VLAN 10 at H2
# 9  S1.10 and S2.10 are gone, while they were isolated: the frames are the lower bridge's again, and a new bridge, which can get the
#    VID the switch had for them, forwards between S1 and S2 (9b)
# 10 S1 and S2 are a LAG in the lower bridge, with a VLAN device of its own: to and from S3.10, isolated or not
#
# Usage: bash port-vlan-bridge.sh <s1> <h1> <s2> <h2> <s3> <h3>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

S1=${1:-}; H1=${2:-}; S2=${3:-}; H2=${4:-}; S3=${5:-}; H3=${6:-}
if [ -z "$H3" ]; then
	echo "Usage: $0 <s1> <h1> <s2> <h2> <s3> <h3>"
	echo "  Cable loops required: s1-h1, s2-h2 and s3-h3 (all of them outside any bridge)"
	exit 2
fi
for cmd in ip bridge tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$S1" "$H1" "$S2" "$H2" "$S3" "$H3"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
	[ ! -e "/sys/class/net/$p.10" ] || { echo "ABORT: $p.10 exists"; exit 1; }
done

BR=br_pvb
N=20	# frames per case
A=02:00:00:00:cb:0a B=02:00:00:00:cb:0b C=02:00:00:00:cb:0c D=02:00:00:00:cb:0d X=02:00:00:00:cb:99 ALL=ff:ff:ff:ff:ff:ff MC=01:00:5e:01:02:03
PASS=0
FAIL=0
ID=0
T=$(mktemp -d); TDS=; ERRS=

cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	for n in 1 2 3 f; do ip netns del pvb_$n 2>/dev/null; done
	netns_wait "$H1" "$H2" "$H3"
	for p in "$S1" "$S2" "$S3"; do
		ip link del "$p.10" 2>/dev/null; ip link del "$p.20" 2>/dev/null; ip link set "$p" nomaster 2>/dev/null
	done
	for b in pvb_bond.10 pvb_bond $BR ${BR}10 ${BR}20 ${BR}30 pvb_veth; do ip link del $b 2>/dev/null; done
	for p in "$S1" "$S2"; do ip link set "$p" up 2>/dev/null; done	# a bond leaves its members down
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

# <name> <namespace or -> <port> [-p]: counts by length, each case has its own. No "vlan" in the filter, that loses frames
listen() {
	local in=
	[ "$2" = - ] || in="ip netns exec $2"
	: >"$T/$1.err"
	# shellcheck disable=SC2086
	$in tcpdump ${4:-} -l -nn -e -i "$3" -Q in "ether[6:4] = 0x02000000 and ether[10] = 0xcb" >"$T/$1" 2>"$T/$1.err" &
	TDS="$TDS $!"; ERRS="$ERRS $T/$1.err"
}
send() {	# <host> <destination> <source> <vid or ->
	local port tag=
	case $1 in 1) port=$H1 ;; 2) port=$H2 ;; 3) port=$H3 ;; f) port=pvb_peer ;; esac
	[ "$4" = - ] || tag="81:00 00:$(printf %02x "$4") "
	ID=$((ID + 1)); LEN=$((64 + 5 * ID))	# a tag adds 4
	ip netns exec "pvb_$1" mausezahn "$port" -q -c $N -d 3msec "$2 $3 ${tag}88:b5 $(printf '42:%.0s' $(seq 1 $((LEN - 1))))42" \
		>/dev/null 2>&1 || { echo "ABORT: mausezahn failed on $port"; exit 1; }
	VID=$4
	[ "$1" != f ] || VID=10
	sleep 0.4
}
got() {	# <capture>: frames of the last call, with their tag
	if [ "$VID" = - ] || [ "$1" = f ]; then
		grep -c "length $((LEN + 14)):" "$T/$1"
	else
		grep -c "length $((LEN + 18)): vlan $VID," "$T/$1"
	fi
}
expect() {	# <name> <CPU> <H1> <H2> <H3> [<behind the other port>]: - for "does not matter", few for what the switch forwards
	local name=$1 ok=1 text= i n; shift
	for i in cpu 1 2 3 f; do
		[ $# -gt 0 ] || break
		[ $i = f ] && [ ! -e "$T/f" ] && break
		n=$(got $i)
		[ $i = cpu ] && n=$((n + $(got cpu2) + $(got cpu3)))
		case $1 in
		-) ;;
		few) [ "$n" -le 3 ] || ok=0 ;;	# the CPU may want to see who is new
		*) [ "$n" = "$1" ] || ok=0 ;;
		esac
		text="$text, $i $n ($1)"
		shift
	done
	if [ $ok = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-62s  %s\n" "$name" "${text#, }"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-62s  %s\n" "$name" "${text#, }"
	fi
}
meet() {	# A and B speak, so that all know where they are
	send 1 $ALL $A 10; send 2 $ALL $B 10
}

i=0
for p in "$H1" "$H2" "$H3"; do
	i=$((i + 1))
	ip netns add pvb_$i && ip link set "$p" netns pvb_$i && ip -n pvb_$i link set "$p" up || { echo "ABORT: namespace"; exit 1; }
	ip netns exec pvb_$i sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
done
for b in $BR ${BR}10 ${BR}20; do
	ip link add $b type bridge vlan_filtering 0 mcast_snooping 0 && ip link set $b up || { echo "ABORT: no bridge"; exit 1; }
done
for p in "$S1" "$S2" "$S3"; do ip link set "$p" up; ip link set "$p" master $BR || { echo "ABORT: $p"; exit 1; }; done
for p in "$S1" "$S2"; do
	for v in 10 20; do
		ip link add link "$p" name "$p.$v" type vlan id $v && ip link set "$p.$v" up && ip link set "$p.$v" master $BR$v ||
			{ echo "ABORT: $p.$v"; exit 1; }
	done
done
need_link "$S1" "$S2" "$S3" "pvb_1:$H1" "pvb_2:$H2" "pvb_3:$H3"
if ip link add pvb_veth type veth peer name pvb_peer 2>/dev/null; then
	ip netns add pvb_f; ip link set pvb_peer netns pvb_f; ip -n pvb_f link set pvb_peer up
	ip link set pvb_veth up; ip link set pvb_veth master ${BR}10
	listen f pvb_f pvb_peer
fi
listen 1 pvb_1 "$H1"; listen 2 pvb_2 "$H2"; listen 3 pvb_3 "$H3"
listen cpu - "$S1" -p; listen cpu2 - "$S2" -p; listen cpu3 - "$S3" -p
for e in $ERRS; do need_cap "$e"; done
sleep 1

send 1 $ALL $A 10;	expect "1a. VLAN 10, broadcast" $N 0 $N 0
send 2 $A $B 10;	expect "1b. VLAN 10, B to A: the switch forwards" few $N 0 0
send 1 $B $A 10;	expect "1c. VLAN 10, A to B: the switch forwards" few 0 $N 0
send 1 $X $A 10;	expect "1d. VLAN 10, unknown address" $N 0 $N 0
send 1 $MC $A 10;	expect "1e. VLAN 10, multicast" $N 0 $N 0
send 1 $ALL $A -;	expect "2a. no tag, broadcast" - 0 $N $N
send 2 $A $B -;		expect "2b. no tag, B to A: the switch forwards" few $N 0 0
send 1 $X $A -;		expect "2c. no tag, unknown address" - 0 $N $N
send 1 $MC $A -;	expect "2d. no tag, multicast" - 0 $N $N

send 2 $ALL $A 20;	expect "3a. VLAN 20, broadcast, A is behind H2 there" $N $N 0 0
send 1 $A $B 20;	expect "3b. VLAN 20, to A" few 0 $N 0
send 2 $A $B 10;	expect "3c. VLAN 10, to A" few $N 0 0

if [ -e "$T/f" ]; then
	send f $ALL $A -;	expect "4a. A moves to another kind of port" - $N $N 0 0
	send 2 $A $B 10;	expect "4b. to A there" $N 0 0 0 $N
	send 1 $ALL $A 10;	expect "4c. A is back" $N 0 $N 0 $N
	send 2 $A $B 10;	expect "4d. to A" few $N 0 0 0

	send f $B $A -;		expect "4e. A moves there with frames to B only" - 0 $N 0 0
	send 2 $A $B 10;	expect "4f. to A there" $N 0 0 0 $N
	send 1 $B $A 10;	expect "4g. A comes back in the same way" - 0 $N 0 0
	send f $A $X -;		expect "4h. to A from the other port" - $N 0 0 0
	send 1 $ALL $C 10
	send 2 $C $A 10;	expect "4i. A moves to H2 with frames to C only" - $N 0 0 0
	send f $A $X -;		expect "4j. to A from the other port" - 0 $N 0 0
	send 1 $ALL $A 10
else
	echo "SKIP: 4a to 4j. no veth"
fi

for p in "$S1" "$S2"; do bridge link set dev "$p.10" isolated on; done; sleep 1; meet
send 1 $B $A 10;	expect "5a. both isolated, A to B" few 0 0 0
send 1 $ALL $A 10;	expect "5b. both isolated, broadcast" - 0 0 0
bridge link set dev "$S2.10" isolated off; sleep 1; meet
send 1 $B $A 10;	expect "5c. only S1.10 isolated, A to B" few 0 $N 0
bridge link set dev "$S1.10" isolated off; sleep 1; meet
send 1 $B $A 10;	expect "5d. no longer isolated" few 0 $N 0

ip link add link "$S3" name "$S3.10" type vlan id 10 && ip link set "$S3.10" up && ip link set "$S3.10" master ${BR}10 ||
	{ echo "ABORT: $S3.10"; exit 1; }
for p in "$S1" "$S2"; do bridge link set dev "$p.10" isolated on; done; sleep 1; meet; send 3 $ALL $D 10
send 1 $D $A 10;	expect "5e. S1.10 and S2.10 isolated, A to D at S3.10" few 0 0 $N
send 3 $A $D 10;	expect "5f. D to A" few $N 0 0
send 1 $B $A 10;	expect "5g. A to B" few 0 0 0
send 1 $ALL $A 10;	expect "5h. broadcast from A" $N 0 0 $N
send 3 $ALL $D 10;	expect "5i. broadcast from D" $N $N $N 0
ip link del "$S3.10"
for p in "$S1" "$S2"; do bridge link set dev "$p.10" isolated off; bridge link set dev "$p" isolated on; done; sleep 1; meet
send 1 $B $A 10;	expect "5j. S1 and S2 isolated in the lower bridge, A to B" $N 0 $N 0
for p in "$S1" "$S2"; do bridge link set dev "$p" isolated off; done; sleep 1; meet

# not "blocking": without STP the kernel has such a port forward at once
bridge link set dev "$S2.10" state 1; sleep 1
bridge link show dev "$S2.10" | grep -q "state listening" || { echo "ABORT: $S2.10 is not listening"; exit 1; }
send 1 $B $A 10;	expect "6a. S2.10 listening, A to B" - 0 0 0
bridge link set dev "$S2.10" state 3; sleep 1; meet
send 1 $B $A 10;	expect "6b. S2.10 forwards again" few 0 $N 0

ip link set "$S2.10" down; sleep 1
send 1 $B $A 10;	expect "7a. S2.10 down, A to B" - 0 0 0
ip link set "$S2.10" up; sleep 1; meet
send 1 $B $A 10;	expect "7b. S2.10 up again" few 0 $N 0

ip link set "$S2.10" nomaster; sleep 1
send 1 $B $A 10;	expect "8.  S2.10 has left the bridge, A to B" $N 0 0 0

ip link set "$S2.10" master ${BR}10
for p in "$S1" "$S2"; do bridge link set dev "$p.10" isolated on; done; sleep 1; meet
ip link del "$S1.10"; ip link del "$S2.10"; sleep 1
send 1 $ALL $A 10;	expect "9a. no VLAN devices, broadcast in the lower bridge" - 0 $N $N
ip link del "$S1.20"; ip link del "$S2.20"; sleep 1
ip link add ${BR}30 type bridge vlan_filtering 0 mcast_snooping 0 && ip link set ${BR}30 up || { echo "ABORT: no bridge"; exit 1; }
for p in "$S1" "$S2"; do ip link set "$p" nomaster; ip link set "$p" master ${BR}30 || { echo "ABORT: $p"; exit 1; }; done
sleep 1; send 1 $ALL $A -; send 2 $ALL $B -
send 1 $B $A -;		expect "9b. S1 and S2 in a new bridge, A to B" few 0 $N 0

# shellcheck disable=SC2086
cap_end "$TDS" $ERRS; TDS= ERRS=
ip link del ${BR}30
for p in "$S1" "$S2"; do ip link set "$p" down; done	# a bond takes only ports that are down
if ip link add pvb_bond type bond mode balance-xor miimon 100 xmit_hash_policy layer2+3 2>/dev/null; then
	for p in "$S1" "$S2"; do ip link set "$p" master pvb_bond || { echo "ABORT: $p does not join the bond"; exit 1; }; done
	ip link set pvb_bond up; ip link set pvb_bond master $BR || { echo "ABORT: the bond is in no bridge"; exit 1; }
	for p in pvb_bond "$S3"; do
		ip link add link "$p" name "$p.10" type vlan id 10 && ip link set "$p.10" up && ip link set "$p.10" master ${BR}10 ||
			{ echo "ABORT: $p.10"; exit 1; }
	done
	need_link "$S1" "$S2" "$S3" "pvb_1:$H1" "pvb_2:$H2" "pvb_3:$H3"
	bond_ready pvb_bond || { echo "ABORT: the bond is not ready"; exit 1; }
	listen 1 pvb_1 "$H1"; listen 2 pvb_2 "$H2"; listen 3 pvb_3 "$H3"
	listen cpu - "$S1" -p; listen cpu2 - "$S2" -p; listen cpu3 - "$S3" -p
	for e in $ERRS; do need_cap "$e"; done
	sleep 1; meet; send 3 $ALL $D 10
	send 1 $D $A 10;	expect "10a. LAG, A behind its first port to D at S3.10" few 0 0 $N
	send 2 $D $B 10;	expect "10b. LAG, B behind its second port to D" few 0 0 $N
	bridge link set dev "$S3.10" isolated on; sleep 1; meet; send 3 $ALL $D 10
	send 1 $D $A 10;	expect "10c. only S3.10 isolated, A to D" few 0 0 $N
	bridge link set dev pvb_bond.10 isolated on; sleep 1; meet; send 3 $ALL $D 10
	send 1 $D $A 10;	expect "10d. both isolated, A to D" few 0 0 0
	send 2 $D $B 10;	expect "10e. both isolated, B to D" few 0 0 0
	send 3 $A $D 10;	expect "10f. both isolated, D to A" few 0 0 0
	# shellcheck disable=SC2086
	cap_end "$TDS" $ERRS; TDS=
else
	echo "SKIP: 10a to 10f. cannot create a bond (kmod-bonding)"
fi
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
