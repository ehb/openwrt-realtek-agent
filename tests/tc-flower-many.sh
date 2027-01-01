#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Do many offloaded tc flower rules on one port still do what tc says?
#
# tc lets the first rule by pref that matches a frame decide. A driver has to keep that order in its table while rules come
# and go in any order, and has to refuse a rule it cannot place. All rules here have skip_sw, so only the switch can act.
#
# Runs ON the switch with two cable loops: H1 <-> S1 and S2 <-> H2. S1 and S2 are in one bridge, the rules are on S1.
#   F1  one drop rule per address, each before all others (as tc does without a pref), until the driver refuses: every
#       rule that was taken drops, and an address without a rule gets through
#   F2  every other rule is deleted: only its address gets through again
#   F3  the deleted ones are added again, in between the others: they fit, and all drop
#   F4  the rule of one address drops without a gap while all others are deleted
#   F5  all deleted: nothing is left in the table
#   O1  prefixes of different length that overlap, drop and trap, added in random order: each address is treated as the
#       first rule by pref says                       O2  the same after some were deleted and others added
#   O3  all deleted again
#   X1  rules that need different templates on one port, IPv4 and IPv6 addresses around one for all frames: all are
#       taken, and the one for all frames keeps the last from acting    X2  without it, that last one acts
#   S1  a rule that lets a frame through, 128 others that fill a block, then one that drops the same frame: it arrives
#   S2  the first drops, the later one traps, redirects or copies: it does not     S3  the first lets through, the later one
#       redirects or copies: it arrives once     S4  as S1 and S2, the later one matches the destination only
#   S5  the later ones have counted nothing
#   P1  as O1 with IPv6: rules for the destination, and for both addresses, for which a switch needs two entries that act as
#       one; some of those have another source and must do nothing     P2  some deleted, others added     P3  all deleted
#   P4  a rule drops without a gap while rules with both addresses, for another source, come and go before it
#
# Usage: bash tc-flower-many.sh <h1> <s1> <s2> <h2>
#   MAX=<n>: stop F1 there (default 1100)     SEED=<n>: another random order for O1 and O2 (default 1)
#   NOHW=1: rules without skip_sw (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

H1=${1:-}; S1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$H1" ] || [ -z "$S1" ] || [ -z "$S2" ] || [ -z "$H2" ]; then
	echo "Usage: $0 <h1> <s1> <s2> <h2>"
	echo "  Cable loops required: h1-s1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
for cmd in ip bridge tc awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$H1" "$S1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_tcm
MAX=${MAX:-1100}
RANDOM=${SEED:-1}
SW=skip_sw; THROUGH=trap	# trap: the CPU forwards the frame, so it arrives; in software trap means drop
[ -n "${NOHW:-}" ] && { SW=; THROUGH=ok; }
PASS=0
FAIL=0
T=$(mktemp -d); TD=; MZ=
M1=02:00:00:00:0d:01; M2=02:00:00:00:0d:02
H1MAC=$(cat "/sys/class/net/$H1/address")

