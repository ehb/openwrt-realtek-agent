#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the ethernet device behind the switch ports (eth0) count what it sends and receives, also past 4 GiB?
#
# On a 32 bit CPU a counter of the size of a long starts again at 0 after 4 GiB, which takes three minutes at 200 Mbit/s. Tools
# that draw a graph of it then show nonsense.
#
# Runs ON the switch with one cable loop, R1 <-> P1. The CPU sends frames of 1000 bytes out of P1, they come back to it at R1.
#   1  packets and bytes sent, 2  packets and bytes received
#   3  one of the byte counters is above 4 GiB. If none is yet, that needs LONG=1: frames of 9000 bytes until it has passed it or
#      started again, a few minutes. Without LONG the test only says that it does not know
#
# Usage: bash conduit-stats.sh <r1> <p1>     LONG=1 needs kmod-pktgen     NOHW=1: a veth pair, where P1 stands for eth0
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}
if [ $# != 2 ]; then echo "Usage: $0 <r1> <p1>"; echo "  Cable loop required: r1-p1 (both outside any bridge)"; exit 2; fi
for cmd in ip bridge mausezahn; do command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }; done
for p in "$@"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done
E=
for i in /sys/class/net/*/ifindex; do [ "$(cat "$i")" = "$(cat "/sys/class/net/$R1/iflink")" ] && E=$(basename "$(dirname "$i")"); done
[ -n "$E" ] || { echo "ABORT: no device behind $R1 found"; exit 1; }

N=500; LEN=1000; MAX=4294967295
A=02:00:00:00:3f:01; B=02:00:00:00:3f:02; SINK=br_cstat; PG=/proc/net/pktgen
PASS=0
FAIL=0
RUN=
V6=$(for p in "$@"; do echo "$p:$(cat "/proc/sys/net/ipv6/conf/$p/disable_ipv6" 2>/dev/null)"; done)
MTU=$(cat "/sys/class/net/$P1/mtu")

# In one piece: bash may write the end of the line on its own, which pktgen takes for an empty command
pg() { printf '%s' "$2" >"$PG/$1"; }
cleanup() {
	trap "" INT TERM
	if [ -n "$RUN" ]; then pg pgctrl stop 2>/dev/null; wait "$RUN" 2>/dev/null; pg kpktgend_0 rem_device_all 2>/dev/null; fi
	ip link del $SINK 2>/dev/null
	for p in "$R1" "$P1"; do ip link set "$p" mtu "$MTU" 2>/dev/null; done
	for v in $V6; do echo "${v#*:}" 2>/dev/null >"/proc/sys/net/ipv6/conf/${v%:*}/disable_ipv6"; done
}
trap cleanup EXIT
trap "exit 130" INT TERM

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then PASS=$((PASS + 1)); printf "PASS: %-34s  %s\n" "$1" "$3"; else FAIL=$((FAIL + 1)); printf "FAIL: %-34s  %s\n" "$1" "$3"; fi
}
get() { cat "/sys/class/net/$E/statistics/$1"; }

echo "# conduit-stats on $E, $R1-$P1 ($(uname -r), $(date '+%F %T'))"
for p in "$@"; do echo 1 2>/dev/null >"/proc/sys/net/ipv6/conf/$p/disable_ipv6"; ip link set "$p" up; done
need_link "$@"; sleep 1

tp=$(get tx_packets); tb=$(get tx_bytes); rp=$(get rx_packets); rb=$(get rx_bytes)
# To the port itself: outside a bridge the switch keeps frames for other addresses away from the CPU
mausezahn "$P1" -q -c $N -d 1msec "$(cat "/sys/class/net/$R1/address") $A 88:b5 $(head -c $((LEN - 14)) /dev/zero | tr '\0' x | sed 's/x/42:/g; s/:$//')" >/dev/null 2>&1
sleep 1
tp=$(($(get tx_packets) - tp)); tb=$(($(get tx_bytes) - tb)); rp=$(($(get rx_packets) - rp)); rb=$(($(get rx_bytes) - rb))
# The kernel and a shell over ssh send as well: a tenth more
right() { [ "$1" -ge $N ] && [ "$1" -le $((N * 11 / 10)) ] && [ "$2" -ge $((N * LEN)) ] && [ "$2" -le $((N * LEN * 11 / 10)) ]; }
right $tp $tb && ok=1 || ok=0
check "1. $N frames of $LEN bytes sent" $ok "$tp packets, $tb bytes"
if [ -n "${NOHW:-}" ]; then echo "NOTE: 2. nothing comes back on a veth pair"
else
	right $rp $rb && ok=1 || ok=0
	check "2. the same received" $ok "$rp packets, $rb bytes"
fi

now=$(get tx_bytes); rx=$(get rx_bytes); [ "$rx" -gt "$now" ] && top=$rx || top=$now
if [ "$top" -gt $MAX ]; then check "3. above 4 GiB" 1 "$top bytes"
elif [ -z "${LONG:-}" ]; then echo "NOTE: 3. $top bytes so far, whether it goes on after 4 GiB is not known. LONG=1 finds out"
elif ! { modprobe pktgen 2>/dev/null; [ -e "$PG/kpktgend_0" ]; }; then echo "SKIP: 3. no pktgen (kmod-pktgen)"
else
	# The switch drops them at R1: R1 is alone in a bridge that knows the address on R1 itself
	hw_sink $SINK "$R1" $B || { echo "ABORT: no static entry"; exit 1; }
	for p in "$R1" "$P1"; do ip link set "$p" mtu 9000 || { echo "SKIP: 3. $p takes no MTU of 9000"; exit 0; }; done
	need_link "$@"; sleep 2
	RUN=x; pg kpktgend_0 rem_device_all; pg kpktgend_0 "add_device $P1"
	for c in "count 0" "pkt_size 9000" "src_mac $A" "dst_mac $B" "delay 0"; do pg "$P1" "$c" || { echo "ABORT: pktgen refuses \"$c\""; exit 1; }; done
	pg pgctrl start & RUN=$!
	last=$now; ok=0; t=$(hw_now); start=$t
	while [ $((t - start)) -lt 90000 ]; do
		sleep 5; now=$(get tx_bytes); t=$(hw_now)
		[ "$now" -gt $MAX ] && { ok=1; break; }
		[ "$now" -lt "$last" ] && break
		[ "$now" -gt $((last + 1000000)) ] || { echo "ABORT: pktgen does not send"; exit 1; }
		last=$now
	done
	check "3. goes on after 4 GiB" $ok "$last, then $now bytes, after $(((t - start) / 100)) s"
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
