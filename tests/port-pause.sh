#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does a port send and obey pause frames as "ethtool -A" says?
#
# A port without the pause bits in its register may still follow what its PHY has negotiated. Then "autoneg off rx on tx off"
# is shown by "ethtool -a" but changes nothing. That goes unseen with "rx off tx off", as the port then offers nothing and
# nothing is negotiated.
#
# Runs ON the switch with two cable loops: H1 <-> S1 and S2 <-> H2, S1 and S2 in one bridge. S2 runs at 10 Mbit/s and gets
# far more from H1, so the switch is congested, and S1 pauses H1 if it may. Counted are the pause frames that S1 sends and
# H1 receives, and whether H1 slows down. H2 is alone in a second bridge, which drops the frames.
#
#   1  both ports as they are, flow control negotiated: S1 sends pause frames and H1 obeys (without this the rest is skipped)
#   2  S1 "autoneg off rx on tx off": it sends none, and H1 goes on at full speed
#   3  the same after the link was down
#   4  S1 "autoneg off rx on tx on", H1 "autoneg off rx off tx off": S1 sends them, H1 does not care
#   5  S1 "autoneg off rx off tx on", H1 "autoneg on rx on tx off": S1 sends them and H1 obeys, as the two have negotiated
#   6  both negotiate again: as in 1
#
# On RTL838x the packet generator of the switch is the load. Elsewhere the CPU sends, and may be too slow to say whether H1 slows
# down: then only the pause frames count.
#
# Usage: bash port-pause.sh <s1> <h1> <s2> <h2>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

S1=${1:-}; H1=${2:-}; S2=${3:-}; H2=${4:-}
if [ $# != 4 ]; then
	echo "Usage: $0 <s1> <h1> <s2> <h2>"
	echo "  Cable loops required: s1-h1 and s2-h2 (all outside any bridge)"
	exit 2
fi
for cmd in ip bridge ethtool mausezahn; do command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }; done
for p in "$@"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done
# <port> <tx|rx>: pause frames so far
frames() { ethtool -I -a "$1" 2>/dev/null | awk -v k="$2_pause_frames:" '$1 == k {print $2}'; }
[ -n "$(frames "$S1" tx)" ] || { echo "SKIP: \"ethtool -I -a $S1\" shows no pause frames (ethtool-full, and a driver that counts them)"; exit 0; }

BR=br_pause; SINK=br_pauses
A=02:00:00:00:3c:01; B=02:00:00:00:3c:02
PASS=0
FAIL=0
LOAD=; HW=
V6=$(for p in "$@"; do echo "$p:$(cat "/proc/sys/net/ipv6/conf/$p/disable_ipv6" 2>/dev/null)"; done)
link_save "$@"
ALL=("$@")

cleanup() {
	trap "" INT TERM
	[ -n "$LOAD" ] && kill "$LOAD" 2>/dev/null
	hw_end
	for b in $BR $SINK; do ip link del $b 2>/dev/null; done
	link_restore "${ALL[@]}"
	for v in $V6; do echo "${v#*:}" 2>/dev/null >"/proc/sys/net/ipv6/conf/${v%:*}/disable_ipv6"; done
}
trap cleanup EXIT
trap "exit 130" INT TERM

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "$1" "$3"; else FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "$1" "$3"; fi
}

echo "# port-pause on $S1-$H1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
for p in "$@"; do
	echo 1 2>/dev/null >"/proc/sys/net/ipv6/conf/$p/disable_ipv6"
	ip link set "$p" up
done
ip link add $BR type bridge vlan_filtering 0 mcast_snooping 0
for p in $S1 $S2; do ip link set "$p" master $BR; done
ip link set $BR up
hw_sink $SINK "$H2" $B && bridge fdb replace $B dev "$S2" master static || { echo "ABORT: no static entries"; exit 1; }
for p in "$S2" "$H2"; do ethtool -s "$p" speed 10 duplex full autoneg off; done
# Both ends offer flow control
for p in "$S1" "$H1"; do ethtool -A "$p" autoneg on rx on tx on || { echo "SKIP: $p does not know flow control"; exit 0; }; done
sleep 3; need_link "$@"
[ "$(cat "/sys/class/net/$S2/speed")" = 10 ] || { echo "SKIP: $S2 does not run at 10 Mbit/s, so nothing is slow"; exit 0; }
hw_ready "$H1" && HW=1