cleanup() {
	trap "" INT TERM
	for i in $TD $MZ; do kill "$i" 2>/dev/null; done
	tc qdisc del dev "$S1" clsact 2>/dev/null
	for n in tcm_1 tcm_2; do ip netns del $n 2>/dev/null; done
	netns_wait "$H1" "$H2"
	ip link set "$H1" address "$H1MAC" 2>/dev/null
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

addr() { echo "198.18.$(($1 / 256)).$(($1 % 256))"; }	# <number>
# <first> <last> [6]: one frame to each address from H1. The numbers that arrive at H2, sorted, go to $T/got, one line per copy
probe() {
	: >"$T/caperr"	# the last one says "listening" as well
	ip netns exec tcm_2 tcpdump -l -nn -i "$H2" -Q in "udp dst port 9 and ether src $M1" >"$T/cap" 2>"$T/caperr" & TD=$!
	cap_wait "$T/caperr"
	# not with mausezahn: on big-endian CPUs it sends the addresses of a range with their bytes reversed
	ip netns exec tcm_1 bash -c 'for ((i = $1; i <= $2; i++)); do
			a=198.18.$((i / 256)).$((i % 256)); [ -z "$3" ] || printf -v a "2001:db8:2::%x" $i
			echo >"/dev/udp/$a/9" || exit 1
		done' - "$1" "$2" "${3:-}" 2>"$T/err" || { echo "ABORT: not sent: $(head -1 "$T/err")"; exit 1; }
	quiet=0; was=x	# until nothing has come for 0.6 s: the CPU may still have frames to forward
	for _ in $(seq 1 30); do
		now=$(wc -l <"$T/cap")
		[ "$now" = "$was" ] && quiet=$((quiet + 1)) || quiet=0
		[ $quiet = 2 ] && break
		was=$now; sleep 0.3
	done
	cap_end "$TD" "$T/caperr"; TD=
	awk '{for (i = 1; i < NF; i++) if ($i == ">") {split($(i + 1), a, ".")
			if (a[1] == 198) print a[3] * 256 + a[4]
			else if (sub(/^2001:db8:2::/, "", a[1])) {
				n = 0; for (k = 1; k <= length(a[1]); k++) n = n * 16 + index("0123456789abcdef", substr(a[1], k, 1)) - 1
				print n}}}' "$T/cap" | sort -n >"$T/got"
}
# <name> <what>: compare $T/got with $T/want, which holds "<number> <0 or 1 for lost or arrives>"
compare() {
	local r
	r=$(awk 'FILENAME == ARGV[1] {n[$1]++; next}
		{t++; g = n[$1] + 0; if (g == $2) next; bad++; if (bad <= 5) l = l " " $1 (g > $2 ? ($2 ? " twice" : " got through") : " lost")}
		END {print bad + 0, t + 0, l}' "$T/got" "$T/want")
	if [ "${r%% *}" = 0 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "$1" "$2"
	else
		# shellcheck disable=SC2086
		set -- "$1" "$2" $r
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "$1" "$2; $3 of $4 addresses wrong:"
		shift 4; echo "      - $*"
	fi
}
batch() { tc -force -batch "$T/batch" >/dev/null 2>"$T/err"; }
taken() { tc filter show dev "$S1" ingress | awk '/ handle / {for (i = 1; i < NF; i++) if ($i == "pref") print $(i + 1)}' | sort -n; }

echo "# tc-flower-many on $H1-$S1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
ip link add $BR type bridge vlan_filtering 1 mcast_snooping 0
for p in "$S1" "$S2"; do ip link set "$p" master $BR; ip link set "$p" up; done
ip link set $BR up
for n in 1 2; do
	d=$H1; [ $n = 2 ] && d=$H2
	ip netns add tcm_$n; ip link set "$d" netns tcm_$n
	ip netns exec tcm_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n tcm_$n link set "$d" up
done
# From H1 all addresses are behind one router, whose MAC the bridge has on S2
ip -n tcm_1 link set "$H1" address $M1
ip -n tcm_1 addr add 192.0.2.1/24 dev "$H1"
ip -n tcm_1 neigh add 192.0.2.254 lladdr $M2 dev "$H1" nud permanent
ip -n tcm_1 route add 198.18.0.0/15 via 192.0.2.254 || { echo "ABORT: no route in the namespace"; exit 1; }
need_link "$S1" "$S2" "tcm_1:$H1" "tcm_2:$H2"
sleep 0.2
bridge fdb add $M2 dev "$S2" master static vlan 1
tc qdisc add dev "$S1" clsact || { echo "ABORT: no clsact (kmod-sched)"; exit 1; }
# shellcheck disable=SC2086
if ! tc filter add dev "$S1" ingress pref 1 protocol ip flower $SW dst_ip 198.18.0.1 action drop 2>"$T/err"; then
	echo "SKIP: the driver takes no flower rule: $(head -1 "$T/err")"; exit 0
fi
tc filter del dev "$S1" ingress pref 1
n=$((MAX + 96))	# all that F uses
probe 1 $n; seq 1 $n | sed 's/$/ 1/' >"$T/want"
compare "control: no rules" "$n addresses"
[ $FAIL = 0 ] || { echo "SUMMARY: PASS=$PASS FAIL=$FAIL"; exit 1; }
# Where a trapped frame is lost on its way through the CPU (RTL93xx without openwrt#27863), the cases that let frames through
# with a trap say nothing about the order of the rules
LOST=
if tc filter add dev "$S1" ingress pref 1 protocol ip flower $SW dst_ip "$(addr 0)/29" action $THROUGH 2>/dev/null; then
	probe 1 7; [ -s "$T/got" ] || LOST=1
	tc filter del dev "$S1" ingress pref 1
fi
untold() { [ -n "$LOST" ] && echo "SKIP: $1. a frame that a rule sends to the CPU does not reach the other port, see tc-flower A2"; }

# --- F: address i has the rule with pref 5000 - i, so that every new rule goes before the others. With both addresses, as
# on some chips such a rule fits half of the blocks only, and one with a single address all of them ---
fill() {	# <first> <last> <step>
	for i in $(seq "$1" "$3" "$2"); do
		echo "filter add dev $S1 ingress pref $((5000 - i)) handle 1 protocol ip flower $SW src_ip 192.0.2.1 dst_ip 198.18.$((i / 256)).$((i % 256)) action drop"
	done >"$T/batch"
	batch
}
want() {	# <last address>: those with a rule are lost
	taken | awk -v last="$1" '{r[5000 - $1] = 1} END {for (i = 1; i <= last; i++) print i, r[i] ? 0 : 1}' >"$T/want"
}
n=0; t0=$(cut -d. -f1 /proc/uptime)
while [ $n -lt "$MAX" ]; do
	fill $((n + 1)) $((n + 64)) 1; n=$((n + 64))
	[ "$(taken | wc -l)" -lt $n ] && break
done
have=$(taken | wc -l)
why="MAX"; [ "$have" -lt $n ] && why=$(grep -v '^We have an error\|^Command failed' "$T/err" | head -1 | cut -c1-90)
echo "NOTE: F1. $have rules on one port in $(($(cut -d. -f1 /proc/uptime) - t0)) s, then: $why"
probe 1 $((n + 32)); want $((n + 32))
compare "F1. every rule drops its address, and no other" "$have rules"

last=$(taken | awk 'NR == 1 {print 5000 - $1}')
all=$((last + 32))	# the last 32 never had a rule: they have to arrive every time
taken | awk -v d="$S1" 'NR % 2 {print "filter del dev " d " ingress pref " $1}' >"$T/batch"
gone=$(wc -l <"$T/batch"); batch
left=$(taken | wc -l)
probe 1 $all; want $all
compare "F2. every other rule deleted" "$left left of $have"
[ $((left + gone)) = "$have" ] || echo "NOTE: F2. $gone rules to delete, but $left of $have are left"

fill 1 "$last" 1	# those that are still there are refused by tc itself
again=$(taken | wc -l)
probe 1 $all; want $all
compare "F3. added again between the others" "$again of $have"
if [ "$again" -lt "$have" ]; then
	FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "F3. the entries of deleted rules are free again" "only $again of $have fit"
fi

# Address 1 has the rule with the last pref. Frames to it all the time, and none may get through.
sent() { ip netns exec tcm_1 cat "/sys/class/net/$H1/statistics/tx_packets"; }
taken | awk -v d="$S1" '$1 != 4999 {print "filter del dev " d " ingress pref " $1}' >"$T/batch"
: >"$T/caperr"	# the last one says "listening" as well
ip netns exec tcm_2 tcpdump -l -nn -i "$H2" -Q in "udp dst port 9 and dst 198.18.0.1" >"$T/cap" 2>"$T/caperr" & TD=$!
cap_wait "$T/caperr"
ip netns exec tcm_1 mausezahn "$H1" -q -c 0 -p 1000 -a $M1 -b $M2 -A 192.0.2.1 -B 198.18.0.1 -t udp "sp=2000,dp=9" >/dev/null 2>&1 & MZ=$!
sleep 0.3; s0=$(sent); batch
for _ in $(seq 1 25); do s=$(($(sent) - s0)); [ "$s" -gt 0 ] && break; sleep 0.2; done	# RTL931x reads its counters every 3 s
kill "$MZ" 2>/dev/null; wait "$MZ" 2>/dev/null; MZ=
sleep 0.2; cap_end "$TD" "$T/caperr"; TD=
got=$(grep -c "> 198.18.0.1.9" "$T/cap"); left=$(taken | wc -l)
what="$got of $s frames got through while $(wc -l <"$T/batch") rules went"
if [ "$got" = 0 ] && [ "$s" -gt 0 ] && [ "$left" = 1 ]; then
	PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "F4. one rule drops while all others are deleted" "$what"
else
	FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "F4. one rule drops while all others are deleted" "$what, $left left"
fi

tc filter del dev "$S1" ingress
probe 1 $all; want $all
compare "F5. all deleted" "$all addresses"

# --- O: prefixes that overlap in 198.18.128.0/26, each pref once, in random order ---
B=$((128 * 256))
add_random() {	# <number of rules>: appends "<pref> <first address> <count> <1 for through>" to $T/rules
	for _ in $(seq 1 "$1"); do
		pref=$((RANDOM % 4000 + 1))
		grep -q "^$pref " "$T/rules" && continue
		len=$((28 + RANDOM % 5)); size=$((1 << (32 - len)))
		first=$((RANDOM % 64 / size * size)); act=drop; go=0
		[ $((RANDOM % 2)) = 1 ] && { act=$THROUGH; go=1; }
		echo "$pref $first $size $go" >>"$T/rules"
		echo "filter add dev $S1 ingress pref $pref handle 1 protocol ip flower $SW dst_ip $(addr $((B + first)))/$len action $act"
	done >"$T/batch"
	batch
}
decide() {	# the first of the rules on stdin that matches decides about each address, of those the driver took
	awk -v b=$B 'FILENAME == ARGV[1] {hw[$1] = 1; next}
		$1 in hw {for (i = $2; i < $2 + $3; i++) if (!(i in go)) go[i] = $4}
		END {for (i = 0; i < 64; i++) print b + i, (i in go) ? go[i] : 1}' "$T/taken" -
}
model() {	# what tc says about each address, and for how many it matters that pref decides and not the order of adding
	taken >"$T/taken"
	sort -n "$T/rules" | decide >"$T/want"
	decide <"$T/rules" >"$T/added"
	what="$(wc -l <"$T/taken") of $(wc -l <"$T/rules") taken, order matters for $(diff "$T/want" "$T/added" | grep -c '^<')"
}
: >"$T/rules"
add_random 60; model; probe $B $((B + 63))
untold O1 || compare "O1. overlapping rules in random order" "$what"

awk -v d="$S1" 'NR % 3 == 0 {print "filter del dev " d " ingress pref " $1}' "$T/taken" >"$T/batch"; batch
taken >"$T/taken"; awk 'FILENAME == ARGV[1] {hw[$1] = 1; next} $1 in hw' "$T/taken" "$T/rules" >"$T/r2"; mv "$T/r2" "$T/rules"
add_random 30; model; probe $B $((B + 63))
untold O2 || compare "O2. some deleted, others added" "$what"

tc filter del dev "$S1" ingress; : >"$T/rules"; model; probe $B $((B + 63))
compare "O3. all deleted" "64 addresses"

# --- X: a chip has the templates for IPv4 and for IPv6 addresses in different blocks, and may hit one rule in each ---
cat >"$T/batch" <<EOF
filter add dev $S1 ingress pref 10 handle 1 protocol ip flower $SW src_ip 192.0.2.1 dst_ip $(addr 1) action drop
filter add dev $S1 ingress pref 20 handle 1 protocol ipv6 flower $SW src_ip 2001:db8::1 action drop
filter add dev $S1 ingress pref 30 handle 1 protocol all flower $SW src_mac $M1 action $THROUGH
filter add dev $S1 ingress pref 40 handle 1 protocol ip flower $SW src_ip 192.0.2.1 dst_ip $(addr 2) action drop
EOF
batch; have=$(taken | wc -l)
if [ "$have" = 4 ]; then
	probe 1 32; seq 1 32 | awk '{print $1, $1 == 1 ? 0 : 1}' >"$T/want"
	untold X1 || compare "X1. IPv4, IPv6, all frames, IPv4" "all 4 rules taken"
	tc filter del dev "$S1" ingress pref 30
	probe 1 32; seq 1 32 | awk '{print $1, $1 <= 2 ? 0 : 1}' >"$T/want"
	compare "X2. the one for all frames deleted" "32 addresses"
else
	FAIL=$((FAIL + 1))
	printf "FAIL: %-58s  %s\n" "X1. IPv4, IPv6, all frames, IPv4" "only $have of 4 rules taken: $(grep -v '^We have an error\|^Command failed' "$T/err" | head -1 | cut -c1-90)"
fi

# --- S: the first rules and 128 others fill a block, so that a later rule for the same frame goes to another one. The first
# still decides alone. Per address: <number>|<case>|<the first action>|<the keys of the later one>|<its action> ---
tc filter del dev "$S1" ingress
R="mirred egress redirect dev $S2"; C="mirred egress mirror dev $S2"; SRC="src_ip 192.0.2.1"
cat >"$T/pairs" <<EOF
1|S1|$THROUGH|$SRC|drop
2|S2|drop|$SRC|$THROUGH
3|S2|drop|$SRC|$R
4|S2|drop|$SRC|$C
5|S3|$THROUGH|$SRC|$R
6|S3|$THROUGH|$SRC|$C
7|S4|$THROUGH||drop
8|S4|drop||$THROUGH
EOF
rule() { echo "filter add dev $S1 ingress pref $1 handle 1 protocol ip flower $SW $2 dst_ip $(addr "$3") action $4"; }
{
	while IFS='|' read -r i _ a _ _; do rule $((10 + i)) "$SRC" "$i" "$a"; done <"$T/pairs"
	for i in $(seq 1 128); do rule $((1000 + i)) "$SRC" $((4096 + i)) drop; done
	while IFS='|' read -r i _ _ k b; do rule $((3000 + i)) "$k" "$i" "$b"; done <"$T/pairs"
} >"$T/batch"
batch; taken >"$T/taken"
why=$(grep -v '^We have an error\|^Command failed' "$T/err" | head -1 | cut -c1-90)
probe 1 8
split() {	# <case> <name>: the pairs of which the driver took both
	awk -F'|' -v g="$1" 'FILENAME == ARGV[1] {hw[$1] = 1; next}
		$2 == g && (10 + $1) in hw && (3000 + $1) in hw {print $1, $3 == "drop" ? 0 : 1}' "$T/taken" "$T/pairs" >"$T/want"
	if [ -s "$T/want" ]; then
		compare "$1. $2" "$(wc -l <"$T/want") pairs, $(wc -l <"$T/taken") rules"
	else
		echo "SKIP: $1. the driver takes $(wc -l <"$T/taken") of these rules and no such pair: $why"
	fi
}
untold S1 || split S1 "the first lets through, a later one drops"
split S2 "the first drops, a later one traps, redirects or copies"
untold S3 || split S3 "the first lets through, a later one redirects or copies"
untold S4 || split S4 "as S1 and S2, the later one with the destination only"
# How many of the first and of the later rules have counted, and the addresses of the latter
read -r a b l < <(tc -s filter show dev "$S1" ingress | awk '
	/ handle / {p = 0; for (i = 1; i < NF; i++) if ($i == "pref") p = $(i + 1)}
	$1 == "Sent" && $3 == "bytes" && $4 > 0 && !(p in seen) {seen[p] = 1; if (p < 1000) a++; else if (p > 3000) {b++; l = l " " p - 3000}}
	END {print a + 0, b + 0, l}')
if ! awk '$1 > 3000 {f = 1} END {exit !f}' "$T/taken"; then
	echo "SKIP: S5. no later rule was taken"
elif [ "$a" -gt 0 ] && [ "$b" = 0 ]; then
	PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "S5. only the first rule counts the frame" "$a of the first have"
else
	FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "S5. only the first rule counts the frame" "$a of the first have, and $b later ones, of address $l"
fi

# --- P: IPv6 prefixes that overlap in 2001:db8:2::/122, for a third of the rules also the source, for another third one that
# no frame has. "<pref> <first address> <count, 0 if it matches nothing> <1 for through>" ---
tc filter del dev "$S1" ingress
ip netns exec tcm_1 sysctl -qw "net.ipv6.conf.$H1.disable_ipv6=0"
ip -n tcm_1 addr add 2001:db8:1::1/64 dev "$H1" nodad
ip -n tcm_1 neigh add 2001:db8:1::fe lladdr $M2 dev "$H1" nud permanent
ip -n tcm_1 route add 2001:db8:2::/64 via 2001:db8:1::fe || { echo "ABORT: no IPv6 route in the namespace"; exit 1; }
B=0
add_random6() {	# <number of rules>
	for i in $(seq 1 "$1"); do
		pref=$((RANDOM % 4000 + 1))
		grep -q "^$pref " "$T/rules" && continue
		len=$((124 + RANDOM % 5)); size=$((1 << (128 - len)))
		first=$((RANDOM % 64 / size * size)); act=drop; go=0
		[ $((RANDOM % 2)) = 1 ] && { act=$THROUGH; go=1; }
		case $((i % 3)) in
		0) src= ;;
		1) src="src_ip 2001:db8:1::1" ;;
		2) src="src_ip 2001:db8:1::2" size=0 ;;
		esac
		echo "$pref $first $size $go" >>"$T/rules"
		[ -z "$src" ] || echo "$pref" >>"$T/both"
		echo "filter add dev $S1 ingress pref $pref handle 1 protocol ipv6 flower $SW $src dst_ip 2001:db8:2::$(printf %x $first)/$len action $act"
	done >"$T/batch"
	batch
}
: >"$T/rules"; : >"$T/both"
probe 0 63 6; model; compare "P. control: no IPv6 rules" "64 addresses"
add_random6 60; model; probe 0 63 6
both=$(sort -n "$T/both" | awk 'FILENAME == ARGV[1] {hw[$1] = 1; next} $1 in hw' "$T/taken" - | wc -l)
if [ "$both" = 0 ]; then
	echo "SKIP: P. the driver takes no rule with both IPv6 addresses: $(grep -v '^We have an error\|^Command failed' "$T/err" | head -1 | cut -c1-90)"
