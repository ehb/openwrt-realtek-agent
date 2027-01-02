#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Do offloaded rate limits limit, at about the rate they were given, and only what they should?
#
# The host sends as fast as the CPU of the switch can, clearly more than the limit, or the case is skipped. What arrives is
# counted at the other host. A limit the driver refuses is listed as a NOTE. Where a case asks for what a switch may not be
# able to do (2a, 2c, 4a, 4c), to refuse it is a fair answer and passes; to take it and do something else is not.
#
# Runs ON the switch with two cable loops: H1 <-> S1 and S2 <-> H2. S1 and S2 are in a bridge, the hosts in namespaces.
#
#   1  control: without a limit more than twice the limit arrives
#   2  matchall police on the ingress port
#   2a a drop rule behind it: software never gets there, as police with "ok" ends the lookup
#   2c a rate too low and one too high for the register: a driver must not take the nearest one, or cut it off
#   2b flower police without a key, the other way to ask for it; drivers take one or both
#   2d matchall police for IPv4 only: other frames are not limited
#   2e an mtu below the length of the frames: software drops them all, whatever the rate
#   3  flower police for one address, the other one is not limited
#   3a an mtu below the length of the frames; 3b one of 1500: tc counts the Ethernet header as well, so it drops full frames
#   4  broadcast police in frames per second (storm control), unicast and multicast are not limited
#   4a a second broadcast rule behind it: the first one decides
#   4b no limit is left behind by the broadcast rule
#   4c a rate too high for the register
#   4d a rule with a small burst right after one with a large burst that was used up: it starts afresh
#   5  a root tbf on the egress port
#   6  everything is as before once the limits are gone
#   7  limits of 100 and 500 Mbit/s and of 100000 frames/s, with the packet generator of the switch as the sender (RTL838x, see
#      lib.sh): matchall and flower police on S1, a root tbf on S2, within 10 %. A limit the driver refuses is a NOTE
#
# Usage: bash tc-rate.sh <h1> <s1> <s2> <h2>
#   NOHW=1: without skip_sw (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

H1=${1:-}; S1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$H1" ] || [ -z "$S1" ] || [ -z "$S2" ] || [ -z "$H2" ]; then
	echo "Usage: $0 <h1> <s1> <s2> <h2>"
	echo "  Cable loops required: h1-s1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
for cmd in ip bridge tc awk mausezahn; do command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }; done
for p in "$H1" "$S1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_tcr
SW=skip_sw; [ -n "${NOHW:-}" ] && SW=
T=$(mktemp -d)
PASS=0
FAIL=0
KBIT=2000	# the limit
PPS=100
SEC=4
M1=02:00:00:00:0d:01; M2=02:00:00:00:0d:02; M3=02:00:00:00:0d:03; MC=01:00:5e:7f:0d:0d
link_save "$S1" "$S2" "$H1" "$H2"

