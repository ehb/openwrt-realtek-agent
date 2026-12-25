#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# What happens when one bucket of the switch's L2 table overflows? (RTL838x / RTL839x / RTL930x / RTL931x)
#
# The table holds 4 (RTL83xx) or 8 (RTL93xx) addresses per hash value, and a
# small CAM takes a few more. Hosts whose addresses share a bucket beyond that
# are not learnt, and their frames have to be flooded: late, but not lost. The
# driver searches bucket and CAM as well, for every static entry and dump.
# RTL931x learns nothing into the CAM (openwrt/openwrt#27298), so there a full
# bucket is enough.
#
# The addresses are chosen to share a bucket. The hash functions only XOR and
# shift, so MAC addresses that differ by certain patterns always collide. The
# patterns below do so for both algorithms the chip can be set to, and for any
# VID. (Idea: l0rdg3x)
#
# Runs ON the switch with two cable loops: R1 <-> P1 (host A) and R2 <-> P2
# (host B), R1 and R2 in one bridge. COUNT addresses live behind R2.
#
#   1  every address behind R2 gets its frame, learnt or not
#   2  those the switch has learnt are on R2, and there are more of them than fit into the bucket
#   3  all of them move to R1: their frames follow
#   4  a static entry for one more address of the bucket works next to the full bucket
#   5  a port in no bridge gets the frames for more addresses of its own (macvlans) than there is room for, the CAM being full
#   6  such a port comes up, and gets its frames, when there is no room for its own address
#   7  once the addresses are gone, it treats unknown addresses as before
#   8  the same when another port has entered the addresses there was no room for
#   9  after a flush the switch holds none of them
#
# Usage: bash l2-bucket.sh <r1> <p1> <r2> <p2>
#   COUNT=<n>     addresses, up to 110 (default 80: bucket, a CAM of 64 and some more)
#   FAMILY=838x   or 839x, 930x, 931x, if /proc/cpuinfo does not tell
#   NOHW=1        no switch underneath (reference run on veth pairs): 2 and 9 ask the bridge instead
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}
if [ -z "$R1" ] || [ -z "$P1" ] || [ -z "$R2" ] || [ -z "$P2" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2>"
	echo "  Cable loops required: r1-p1 and r2-p2 (all 4 outside any bridge)"
	exit 2
fi
for cmd in ip bridge awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$R1" "$P1" "$R2" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

if [ -z "${FAMILY:-}" ]; then
	case $(sed -n 's/^system type.*RTL\([0-9]*\).*/\1/p' /proc/cpuinfo | head -1) in
	83[38]*|8332*) FAMILY=838x ;;
	839*|835*) FAMILY=839x ;;
	930*) FAMILY=930x ;;
	931*) FAMILY=931x ;;
	*) FAMILY= ;;
	esac
	[ -n "$FAMILY" ] || [ -z "${NOHW:-}" ] || FAMILY=838x
fi
# Any sum (XOR) of these can be added to a MAC address without changing its bucket
case $FAMILY in
838x) WAYS=4; PAT="0x0000208410 0x0000410820 0x0000821040 0x0001042080 0x0002084100 0x0004108200 0x00081efbff" ;;
839x) WAYS=4; PAT="0x0000041041 0x0000082082 0x0000104104 0x0000208208 0x0000410410 0x0000820820 0x0001000001" ;;
930x) WAYS=8; PAT="0x00003fffff 0x0000400001 0x0000800002 0x0001000004 0x0002000008 0x0004000010 0x0008000020" ;;
931x) WAYS=8; PAT="0x0000249249 0x0000492492 0x0000924924 0x0001049048 0x0002092090 0x0004124120 0x0008001009" ;;
*) echo "SKIP: unknown switch, set FAMILY"; exit 0 ;;
esac

COUNT=${COUNT:-80}
[ "$COUNT" -le 110 ] || { echo "ABORT: COUNT goes up to 110"; exit 2; }
PASS=0
FAIL=0
BR=br_l2b
A=02:00:00:00:99:0a
OLD1=$(cat "/sys/class/net/$P1/address"); OLD2=$(cat "/sys/class/net/$P2/address")
T=$(mktemp -d); TD=

cleanup() {
	trap "" INT TERM
	[ -n "$TD" ] && kill "$TD" 2>/dev/null
	for n in l2b_a l2b_b; do ip netns del $n 2>/dev/null || true; done
	netns_wait "$P1" "$P2"
	ip link set "$P1" address "$OLD1" 2>/dev/null || true
	ip link set "$P2" address "$OLD2" 2>/dev/null || true
	for p in "$R1" "$R2"; do ip link set "$p" nomaster 2>/dev/null || true; done
	ip link del $BR 2>/dev/null || true
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s %s\n" "$1" "$3"
	fi
}

