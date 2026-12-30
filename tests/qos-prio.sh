#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Which priority does a frame get: from its tag, its DSCP or the port (dcb app, dcb apptrust)?
#
# Seen by what it is good for. Two streams share a port of 10 Mbit/s whose queues 7 and 6 are strict (root ets, offloaded):
# the one with the higher priority has to get nearly all of it. Two of the same priority share it.
#
# Runs ON the switch with two cable loops: H1 <-> S1 and S2 <-> H2. S1 and S2 are in a VLAN-aware bridge, untagged in
# VLAN 1; tags carry VLAN 0 and only a priority. The hosts are in namespaces.
#
# Usage: bash qos-prio.sh <h1> <s1> <s2> <h2>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

H1=${1:-}; S1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$H1" ] || [ -z "$S1" ] || [ -z "$S2" ] || [ -z "$H2" ]; then
	echo "Usage: $0 <h1> <s1> <s2> <h2>"
	echo "  Cable loops required: h1-s1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
for cmd in ip bridge tc awk ethtool mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$H1" "$S1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_qpr
SEC=4
PASS=0
FAIL=0
T=$(mktemp -d); PIDS=
MA=02:00:00:00:0f:0a; MB=02:00:00:00:0f:0b	# the receivers of the two streams
TRUST=; DEF=; MAP=
link_save "$H1" "$S1" "$S2" "$H2"

