#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does a rule act on every port it was given to, when several ports share it?
#
# Ports can share a tc block ("tc qdisc add dev <port> ingress_block 1 clsact", "tc filter add block 1 ..."), and an nft chain
# can name several devices. The driver then gets one rule once per port, each time with the same cookie. A driver that looks
# its rules up by the cookie alone takes the rule for the first port and refuses it for all others, and when one port
# leaves the block it removes the rule of another. sja1105 and ocelot keep a mask of ports per rule.
#
# Runs ON the switch with two cable loops: H1 <-> S1 and S2 <-> H2, the hosts in namespaces, S1 and S2 in one bridge. The rule
# drops one IPv4 destination. Each case sends frames to it and to another address, in both directions.
#   0  no rule (control)                                  1  a rule with skip_sw for a block of both ports
#   2  its counter has the frames of both ports           3  S2 leaves the block: S1 keeps the rule, S2 has none
#   4  S2 joins again and gets the rule                   5  S1, which had the rule first, leaves
#   6  the rule is deleted                                7  a rule without skip_sw, which nobody refuses
#   8  two rules of one pref, the first one to pass, given to S1 and then to S2, which joins later
#   9  an nft chain on both ports, with "flags offload"  10  the chain is deleted
#
# Usage: bash tc-shared-block.sh <h1> <s1> <s2> <h2>
#   NOHW=1: rules with skip_hw, a chain without offload (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

H1=${1:-}; S1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$H2" ]; then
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

BR=br_tsb
BLOCK=4711
N=5
M1=02:00:00:00:5b:01; M2=02:00:00:00:5b:02	# the hosts
HIT=203.0.113.213; MISS=203.0.113.214
SKIP=skip_sw; OFFLOAD="flags offload;"
[ -n "${NOHW:-}" ] && { SKIP=skip_hw; OFFLOAD=; }
PASS=0
FAIL=0
TDS=
T=$(mktemp -d)

cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	nft delete table netdev tsb 2>/dev/null
	for p in "$S1" "$S2"; do tc qdisc del dev "$p" clsact 2>/dev/null; done
	for n in 1 2; do ip netns del tsb_$n 2>/dev/null; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$H1" ] && [ -d "/sys/class/net/$H2" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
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
reason() { grep -v '^We have an error' "$T/err" | grep . | head -1 | cut -c1-70; }

frame() {	# <destination MAC address> <source MAC address> <last byte of the IPv4 destination>: IPv4 and UDP in hex
	local h s=0 i
	h=4500002e000100004011c0000201cb0071$(printf %02x "$3")
	for i in 0 4 8 12 16 20 24 28 32; do s=$((s + 0x${h:$i:4})); done
	while [ $s -gt 65535 ]; do s=$(((s & 65535) + (s >> 16))); done
	h=${h:0:20}$(printf %04x $((~s & 65535)))${h:20}
	echo "${1//:/}${2//:/}0800${h}03e807d0001a0000$(printf %036d 0)" | sed 's/../&:/g; s/:$//'
}
count() { grep -c "> $2\.2000:" "$T/cap$1"; }	# <host> <address>
# Sets got: what arrived at host 2 of both kinds, then at host 1
send() {
	local a b c d
	a=$(count 2 $HIT); b=$(count 2 $MISS); c=$(count 1 $HIT); d=$(count 1 $MISS)
	ip netns exec tsb_1 mausezahn "$H1" -q -c $N "$(frame $M2 $M1 ${HIT##*.})" >/dev/null 2>&1
	ip netns exec tsb_1 mausezahn "$H1" -q -c $N "$(frame $M2 $M1 ${MISS##*.})" >/dev/null 2>&1
	ip netns exec tsb_2 mausezahn "$H2" -q -c $N "$(frame $M1 $M2 ${HIT##*.})" >/dev/null 2>&1
	ip netns exec tsb_2 mausezahn "$H2" -q -c $N "$(frame $M1 $M2 ${MISS##*.})" >/dev/null 2>&1
	sleep 2
	got="$(($(count 2 $HIT) - a)) $(($(count 2 $MISS) - b)) $(($(count 1 $HIT) - c)) $(($(count 1 $MISS) - d))"
}
# <name> <S1 drops: 0 or 1> <S2 drops: 0 or 1>
judge() {
	local want ok=0
	want="$(($2 ? 0 : N)) $N $(($3 ? 0 : N)) $N"
	send
	[ -n "${WANT:-}" ] && want=$WANT
	[ "$got" = "$want" ] && ok=1
	# shellcheck disable=SC2086
	set -- "$1" $got
	check "$1" $ok "arrived of $N: in at $S1 $2 (others $3), in at $S2 $4 (others $5)"
}
rule() {	# <skip_sw, skip_hw or nothing> [<action>]: 1 if it is refused
	# shellcheck disable=SC2086
	tc filter add block $BLOCK pref 1 handle 1 protocol ip flower $1 dst_ip $HIT action "${2:-drop}" 2>"$T/err"
}

