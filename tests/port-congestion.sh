#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does one slow port cost the others? (RTL838x / RTL839x / RTL93xx)
#
# All ports share the packet buffer. A port that gets more than it can send
# fills it until the switch reports congestion, and from then on every queue of
# every port is cut to a threshold. If that is too small, short bursts to ports
# that have nothing to do with the slow one get lost.
#
# Runs ON the switch with three cable loops, R1, R2 and R3 in one bridge:
#   R1 <-> P1  the sender
#   R2 <-> P2  the slow port: 10 Mbit/s, and gets 20
#   R3 <-> P3  another port, also at 10 Mbit/s, which gets bursts of 16 frames
# The frames are counted by the switch, as they come in at the far end.
#
# The CPU has one core, so whatever else it does must not stop the load, or the
# congestion ends: the load waits in a tbf on P1, from where the kernel goes on
# sending it. A burst is one large ping, which the kernel cuts into fragments at
# once, and passes the load in a prio.
#
#   1  the bursts alone arrive
#   2  the slow port drops, so it is full (without this, 3 says nothing)
#   3  the bursts arrive as well while it is full
#
# Usage: bash port-congestion.sh <r1> <p1> <r2> <p2> <r3> <p3>
#   BURSTS=<n>    bursts per case (default 300)
#   LEN=<frames>  frames in a burst (default 16, about 24 kB). 10 arrive even with the default threshold of RTL838x, and 16 are
#                 what a queue may hold on a switch with 10 ports. 20 arrived only from a CPU too slow to send them at once
#   LOSS=<%>      what may get lost (default 1)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}; R3=${5:-}; P3=${6:-}
if [ -z "$P3" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2> <r3> <p3>"
	echo "  Cable loops required: r1-p1, r2-p2 and r3-p3 (all 6 outside any bridge)"
	exit 2
fi
for cmd in ip bridge tc ethtool mausezahn awk; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BURSTS=${BURSTS:-300}; LEN=${LEN:-16}; LOSS=${LOSS:-1}
BR=br_cong
A=02:00:00:00:77:01; B=02:00:00:00:77:02; C=02:00:00:00:77:03
PASS=0
FAIL=0
LOAD=
V6=$(for p in "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"; do echo "$p:$(cat "/proc/sys/net/ipv6/conf/$p/disable_ipv6" 2>/dev/null)"; done)
link_save "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"

cleanup() {
	trap "" INT TERM
	[ -n "$LOAD" ] && kill "$LOAD" 2>/dev/null
	tc qdisc del dev "$P1" root 2>/dev/null || true
	ip addr del 198.18.77.1/24 dev "$P1" 2>/dev/null || true
	for p in "$R1" "$R2" "$R3"; do ip link set "$p" nomaster 2>/dev/null || true; done
	ip link del $BR 2>/dev/null || true
	link_restore "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"
	for v in $V6; do echo "${v#*:}" >"/proc/sys/net/ipv6/conf/${v%:*}/disable_ipv6" 2>/dev/null; done
}
trap cleanup EXIT
trap "exit 130" INT TERM

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-50s  %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-50s  %s\n" "$1" "$3"
	fi
}
rx() { cat "/sys/class/net/$1/statistics/rx_packets"; }
tx() { cat "/sys/class/net/$1/statistics/tx_packets"; }

bursts() {	# sets SENT and GOT
	local r i
	r=$(rx "$P3"); SENT=$((BURSTS * LEN))
	# The congestion comes and goes about every 30 ms. Bursts that keep step with it would always meet it, or never
	for i in 0.041 0.053 0.067; do
		ping -q -n -Q 0x10 -S 200000 -c $((BURSTS / 3)) -i $i -W 1 -s $((LEN * 1480 - 100)) 198.18.77.3 >/dev/null 2>&1
	done
	sleep 4	# some families read the counters only every 3 s
	GOT=$(($(rx "$P3") - r))
	[ $GOT -le $((SENT + SENT / 50)) ] || { echo "ABORT: $GOT frames instead of $SENT, the load is flooded as well"; exit 1; }
}
arrived() { awk -v s="$SENT" -v g="$GOT" -v l="$LOSS" 'BEGIN {exit !(g >= s * (1 - l / 100))}' && ok=1 || ok=0; }
lost() { awk -v s="$SENT" -v g="$GOT" 'BEGIN {d = s - g; if (d < 0) d = 0; printf "%d of %d lost (%.1f %%)", d, s, 100 * d / s}'; }

echo "# port-congestion on $R1-$P1 / $R2-$P2 / $R3-$P3 ($(uname -r), $(date '+%F %T')), $BURSTS bursts of $LEN frames"
for p in "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"; do
	echo 1 >"/proc/sys/net/ipv6/conf/$p/disable_ipv6"
	ip link set "$p" up
	ethtool -A "$p" autoneg off rx off tx off 2>/dev/null
done
ip link add $BR type bridge vlan_filtering 0 mcast_snooping 0 ageing_time 100000
echo 1 >/proc/sys/net/ipv6/conf/$BR/disable_ipv6
for p in "$R1" "$R2" "$R3"; do ip link set "$p" master $BR; done
ip link set $BR up
for p in "$R2" "$P2" "$R3" "$P3"; do ethtool -s "$p" speed 10 duplex full autoneg off; done
need_link "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"; sleep 2
for p in "$R2" "$R3"; do
	[ "$(cat "/sys/class/net/$p/speed")" = 10 ] || { echo "SKIP: $p does not run at 10 Mbit/s, so nothing is slow"; exit 0; }
done
# Not learnt: an entry that ages out would have the load flooded to R3. Until a fix of late 2026 DSA keeps the shortest ageing
# time any port ever had, such as the 10 s of the kernel selftests
bridge fdb replace $B dev "$R2" master static && bridge fdb replace $C dev "$R3" master static || { echo "ABORT: no static entries"; exit 1; }
sleep 1
ip addr add 198.18.77.1/24 dev "$P1"; ip neigh replace 198.18.77.3 lladdr $C dev "$P1" nud permanent
# TOS 0x10 is skb priority 6, which goes to band 1 of the prio; 0 goes to band 2
tc qdisc add dev "$P1" root handle 1: prio && tc qdisc add dev "$P1" parent 1:2 handle 20: tbf rate 20mbit burst 3100 limit 1m ||
	{ echo "ABORT: needs sch_prio and sch_tbf"; exit 1; }

bursts; arrived
check "1. the bursts alone" $ok "$(lost)"

mausezahn "$P1" -q -c 0 -p 1400 -a $A -b $B -A 198.18.77.1 -B 198.18.77.2 -t udp "sp=7,dp=9" >/dev/null 2>&1 & LOAD=$!
sleep 3
t=$(tx "$P1"); r=$(rx "$P2"); sleep 6; t=$(($(tx "$P1") - t)); r=$(($(rx "$P2") - r))
# 10 Mbit/s are about 850 of these frames per second
[ "$r" -ge 3000 ] && [ "$t" -gt $((r * 3 / 2)) ] && ok=1 || ok=0
check "2. the slow port gets more than it can send" $ok "sent $t, arrived $r in 6 s"
if [ "$r" -lt 3000 ]; then echo "NOTE: 2. the port sends far less than 10 Mbit/s, see port-speeds.sh"
elif [ $ok = 0 ]; then echo "NOTE: 2. the CPU does not send enough to fill the buffer"; fi

bursts; arrived
check "3. the same while another port is full" $ok "$(lost)"
kill "$LOAD" 2>/dev/null; wait "$LOAD" 2>/dev/null; LOAD=

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
