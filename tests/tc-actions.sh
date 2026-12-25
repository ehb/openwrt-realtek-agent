#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Do flower rules that change a frame do what Linux does: "skbedit priority" and a rewritten DSCP (pedit)?
#
# The rules carry skip_sw, so that only the switch can act on them. A driver that refuses an action passes its cases as
# SKIP; one that takes it has to get it right.
#
# DSCP: whole frames are compared. The DSCP is the new one, the ECN bits next to it, the rest of the frame and its tag are as
# they were, and the checksum of the IPv4 header is right again.
# Priority: seen by what it is good for. Two streams share a port of 10 Mbit/s with strict queues (ets, offloaded): the one
# with the higher priority has to get nearly all of it.
#
# Copies: a macvlan on the bridge that shares its address with a station gets the same frames as the station, and a rule that
# lets them go on must not change that. A switch that knows one place for an address skips this.
#
# Runs ON the switch with two cable loops: H1 <-> S1 and S2 <-> H2. S1 and S2 are in a VLAN-aware bridge, untagged in VLAN 1
# and tagged in 100, the rules are on S1. The hosts are in namespaces. Takes about 80 s.
#
# Usage: bash tc-actions.sh <h1> <s1> <s2> <h2>
#   NOHW=1: rules with skip_hw, tbf and prio instead of the slow port and ets (reference run on veth pairs)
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
[ -n "${NOHW:-}" ] || command -v ethtool >/dev/null 2>&1 || { echo "ABORT: missing ethtool"; exit 1; }
for p in "$H1" "$S1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_tca
SEC=3
PASS=0
FAIL=0
ID=0
SKIP=skip_sw; [ -n "${NOHW:-}" ] && SKIP=skip_hw
T=$(mktemp -d); PIDS=; TD=
: >"$T/expect"
MA=02:00:00:00:0a:0a; MB=02:00:00:00:0a:0b	# the receivers of the two streams, 192.0.2.2 and .3
SRC=020000000a01
link_save "$H1" "$S1" "$S2" "$H2"

cleanup() {
	trap "" INT TERM
	for i in $PIDS $TD; do kill "$i" 2>/dev/null; done
	tc qdisc del dev "$S1" clsact 2>/dev/null
	tc qdisc del dev "$S2" root 2>/dev/null
	ip link del tca_own 2>/dev/null
	for n in tca_1 tca_2; do ip netns del $n 2>/dev/null; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$H1" ] && [ -d "/sys/class/net/$H2" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	link_restore "$H1" "$S1" "$S2" "$H2"
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

pass() { PASS=$((PASS + 1)); printf "PASS: %-60s %s\n" "$1" "${2:-}"; }
fail() { FAIL=$((FAIL + 1)); printf "FAIL: %-60s %s\n" "$1" "${2:-}"; }
why() { grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90; }
unrule() { tc filter del dev "$S1" ingress pref 1 2>/dev/null; }
rule() {	# <protocol> <match and actions>: 1 if the driver refuses it
	local proto=$1
	shift
	unrule
	# shellcheck disable=SC2086
	tc filter add dev "$S1" ingress pref 1 protocol "$proto" flower $SKIP "$@" 2>"$T/err"
}

csum() {	# <header in hex>: the IPv4 header checksum
	local h=$1 s=0
	while [ -n "$h" ]; do s=$((s + 0x${h:0:4})); h=${h:4}; done
	while [ $s -gt 65535 ]; do s=$(((s & 65535) + (s >> 16))); done
	printf "%04x" $((~s & 65535))
}
# <host part of the destination> <TOS in hex> <payload length>: IPv4 and UDP without a checksum, the number ID in the payload
ip4() {
	local h ips
	ips=c0000201c00002$(printf %02x "$1")
	h=45$2$(printf %04x $((28 + $3)))$(printf %04x $ID)00004011
	echo "$h$(csum "${h}0000$ips")$ips$(printf "%04x%04x%04x%04x" 7 9 $((8 + $3)) 0)0e5c$(printf %04x $ID)$(printf "%0$((2 * $3 - 8))d" 0)"
}
ip6() {	# <traffic class in hex> <payload length>
	echo "6${1}00000$(printf %04x $((8 + $2)))114020010db80000000000000000000000012001$(printf "0db8%024x" 2)$(printf "%04x%04x%04x%04x" 7 9 $((8 + $2)) 4242)0e5c$(printf %04x $ID)$(printf "%0$((2 * $2 - 8))d" 0)"
}
send() {	# <frame in hex>
	ip netns exec tca_1 mausezahn "$H1" -q -c 1 "$(echo "$1" | sed 's/../&:/g; s/:$//')" >/dev/null 2>&1 || { echo "ABORT: mausezahn failed"; exit 1; }
}
# <name> <ip4|ip4-tag|ip4-other|ip6> <TOS or class sent> <the one wanted>: one frame, and the frame that has to arrive
frame() {
	local dst=${MA//:/} a b
	ID=$((ID + 1))
	case $2 in
	ip4) a=0800$(ip4 2 "$3" 40); b=0800$(ip4 2 "$4" 40) ;;
	ip4-tag) a=810000640800$(ip4 2 "$3" 40); b=810000640800$(ip4 2 "$4" 40) ;;
	ip4-other) dst=${MB//:/}; a=0800$(ip4 3 "$3" 40); b=0800$(ip4 3 "$4" 40) ;;
	ip6) a=86dd$(ip6 "$3" 40); b=86dd$(ip6 "$4" 40) ;;
	esac
	send "$dst$SRC$a"
	echo "$(printf %04x $ID);$1;$dst$SRC$b" >>"$T/expect"
}