echo "# tc-shared-block on $H1-$S1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
ip link add $BR type bridge mcast_snooping 0
for p in "$S1" "$S2"; do ip link set "$p" master $BR; ip link set "$p" up; done
ip link set $BR up
for x in "1 $H1 $M1" "2 $H2 $M2"; do
	# shellcheck disable=SC2086
	set -- $x
	ip netns add tsb_$1; ip link set "$2" netns tsb_$1
	ip netns exec tsb_$1 sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n tsb_$1 link set "$2" up
done
need_link "$S1" "$S2" "tsb_1:$H1" "tsb_2:$H2"
bridge fdb replace $M1 dev "$S1" master static; bridge fdb replace $M2 dev "$S2" master static
for x in "1 $H1 $M2" "2 $H2 $M1"; do
	# shellcheck disable=SC2086
	set -- $x
	ip netns exec tsb_$1 tcpdump -l -nn -i "$2" -Q in "ether src $3 and udp" >"$T/cap$1" 2>"$T/caperr$1" & TDS="$TDS $!"
	for _ in $(seq 1 15); do grep -q listening "$T/caperr$1" && break; sleep 1; done
	grep -q listening "$T/caperr$1" || { echo "ABORT: no capture: $(head -1 "$T/caperr$1")"; exit 1; }
done
sleep 2

judge "0. no rule" 0 0
[ "$FAIL" = 0 ] || { echo "ABORT: the frames do not get through without a rule"; exit 1; }

# What the driver takes on one port it has to take on two
tc qdisc add dev "$S1" ingress_block $BLOCK clsact 2>"$T/err" || { echo "SKIP: no shared blocks: $(reason)"; exit 0; }
if ! rule $SKIP; then
	echo "SKIP: the driver takes no such rule, not even on one port: $(reason)"; exit 0
fi
tc filter del block $BLOCK pref 1
tc qdisc add dev "$S2" ingress_block $BLOCK clsact || { echo "ABORT: $S2 cannot join the block"; exit 1; }

if rule $SKIP; then
	judge "1. a rule for a block of two ports" 1 1
	n=$(tc -s filter show block $BLOCK pref 1 | sed -n 's/.*Sent [0-9]* bytes \([0-9]*\) pkt.*/\1/p' | head -1)
	[ "${n:-0}" = $((2 * N)) ] && ok=1 || ok=0
	check "2. the counter has both ports" $ok "${n:-no} of $((2 * N)) packets"
	tc qdisc del dev "$S2" clsact
	judge "3. $S2 leaves the block" 1 0
	tc qdisc add dev "$S2" ingress_block $BLOCK clsact 2>"$T/err" || echo "NOTE: 4. $S2 cannot join again: $(reason)"
	judge "4. $S2 joins again" 1 1
	tc qdisc del dev "$S1" clsact
	judge "5. $S1 leaves the block" 0 1
	tc qdisc add dev "$S1" ingress_block $BLOCK clsact 2>"$T/err" || echo "NOTE: 6. $S1 cannot join again: $(reason)"
else
	check "1. a rule for a block of two ports" 0 "refused, but taken on one port: $(reason)"
fi
tc filter del block $BLOCK pref 1 2>/dev/null
judge "6. the rule is deleted" 0 0

SW=; [ -n "${NOHW:-}" ] && SW=skip_hw
rule "$SW" || echo "NOTE: 7. refused: $(reason)"
if [ -n "${NOHW:-}" ] || tc filter show block $BLOCK pref 1 | grep -qw in_hw; then
	judge "7. a rule without skip_sw that tc shows as in_hw" 1 1
else
	echo "NOTE: 7. tc shows the rule as not in hardware, which is an answer"
fi
for p in "$S1" "$S2"; do tc qdisc del dev "$p" clsact; done

# Within a pref flower tries its masks in the order it got them. For a port that joins later tc offers the filters from the
# last to the first
tc qdisc add dev "$S1" ingress_block $BLOCK clsact
if rule "$SKIP" pass && tc filter add block $BLOCK pref 1 handle 2 protocol ip flower $SKIP ip_proto udp action drop 2>"$T/err" &&
   tc qdisc add dev "$S2" ingress_block $BLOCK clsact 2>"$T/err"; then
	WANT="$N 0 $N 0" judge "8. two rules of one pref, $S2 joins later" 0 0
else
	echo "NOTE: 8. refused: $(reason)"
fi
for p in "$S1" "$S2"; do tc qdisc del dev "$p" clsact 2>/dev/null; done

chain() {	# <devices>
	nft delete table netdev tsb 2>/dev/null
	nft -f - 2>"$T/err" <<EOF
table netdev tsb {
	chain c {
		type filter hook ingress devices = { $1 } priority 10; policy accept; $OFFLOAD
		ip daddr $HIT drop
	}
}
EOF
}
if ! command -v nft >/dev/null 2>&1 || ! chain "\"$S1\""; then
	echo "NOTE: 9. left out: no nft, or it cannot offload a chain on one port: $(reason 2>/dev/null)"
else
	if chain "\"$S1\", \"$S2\""; then
		judge "9. an nft chain on two ports" 1 1
	else
		check "9. an nft chain on two ports" 0 "refused, but taken on one port: $(reason)"
	fi
	nft delete table netdev tsb 2>/dev/null
	judge "10. the chain is deleted" 0 0
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