cleanup() {
	trap "" INT TERM
	hw_end
	ip link del br_tcrs 2>/dev/null
	tc qdisc del dev "$S1" clsact 2>/dev/null; tc qdisc del dev "$S2" root 2>/dev/null
	for n in tcr_1 tcr_2; do ip netns del $n 2>/dev/null; done
	netns_wait "$H1" "$H2"
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	link_restore "$S1" "$S2" "$H1" "$H2"
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then PASS=$((PASS + 1)); printf "PASS: %-50s  %s\n" "$1" "$3"; else FAIL=$((FAIL + 1)); printf "FAIL: %-50s  %s\n" "$1" "$3"; fi
}
# A macvlan for every address on H2: the kernel counts there what arrives for it, at once and per address. Broadcasts
# reach all of them
csum() {	# <header in hex>: the IPv4 header checksum
	local h=$1 s=0
	while [ -n "$h" ]; do s=$((s + 0x${h:0:4})); h=${h:4}; done
	while [ $s -gt 65535 ]; do s=$(((s & 65535) + (s >> 16))); done
	printf "%04x" $((~s & 65535))
}
H=45000404000000004011; IPS=c0000201c0000202	# 1028 bytes, UDP, 192.0.2.1 to 192.0.2.2
BODY=0800$H$(csum "${H}0000$IPS")$IPS$(printf "%04x%04x%04x%04x" 7 9 1008 0)$(printf "%02000d" 0)
IP4=$BODY; NOIP=88b5${BODY#0800}
IPG=c0000201ef7f0d0d	# to 239.127.13.13, the group of $MC: a switch may drop a group address with a unicast IP address behind it
GROUP=0800$H$(csum "${H}0000$IPG")$IPG$(printf "%04x%04x%04x%04x" 7 9 1008 0)$(printf "%02000d" 0)
H15=450005dc000000004011	# 1500 bytes
FULL=0800$H15$(csum "${H15}0000$IPS")$IPS$(printf "%04x%04x%04x%04x" 7 9 1480 0)$(printf "%02944d" 0)
rx() { ip netns exec tcr_2 cat "/sys/class/net/$1/statistics/rx_packets"; }	# <tcr_a or tcr_b>
up() { awk '{print int($1 * 100)}' /proc/uptime; }
load() {	# <destination>: for SEC seconds; sets FPS, frames per second that arrive at tcr_a, and OTH, the same at tcr_b
	local a b t
	ip netns exec tcr_1 mausezahn "$H1" -q -c 0 "$(echo "${1//:/}${M1//:/}$BODY" | sed 's/../&:/g; s/:$//')" >/dev/null 2>"$T/mz" & MZ=$!
	sleep 1	# past the first burst, and counted before the sender stops: the buffer of the switch drains afterwards
	a=$(rx tcr_a); b=$(rx tcr_b); t=$(up)
	sleep $SEC
	a=$(($(rx tcr_a) - a)); b=$(($(rx tcr_b) - b)); t=$(($(up) - t))
	kill $MZ 2>/dev/null; wait $MZ 2>/dev/null; sleep 1
	FPS=$((a * 100 / t)); OTH=$((b * 100 / t)); FRAMES=$a
}
kbit() { echo $(($1 * 1046 * 8 / 1000)); }	# <frames per second>: 1042 bytes and the FCS
near() { [ "$1" -ge $(($2 * 70 / 100)) ] && [ "$1" -le $(($2 * 130 / 100)) ]; }	# <measured> <limit>
why() { grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90; }
note() { echo "NOTE: $1: not offloaded: $(why)"; }
# <pref> <filter and action>: an offloaded ingress rule on S1, 1 if the driver refuses it
rule() {
	local pref=$1
	shift
	# shellcheck disable=SC2086
	tc filter add dev "$S1" ingress pref "$pref" protocol "${PROTO:-all}" "$1" $SW "${@:2}" conform-exceed drop/ok 2>"$T/err"
}
drop_rule() {	# <pref> <address>
	# shellcheck disable=SC2086
	tc filter add dev "$S1" ingress pref "$1" protocol all flower $SW dst_mac "$2" action drop 2>"$T/err"
}
unrule() { tc filter del dev "$S1" ingress pref "$1" 2>/dev/null; }
refused() { check "$1" 1 "refused: $(why)"; }

echo "# tc-rate on $H1-$S1 / $S2-$H2 ($(uname -r), $(date '+%F %T')), limit $KBIT kbit/s, $PPS frames/s"
ip link add $BR type bridge mcast_snooping 0
for p in "$S1" "$S2"; do ip link set "$p" master $BR; ip link set "$p" up; done
ip link set $BR up
for n in 1 2; do
	d=$H1; [ $n = 2 ] && d=$H2
	ip netns add tcr_$n; ip link set "$d" netns tcr_$n
	ip netns exec tcr_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n tcr_$n link set "$d" up
done
ip -n tcr_2 link add tcr_a link "$H2" address $M2 type macvlan mode private; ip -n tcr_2 link set tcr_a up
ip -n tcr_2 link add tcr_b link "$H2" address $M3 type macvlan mode private; ip -n tcr_2 link set tcr_b up
ip -n tcr_2 maddr add $MC dev tcr_a	# a macvlan gets only the groups it asked for
need_link "$S1" "$S2" "tcr_1:$H1" "tcr_2:$H2"
# No static entries for the two addresses: on a driver with one FDB for all ports H2 would look them up as well and drop
tc qdisc add dev "$S1" clsact || { echo "ABORT: no clsact (kmod-sched)"; exit 1; }
sleep 3

load $M2; k=$(kbit "$FPS")
if [ "$k" -lt $((KBIT * 2)) ] || [ "$FPS" -lt $((PPS * 2)) ]; then
	echo "SKIP: the host sends only $k kbit/s, $FPS frames/s: too little to test a limit of $KBIT kbit/s $(head -1 "$T/mz")"; exit 0
fi
check "1. control: no limit" 1 "$k kbit/s, $FPS frames/s"

if rule 1 matchall action police rate ${KBIT}kbit burst 16k; then
	load $M2; k=$(kbit "$FPS"); near "$k" $KBIT && ok=1 || ok=0
	check "2. matchall police on the port" $ok "$k kbit/s"
	if drop_rule 2 $M2; then
		load $M2; k=$(kbit "$FPS"); near "$k" $KBIT && ok=1 || ok=0
		check "2a. a drop rule behind it does not act" $ok "$k kbit/s"
		unrule 2
	else refused "2a. a drop rule behind it"; fi
	unrule 1
	for r in 8 16777376; do	# below 16 kbit/s, and 160 kbit/s more than 16 or 20 bits hold in that unit
		if rule 1 matchall action police rate ${r}kbit burst 16k; then
			# 8 kbit/s are 10 frames in 10 s, and 16 kbit/s 19: fewer than one per second needs the longer look
			if [ $r = 8 ]; then SEC=10 load $M2; else load $M2; fi
			k=$(kbit "$FPS")
			if [ $r = 8 ]; then [ "$FRAMES" -le 13 ] && ok=1 || ok=0; k="$FRAMES frames in 10 s,  $k"; else [ "$k" -ge $((KBIT * 2)) ] && ok=1 || ok=0; fi
			check "2c. matchall police with $r kbit/s" $ok "$k kbit/s"
			unrule 1
		else refused "2c. matchall police with $r kbit/s"; fi
	done
	if PROTO=ip rule 1 matchall action police rate ${KBIT}kbit burst 16k; then
		load $M2; k=$(kbit "$FPS"); near "$k" $KBIT && ok=1 || ok=0
		BODY=$NOIP; load $M2; BODY=$IP4; o=$(kbit "$FPS"); [ "$o" -ge $((KBIT * 2)) ] || ok=0
		check "2d. matchall police for IPv4 only" $ok "$k kbit/s, other frames $o kbit/s"
		unrule 1
	else refused "2d. matchall police for IPv4 only"; fi
	if rule 1 matchall action police rate ${KBIT}kbit burst 16k mtu 600; then
		load $M2; [ "$FPS" = 0 ] && ok=1 || ok=0
		check "2e. matchall police with an mtu of 600" $ok "$FPS frames/s of 1042 bytes"
		unrule 1
	else refused "2e. matchall police with an mtu of 600"; fi
else note "2. matchall police"; fi

if rule 1 flower action police rate ${KBIT}kbit burst 16k; then
	load $M2; k=$(kbit "$FPS"); near "$k" $KBIT && ok=1 || ok=0
	check "2b. flower police without a key" $ok "$k kbit/s"
	unrule 1
else note "2b. flower police without a key"; fi

if rule 1 flower dst_mac $M2 action police rate ${KBIT}kbit burst 16k; then
	load $M2; k=$(kbit "$FPS"); near "$k" $KBIT && ok=1 || ok=0
	load $M3; o=$(kbit "$OTH"); [ "$o" -ge $((KBIT * 2)) ] || ok=0
	check "3. flower police for one address" $ok "$k kbit/s, another address $o kbit/s"
	unrule 1
	if rule 1 flower dst_mac $M2 action police rate ${KBIT}kbit burst 16k mtu 600; then
		load $M2; [ "$FPS" = 0 ] && ok=1 || ok=0
		check "3a. flower police with an mtu of 600" $ok "$FPS frames/s of 1042 bytes"
		unrule 1
	else refused "3a. flower police with an mtu of 600"; fi
	if rule 1 flower dst_mac $M2 action police rate ${KBIT}kbit burst 16k mtu 1500; then
		BODY=$FULL; load $M2; BODY=$IP4; [ "$FPS" = 0 ] && ok=1 || ok=0
		check "3b. flower police with an mtu of 1500" $ok "$FPS frames/s of 1514 bytes"
		unrule 1
	else refused "3b. flower police with an mtu of 1500"; fi
else note "3. flower police"; fi

ALL=ff:ff:ff:ff:ff:ff
if rule 1 flower dst_mac $ALL action police pkts_rate $PPS pkts_burst 32; then
	load $ALL; b=$FPS; near "$b" $PPS && ok=1 || ok=0
	load $M2; u=$FPS; [ "$u" -ge $((PPS * 2)) ] || ok=0
	BODY=$GROUP; load $MC; BODY=$IP4; m=$FPS; [ "$m" -ge $((PPS * 2)) ] || ok=0
	check "4. broadcast police in frames per second" $ok "$b broadcasts/s, unicast $u, multicast $m frames/s"
	if rule 2 flower dst_mac $ALL action police pkts_rate $((PPS / 4)) pkts_burst 8; then
		load $ALL; near "$FPS" $PPS && ok=1 || ok=0
		check "4a. a second broadcast rule behind it does not act" $ok "$FPS broadcasts/s"
		unrule 2
	else refused "4a. a second broadcast rule behind it"; fi
	unrule 1
	load $ALL; [ "$FPS" -ge $((PPS * 2)) ] && ok=1 || ok=0
	check "4b. the broadcast rule deleted" $ok "$FPS broadcasts/s"
	[ "$m" -ge $((PPS * 2)) ] || { BODY=$GROUP; load $MC; BODY=$IP4; echo "NOTE: 4. multicast without the rule: $FPS frames/s"; }
	if rule 1 flower dst_mac $ALL action police pkts_rate 16777266 pkts_burst 32; then	# 50 more than 18 or 24 bits hold
		load $ALL; [ "$FPS" -ge $((PPS * 2)) ] && ok=1 || ok=0
		check "4c. broadcast police with 16777266 frames/s" $ok "$FPS broadcasts/s"
		unrule 1
	else refused "4c. broadcast police with 16777266 frames/s"; fi
	if rule 1 flower dst_mac $ALL action police pkts_rate $PPS pkts_burst 3000; then	# used up within 3 s
		load $ALL; b=$FPS; unrule 1
		if rule 1 flower dst_mac $ALL action police pkts_rate $PPS pkts_burst 32; then
			load $ALL; near "$FPS" $PPS && ok=1 || ok=0
			check "4d. a small burst after a large one" $ok "$FPS broadcasts/s, with the large burst $b"
			unrule 1
		else refused "4d. a small burst after a large one"; fi
	else refused "4d. a small burst after a large one"; fi
else note "4. broadcast police"; fi

if tc qdisc add dev "$S2" root handle 1: tbf rate ${KBIT}kbit burst 16k latency 100ms 2>"$T/err"; then
	if [ -n "${NOHW:-}" ] || tc -s qdisc show dev "$S2" root | grep -q offloaded; then
		load $M2; k=$(kbit "$FPS"); near "$k" $KBIT && ok=1 || ok=0
		check "5. root tbf on the egress port" $ok "$k kbit/s"
	else echo "NOTE: 5. root tbf: not offloaded"; fi
	tc qdisc del dev "$S2" root
else note "5. root tbf"; fi

load $M2; k=$(kbit "$FPS"); [ "$k" -ge $((KBIT * 2)) ] && ok=1 || ok=0
check "6. no limit is left behind" $ok "$k kbit/s"

# The far ends leave their namespaces: the CPU must not get these frames, so H2 becomes a sink in the switch
wire_rate() {
	local i r b f name
	for n in tcr_1 tcr_2; do ip netns del $n; done
	netns_wait "$H1" "$H2"
	ip link set "$H1" up; ip link set "$H2" up
	# With flow control the switch pauses the sender instead of dropping what is too much
	for i in "$S1" "$S2" "$H1" "$H2"; do ethtool -A "$i" autoneg off rx off tx off 2>/dev/null; done
	sleep 2	# or the link is still seen that goes down now
	hw_ready "$H1" "$H2" || { echo "SKIP: 7. at wire rate: $HW_WHY"; return; }
	hw_sink br_tcrs "$H2" $M2 && bridge fdb replace $M2 dev "$S2" master static || { echo "SKIP: 7. at wire rate: no static entries"; return; }
	linked "$S1" "$S2" "$H1" "$H2" || { echo "SKIP: 7. at wire rate: no link"; return; }
	hload() {	# <bytes>: sets FPS at H2 and k, in kbit/s; 1 if it cannot be measured
		local a b t w
		w=$(hw_wire "$H1" "$1")
		hw_send "$H1" $M2 $M1 "$1" $((w * 8)) || return 1
		sleep 1
		b=$(hw_tx "$H1"); a=$(hw_rx "$H2"); t=$(hw_now)
		hw_hold 3 || return 1
		b=$((($(hw_tx "$H1") - b) & 0xffffffff)); a=$((($(hw_rx "$H2") - a) & 0xffffffff)); t=$(($(hw_now) - t))
		hw_stop; sleep 0.5
		FPS=$((a * 100 / t)); k=$((FPS * $1 * 8 / 1000)); b=$((b * 100 / t))
		# A sender that is too slow looks like a limit that is too low
		hnear "$b" "$w" || { HW_WHY="no result: the generator sent $b frames/s, not $w"; return 1; }
	}
	hnear() { [ "$1" -ge $(($2 * 90 / 100)) ] && [ "$1" -le $(($2 * 110 / 100)) ]; }
	hcase() {	# <name> <bytes> <limit> <kbit or fps>: with the limit in place
		local v
		hload "$2" || { check "$1" 0 "$HW_WHY"; return; }
		[ "$4" = fps ] && v=$FPS || v=$k
		hnear "$v" "$3" && ok=1 || ok=0
		check "$1" $ok "$k kbit/s, $FPS frames/s"
	}
	f=$(hw_wire "$H1" 1000)
	hload 1000 || { echo "SKIP: 7. at wire rate: $HW_WHY"; return; }
	hnear "$FPS" "$f" || { check "7. at wire rate, no limit" 0 "$FPS frames/s, the cable takes $f"; return; }
	check "7. at wire rate, no limit" 1 "$k kbit/s, $FPS frames/s"
	for r in 100 500; do
		for b in "matchall" "flower dst_mac $M2"; do
			name="7. ${b%% *} police with $r Mbit/s"
			# shellcheck disable=SC2086
			if rule 1 $b action police rate ${r}mbit burst 256k; then
				hcase "$name" 1000 $((r * 1000)) kbit; unrule 1
			else note "$name"; fi
		done
		name="7. root tbf with $r Mbit/s"
		if tc qdisc add dev "$S2" root handle 1: tbf rate ${r}mbit burst 256k latency 100ms 2>"$T/err"; then
			if [ -n "${NOHW:-}" ] || tc -s qdisc show dev "$S2" root | grep -q offloaded; then hcase "$name" 1000 $((r * 1000)) kbit
			else echo "NOTE: $name: not offloaded"; fi
			tc qdisc del dev "$S2" root
		else note "$name"; fi
	done
	name="7. flower police with 100000 frames/s"
	if rule 1 flower dst_mac $M2 action police pkts_rate 100000 pkts_burst 1000; then
		hcase "$name" 64 100000 fps; unrule 1
	else note "$name"; fi
	hload 1000 && hnear "$FPS" "$f" && ok=1 || ok=0
	check "7. at wire rate, the limits are gone" $ok "$k kbit/s, $FPS frames/s"
}
wire_rate

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
