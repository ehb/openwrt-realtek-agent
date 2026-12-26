#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does "bridge fdb show" list every address the switch has on a port, and each of them once?
#
# The kernel hands out the list in messages of 4 KiB to 32 KiB, for "bridge" the large ones, with several hundred entries. The
# driver is told when a message is full and has to stop there and say so. If it does not, the rest of that port is missing
# and nobody sees an error. A test with 300 addresses on a port may not notice.
#
# Runs ON the switch with three cable loops: R1 <-> P1, R2 <-> P2 and R3 <-> P3. The R ports are in one bridge. What counts
# are the entries of the switch ("self"); static ones only once the driver has confirmed them ("offload").
#   S1  static addresses on R1, asked for that port     S2  the same on R2     S3  both in the list of all ports
#   S4  deleted: none is left
#   L1 to L3  the same with addresses that the switch has learned
#   B1  addresses learned behind a bond of R1 and R2: each once, on a member or on the bond
#   B2  static addresses on the bond
# A driver that lists none of the addresses behind a bond is not wrong (mv88e6xxx leaves them out): that is a NOTE.
# The TIME lines say how long the list takes. "one port" has few entries, so the driver walks through its table once.
#
# Usage: bash fdb-dump.sh <r1> <p1> <r2> <p2> <r3> <p3>
#   STATIC=<n>: static addresses on R1 (default 1000, R2 gets 300)     LEARN=<n>: learned ones per port (default 900)
#   NOHW=1: look at the entries of the bridge instead (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}; R3=${5:-}; P3=${6:-}
if [ -z "$P3" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2> <r3> <p3>"
	echo "  Cable loops required: r1-p1, r2-p2 and r3-p3 (all 6 outside any bridge)"
	exit 2
fi
for cmd in ip bridge awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge or bond"; exit 1; }
done

BR=br_fdd
SINK=02:00:00:00:fd:01	# on R3, so that no frame is flooded
STATIC=${STATIC:-1000}
LEARN=${LEARN:-900}
KIND=self
[ -n "${NOHW:-}" ] && KIND=master
PASS=0
FAIL=0
T=$(mktemp -d); TD=

cleanup() {
	trap "" INT TERM
	[ -n "$TD" ] && kill "$TD" 2>/dev/null
	ip netns del fdd_far 2>/dev/null
	netns_wait "$P1" "$P2" "$P3"
	ip link del fdd_bond 2>/dev/null
	for p in "$R1" "$R2" "$R3"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	for p in "$R1" "$R2"; do ip link set "$p" up 2>/dev/null; done	# a bond leaves its members down
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

# [<port>]: "<address> <port>" for each entry of the kind that counts. With a port, bridge does not print its name
list() {
	bridge fdb show ${1:+dev "$1"} | awk -v kind=$KIND -v dev="${1:-}" '{
		d = dev; hit = 0
		for (i = 2; i <= NF; i++) {if ($i == "dev") d = $(i + 1); if ($i == kind) hit = 1}
		if (hit) print $1, d
	}'
}
# <name> <file with "<address> <port>" for all that are wanted> [any]: compare with $T/got, "any" port will do
check() {
	local r miss twice other all
	r=$(awk -v any="${3:-}" 'FILENAME == ARGV[1] {n[$1]++; d[$1] = $2; next}
		{t++} !($1 in n) {m++; next} n[$1] > 1 {w++; next} any == "" && d[$1] != $2 {o++}
		END {print m + 0, w + 0, o + 0, t + 0}' "$T/got" "$2")
	read -r miss twice other all <<<"$r"
	if [ "$all" -gt 0 ] && [ $((miss + twice + other)) = 0 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-52s %s\n" "$1" "all $all, each once"
	elif [ -n "${3:-}" ] && [ "$miss" = "$all" ]; then
		printf "NOTE: %-52s %s\n" "$1" "the driver lists none of $all"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-52s %s\n" "$1" "of $all: $miss missing, $twice more than once, $other on another port"
	fi
}
# <add|del> <port> <third byte> <n> [<seconds>]: static addresses; those the switch has go to $T/want.<port>
static() {
	local i n=0
	for ((i = 0; i < $4; i++)); do printf "fdb $1 02:00:$3:00:%02x:%02x dev $2 master static\n" $((i / 256)) $((i % 256)); done >"$T/batch"
	bridge -batch "$T/batch" 2>"$T/err" || { echo "ABORT: static addresses: $(head -1 "$T/err")"; exit 1; }
	[ "$1" = add ] || return 0
	# DSA passes them on in the background and marks each one that the driver took
	for _ in $(seq 1 $((5 * ${5:-30}))); do
		bridge fdb show dev "$2" | awk -v pre="02:00:$3:" -v all="${NOHW:-}" -v dev="$2" \
			'index($1, pre) == 1 && / master / && (all != "" || / offload( |$)/) {print $1, dev}' >"$T/want.$2"
		n=$(wc -l <"$T/want.$2")
		[ "$n" -ge "$4" ] && return 0
		sleep 0.2
	done
	echo "      - the switch has $n of $4 static addresses on $2"
}
# <far port> <switch port> <n>: that many frames, each from another address, which go to $T/want.<switch port>
learn() {
	local n
	: >"$T/caperr"	# the last one says "listening" as well
	ip netns exec fdd_far tcpdump -e -l -nn -i "$1" -Q out "udp and ether dst $SINK" >"$T/cap" 2>"$T/caperr" & TD=$!
	cap_wait "$T/caperr"
	ip netns exec fdd_far mausezahn "$1" -q -c "$3" -d 1m -a rand -b $SINK -A 192.0.2.1 -B 192.0.2.2 -t udp "sp=9,dp=9" >/dev/null 2>"$T/err" ||
		{ echo "ABORT: not sent: $(head -1 "$T/err")"; exit 1; }
	sleep 1.2	# tcpdump may hold frames back for a second
	kill "$TD" 2>/dev/null; wait "$TD" 2>/dev/null; TD=
	awk -v dev="$2" '$2 ~ /:/ {print $2, dev}' "$T/cap" >"$T/want.$2"
	n=$(wc -l <"$T/want.$2")
	[ "$n" -ge "$3" ] || { echo "ABORT: $3 frames sent from $1, tcpdump saw $n"; exit 1; }
}
# Addresses on both ports; all of them go to $T/want as well. "-a rand" gives the same ones in each run, so P2 sends twice as
# many and the first half then moves to R1.
learn_both() {
	learn "$P2" "$R2" $((LEARN * 2))
	learn "$P1" "$R1" "$LEARN"
	awk 'FILENAME == ARGV[1] {n[$1]; next} !($1 in n)' "$T/want.$R1" "$T/want.$R2" >"$T/rest"
	mv "$T/rest" "$T/want.$R2"
	cat "$T/want.$R1" "$T/want.$R2" >"$T/want"
}
ms() {	# [dev <port>]: the best of three
	local a b best=
	for _ in 1 2 3; do
		a=${EPOCHREALTIME/[^0-9]/}; bridge fdb show "$@" >/dev/null; b=${EPOCHREALTIME/[^0-9]/}
		[ -z "$best" ] || [ $((b - a)) -lt "$best" ] && best=$((b - a))
	done
	echo $((best / 1000))
}
times() { echo "TIME: $1: all ports $(ms) ms, one port ($R3) $(ms dev "$R3") ms, the command alone $(ms dev lo) ms"; }

echo "# fdb-dump on $R1-$P1 / $R2-$P2 / $R3-$P3 ($(uname -r), $(date '+%F %T'))"
ip link add $BR type bridge vlan_filtering 0 vlan_default_pvid 0 mcast_snooping 0	# or a static address gets a second entry, for VLAN 1
for p in "$R1" "$R2" "$R3"; do ip link set "$p" master $BR; ip link set "$p" up; done
ip link set $BR up
ip netns add fdd_far
ip netns exec fdd_far sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
for p in "$P1" "$P2" "$P3"; do ip link set "$p" netns fdd_far; ip -n fdd_far link set "$p" up; done
need_link "$R1" "$R2" "$R3" "fdd_far:$P1" "fdd_far:$P2" "fdd_far:$P3"
sleep 0.5
bridge fdb add $SINK dev "$R3" master static
times "few addresses"

static add "$R1" 51 "$STATIC"
static add "$R2" 52 300
list "$R1" >"$T/got"; check "S1. static addresses, list of $R1" "$T/want.$R1"
list "$R2" >"$T/got"; check "S2. static addresses, list of $R2" "$T/want.$R2"
cat "$T/want.$R1" "$T/want.$R2" >"$T/want"
list >"$T/got"; check "S3. static addresses, list of all ports" "$T/want"
times "$(wc -l <"$T/want") static addresses"
static del "$R1" 51 "$STATIC"
static del "$R2" 52 300
for _ in $(seq 1 150); do
	list >"$T/got"
	left=$(awk '$1 ~ /^02:00:5[12]:/' "$T/got" | wc -l)
	[ "$left" = 0 ] && break
	sleep 0.2
done
if [ "$left" = 0 ]; then
	PASS=$((PASS + 1)); echo "PASS: S4. deleted: none is left"
else
	FAIL=$((FAIL + 1)); echo "FAIL: S4. deleted: $left are left"
fi

learn_both
list "$R1" >"$T/got"; check "L1. learned addresses, list of $R1" "$T/want.$R1"
list "$R2" >"$T/got"; check "L2. learned addresses, list of $R2" "$T/want.$R2"
list >"$T/got"; check "L3. learned addresses, list of all ports" "$T/want"
times "$(wc -l <"$T/want") learned addresses"

for p in "$R1" "$R2"; do ip link set "$p" nomaster; ip link set "$p" down; done	# a bond takes only ports that are down
if ip link add fdd_bond type bond mode balance-xor miimon 100 xmit_hash_policy layer2+3 2>/dev/null; then
	for p in "$R1" "$R2"; do ip link set "$p" master fdd_bond || { echo "ABORT: $p does not join the bond"; exit 1; }; done
	ip link set fdd_bond master $BR
	for p in "$R1" "$R2" fdd_bond; do ip link set "$p" up; done
	need_link "$R1" "$R2" "$R3" "fdd_far:$P1" "fdd_far:$P2" "fdd_far:$P3"
	for _ in $(seq 1 100); do	# until the bond uses them (miimon 100) and the bridge forwards on it
		[ "$(cat "/sys/class/net/$R1/bonding_slave/mii_status" "/sys/class/net/$R2/bonding_slave/mii_status" \
			"/sys/class/net/fdd_bond/brport/state" 2>/dev/null | tr '\n' ' ')" = "up up 3 " ] && break
		sleep 0.1
	done
	sleep 0.5
	learn_both
	list >"$T/got"; check "B1. learned behind a bond, list of all ports" "$T/want" any
	static add fdd_bond 54 1 3 >/dev/null	# one first: DSA logs an error for each address the driver does not take
	if [ -s "$T/want.fdd_bond" ]; then
		static add fdd_bond 53 "$STATIC"
		list >"$T/got"; check "B2. static on the bond, list of all ports" "$T/want.fdd_bond" any
	else
		echo "SKIP: B2. the driver takes no static addresses on a bond"
	fi
else
	echo "SKIP: B1 and B2, no bond (kmod-bonding)"
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