mac() {	# <0..127>: the address with this number
	local m=$((0x020000001000)) i=0 p
	for p in $PAT; do [ $((($1 >> i) & 1)) -eq 1 ] && m=$((m ^ p)); i=$((i + 1)); done
	printf "%02x:%02x:%02x:%02x:%02x:%02x\n" $((m >> 40 & 255)) $((m >> 32 & 255)) $((m >> 24 & 255)) $((m >> 16 & 255)) $((m >> 8 & 255)) $((m & 255))
}
for i in $(seq 0 $((COUNT - 1))); do mac "$i"; done >"$T/macs"
[ "$(sort -u "$T/macs" | wc -l)" -eq "$COUNT" ] || { echo "ABORT: the addresses are not all different"; exit 1; }
EXTRA=$(mac "$COUNT")

frame() { ip netns exec "$1" mausezahn "$2" -q -c 1 "$4 $3 88:b5 4c:32:42" >/dev/null 2>&1 || echo x >>"$T/failed"; }	# <ns> <port> <source> <destination>
tx() { ip netns exec "$1" cat "/sys/class/net/$2/statistics/tx_packets"; }
speak() {	# <ns> <port>: every address sends once
	ip netns exec "$1" sh -c '
		dev=$1; macs=$2; failed=$3
		while read -r m; do
			mausezahn "$dev" -q -c 1 "ff:ff:ff:ff:ff:ff $m 88:b5 4c:32:42" >/dev/null 2>&1 || echo x >>"$failed"
		done <"$macs"
	' _ "$2" "$T/macs" "$T/failed"
	sleep 0.15
}

deliver() {	# <sender ns> <port> <receiver ns> <port>: a frame to each address; sets GOT (addresses served), DUP and SENT
	local s
	: >"$T/err"
	ip netns exec "$3" tcpdump -l -n -e -i "$4" -Q in "ether proto 0x88b5 and not ether broadcast" >"$T/cap" 2>"$T/err" & TD=$!
	cap_wait "$T/err" || { echo "ABORT: no capture: $(head -1 "$T/err")"; exit 1; }
	s=$(tx "$1" "$2")
	ip netns exec "$1" sh -c '
		dev=$1; src=$2; macs=$3; failed=$4
		while read -r m; do
			mausezahn "$dev" -q -c 1 "$m $src 88:b5 4c:32:42" >/dev/null 2>&1 || echo x >>"$failed"
		done <"$macs"
	' _ "$2" "$A" "$T/macs" "$T/failed"
	sleep 0.25
	# RTL931x reads its counters every 3 s
	for _ in $(seq 1 25); do SENT=$(($(tx "$1" "$2") - s)); [ "$SENT" -ge "$(wc -l <"$T/macs")" ] && break; sleep 0.2; done
	kill "$TD" 2>/dev/null; wait "$TD" 2>/dev/null; TD=
	awk '{for (i = 1; i < NF; i++) if ($i == ">") {d = $(i + 1); sub(/,$/, "", d); print d}}' "$T/cap" >"$T/dst"
	GOT=$(sort -u "$T/dst" | grep -c -x -F -f "$T/macs"); DUP=$(($(wc -l <"$T/dst") - $(sort -u "$T/dst" | wc -l)))
}
held() {	# <port>: how many of the addresses the switch (with NOHW the bridge) holds there
	if [ -n "${NOHW:-}" ]; then bridge fdb show dev "$1" | grep -v self; else bridge fdb show dev "$1" | grep self; fi |
		cut -d" " -f1 | sort -u | grep -c -x -F -f "$T/macs"
}

echo "# l2-bucket on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T')), RTL$FAMILY, $COUNT addresses in a bucket of $WAYS"
: >"$T/failed"
ip link add $BR type bridge vlan_filtering 0 mcast_snooping 0 ageing_time 30000
for p in "$R1" "$R2"; do ip link set "$p" master $BR; ip link set "$p" up; done
ip link set $BR up
for x in "l2b_a $P1 $A" "l2b_b $P2 02:00:00:00:99:0b"; do
	# shellcheck disable=SC2086
	set -- $x
	ip netns add "$1"; ip link set "$2" netns "$1"
	ip netns exec "$1" sh -c 'echo 1 > /proc/sys/net/ipv6/conf/all/disable_ipv6; echo 1 > /proc/sys/net/ipv6/conf/default/disable_ipv6'
	ip -n "$1" link set "$2" down; ip -n "$1" link set "$2" address "$3"; ip -n "$1" link set "$2" up
