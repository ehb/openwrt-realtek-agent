#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# How many packets per second does the CPU route? A number to compare drivers by, without a second machine.
#
# The packet generator of the switch sends more than the CPU can take, so all of its time goes into receiving, routing and
# sending. With a file as fifth argument, such as a parameter of a module, the test writes 0 and 1 to it in turns. Two values in
# one boot say more than two builds: from boot to boot the rate differs by 5 to 8 %.
#
# Runs ON the switch with two cable loops, in no bridge: H1 -> S1, routed in software to S2 -> H2. H1 and S1 run at 100 Mbit/s,
# 21000 packets/s. H2 is alone in a bridge that drops the packets, and its port counts them. They are IPv6 packets of 554 bytes,
# all of one flow. A rule for a mark nobody sets keeps the routes out of the hardware.
#
#   1  50 packets: all arrive, and the CPU has had them
#   2  the rate, 6 times 2 s, or 6 times for each value of <file>
#
# Usage: bash cpu-forward-rate.sh <s1> <h1> <s2> <h2> [<file>]
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

if [ $# != 4 ] && [ $# != 5 ]; then
	echo "Usage: $0 <s1> <h1> <s2> <h2> [<file to write 0 and 1 to>]"
	echo "  Cable loops required: s1-h1 and s2-h2 (all outside any bridge)"
	exit 2
fi
S1=$1 H1=$2 S2=$3 H2=$4 FILE=${5:-}
ALL=("$S1" "$H1" "$S2" "$H2")
for cmd in ip bridge ethtool; do command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }; done
for p in "${ALL[@]}"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done
[ -z "$FILE" ] || [ -w "$FILE" ] || { echo "ABORT: cannot write to $FILE"; exit 1; }
if command -v nft >/dev/null 2>&1 && nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall is active (hook forward)"; exit 1
fi
hw_ready "$H1" "$H2" || { echo "SKIP: $HW_WHY"; exit 0; }

SINK=br_cfrs; GW=02:00:00:00:cf:02; PREF=900
PASS=0
FAIL=0
FWD=$(cat /proc/sys/net/ipv6/conf/all/forwarding)
V6=$(for p in "${ALL[@]}"; do echo "$p:$(cat "/proc/sys/net/ipv6/conf/$p/disable_ipv6")"; done)
OLD=; [ -z "$FILE" ] || OLD=$(cat "$FILE")
link_save "$S1" "$H1"

cleanup() {
	trap "" INT TERM
	hw_end
	[ -z "$FILE" ] || echo "$OLD" >"$FILE"
	ip -6 route del $HW_IP6/128 2>/dev/null
	ip -6 rule del pref $PREF 2>/dev/null
	ip -6 neigh del fd00:cf:2::2 dev "$S2" 2>/dev/null
	ip -6 addr del fd00:cf:2::1/64 dev "$S2" 2>/dev/null
	ip link del $SINK 2>/dev/null
	echo "$FWD" >/proc/sys/net/ipv6/conf/all/forwarding
	link_restore "$S1" "$H1"
	for v in $V6; do echo "${v#*:}" >"/proc/sys/net/ipv6/conf/${v%:*}/disable_ipv6"; done
}
trap cleanup EXIT
trap "exit 130" INT TERM

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "$1" "$3"; else FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "$1" "$3"; fi
}

echo "# cpu-forward-rate on $S1-$H1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
for p in "$H1" "$H2"; do echo 1 >"/proc/sys/net/ipv6/conf/$p/disable_ipv6"; done
for p in "$S1" "$S2"; do echo 0 >"/proc/sys/net/ipv6/conf/$p/disable_ipv6"; done
for p in "${ALL[@]}"; do ip link set "$p" up; done
for p in "$S1" "$H1"; do ethtool -s "$p" speed 100 duplex full autoneg off; done
hw_sink $SINK "$H2" $GW || { echo "ABORT: no static entry"; exit 1; }
need_link "${ALL[@]}"
echo 1 >/proc/sys/net/ipv6/conf/all/forwarding
ip -6 rule add pref $PREF fwmark 0x7a7a lookup 7000 &&
	ip -6 addr add fd00:cf:2::1/64 dev "$S2" nodad &&
	ip -6 neigh replace fd00:cf:2::2 lladdr $GW dev "$S2" nud permanent &&
	ip -6 route add $HW_IP6/128 via fd00:cf:2::2 dev "$S2" || { echo "ABORT: no route"; exit 1; }
sleep 1

MAC=$(cat "/sys/class/net/$S1/address")
WIRE=$(hw_wire "$H1" $HW_IP6_LEN)
c=$(hw_cpu); r=$(hw_rx "$H2")
hw_route "$H1" "$MAC" 50 || { echo "ABORT: $HW_WHY"; exit 1; }
sleep 1
c=$(($(hw_cpu) - c)); r=$(($(hw_rx "$H2") - r))
ok=0; [ $r -ge 50 ] && [ $r -lt 60 ] && [ $c -ge 50 ] && ok=1
check "1. the CPU routes the packets of the generator" $ok "50 sent, the CPU received $c, $r arrived"
if [ $ok = 0 ]; then
	echo "summary: $PASS passed, $FAIL failed"
	exit 1
fi

# Packets per second. Those the CPU does not get to are dropped by the switch. It gets the last ones out before the next run
rate() {
	local n t
	hw_route "$H1" "$MAC" $((WIRE * 4)) || return 1
	sleep 0.5; n=$(hw_rx "$H2"); t=$(hw_now)
	sleep 2; n=$((($(hw_rx "$H2") - n) & 0xffffffff)); t=$(($(hw_now) - t))
	hw_stop; sleep 0.5
	echo $((n * 100 / t))
}
# <numbers>: the middle, the smallest and the largest
middle() { echo "$*" | tr ' ' '\n' | sort -n | awk '{v[NR] = $1} END {printf "%d (%d to %d)", (v[int((NR + 1) / 2)] + v[int(NR / 2) + 1]) / 2, v[1], v[NR]}'; }

R0=; R1=
for _ in 1 2 3 4 5 6; do
	[ -z "$FILE" ] || echo 0 >"$FILE"
	n=$(rate) || { echo "ABORT: the generator does not start"; exit 1; }
	R0="$R0 $n"
	[ -n "$FILE" ] || continue
	echo 1 >"$FILE"
	n=$(rate) || { echo "ABORT: the generator does not start"; exit 1; }
	R1="$R1 $n"
done
# shellcheck disable=SC2086
M0=$(middle $R0)
ok=0; [ "${M0%% *}" -gt 0 ] && ok=1
if [ -z "$FILE" ]; then
	check "2. packets per second the CPU routes" $ok "$M0"
else
	# shellcheck disable=SC2086
	M1=$(middle $R1)
	check "2. packets per second the CPU routes" $ok "with 0: $M0, with 1: $M1"
	echo "NOTE: 0:$R0"
	echo "NOTE: 1:$R1"
	awk -v a="${M0%% *}" -v b="${M1%% *}" 'BEGIN {if (a > 0) printf "NOTE: with 1 it routes %+.1f %%\n", (b / a - 1) * 100}'
fi
[ "${M0%% *}" -lt $((WIRE * 9 / 10)) ] || echo "NOTE: the CPU keeps up with the generator ($WIRE packets/s), so this is no limit"

echo "summary: $PASS passed, $FAIL failed"
[ $FAIL = 0 ]