stream() {	# <a|b> [pcp=<n>]: frames of 1400 bytes to receiver A or B, until stopped
	local dst=${MA//:/} host=2 tag=
	[ "$1" = b ] && { dst=${MB//:/}; host=3; }
	case ${2:-} in pcp=*) tag=8100$(printf "%x" $((${2#*=} * 2)))000 ;; esac
	ip netns exec tca_1 mausezahn "$H1" -q -c 0 "$(echo "$dst$SRC${tag}0800$(ip4 $host 00 1358)" | sed 's/../&:/g; s/:$//')" >/dev/null 2>&1 &
	PIDS="$PIDS $!"
}
rx() { ip netns exec tca_2 cat "/sys/class/net/$1/statistics/rx_bytes"; }
share() {	# <arguments of stream a> <of stream b>: A: its share in percent, RATE: both together in kbit/s, RA: that of A
	local a b
	# shellcheck disable=SC2086
	{ stream b $2; stream a $1; }
	sleep 2
	a=$(rx tca_a); b=$(rx tca_b)
	sleep $SEC
	a=$(($(rx tca_a) - a)); b=$(($(rx tca_b) - b))
	# shellcheck disable=SC2086
	{ kill $PIDS; wait $PIDS; } 2>/dev/null
	PIDS=; sleep 1	# the queues drain
	RATE=$(((a + b) * 8 / 1000 / SEC)); RA=$((a * 8 / 1000 / SEC)); A=0
	[ $((a + b)) -gt 0 ] && A=$((100 * a / (a + b)))
}
judge() {	# <name> <least share of A> <most>
	if [ "$RATE" -lt 8000 ]; then fail "$1" "only $RATE kbit/s arrive, the port is not full"
	elif [ "$A" -ge "$2" ] && [ "$A" -le "$3" ]; then pass "$1" "$A % of $RATE kbit/s"; else fail "$1" "$A % of $RATE kbit/s, want $2 to $3 %"; fi
}

finish() { echo "SUMMARY: PASS=$PASS FAIL=$FAIL"; [ "$FAIL" -eq 0 ]; exit; }

echo "# tc-actions on $H1-$S1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
ip link add $BR type bridge vlan_filtering 1 mcast_snooping 0
for p in "$S1" "$S2"; do ip link set "$p" master $BR; ip link set "$p" up; bridge vlan add dev "$p" vid 100; done
ip link set $BR up
for x in "1 $H1" "2 $H2"; do
	n=${x%% *}; d=${x#* }
	ip netns add tca_$n; ip link set "$d" netns tca_$n
	ip netns exec tca_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n tca_$n link set "$d" up
done
for x in "a $MA" "b $MB"; do
	ip -n tca_2 link add tca_${x%% *} link "$H2" address "${x#* }" type macvlan mode private && ip -n tca_2 link set tca_${x%% *} up ||
		{ echo "ABORT: cannot create a macvlan device (kmod-macvlan)"; exit 1; }
done
need_link "$S1" "$S2" "tca_1:$H1" "tca_2:$H2"
tc qdisc add dev "$S1" clsact || { echo "ABORT: no clsact (kmod-sched-core)"; exit 1; }

# --- DSCP
: >"$T/caperr"
ip netns exec tca_2 tcpdump -i "$H2" -Q in -s 200 -w "$T/cap" "ether src 02:00:00:00:0a:01" 2>"$T/caperr" & TD=$!
for _ in $(seq 1 15); do grep -q listening "$T/caperr" && break; sleep 1; done
grep -q listening "$T/caperr" || { echo "ABORT: no capture: $(head -1 "$T/caperr")"; exit 1; }

# DSCP 10 with ECN 2 (ECT) is 2a, 46 with it ba
EF="action pedit ex munge ip tos set 0xb8 retain 0xfc pipe action csum ip4h"
frame "1. no rule (control)" ip4 2a 2a; frame "1. no rule (control)" ip4-tag 2a 2a; frame "1. no rule (control)" ip6 2a 2a
# shellcheck disable=SC2086
if ! rule ip dst_ip 192.0.2.2 $EF; then
	echo "SKIP: 2. to 7. no DSCP rewriting: $(why)"
else
	frame "2a. IPv4: DSCP 10 to 46, ECN kept" ip4 2a ba
	frame "2b. IPv4: DSCP 63 to 46, no ECN" ip4 fc b8
	frame "2c. IPv4: already 46" ip4 b9 b9
	frame "3. another address stays as it is" ip4-other 2a 2a
	sleep 1; unrule
	frame "4. the rule deleted" ip4 2a 2a
	rule ip dst_ip 192.0.2.2 action pedit ex munge ip tos set 0 retain 0xfc pipe action csum ip4h pipe action ok &&
		frame "5a. IPv4: to 0, with \"ok\" at the end" ip4 bb 03
	sleep 1
	# shellcheck disable=SC2086
	if rule 802.1q vlan_id 100 vlan_ethtype ip dst_ip 192.0.2.2 $EF; then
		frame "5b. IPv4 with a VLAN tag" ip4-tag 2a ba
	else
		echo "SKIP: 5b. a match behind the tag: $(why)"
	fi
	sleep 1
	if rule ipv6 dst_ip 2001:db8::2 action pedit ex munge ip6 traffic_class set 0xb8 retain 0xfc; then
		frame "6. IPv6: DSCP 10 to 46, ECN kept" ip6 2a ba
	else
		echo "SKIP: 6. IPv6: $(why)"
	fi
	sleep 1
	# All eight bits: the ECN goes as well. A switch that knows only the DSCP has to refuse this
	if rule ip dst_ip 192.0.2.2 action pedit ex munge ip tos set 0xb8 pipe action csum ip4h; then
		frame "7. the whole byte, ECN included" ip4 2b b8
	else
		pass "7. the whole byte, ECN included: refused" "$(why)"
	fi
	sleep 1
fi
unrule
sleep 1; kill "$TD"; wait "$TD" 2>/dev/null; TD=
tcpdump -nn -xx -r "$T/cap" 2>/dev/null | awk '
	/^[ \t]+0x/ { sub(/^[ \t]+0x[0-9a-f]+:/, ""); gsub(/[ \t]/, ""); h = h $0; next }
	{ if (h != "") print h; h = "" }
	END { if (h != "") print h }' >"$T/seen"
awk -F';' -v seen="$T/seen" '
	BEGIN {
		while ((getline line < seen) > 0) {
			if (!match(line, /00000e5c..../) && !match(line, /10920e5c..../)) continue
			id = substr(line, RSTART + 8, 4); n[id]++; hex[id] = line
		}
	}
	{
		if (!($2 in all)) order[++c] = $2
		all[$2]++; want = $3
		if (n[$1] != 1) { bad[$2] = bad[$2] " arrived " n[$1] + 0 " times"; next }
		if (hex[$1] == want) next
		for (i = 1; i <= length(want); i += 2) if (substr(hex[$1], i, 2) != substr(want, i, 2)) break
		bad[$2] = bad[$2] sprintf(" byte %d is %s, want %s;", (i - 1) / 2, substr(hex[$1], i, 2), substr(want, i, 2))
	}
	END { for (i = 1; i <= c; i++) print ((order[i] in bad) ? "FAIL" : "PASS") ";" order[i] ";" bad[order[i]] }' "$T/expect" >"$T/verdict"
while IFS=';' read -r v name detail; do
	if [ "$v" = PASS ]; then pass "$name"; else fail "$name" "$detail"; fi
done <"$T/verdict"

# --- An address that the bridge has as well
both() {	# <name>: 20 frames, each has to arrive once at the station and once at the macvlan
	local a b
	a=$(ip netns exec tca_2 cat /sys/class/net/tca_a/statistics/rx_packets); b=$(cat /sys/class/net/tca_own/statistics/rx_packets)
	ip netns exec tca_1 mausezahn "$H1" -q -c 20 -d 2msec "$(echo "${MA//:/}${SRC}0800$(ip4 2 00 40)" | sed 's/../&:/g; s/:$//')" >/dev/null 2>&1
	sleep 1
	a=$(($(ip netns exec tca_2 cat /sys/class/net/tca_a/statistics/rx_packets) - a)); b=$(($(cat /sys/class/net/tca_own/statistics/rx_packets) - b))
	GOT="$a at the station, $b at the macvlan, of 20"
	[ "$a $b" = "20 20" ]
}
ip link add tca_own link $BR address $MA type macvlan mode private
echo 1 >/proc/sys/net/ipv6/conf/tca_own/disable_ipv6 2>/dev/null; ip link set tca_own up; ip link set $BR up
ip netns exec tca_2 mausezahn "$H2" -q -c 2 "$(echo "ffffffffffff${MA//:/}88b5$(printf %0100d 0)" | sed 's/../&:/g; s/:$//')" >/dev/null 2>&1
sleep 5	# a driver may look for such addresses now and then only
if ! both; then
	echo "SKIP: 8. an address shared with a station: $GOT without a rule"
else
	for x in "8a. a shared address, with \"ok\"=pass" "8b. a shared address, with a priority=skbedit priority 5"; do
		# shellcheck disable=SC2086
		if rule all dst_mac $MA action ${x#*=}; then
			if both; then pass "${x%%=*}" "$GOT"; else fail "${x%%=*}" "$GOT"; fi
		else
			echo "SKIP: ${x%%=*}: $(why)"
		fi
		unrule
	done
fi
ip link del tca_own

# --- Priority
strict() {	# priority 7 goes first
	if [ -z "${NOHW:-}" ]; then
		tc qdisc replace dev "$S2" root handle 10: ets bands 8 strict 8 priomap 7 6 5 4 3 2 1 0
	else
		tc qdisc replace dev "$S2" root handle 1: tbf rate 10mbit burst 15k latency 50ms &&
			tc qdisc replace dev "$S2" parent 1: handle 10: prio bands 8 priomap 7 6 5 4 3 2 1 0 0 0 0 0 0 0 0 0
	fi 2>"$T/err"
}
if ! strict; then
	echo "SKIP: 10. to 16. no strict queues (kmod-sched-ets): $(why)"
elif [ -z "${NOHW:-}" ] && ! tc qdisc show dev "$S2" | grep -q offloaded; then
	echo "SKIP: 10. to 16. the driver does not offload ets, no queue has priority"
elif ! rule ip dst_ip 192.0.2.2 action skbedit priority 7; then
	echo "SKIP: 10. to 16. no skbedit priority: $(why)"
else
	unrule
	if [ -z "${NOHW:-}" ]; then
		# Flow control off at the sender as well: S1 would pause H1 and so hold back both streams alike
		for x in "$H1" "$S1" "$S2" "$H2"; do
			ns=
			[ "$x" = "$H1" ] && ns="ip netns exec tca_1"
			[ "$x" = "$H2" ] && ns="ip netns exec tca_2"
			$ns ethtool -A "$x" autoneg off rx off tx off 2>/dev/null
			[ "$x" = "$S2" ] || [ "$x" = "$H2" ] || continue
			$ns ethtool -s "$x" speed 10 duplex full autoneg off 2>/dev/null
		done
		need_link "$S1" "$S2" "tca_1:$H1" "tca_2:$H2"
		[ "$(cat "/sys/class/net/$S2/speed" 2>/dev/null)" = 10 ] ||
			{ echo "SKIP: 10. to 16. $S2 does not run at 10 Mbit/s, so nothing is contended"; finish; }
	fi
	sleep 2
	share "" ""
	judge "10. no rule: the streams share the port (control)" 25 75
	[ "$RATE" -ge 8000 ] || { echo "ABORT: only $RATE kbit/s arrive, the port is not full"; exit 1; }
	rule ip dst_ip 192.0.2.2 action skbedit priority 7; share "" ""
	judge "11. priority 7 for one: it goes first" 85 100
	n=$(tc -s filter show dev "$S1" ingress | awk '$1 == "Sent" && $3 == "bytes" {n = $4} END {print n + 0}')
	if [ "$n" -ge 1000 ]; then pass "11b. and the rule counts it" "$n packets"; else fail "11b. and the rule counts it" "$n packets"; fi
	if rule ip dst_ip 192.0.2.3 action skbedit priority 3 pipe action ok; then
		share "" ""
		judge "12. priority 3 for the other, with \"ok\" at the end" 0 15
	else
		echo "SKIP: 12. priority 3 for the other, with \"ok\" at the end: $(why)"
	fi
	if [ -z "${NOHW:-}" ]; then	# Linux takes no priority from a tag, so there is nothing to compare with
		if rule 802.1q vlan_ethtype ip dst_ip 192.0.2.2 action skbedit priority 0; then
			share "pcp=7" "pcp=6"
			judge "13. priority 0 counts more than PCP 7 of the tag" 0 15
		else
			echo "SKIP: 13. priority 0 counts more than PCP 7 of the tag: $(why)"
		fi
	fi
	if rule ip dst_ip 192.0.2.2 action skbedit priority 7 pipe action pedit ex munge ip tos set 0xb8 retain 0xfc pipe action csum ip4h; then
		share "" ""
		judge "14. priority and DSCP in one rule: it goes first" 85 100
	else
		echo "SKIP: 14. priority and DSCP in one rule: $(why)"
	fi
	if rule ip dst_ip 192.0.2.2 action skbedit priority 7 pipe action police rate 3mbit burst 64k conform-exceed drop/ok; then
		share "" ""
		if [ $RA -ge 2300 ] && [ $RA -le 3500 ] && [ $RATE -ge 8000 ]; then pass "15. priority and police: 3 Mbit/s, the rest for the other" "$RA of $RATE kbit/s"
		else fail "15. priority and police: 3 Mbit/s, the rest for the other" "$RA of $RATE kbit/s"; fi
	else
		echo "SKIP: 15. priority and police in one rule: $(why)"
	fi
	if [ -z "${NOHW:-}" ]; then
		if rule ip dst_ip 192.0.2.2 action skbedit priority 8; then fail "15b. priority 8 is refused" "taken, but there are eight queues"
		else pass "15b. priority 8 is refused" "$(why)"; fi
	fi
	unrule; share "" ""
	judge "16. the rules deleted: they share it again" 25 75
fi

finish
