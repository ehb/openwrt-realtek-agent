#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the switch understand an ageing time of 0, and a very long one?
#
# With an ageing time of 0 a Linux bridge learns no addresses and floods all frames, while the ageing register of a switch often
# takes 0 for "never". And a long time in milliseconds times a factor may not fit into 32 bits: on RTL838x 6872 s became 0.2 s.
#
# Runs ON the switch with two cable loops: S1 <-> H1 and S2 <-> H2; S1 and S2 are in the bridge, H1 and H2 the hosts. S1 does
# not get frames for unknown addresses (flood off), so what H2 sends to a silent host behind S1 arrives only while the
# switch knows it.
#   1  300 s (control): known after 5 s
#   2  0: forgotten after 5 s
#   3  6872 s: known after 5 s
#   4  two hours: known after 5 s (328 s on RTL838x with the overflow, so this only fails if it gets worse)
#   5  300 s, and then 0 on another bridge of the switch: known after 5 s (needs a port without a bridge)
#
# Each time is set twice: up to Linux 7.4 DSA counts the old time of the port it is changing (bridge-ageing.sh tests that).
# It uses the shortest time of all ports, also of those that have left their bridge. So the test gives the other ports of the
# switch a long time first: other bridges until the end, ports without a bridge by a moment in one of its own. Without that
# cases 3 and 4 only see the 300 s of another port and pass on every driver.
#
# Usage: bash bridge-ageing-range.sh <s1> <h1> <s2> <h2>
#   NOHW=1: the CPU may forward (veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

S1=${1:-}; H1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$H2" ]; then
	echo "Usage: $0 <s1> <h1> <s2> <h2>"
	echo "  Cable loops required: s1-h1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
for cmd in ip bridge awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$S1" "$H1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_agr
PASS=0
FAIL=0
IDS=0
T=$(mktemp -d); TD=; OTHER=; SPARE=

age() { for _ in 1 2; do ip link set $BR type bridge ageing_time $(($1 * 100)) || return 1; sleep 0.5; done; }	# <seconds>
cleanup() {
	trap "" INT TERM
	[ -n "$TD" ] && kill "$TD" 2>/dev/null
	for ns in agr_1 agr_2; do ip netns del $ns 2>/dev/null; done
	netns_wait "$H1" "$H2"
	age 300 2>/dev/null	# the next bridge starts with what this one leaves
	for b in $OTHER; do ip link set "${b%=*}" type bridge ageing_time "${b#*=}"; done
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null; ip link del br_agr_o 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

new() { IDS=$((IDS + 1)); printf -v A '02:0a:00:00:02:%02x' $IDS; }	# A: an unused address
send() {	# <from host> <destination> <source> <count>
	local d=$H1
	[ "$1" = 2 ] && d=$H2
	ip netns exec "agr_$1" mausezahn "$d" -q -c "$4" "$2 $3 88:b5 41:47:52" >/dev/null 2>"$T/err" ||
		{ echo "ABORT: not sent: $(head -1 "$T/err")"; exit 1; }
}
ask() { send 2 "$A" 02:0a:00:00:02:fe 3; sleep 1; N=$(grep -c "> $A" "$T/h1"); }	# N: how many of three arrive
round() {	# <name> <seconds> <known|forgotten> [<port that then goes to a bridge with 0>]
	local is=forgotten
	age "$2" 2>"$T/err" || { echo "SKIP: $1: refused: $(head -1 "$T/err")"; return; }
	[ -z "${4:-}" ] || { ip link add br_agr_o type bridge ageing_time 0; ip link set "$4" master br_agr_o; }
	new; send 1 ff:ff:ff:ff:ff:ff "$A" 1; sleep 5; ask
	[ "$N" -gt 0 ] && is=known
	if [ "$is" = "$3" ]; then
		PASS=$((PASS + 1)); printf "PASS: %-52s  %s after 5 s\n" "$1" "$is"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-52s  %s after 5 s, %d of 3 frames arrived\n" "$1" "$is" "$N"
	fi
}

others() {	# take the other ports of this switch out of the way of a long time
	local id p m b
	id=$(cat "/sys/class/net/$S1/phys_switch_id" 2>/dev/null) && [ -n "$id" ] || return 0
	ip link add br_agr_o type bridge ageing_time 1000000 || return 0
	for p in /sys/class/net/*; do
		p=${p##*/}
		[ "$(cat "/sys/class/net/$p/phys_switch_id" 2>/dev/null)" = "$id" ] || continue
		if [ ! -e "/sys/class/net/$p/master" ]; then
			# not a port somebody uses: with an address, or with a VLAN device on it
			if [ -n "$(ip -o addr show dev "$p" scope global)" ] || ls -d "/sys/class/net/$p"/upper_* >/dev/null 2>&1 ||
				! ip link set "$p" master br_agr_o 2>/dev/null; then
				echo "NOTE: $p may keep a shorter time, then cases 3 and 4 prove nothing"
				continue
			fi
			ip link set "$p" nomaster
			case " $S1 $H1 $S2 $H2 " in *" $p "*) ;; *) SPARE=$p ;; esac
			continue
		fi
		m=$(readlink "/sys/class/net/$p/master"); m=${m##*/}
		b=$(cat "/sys/class/net/$m/bridge/ageing_time" 2>/dev/null) || { echo "NOTE: $p in $m may keep a shorter time"; continue; }
		[ "$b" -lt 1000000 ] || continue
		OTHER="$OTHER $m=$b"
		for _ in 1 2; do ip link set "$m" type bridge ageing_time 1000000; sleep 0.5; done
	done
	ip link del br_agr_o
}

echo "# bridge-ageing-range on $S1-$H1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
others
for n in 1 2; do
	d=$H1; [ $n = 2 ] && d=$H2
	ip netns add agr_$n; ip link set "$d" netns agr_$n
	ip netns exec agr_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n agr_$n link set "$d" up
done
ip link add $BR type bridge vlan_filtering 0 mcast_snooping 0
for p in "$S1" "$S2"; do ip link set "$p" master $BR; ip link set "$p" up; done
ip link set $BR up
bridge link set dev "$S1" flood off 2>/dev/null || { echo "SKIP: the driver refuses \"flood off\""; exit 0; }
need_link "$S1" "$S2" "agr_1:$H1" "agr_2:$H2"
sleep 1
: >"$T/h1err"	# a capture says "listening" once it runs
ip netns exec agr_1 tcpdump -l -nn -e -i "$H1" -Q in "ether proto 0x88b5" >"$T/h1" 2>"$T/h1err" & TD=$!
need_cap "$T/h1err"

new; ask
[ "$N" = 0 ] || { echo "SKIP: frames for unknown addresses arrive in spite of \"flood off\", see bridge-basics"; exit 0; }
round "1. 300 s (control)" 300 known
[ $FAIL = 0 ] || { echo "ABORT: a shorter ageing time is left from before, see bridge-ageing. Run this after a boot"; exit 1; }
round "2. an ageing time of 0" 0 forgotten
round "3. 6872 s" 6872 known
round "4. 7200 s" 7200 known
if [ -n "$SPARE" ]; then
	round "5. 300 s, another bridge has 0" 300 known "$SPARE"
else
	echo "SKIP: 5. another bridge has 0: no port left for it"
fi

cap_end "$TD" "$T/h1err"; TD=
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