done
need_link "$R1" "$R2" "l2b_a:$P1" "l2b_b:$P2"
sleep 0.3

speak l2b_b "$P2"
deliver l2b_a "$P1" l2b_b "$P2"
[ "$GOT" -eq "$COUNT" ] && [ "$DUP" -eq 0 ] && [ "$SENT" -ge "$COUNT" ] && ok=1 || ok=0
check "1. every address gets its frame" $ok "got=$GOT/$COUNT twice=$DUP sent=$SENT"

h=$(held "$R2"); o=$(held "$R1")
least=$((WAYS + 1)); what="more than the bucket takes"
[ "$FAMILY" = 931x ] && { least=$WAYS; what="as many as the bucket takes"; }
[ "$h" -ge "$least" ] && [ "$o" -eq 0 ] && ok=1 || ok=0
check "2. learnt on $R2, $what" $ok "$R2=$h $R1=$o (want at least $least, 0)"
# rtl_otto shows where the entries are: they have to share a bucket, or this test tests nothing
F=/sys/kernel/debug/realtek_otto_fdb/fdb
if [ -r $F ] && [ -z "${NOHW:-}" ]; then
	# an entry takes several lines, its place in the table stands in the first
	awk '/^(Hash table|CAM)/ {if (r) print r; r = ""} {r = r " " $0} END {if (r) print r}' $F | grep -i -F -f "$T/macs" >"$T/fdb"
	b=$(sed -n 's/.*Hash table bucket \([0-9]*\).*/\1/p' "$T/fdb" | sort -u | wc -l)
	echo "NOTE: 2. $(grep -c 'Hash table' "$T/fdb") in the hash table in $b bucket(s) of $WAYS, $(grep -c CAM "$T/fdb") in the CAM"
	[ "$(grep -c 'Hash table' "$T/fdb")" -le $((WAYS * 2)) ] || { echo "ABORT: the addresses do not share a bucket"; exit 1; }
fi

speak l2b_a "$P1"
deliver l2b_b "$P2" l2b_a "$P1"
o=$(held "$R2")
[ "$GOT" -eq "$COUNT" ] && [ "$DUP" -eq 0 ] && [ "$SENT" -ge "$COUNT" ] && [ "$o" -eq 0 ] && ok=1 || ok=0
check "3. all move to $R1, their frames follow" $ok "got=$GOT/$COUNT twice=$DUP sent=$SENT still on $R2=$o"

# Taking a static entry is up to the driver where bucket and CAM are full. If it says yes, it has to hold.
if bridge fdb add "$EXTRA" dev "$R2" master static 2>"$T/err"; then
	sleep 0.4
	echo "$EXTRA" >"$T/one"; mv "$T/macs" "$T/all"; mv "$T/one" "$T/macs"
	deliver l2b_a "$P1" l2b_b "$P2"; h=$(held "$R2")
	mv "$T/all" "$T/macs"
	bridge fdb del "$EXTRA" dev "$R2" master 2>/dev/null
	[ "$GOT" -eq 1 ] && [ "$SENT" -ge 1 ] && ok=1 || ok=0
	check "4. a static entry for one more address" $ok "got=$GOT/1 sent=$SENT"
	[ "$h" -ge 1 ] || echo "NOTE: 4. the switch does not show the entry: no room, its frames are flooded"
else
	echo "SKIP: 4. a static entry for one more address: $(head -1 "$T/err")"
fi

# A port in no bridge has its addresses in the table as well, in another VID and so in another bucket. With the CAM still
# full of the addresses on $R1, that bucket takes $WAYS. What finds no room has to reach the port some other way
own() { mac $((COUNT + 1 + $1)); }	# <number>: an address nothing has used so far
rx() { ip netns exec l2b_b cat "/sys/class/net/$1/statistics/rx_packets"; }	# <macvlan>
heard() {	# <address>: frames to it that reach the CPU through P2. The counters of a port are those of the switch, and a
	# promiscuous capture would make the driver trap everything
	: >"$T/err"
	ip netns exec l2b_b tcpdump -p -l -n -e -i "$P2" -Q in "ether proto 0x88b5 and ether dst $1" >"$T/heard" 2>"$T/err" & TD=$!
	cap_wait "$T/err" || true
	frame l2b_a "$P1" $A "$1"; sleep 0.25
	kill "$TD" 2>/dev/null; wait "$TD" 2>/dev/null; TD=
	grep -c "$1" "$T/heard"
}
stray() { [ "$(heard "$(own 16)")" -gt 0 ] && echo yes || echo no; }	# and those to an address the port does not have
if ! ip -n l2b_b link add mv0 link "$P2" type macvlan mode private 2>"$T/err"; then
	echo "SKIP: 5. to 8. more addresses of a standalone port: no macvlan (kmod-macvlan): $(head -1 "$T/err")"
