#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Do offloaded rate limits limit, at about the rate they were given, and only what they should?
#
# The host sends as fast as the CPU of the switch can, clearly more than the limit, or the case is skipped. What arrives is
# counted at the other host. A limit the driver refuses is listed as a NOTE: it works in software then.
#
# Runs ON the switch with two cable loops: H1 <-> S1 and S2 <-> H2. S1 and S2 are in a bridge, the hosts in namespaces.
#
#   1  control: without a limit more than twice the limit arrives
#   2  matchall police on the ingress port
#   2b flower police without a key, the other way to ask for it; drivers take one or both
#   3  flower police for one address, the other one is not limited
#   4  broadcast police in frames per second (storm control), unicast is not limited
#   5  a root tbf on the egress port
#   6  everything is as before once the limits are gone
#
# Usage: bash tc-rate.sh <h1> <s1> <s2> <h2>
#   NOHW=1: without skip_sw (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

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
M1=02:00:00:00:0d:01; M2=02:00:00:00:0d:02; M3=02:00:00:00:0d:03

cleanup() {
	trap "" INT TERM
	tc qdisc del dev "$S1" clsact 2>/dev/null; tc qdisc del dev "$S2" root 2>/dev/null
	for n in tcr_1 tcr_2; do ip netns del $n 2>/dev/null; done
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
	if [ "$2" = 1 ]; then PASS=$((PASS + 1)); printf "PASS: %-50s %s\n" "$1" "$3"; else FAIL=$((FAIL + 1)); printf "FAIL: %-50s %s\n" "$1" "$3"; fi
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
	FPS=$((a * 100 / t)); OTH=$((b * 100 / t))
}
kbit() { echo $(($1 * 1046 * 8 / 1000)); }	# <frames per second>: 1042 bytes and the FCS
near() { [ "$1" -ge $(($2 * 70 / 100)) ] && [ "$1" -le $(($2 * 130 / 100)) ]; }	# <measured> <limit>
note() { echo "NOTE: $1: not offloaded: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"; }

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
# All four ends: a switch port still shows its old link for a second after the move of the other end took it down
links() {
	{ cat "/sys/class/net/$S1/carrier" "/sys/class/net/$S2/carrier"
	ip netns exec tcr_1 cat "/sys/class/net/$H1/carrier"; ip netns exec tcr_2 cat "/sys/class/net/$H2/carrier"; } 2>/dev/null | tr -d '\n'
}
for _ in $(seq 1 20); do [ "$(links)" = 1111 ] && break; sleep 1; done
[ "$(links)" = 1111 ] || { echo "ABORT: no link on $H1, $S1, $S2 or $H2"; exit 1; }
# No static entries for the two addresses: on a driver with one FDB for all ports H2 would look them up as well and drop
tc qdisc add dev "$S1" clsact || { echo "ABORT: no clsact (kmod-sched)"; exit 1; }
sleep 3

load $M2; k=$(kbit "$FPS")
if [ "$k" -lt $((KBIT * 2)) ] || [ "$FPS" -lt $((PPS * 2)) ]; then
	echo "SKIP: the host sends only $k kbit/s, $FPS frames/s: too little to test a limit of $KBIT kbit/s $(head -1 "$T/mz")"; exit 0
fi
check "1. control: no limit" 1 "$k kbit/s, $FPS frames/s"

# shellcheck disable=SC2086
if tc filter add dev "$S1" ingress pref 1 protocol all matchall $SW action police rate ${KBIT}kbit burst 16k conform-exceed drop/ok 2>"$T/err"; then
	load $M2; k=$(kbit "$FPS"); near "$k" $KBIT && ok=1 || ok=0
	check "2. matchall police on the port" $ok "$k kbit/s"
	tc filter del dev "$S1" ingress pref 1
else note "2. matchall police"; fi

# shellcheck disable=SC2086
if tc filter add dev "$S1" ingress pref 1 protocol all flower $SW action police rate ${KBIT}kbit burst 16k conform-exceed drop/ok 2>"$T/err"; then
	load $M2; k=$(kbit "$FPS"); near "$k" $KBIT && ok=1 || ok=0
	check "2b. flower police without a key" $ok "$k kbit/s"
	tc filter del dev "$S1" ingress pref 1
else note "2b. flower police without a key"; fi

# shellcheck disable=SC2086
if tc filter add dev "$S1" ingress pref 1 protocol all flower $SW dst_mac $M2 action police rate ${KBIT}kbit burst 16k conform-exceed drop/ok 2>"$T/err"; then
	load $M2; k=$(kbit "$FPS"); near "$k" $KBIT && ok=1 || ok=0
	load $M3; o=$(kbit "$OTH"); [ "$o" -ge $((KBIT * 2)) ] || ok=0
	check "3. flower police for one address" $ok "$k kbit/s, another address $o kbit/s"
	tc filter del dev "$S1" ingress pref 1
else note "3. flower police"; fi

# shellcheck disable=SC2086
if tc filter add dev "$S1" ingress pref 1 protocol all flower $SW dst_mac ff:ff:ff:ff:ff:ff action police pkts_rate $PPS pkts_burst 32 conform-exceed drop/ok 2>"$T/err"; then
	load ff:ff:ff:ff:ff:ff; b=$FPS; near "$b" $PPS && ok=1 || ok=0
	load $M2; [ "$FPS" -ge $((PPS * 2)) ] || ok=0
	check "4. broadcast police in frames per second" $ok "$b broadcasts/s, unicast $FPS frames/s"
	tc filter del dev "$S1" ingress pref 1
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

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