else
	untold P1 || compare "P1. overlapping IPv6 rules in random order" "$what, $both with both addresses"
	awk -v d="$S1" 'NR % 3 == 0 {print "filter del dev " d " ingress pref " $1}' "$T/taken" >"$T/batch"; batch
	taken >"$T/taken"; awk 'FILENAME == ARGV[1] {hw[$1] = 1; next} $1 in hw' "$T/taken" "$T/rules" >"$T/r2"; mv "$T/r2" "$T/rules"
	add_random6 30; model; probe 0 63 6
	untold P2 || compare "P2. some deleted, others added" "$what"
	tc filter del dev "$S1" ingress; : >"$T/rules"; model; probe 0 63 6
	compare "P3. all deleted" "64 addresses"

	# shellcheck disable=SC2086
	tc filter add dev "$S1" ingress pref 4000 handle 1 protocol ipv6 flower $SW dst_ip 2001:db8:2::1 action drop
	for i in $(seq 1 40); do
		echo "filter add dev $S1 ingress pref $((41 - i)) handle 1 protocol ipv6 flower $SW src_ip 2001:db8:1::2 dst_ip 2001:db8:2::1 action drop"
	done >"$T/batch"
	awk -v d="$S1" 'NR <= 40 {print "filter del dev " d " ingress pref " $6}' "$T/batch" >"$T/batch2"
	: >"$T/caperr"
	ip netns exec tcm_2 tcpdump -l -nn -i "$H2" -Q in "udp dst port 9 and dst 2001:db8:2::1" >"$T/cap" 2>"$T/caperr" & TD=$!
	cap_wait "$T/caperr"
	ip netns exec tcm_1 mausezahn "$H1" -6 -q -c 0 -p 100 -a $M1 -b $M2 -A 2001:db8:1::1 -B 2001:db8:2::1 -t udp "sp=2000,dp=9" >/dev/null 2>&1 & MZ=$!
	sleep 1; s0=$(sent); most=0
	for _ in 1 2 3 4 5; do
		batch; n=$(taken | wc -l); [ "$n" -le "$most" ] || most=$n
		tc -force -batch "$T/batch2" >/dev/null 2>&1
	done
	for _ in 1 2 3 4 5; do s=$(($(sent) - s0)); [ "$s" -gt 0 ] && break; sleep 1; done
	kill "$MZ" 2>/dev/null; wait "$MZ" 2>/dev/null; MZ=
	sleep 0.2; cap_end "$TD" "$T/caperr"; TD=
	got=$(grep -c "> 2001:db8:2::1.9" "$T/cap")
	what="$got of $s frames got through while $((most - 1)) rules came and went five times"
	if [ "$got" = 0 ] && [ "$s" -gt 0 ] && [ "$most" -gt 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "P4. one rule drops behind pairs that come and go" "$what"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "P4. one rule drops behind pairs that come and go" "$what"
	fi
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