else
	ip -n l2b_b link del mv0
	before=$(stray)
	for i in $(seq 0 $((WAYS + 1))); do
		ip -n l2b_b link add mv$i link "$P2" address "$(own "$i")" type macvlan mode private && ip -n l2b_b link set mv$i up
	done
	sleep 0.3
	for i in $(seq 0 $((WAYS + 1))); do rx mv$i; done >"$T/rx0"
	for i in $(seq 0 $((WAYS + 1))); do frame l2b_a "$P1" $A "$(own "$i")"; done
	sleep 0.25
	for i in $(seq 0 $((WAYS + 1))); do rx mv$i; done >"$T/rx1"
	n=$(awk 'NR == FNR {a[FNR] = $1; next} $1 > a[FNR] {n++} END {print n + 0}' "$T/rx0" "$T/rx1")
	[ "$n" -eq $((WAYS + 2)) ] && ok=1 || ok=0
	check "5. more addresses of a standalone port than fit" $ok "got=$n/$((WAYS + 2))"

	ip -n l2b_b link set "$P2" down; ip -n l2b_b link set "$P2" address "$(own $((WAYS + 2)))"
	ip -n l2b_b link set "$P2" up 2>"$T/err" && up=yes || up="no ($(head -1 "$T/err"))"
	[ "$up" = yes ] && linked "$R2" "l2b_b:$P2"
	sleep 0.3
	n=$(heard "$(own $((WAYS + 2)))")
	[ "$up" = yes ] && [ "$n" -ge 1 ] && ok=1 || ok=0
	check "6. a standalone port without room for its own address" $ok "up=$up got=$n/1"

	for i in $(seq 0 $((WAYS + 1))); do ip -n l2b_b link del mv$i 2>/dev/null; done
	ip -n l2b_b link set "$P2" down; ip -n l2b_b link set "$P2" address 02:00:00:00:99:0b; ip -n l2b_b link set "$P2" up
	linked "$R2" "l2b_b:$P2"
	sleep 0.3
	after=$(stray)
	[ "$before" = "$after" ] && ok=1 || ok=0
	check "7. unknown addresses are treated as before" $ok "to the CPU: before=$before after=$after"

	# Again two addresses of P2 without room. Two others go, and P1 enters the two: in the table they serve both ports
	for i in $(seq 0 $((WAYS + 1))); do
		ip -n l2b_b link add mv$i link "$P2" address "$(own "$i")" type macvlan mode private && ip -n l2b_b link set mv$i up
	done
	sleep 0.3; short=$(stray)
	for i in 0 1; do ip -n l2b_b link del mv$i; done
	for i in $WAYS $((WAYS + 1)); do
		ip -n l2b_a link add mv$i link "$P1" address "$(own "$i")" type macvlan mode private && ip -n l2b_a link set mv$i up
	done
	sleep 0.3; after=$(stray); n=0
	for i in $WAYS $((WAYS + 1)); do [ "$(heard "$(own "$i")")" -ge 1 ] && n=$((n + 1)); done
	[ "$before" = "$after" ] && [ $n -eq 2 ] && ok=1 || ok=0
	check "8. the same once another port has entered the missing ones" $ok "to the CPU: before=$before missing=$short after=$after, got=$n/2"
	for i in $(seq 0 $((WAYS + 1))); do ip -n l2b_a link del mv$i 2>/dev/null; ip -n l2b_b link del mv$i 2>/dev/null; done
fi

# DSA flushes a port when it stops learning
bridge link set dev "$R1" learning off; bridge link set dev "$R2" learning off; sleep 2
[ -n "${NOHW:-}" ] && bridge fdb flush dev $BR 2>/dev/null
h=$(($(held "$R1") + $(held "$R2")))
[ "$h" -eq 0 ] && ok=1 || ok=0
check "9. gone after a flush" $ok "left=$h"

[ -s "$T/failed" ] && { echo "ABORT: $(wc -l <"$T/failed") frames were not sent, the result above does not count"; FAIL=$((FAIL + 1)); }
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
