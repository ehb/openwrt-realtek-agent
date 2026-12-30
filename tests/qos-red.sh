#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does RED keep the queue of a slow port short, and leave the ports without it alone? (RTL838x / RTL93xx)
#
# A port of 10 Mbit/s that gets more than that fills its queue, and everything through it waits. RED drops earlier, so the
# queue stays between its two limits. The switch may have one drop algorithm for all ports (RTL838x), so the port next to it
# must not change. The length of the queue is seen as the round trip time of a ping that shares it: 10 kB are 8 ms.
#
# Runs ON the switch with three cable loops, R1, R2 and R3 in one bridge, the far ends in namespaces:
#   R1 <-> P1  the sender
#   R2 <-> P2  and  R3 <-> P3  the slow ports
#
#   1  without RED both queues are long (without this, the rest says nothing)
#   2  RED at the root of R2: its queue is short and the port still full
#   3  R3, which has no RED, is as before
#   4  both have RED, each with its own limits
#   5  RTL838x has room for two settings: a third stays in software, and the port that has the first keeps it
#   6  RED on a band of ETS
#   7  RED that marks instead of dropping (ecn) stays in software
#   8  without RED again: long, as in 1
#
# On veth pairs (NOHW=1) nothing is slow: there a tbf of 10 Mbit/s sits above the qdisc under test.
#
# Usage: bash qos-red.sh <r1> <p1> <r2> <p2> <r3> <p3>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}; R3=${5:-}; P3=${6:-}
if [ -z "$P3" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2> <r3> <p3>"
	echo "  Cable loops required: r1-p1, r2-p2 and r3-p3 (all 6 outside any bridge)"
	exit 2
fi
for cmd in ip bridge tc ethtool awk; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_qred
NOHW=${NOHW:-}
NET=198.18.78
LONG=50		# ms, a queue nobody keeps short is longer than that: 62 kB
# limits in bytes; at 10 Mbit/s 15000 to 45000 are 12 to 36 ms, 30000 to 75000 are 24 to 60 ms. The load needs a loss of 14 %,
# and RTL93xx has no probability above 0.249
SHORT="limit 400000 min 15000 max 45000 avpkt 1500 burst 20 bandwidth 10mbit probability 0.24"
WIDE="limit 400000 min 30000 max 75000 avpkt 1500 burst 32 bandwidth 10mbit probability 0.2"
OTHER="limit 400000 min 20000 max 60000 avpkt 1500 burst 26 bandwidth 10mbit probability 0.22"
ETS="ets bands 8 strict 8 priomap 7 6 5 4 3 2 1 0"
PASS=0
FAIL=0
PIDS=
T=$(mktemp -d)
link_save "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"
MAC1=$(cat "/sys/class/net/$P1/address"); MAC2=$(cat "/sys/class/net/$P2/address"); MAC3=$(cat "/sys/class/net/$P3/address")

cleanup() {
	trap "" INT TERM
	for i in $PIDS; do kill "$i" 2>/dev/null; done
	for p in "$R2" "$R3"; do tc qdisc del dev "$p" root 2>/dev/null; done
	ip netns exec qred_1 tc qdisc del dev "$P1" root 2>/dev/null
	for n in 1 2 3; do ip netns del qred_$n 2>/dev/null; done
	netns_wait "$P1" "$P2" "$P3"
	for p in "$P1 $MAC1" "$P2 $MAC2" "$P3 $MAC3"; do ip link set "${p% *}" address "${p#* }" 2>/dev/null; done
	link_restore "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"
	for p in "$R1" "$R2" "$R3"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-56s  %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-56s  %s\n" "$1" "$3"
	fi
}

# qdisc <port> [<qdisc and its arguments>]: at the root of the port, or below the tbf that makes a veth slow; without one, none
qdisc() {
	local p=$1 at=root; shift
	tc qdisc del dev "$p" root 2>/dev/null
	if [ -n "$NOHW" ]; then
		tc qdisc add dev "$p" root handle 5: tbf rate 10mbit burst 3100 limit 200000 || return 1
		at="parent 5:1"
	fi
	# shellcheck disable=SC2086
	[ $# = 0 ] || tc qdisc add dev "$p" $at handle 10: "$@"
}
in_hw() { [ -n "$NOHW" ] || tc qdisc show dev "$1" | grep "qdisc red $2: " | grep -q offloaded; }	# <port> <handle>

rx() { ip netns exec "qred_$1" cat "/sys/class/net/$2/statistics/rx_bytes"; }
# rx_now <n> <port>: "<bytes> <ms>" just after the counter has moved: RTL931x reads its counters only every 3 s, and a window
# that starts and ends anywhere in between is wrong by up to 3 s
rx_now() {
	local a b i=0
	a=$(rx "$1" "$2")
	while b=$(rx "$1" "$2"); [ "$b" = "$a" ] && [ $i -lt 40 ]; do sleep 0.1; i=$((i + 1)); done
	echo "$b $(awk '{printf "%d", $1 * 1000}' /proc/uptime)"
}
# measure [2|3]: fills both slow ports, or only one, and sets D2, D3 (ms, 0 if nothing came back) and K2, K3 (kbit/s that arrive).
# The load is one large ping per port to an address nobody has. The kernel cuts it into fragments, which costs a slow CPU less
# than single frames, and a tbf on P1 sends both loads on evenly, 11.5 Mbit/s each. The pings that measure pass it in a prio: in
# step with the bursts of the load they would always meet the same end of the queue
measure() {
	local a b t i p was=() since=()
	for i in ${1:-2 3}; do
		ip netns exec qred_1 ping -q -n -S 400000 -s $((LEN * 1480 - 100)) -i 0.005 $NET.1$i >/dev/null 2>&1 &
		PIDS="$PIDS $!"
	done
	sleep 3
	for i in ${1:-2 3}; do p=P$i; read -r a t < <(rx_now "$i" "${!p}"); was[i]=$a since[i]=$t; done
	ip netns exec qred_1 ping -q -n -Q 0x10 -c 40 -i 0.15 -W 1 $NET.2 >"$T/2" 2>/dev/null & i=$!
	ip netns exec qred_1 ping -q -n -Q 0x10 -c 40 -i 0.15 -W 1 $NET.3 >"$T/3" 2>/dev/null; wait $i
	for i in ${1:-2 3}; do
		p=P$i; read -r b t < <(rx_now "$i" "${!p}")
		printf -v "K$i" %d $(((b - was[i]) * 8 / (t - since[i])))
	done
	D2=$(awk -F/ '/^rtt|^round-trip/ {d = $5} END {print int(d)}' "$T/2"); D3=$(awk -F/ '/^rtt|^round-trip/ {d = $5} END {print int(d)}' "$T/3")
	# shellcheck disable=SC2086
	{ kill $PIDS; wait $PIDS; } 2>/dev/null
	PIDS=; sleep 1	# the queues drain
}
full() { [ "$1" -ge 8500 ]; }
# Without RED the two ports share what is left of the packet buffer, and not always in halves: one after the other
measure_each() { local d k; measure 2; d=$D2 k=$K2; measure 3; D2=$d K2=$k; }

echo "# qos-red on $R1-$P1 / $R2-$P2 / $R3-$P3 ($(uname -r), $(date '+%F %T'))"
ip link add $BR type bridge vlan_filtering 0 mcast_snooping 0 && ip link set $BR up || { echo "ABORT: cannot create a bridge"; exit 1; }
echo 1 >/proc/sys/net/ipv6/conf/$BR/disable_ipv6
n=0
for x in "$R1 $P1" "$R2 $P2" "$R3 $P3"; do
	n=$((n + 1)); r=${x% *}; p=${x#* }
	ip netns add qred_$n; ip link set "$p" netns qred_$n
	ip netns exec qred_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n qred_$n link set "$p" address 02:00:00:00:78:0$n
	ip -n qred_$n link set "$p" up; ip -n qred_$n addr add $NET.$n/24 dev "$p"
	ip link set "$r" master $BR; ip link set "$r" up
	ethtool -A "$r" autoneg off rx off tx off 2>/dev/null
	ip netns exec qred_$n ethtool -A "$p" autoneg off rx off tx off 2>/dev/null
	[ $n = 1 ] || [ -n "$NOHW" ] && continue
	ethtool -s "$r" speed 10 duplex full autoneg off 2>/dev/null
	ip netns exec qred_$n ethtool -s "$p" speed 10 duplex full autoneg off 2>/dev/null
done
need_link "$R1" "$R2" "$R3" "qred_1:$P1" "qred_2:$P2" "qred_3:$P3"
for p in "$R2" "$R3"; do
	[ -n "$NOHW" ] || [ "$(cat "/sys/class/net/$p/speed")" = 10 ] || { echo "SKIP: $p does not run at 10 Mbit/s, so nothing is slow"; exit 0; }
	qdisc "$p" || { echo "ABORT: no tbf"; exit 1; }
done
for x in "2 $R2" "3 $R3"; do	# the hosts, and the addresses the load goes to
	n=${x% *}; r=${x#* }
	bridge fdb replace 02:00:00:00:78:0$n dev "$r" master static && bridge fdb replace 02:00:00:00:78:1$n dev "$r" master static ||
		{ echo "ABORT: no static entries"; exit 1; }
	ip -n qred_1 neigh replace $NET.$n lladdr 02:00:00:00:78:0$n dev "$P1" nud permanent
	ip -n qred_1 neigh replace $NET.1$n lladdr 02:00:00:00:78:1$n dev "$P1" nud permanent
	ip netns exec qred_1 ping -q -c 2 -W 2 $NET.$n >/dev/null 2>&1 || { echo "ABORT: no ping to $NET.$n (firewall?)"; exit 1; }
done

if ! qdisc "$R2" red $SHORT 2>"$T/err"; then echo "SKIP: no red (kmod-sched-red): $(head -n1 "$T/err")"; exit 0; fi
in_hw "$R2" 10 || { echo "SKIP: the driver does not offload RED: $(tc qdisc show dev "$R2" | head -n1 | cut -c1-70)"; exit 0; }
qdisc "$R2"

# Frames per ping for 1100 frames/s: the timer of the kernel decides how often a ping really sends
LEN=$(ip netns exec qred_1 ping -q -n -w 2 -i 0.005 $NET.12 2>/dev/null | awk '/transmitted/ {n = $1; sub(/.*time /, ""); t = $0 + 0}
	END {if (n && t) {x = 1100 * t / 1000 / n; print int(x) + (x > int(x))}}')
[ "${LEN:-0}" -ge 1 ] && [ "$LEN" -le 40 ] || { echo "ABORT: ping sends too seldom for a load (${LEN:-no} frames each would be needed)"; exit 1; }
# TOS 0x10 goes to band 1 of the prio, the load to band 2
ip netns exec qred_1 tc qdisc add dev "$P1" root handle 1: prio &&
	ip netns exec qred_1 tc qdisc add dev "$P1" parent 1:2 handle 20: tbf rate 23mbit burst 3100 limit 150000 ||
	{ echo "ABORT: needs sch_prio and sch_tbf"; exit 1; }
measure_each
[ "$D2" -gt $LONG ] && [ "$D3" -gt $LONG ] && full "$K2" && full "$K3" && ok=1 || ok=0
check "1. without RED the queues are long" $ok "$D2 and $D3 ms, $K2 and $K3 kbit/s"
[ $ok = 1 ] || { echo "ABORT: the ports are not full, or something else keeps the queues short"; exit 1; }

qdisc "$R2" red $SHORT
measure
[ "$D2" -ge 5 ] && [ "$D2" -le 45 ] && full "$K2" && in_hw "$R2" 10 && ok=1 || ok=0
check "2. RED keeps it short, and the port full" $ok "$D2 ms (12 to 36), $K2 kbit/s"
[ "$D3" -gt $LONG ] && full "$K3" && ok=1 || ok=0
check "3. the port next to it has none and is as before" $ok "$D3 ms, $K3 kbit/s"

LIM="24 to 60"
qdisc "$R3" red $WIDE
# RTL93xx has one setting for all ports
in_hw "$R3" 10 || { echo "NOTE: 4. a second setting is not offloaded, both ports get the same"; LIM="12 to 36"; qdisc "$R3" red $SHORT; }
measure
[ "$D2" -ge 5 ] && [ "$D2" -le 45 ] && full "$K2" && in_hw "$R2" 10 && ok=1 || ok=0
check "4a. both have RED: the first" $ok "$D2 ms (12 to 36), $K2 kbit/s"
[ "$D3" -ge $((${LIM%% *} - 7)) ] && [ "$D3" -le $((${LIM##* } + 9)) ] && full "$K3" && in_hw "$R3" 10 && ok=1 || ok=0
check "4b. the second, with its own limits" $ok "$D3 ms ($LIM), $K3 kbit/s"

if [ -z "$NOHW" ] && [ "$LIM" = "24 to 60" ] && hw_soc; then
	if qdisc "$R3" $ETS 2>/dev/null && tc qdisc add dev "$R3" parent 10:8 handle 21: red $WIDE && in_hw "$R3" 21; then
		tc qdisc add dev "$R3" parent 10:7 handle 22: red $OTHER
		! in_hw "$R3" 22 && in_hw "$R2" 10 && ok=1 || ok=0
		check "5a. a third setting stays in software" $ok "$(tc qdisc show dev "$R3" | grep 'red 22:' | cut -c1-60)"
		tc qdisc del dev "$R3" parent 10:7
		in_hw "$R3" 21 && in_hw "$R2" 10 && ok=1 || ok=0
		check "5b. the second is back once the third has gone" $ok ""
	else
		echo "SKIP: 5. no ets with RED on a band"
	fi
fi
qdisc "$R3"

if qdisc "$R2" $ETS 2>/dev/null && tc qdisc add dev "$R2" parent 10:8 handle 21: red $SHORT; then
	measure
	[ "$D2" -ge 5 ] && [ "$D2" -le 45 ] && full "$K2" && in_hw "$R2" 21 && ok=1 || ok=0
	check "6. RED on a band of ETS" $ok "$D2 ms (12 to 36), $K2 kbit/s"
else
	echo "SKIP: 6. no ets (kmod-sched-ets)"
fi

if [ -z "$NOHW" ]; then
	qdisc "$R2"; qdisc "$R2" red $SHORT ecn
	in_hw "$R2" 10 && ok=0 || ok=1
	check "7. RED with ecn stays in software" $ok "$(tc qdisc show dev "$R2" | head -n1 | cut -c1-60)"
fi

qdisc "$R2"
measure_each
[ "$D2" -gt $LONG ] && [ "$D3" -gt $LONG ] && full "$K2" && full "$K3" && ok=1 || ok=0
check "8. without RED again as in 1" $ok "$D2 and $D3 ms, $K2 and $K3 kbit/s"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