cleanup() {
	trap "" INT TERM
	for i in $PIDS; do kill "$i" 2>/dev/null; done
	# shellcheck disable=SC2086
	[ -n "$TRUST" ] && dcb apptrust set dev "$S1" order $TRUST 2>/dev/null
	[ -n "$MAP" ] && for i in 5 7; do dcb app del dev "$S1" dscp-prio 10:$i 2>/dev/null; done
	[ -n "$DEF" ] && dcb app del dev "$S1" default-prio 7 2>/dev/null
	tc qdisc del dev "$S2" root 2>/dev/null
	for n in qpr_1 qpr_2; do ip netns del $n 2>/dev/null; done
	netns_wait "$H1" "$H2"
	link_restore "$H1" "$S1" "$S2" "$H2"
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

csum() {	# <header in hex>: the IPv4 header checksum
	local h=$1 s=0
	while [ -n "$h" ]; do s=$((s + 0x${h:0:4})); h=${h:4}; done
	while [ $s -gt 65535 ]; do s=$(((s & 65535) + (s >> 16))); done
	printf "%04x" $((~s & 65535))
}
stream() {	# <destination> [pcp=<n>] [dscp=<n>|other]: frames of 1400 bytes from H1, until stopped
	local dst=${1//:/} tag= h ips=c0000201c0000202 body
	shift
	body=88b5$(printf "%02772d" 0)
	for x in "$@"; do
		case $x in
		pcp=*) tag=8100$(printf "%x" $((${x#*=} * 2)))000 ;;
		dscp=*)
			h=45$(printf "%02x" $((${x#*=} * 4)))056a000000004011	# 1386 bytes of IPv4, UDP
			body=0800$h$(csum "${h}0000$ips")$ips$(printf "%04x%04x%04x%04x" 7 9 1366 0)$(printf "%02716d" 0) ;;
		esac
	done
	ip netns exec qpr_1 mausezahn "$H1" -q -c 0 "$(echo "${dst}020000000f01$tag$body" | sed 's/../&:/g; s/:$//')" >/dev/null 2>&1 &
	PIDS="$PIDS $!"
}
rx() { ip netns exec qpr_2 cat "/sys/class/net/$1/statistics/rx_bytes"; }
share() {	# <stream A> <stream B>: sets A to its share in percent, and RATE to both together in kbit/s
	local a b
	# shellcheck disable=SC2086
	{ stream $MB $2; stream $MA $1; }
	sleep 2
	a=$(rx qpr_a); b=$(rx qpr_b)
	sleep $SEC
	a=$(($(rx qpr_a) - a)); b=$(($(rx qpr_b) - b))
	# shellcheck disable=SC2086
	{ kill $PIDS; wait $PIDS; } 2>/dev/null
	PIDS=; sleep 1	# the queues drain
	RATE=$(((a + b) * 8 / 1000 / SEC)); A=0
	[ $((a + b)) -gt 0 ] && A=$((100 * a / (a + b)))
}
result() {	# <name> <ok>
	if [ "$2" = 1 ]; then PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "$1" "$A % of $RATE kbit/s"
	else FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "$1" "$A % of $RATE kbit/s"; fi
}
wins() { share "$2" "$3"; result "$1" $((A >= 85)); }	# <name> <stream that has to win> <the other one>
even() { share "$2" "$3"; result "$1" $((A >= 25 && A <= 75)); }

echo "# qos-prio on $H1-$S1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
ip link add $BR type bridge vlan_filtering 1 mcast_snooping 0
for p in "$S1" "$S2"; do ip link set "$p" master $BR; ip link set "$p" up; done
ip link set $BR up
for x in "1 $H1" "2 $H2"; do
	n=${x%% *}; d=${x#* }
	ip netns add qpr_$n; ip link set "$d" netns qpr_$n
	ip netns exec qpr_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n qpr_$n link set "$d" up
done
for x in "a $MA" "b $MB"; do
	ip -n qpr_2 link add qpr_${x%% *} link "$H2" address "${x#* }" type macvlan mode private && ip -n qpr_2 link set qpr_${x%% *} up ||
		{ echo "ABORT: cannot create a macvlan device (kmod-macvlan)"; exit 1; }
done
tc qdisc replace dev "$S2" root handle 10: ets bands 8 strict 2 quanta 1000 1000 1000 1000 1000 1000 priomap 7 6 5 4 3 2 1 0 2>"$T/err" ||
	{ echo "SKIP: no ets (kmod-sched-ets): $(head -1 "$T/err")"; exit 0; }
tc qdisc show dev "$S2" | grep -q offloaded || { echo "SKIP: the driver does not offload ets, no queue has priority"; exit 0; }
# Flow control off at the sender as well: S1 would pause H1 and so hold back both streams alike
for x in "$H1" "$S1" "$S2" "$H2"; do
	ns=
	[ "$x" = "$H1" ] && ns="ip netns exec qpr_1"
	[ "$x" = "$H2" ] && ns="ip netns exec qpr_2"
	$ns ethtool -A "$x" autoneg off rx off tx off 2>/dev/null
	[ "$x" = "$S2" ] || [ "$x" = "$H2" ] || continue
	$ns ethtool -s "$x" speed 10 duplex full autoneg off 2>/dev/null
done
need_link "$S1" "$S2" "qpr_1:$H1" "qpr_2:$H2"
[ "$(cat "/sys/class/net/$S2/speed" 2>/dev/null)" = 10 ] || { echo "SKIP: $S2 does not run at 10 Mbit/s, so nothing is contended"; exit 0; }
sleep 2

even "1. the same priority shares the port (control)" "pcp=0 other" "pcp=0 other"
[ "$RATE" -ge 8000 ] || { echo "ABORT: only $RATE kbit/s arrive, the port is not full"; exit 1; }
wins "2. PCP 7 before PCP 6" "pcp=7 other" "pcp=6 other"
wins "3. PCP 6 before PCP 0" "pcp=6 other" "pcp=0 other"

asis() {	# nothing to set, so nothing to expect: say what the switch does
	share "dscp=56" "dscp=0"
	if [ "$A" -ge 85 ]; then echo "NOTE: untagged, DSCP 56 goes before DSCP 0 ($A % of $RATE kbit/s)"
	else echo "NOTE: untagged, the DSCP gives no priority (DSCP 56 against 0: $A % of $RATE kbit/s)"; fi
}
newtag() {	# in S1 without a tag, out of S2 with one: nothing says which priority has to be in it, so only a NOTE
	command -v tcpdump >/dev/null 2>&1 || return
	bridge vlan add dev "$S2" vid 1	# leaves with its tag now
	ip netns exec qpr_2 timeout 6 tcpdump -nn -e -c 3 -i "$H2" "vlan and ether src 02:00:00:00:0f:01" >"$T/tag" 2>/dev/null & TD=$!
	sleep 2; stream $MA other; sleep 1
	# shellcheck disable=SC2086
	{ kill $PIDS; wait $PIDS; } 2>/dev/null
	PIDS=; wait $TD
	echo "NOTE: 9d. a tag that the switch adds carries priority $(sed -n 's/.*vlan 1, p \([0-7]\).*/\1/p' "$T/tag" | sort -u | tr '\n' ' ')(default priority 7)"
	bridge vlan add dev "$S2" vid 1 pvid untagged; sleep 1
}
if ! command -v dcb >/dev/null 2>&1; then
	asis
	echo "SKIP: 4. to 10.: no dcb (package dcb)"
	echo "SUMMARY: PASS=$PASS FAIL=$FAIL"; [ "$FAIL" -eq 0 ]; exit
fi
# DSA fills the table once, when it creates the port, and the kernel empties it when the port changes its network namespace, which
# other tests have it do. The switch goes on with its own map. A switch with one map for all ports also takes no entry that another
# port still has. So add an entry that no port has, and delete it again
if dcb app add dev "$S1" dscp-prio 10:7 2>"$T/err" && dcb app del dev "$S1" dscp-prio 10:7 2>"$T/err"; then
	MAP=1
fi
if [ -z "$MAP" ]; then
	asis
	echo "SKIP: 4. to 8.: the driver has no DSCP map to set (dcb app, CONFIG_DCB): $(head -1 "$T/err")"
else
	wins "4. DSCP 56 before DSCP 0" "dscp=56" "dscp=0"
	wins "5. DSCP 48 before DSCP 10" "dscp=48" "dscp=10"
	dcb app add dev "$S1" dscp-prio 10:7 2>"$T/err" || echo "NOTE: 6. an entry is refused: $(head -1 "$T/err")"
	wins "6. DSCP 10 mapped to 7 as well: before DSCP 48" "dscp=10" "dscp=48"
	dcb app del dev "$S1" dscp-prio 10:7 2>"$T/err" || echo "NOTE: 7. an entry is not deleted: $(head -1 "$T/err")"
	wins "7. that entry deleted: behind it again" "dscp=48" "dscp=10"
	# The new entry is added before the old one goes, so a driver must not fall back to the default for the DSCP. "dcb app replace"
	# does it in this order as well, but it would delete an entry that a port in a namespace has lost: then DSA writes the old
	# priority into the switch, and dcb reports no error
	if dcb app add dev "$S1" dscp-prio 10:5 2>"$T/err" && dcb app add dev "$S1" dscp-prio 10:7 2>"$T/err" &&
	   dcb app del dev "$S1" dscp-prio 10:5 2>"$T/err"; then
		wins "7b. an entry replaced by a higher one: before DSCP 48" "dscp=10" "dscp=48"
		dcb app del dev "$S1" dscp-prio 10:7 2>/dev/null
		wins "7c. and back" "dscp=48" "dscp=10"
	else
		echo "NOTE: no case 7b, an entry is refused: $(head -1 "$T/err")"
	fi
	wins "8. a tag counts more than the DSCP" "pcp=6 dscp=0" "pcp=0 dscp=56"
fi

if dcb app add dev "$S1" default-prio 7 2>"$T/err"; then
	DEF=1
	wins "9. default priority 7: untagged, not IP, before PCP 6" "other" "pcp=6 other"
	[ -z "$MAP" ] || wins "9c. it does not count for IP, which has a DSCP" "pcp=6 other" "dscp=0"
	newtag
	dcb app del dev "$S1" default-prio 7; DEF=
	wins "9b. deleted: behind it" "pcp=6 other" "other"
else
	echo "SKIP: 9. no default priority of a port: $(head -1 "$T/err")"
fi

TRUST=$(dcb apptrust show dev "$S1" 2>/dev/null | sed -n 's/^order: *//p')
if [ -n "$TRUST" ] && [ -n "$MAP" ] && dcb apptrust set dev "$S1" order pcp 2>"$T/err"; then
	wins "10. only PCP trusted: DSCP 56 without a tag is nothing" "pcp=6 other" "dscp=56"
	if dcb apptrust set dev "$S1" order dscp 2>"$T/err"; then
		wins "10b. only DSCP trusted: PCP 7 is nothing" "dscp=48" "pcp=7 dscp=0"
	else
		echo "NOTE: 10b. refused: $(head -1 "$T/err")"
	fi
	if dcb apptrust set dev "$S1" order 2>"$T/err"; then
		even "10c. nothing trusted: PCP 7 and DSCP 56 are the same" "pcp=7 other" "dscp=56"
	else
		echo "NOTE: 10c. refused: $(head -1 "$T/err")"
	fi
	# shellcheck disable=SC2086
	dcb apptrust set dev "$S1" order $TRUST
	wins "10d. as at the start: the DSCP counts again" "dscp=48" "dscp=10"
else
	echo "SKIP: 10. the driver has no choice of what to trust (dcb apptrust)"
	TRUST=
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