sent() { if [ -n "$HW" ]; then hw_tx "$H1"; else cat "/sys/class/net/$H1/statistics/tx_packets"; fi; }
# Two seconds of load. P and Q: pause frames S1 sent and H1 received. K: percent of its link speed at which H1 sent, - if not known
load() {
	local w a t
	K=-
	if [ -n "$HW" ]; then
		w=$(hw_wire "$H1" 1000)
		hw_send "$H1" $B $A 1000 $((w * 9)) || { echo "ABORT: $HW_WHY"; exit 1; }
	else
		mausezahn "$H1" -q -c 0 -p 1486 -a $A -b $B >/dev/null 2>&1 & LOAD=$!
	fi
	sleep 1	# until the buffer is full
	P=$(frames "$S1" tx); Q=$(frames "$H1" rx); a=$(sent); t=$(hw_now)
	if [ -n "$HW" ]; then hw_hold 2 || { echo "ABORT: $HW_WHY"; exit 1; }; else sleep 2; fi
	a=$((($(sent) - a) & 0xffffffff)); t=$(($(hw_now) - t))
	P=$(($(frames "$S1" tx) - P)); Q=$(($(frames "$H1" rx) - Q))
	if [ -n "$HW" ]; then hw_stop; K=$((a * 10000 / t / w)); else kill "$LOAD"; wait "$LOAD" 2>/dev/null; LOAD=; fi
	sleep 0.5	# the buffer drains, or the next case starts with a full one
	[ -z "$HW" ] || hw_heal
}
D() { echo "$S1 sent $P, $H1 got $Q$([ "$K" = - ] || echo ", $H1 sent at $K %")"; }
paused() { [ "$P" -ge 20 ] && [ "$Q" -ge 20 ] && { [ "$K" = - ] || [ "$K" -le 50 ]; }; }	# S1 sends them and H1 obeys
free() { [ "$K" = - ] || [ "$K" -ge 95 ]; }
fc() { local p=$1; shift; ethtool -A "$p" "$@" || { echo "ABORT: ethtool -A $p $*"; exit 1; }; }
settle() { sleep 3; need_link "$S1" "$H1" "$S2" "$H2"; }	# a change can end in a new negotiation

load
paused || { echo "SKIP: 1. no flow control between $S1 and $H1 to begin with: $(D)"; exit 0; }
check "1. negotiated: $S1 pauses $H1" 1 "$(D)"

fc "$S1" autoneg off rx on tx off; settle; load
[ "$P" = 0 ] && free && ok=1 || ok=0
check "2. $S1 may not send them" $ok "$(D)"

ip link set "$H1" down; sleep 2; ip link set "$H1" up; settle; load
[ "$P" = 0 ] && free && ok=1 || ok=0
check "3. ... also after the link was down" $ok "$(D)"

fc "$S1" autoneg off rx on tx on; fc "$H1" autoneg off rx off tx off; settle; load
[ "$P" -ge 20 ] && free && ok=1 || ok=0
check "4. $S1 has to send them, $H1 may not obey" $ok "$(D)"

fc "$H1" autoneg on rx on tx off; fc "$S1" autoneg off rx off tx on; settle; load
paused && ok=1 || ok=0
check "5. $S1 only sends, $H1 negotiates" $ok "$(D)"

fc "$H1" autoneg on rx on tx on; fc "$S1" autoneg on rx on tx on; settle; load
paused && ok=1 || ok=0
check "6. negotiated again" $ok "$(D)"

[ -n "$HW" ] || echo "NOTE: without a packet generator: whether $H1 slows down is not known ($HW_WHY)"
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
