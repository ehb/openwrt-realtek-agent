#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does a group on an offloaded bond get every frame once, whatever its members do? (RTL838x / RTL839x / RTL93xx)
#
# The bridge knows a group on the bond, the switch a mask of ports. The driver
# enters one member for the bond and has to move the entry when that member
# leaves. The bridge deletes a group once per member of the bond: only the last
# deletion may take it out, and it has to. Whoever deletes too early loses the
# group, whoever forgets one keeps sending. Flooding is off, so that a lost entry
# shows as lost frames and is not covered up.
#
# Runs ON the switch with three cable loops: R1 <-> P1, R2 <-> P2 (the bond,
# balance-xor with layer2+3) and R3 <-> P3. Frames of 8 senders go in at P3 and
# are counted at P1 and P2.
#   1  no group: nothing arrives                 2  a group on the bond: every frame once
#   3  R3 joins the group and leaves it          4  a second group comes and goes
#   5  the link of a member goes down            6  each member leaves the bond in turn and joins again
#   7  the group is deleted: nothing arrives     8  with a member missing as well; then it is entered again
#
# Usage: bash lag-multicast.sh <r1> <p1> <r2> <p2> <r3> <p3>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}; R3=${5:-}; P3=${6:-}
if [ -z "$R1" ] || [ -z "$P1" ] || [ -z "$R2" ] || [ -z "$P2" ] || [ -z "$R3" ] || [ -z "$P3" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2> <r3> <p3>"
	echo "  Cable loops required: r1-p1, r2-p2 and r3-p3 (all 6 outside any bridge)"
	exit 2
fi
for cmd in ip bridge awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge or a bond"; exit 1; }
done

PASS=0
FAIL=0
BR=br_lagmc
BO=lag_mc
FLOWS=8
PER=4
TOTAL=$((FLOWS * PER))
G1=239.77.3.1; M1=01:00:5e:4d:03:01
G2=239.77.3.2
RUN=0
T=$(mktemp -d); TDS=

cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	ip link del $BR 2>/dev/null || true
	ip link del $BO 2>/dev/null || true
	for p in "$R1" "$R2" "$R3"; do ip link set "$p" up 2>/dev/null || true; done	# a bond leaves its members down
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

# the bond uses every member it has (miimon 100), and the bridge forwards on both of its ports
all_forward() {	# the members of the bond are up and the bridge forwards on both of its ports
	local p ok
	for _ in $(seq 1 100); do
		ok=1
		for p in "$R1" "$R2"; do
			[ ! -e "/sys/class/net/$p/bonding_slave" ] || [ "$(cat "/sys/class/net/$p/bonding_slave/mii_status")" = up ] || ok=0
		done
		for p in $BO "$R3"; do [ "$(cat "/sys/class/net/$p/brport/state")" = 3 ] || ok=0; done
		[ $ok = 1 ] && return 0
		sleep 0.1
	done
	return 1
}
# every port has a link again and the bond uses it, then time for the driver
wait_link() { linked "$R1" "$P1" "$R2" "$P2" "$R3" "$P3" && all_forward && sleep 0.5; }

# send <n>: PER frames of each of the FLOWS senders into group 1 at P3; n of each should arrive. The senders of every run
# are new, so that a late frame of the run before does not count. They share an IP address: with both counting up, the two
# cancel out in the hash. Sets N1 and N2 (frames at P1 and P2) and ODD (senders without exactly n).
send() {
	local i a b
	RUN=$((RUN + 1))
	: >"$T/e1"; : >"$T/e2"	# the last ones say "listening" as well
	tcpdump -l -e -nn -i "$P1" -Q in "ether dst $M1" >"$T/1" 2>"$T/e1" & a=$!
	tcpdump -l -e -nn -i "$P2" -Q in "ether dst $M1" >"$T/2" 2>"$T/e2" & b=$!
	TDS="$a $b"
	cap_wait "$T/e1"; cap_wait "$T/e2"
	for i in $(seq 1 $FLOWS); do
		mausezahn "$P3" -c $PER -d 5m -p 64 -a "$(printf "02:79:00:00:%02x:%02x" $RUN "$i")" -b $M1 \
			-A 198.51.100.79 -B $G1 -t udp sp=2000,dp=7779 -q >/dev/null 2>&1
	done
	local now was=x quiet=0	# until nothing has come for 1.2 s: tcpdump may hold a frame back for one
	for _ in $(seq 1 30); do
		now=$(cat "$T/1" "$T/2" | wc -l)
		[ "$now" = "$was" ] && quiet=$((quiet + 1)) || quiet=0
		[ $quiet = 3 ] && break
		was=$now; sleep 0.4
	done
	kill "$a" "$b" 2>/dev/null; wait "$a" "$b" 2>/dev/null
	TDS=
	i=$(printf "02:79:00:00:%02x:" $RUN)
	N1=$(grep -c "$i" "$T/1"); N2=$(grep -c "$i" "$T/2")
	ODD=$(cat "$T/1" "$T/2" | awk -v run="$i" -v flows=$FLOWS -v per="$1" '
		(p = index($0, run)) { n[substr($0, p, 17)]++ }
		END { for (s in n) { seen++; if (n[s] != per) odd++ } print odd + (per ? flows - seen : 0) }')
}

# expect <name> <frames per sender> [<port that must get none>]
expect() {
	local ok=1
	send "$2"
	[ "$ODD" = 0 ] || ok=0
	[ "${3:-}" != "$P1" ] || [ "$N1" = 0 ] || ok=0
	[ "${3:-}" != "$P2" ] || [ "$N2" = 0 ] || ok=0
	if [ $ok = 1 ]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); fi
	printf "%s: %-58s %s=%d %s=%d, want %d in all%s\n" "$([ $ok = 1 ] && echo PASS || echo FAIL)" "$1" \
		"$P1" "$N1" "$P2" "$N2" $((FLOWS * $2)) "$([ "$ODD" = 0 ] || echo ", $ODD of $FLOWS senders wrong")"
}

mdb() {	# add|del <port> <group>
	bridge mdb "$1" dev $BR port "$2" grp "$3" permanent || { echo "ABORT: bridge mdb $1 on $2 failed"; exit 1; }
	sleep 0.5	# the bridge hands it to the driver from a work queue
}
# <member> <far end>: without its link again it could not show a frame the switch still sends there
leave() { ip link set "$1" nomaster; ip link set "$1" up; linked "$1" "$2"; sleep 0.5; }
join() { ip link set "$1" down; ip link set "$1" master $BO; wait_link; }

echo "# lag-multicast on $R1-$P1 / $R2-$P2 / $R3-$P3 ($(uname -r), $(date '+%Y-%m-%d %H:%M:%S'))"

ip link add $BO type bond mode balance-xor xmit_hash_policy layer2+3 miimon 100 ||
	{ echo "ABORT: no bond (kmod-bonding)"; exit 1; }
for p in "$R1" "$R2"; do
	ip link set "$p" down
	ip link set "$p" master $BO 2>>"$T/join" || { echo "ABORT: $p does not join the bond: $(tail -1 "$T/join")"; exit 1; }
done
if [ -z "${NOHW:-}" ] && grep -qi "not supported" "$T/join"; then
	echo "SKIP: the driver leaves this bond to the CPU: $(grep -i "not supported" "$T/join" | head -1 | cut -c1-90)"; exit 0
fi
ip link set $BO up
# Linux follows its own entries only once it knows a querier: be one. It waits one response interval before it counts,
# and takes the interval that is set by then: two commands.
ip link add $BR type bridge vlan_filtering 0 mcast_snooping 1 mcast_query_response_interval 100
ip link set $BR type bridge mcast_querier 1
ip link set $BR up
for p in $BO "$R3"; do
	ip link set $p master $BR || { echo "ABORT: $p does not join the bridge"; exit 1; }
	ip link set $p up
	bridge link set dev $p mcast_flood off 2>"$T/err" || {
		echo "SKIP: $p goes on flooding, and that hides a lost entry: mcast_flood off: $(head -1 "$T/err")"; exit 0; }
done
for p in "$P1" "$P2" "$P3"; do ip link set "$p" up; done
wait_link || { echo "ABORT: no link on one of $R1 $P1 $R2 $P2 $R3 $P3"; exit 1; }

expect "1. no group" 0
mdb add $BO $G1
expect "2. a group on the bond" $PER
[ "$N1" -gt 0 ] && [ "$N2" -gt 0 ] || echo "NOTE: 2. all frames took one member of the bond"

mdb add "$R3" $G1; mdb del "$R3" $G1
expect "3. another port joined the group and left it" $PER

mdb add $BO $G2; mdb del $BO $G2
expect "4. a second group came and went" $PER

ip link set "$P1" down
for _ in $(seq 1 100); do [ "$(cat "/sys/class/net/$R1/bonding_slave/mii_status")" = down ] && break; sleep 0.1; done
sleep 0.5	# the driver takes it out of the LAG
expect "5. no link on $R1" $PER "$P1"
ip link set "$P1" up; wait_link
expect "5b. the link is back" $PER

leave "$R1" "$P1"
expect "6. $R1 left the bond" $PER "$P1"
join "$R1"
expect "6b. $R1 is back" $PER
leave "$R2" "$P2"
expect "6c. $R2 left the bond" $PER "$P2"
join "$R2"
expect "6d. $R2 is back" $PER

mdb del $BO $G1
expect "7. the group is deleted" 0

mdb add $BO $G1
leave "$R1" "$P1"
mdb del $BO $G1
expect "8. deleted while $R1 was out" 0
join "$R1"
expect "8b. $R1 is back, no group" 0
mdb add $BO $G1
expect "8c. entered again" $PER

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
