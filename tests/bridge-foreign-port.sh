#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does a bridge port of another driver get what the bridge floods, and each port only one copy?
#
# A WLAN, a tunnel or a bond that is not offloaded can be in one bridge with ports of the switch. The switch floods only to its
# own ports, so it has to hand these frames to Linux as well. Linux then must not send them to the ports of the switch again.
#
# Runs ON the switch with two cable loops: S1 <-> H1 and S2 <-> H2; S1, S2 and a dummy device are in the bridge, H1 and H2 the
# hosts. H1 sends to addresses nobody has, each frame from a new source address: chips tell the CPU about those as well.
#   a  unknown unicast        d  unknown unicast after the dummy device left and came back
#   b  broadcast              e  the same with "flood off" on the dummy device: not there, but still at H2
#   c  a second time, as a    f  and with "flood on" again
#   g  tagged, in a VLAN (only with VLAN filtering)
#   h  without the dummy device: H2 still gets one copy, and a NOTE says whether the CPU does
#   i  in a VLAN the dummy device is not in: the same (idea: plappermaul, openwrt/openwrt#27818)
#   j  once it is in that VLAN as well        k  and out of it again        (i to k only with VLAN filtering)
# 1 is a VLAN-unaware bridge, 2 a VLAN-aware one.
#
# Usage: bash bridge-foreign-port.sh <s1> <h1> <s2> <h2>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

S1=${1:-}; H1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$S1" ] || [ -z "$H1" ] || [ -z "$S2" ] || [ -z "$H2" ]; then
	echo "Usage: $0 <s1> <h1> <s2> <h2>"
	echo "  Cable loops required: s1-h1 and s2-h2 (all of them outside any bridge)"
	exit 2
fi
for cmd in ip bridge awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$S1" "$H1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_for
DEV=bf_dummy
N=3	# frames per case
PASS=0
FAIL=0
ID=0
T=$(mktemp -d); TDS=

cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	for ns in for_1 for_2; do ip netns del $ns 2>/dev/null; done
	netns_wait "$H1" "$H2"
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	ip link del $DEV 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

copies() {	# <capture>: how many frames of this case came once, never or more often
	awk -v p="$SRC" -v n=$N '
		{for (i = 2; i < NF; i++) if ($i == ">" && index($(i - 1), p) == 1) c[substr($(i - 1), length(p) + 1) + 0]++}
		END {for (i = 1; i <= n; i++) if (c[i] == 1) one++; else if (c[i]) more++; else none++; print one + 0, none + 0, more + 0}' "$T/$1"
}
want() {	# <where> <capture> <copies of each frame that should arrive>
	local one none more
	read -r one none more < <(copies "$2")
	if [ "$3" = 1 ] && [ "$one" != $N ]; then
		BAD="$BAD; $1: $none lost, $more more than once"
	elif [ "$3" = 0 ] && [ "$none" != $N ]; then
		BAD="$BAD; $1: $((one + more)) arrived"
	fi
}
flood() {	# <name> <destination, or "new"> <copies on the dummy device> [<VLAN tag as hex>]
	local i dst=$2
	ID=$((ID + 1)); BAD=
	printf -v SRC '02:0f:00:00:%02x:' $ID
	[ "$dst" = new ] && printf -v dst '02:0f:00:01:%02x:01' $ID
	# A driver may follow the bridge a moment later. Longer where nothing may arrive: that only counts once it has followed
	if [ "$3" = 0 ]; then sleep 1; else sleep 0.5; fi
	for i in $(seq 1 $N); do
		ip netns exec for_1 mausezahn "$H1" -q -c 1 "$dst ${SRC}0$i ${4:-}88:b5 46:4f:52" >/dev/null 2>"$T/err" ||
			{ echo "ABORT: not sent: $(head -1 "$T/err")"; exit 1; }
	done
	sleep 1.3	# the captures go on running, and tcpdump may hold a frame back for a second
	want "$H2" h2 1
	want $DEV dev "$3"
	if [ -z "$BAD" ]; then
		PASS=$((PASS + 1)); echo "PASS: $1"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-52s  %s (of %d)\n" "$1" "${BAD#; }" "$N"
	fi
}
cpu_idle() {	# <case>: did the CPU get the frames of the last case?
	local one more
	read -r one _ more < <(copies cpu)
	[ $((one + more)) = 0 ] || echo "NOTE: $1. unknown unicast reaches the CPU although nobody there wants it: no error, but load"
}
join() { ip link set $DEV master $BR; }

echo "# bridge-foreign-port on $S1-$H1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
ip link add $DEV type dummy 2>"$T/err" || { echo "SKIP: no dummy device (kmod-dummy): $(head -1 "$T/err")"; exit 0; }
for n in 1 2; do
	d=$H1; [ $n = 2 ] && d=$H2
	ip netns add for_$n; ip link set "$d" netns for_$n
	ip netns exec for_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n for_$n link set "$d" up
done
echo 1 >/proc/sys/net/ipv6/conf/$DEV/disable_ipv6 2>/dev/null
ip link set $DEV up
for p in "$S1" "$S2"; do ip link set "$p" up; done
need_link "$S1" "$S2" "for_1:$H1" "for_2:$H2"
: >"$T/h2err"; : >"$T/deverr"; : >"$T/cpuerr"
ip netns exec for_2 tcpdump -l -nn -e -i "$H2" -Q in "ether[6:2] = 0x020f" >"$T/h2" 2>"$T/h2err" & TDS="$TDS $!"
tcpdump -p -l -nn -e -i $DEV -Q out "ether[6:2] = 0x020f" >"$T/dev" 2>"$T/deverr" & TDS="$TDS $!"
tcpdump -p -l -nn -e -i "$S1" -Q in "ether[6:2] = 0x020f" >"$T/cpu" 2>"$T/cpuerr" & TDS="$TDS $!"
for f in h2err deverr cpuerr; do
	cap_wait "$T/$f"
done

for vf in 0 1; do
	c=$((vf + 1)); what="VLAN-unaware bridge"; [ $vf = 1 ] && what="VLAN-aware bridge"
	ip link del $BR 2>/dev/null
	# A PVID of its own: VLAN 1 is mostly that of the management bridge as well
	ip link add $BR type bridge vlan_filtering $vf vlan_default_pvid 77 mcast_snooping 0
	echo 1 >/proc/sys/net/ipv6/conf/$BR/disable_ipv6 2>/dev/null
	for p in "$S1" "$S2"; do ip link set "$p" master $BR || { echo "ABORT: $p does not join a bridge"; exit 1; }; done
	join; ip link set $BR up
	flood "${c}a. $what: unknown unicast" new 1
	flood "${c}b. $what: broadcast" ff:ff:ff:ff:ff:ff 1
	flood "${c}c. $what: unknown unicast again" new 1
	ip link set $DEV nomaster
	sleep 1
	join
	flood "${c}d. $what: the port left and came back" new 1
	bridge link set dev $DEV flood off
	flood "${c}e. $what: flood off on the port" new 0
	bridge link set dev $DEV flood on
	flood "${c}f. $what: flood on again" new 1
	if [ $vf = 1 ]; then
		for p in "$S1" "$S2" $DEV; do bridge vlan add dev "$p" vid 10; done
		flood "${c}g. $what: unknown unicast in a VLAN" new 1 "81:00 00:0a "
	fi
	ip link set $DEV nomaster
	flood "${c}h. $what: without the port" new 0; cpu_idle ${c}h
	if [ $vf = 1 ]; then
		# With VLAN 10 on the bridge itself DSA does not tell its driver when the dummy device joins it or leaves it
		bridge vlan add dev $BR vid 10 self
		join; bridge vlan del dev $DEV vid 77; bridge vlan add dev $DEV vid 20
		flood "${c}i. $what: in a VLAN the port is not in" new 0 "81:00 00:0a "; cpu_idle ${c}i
		bridge vlan add dev $DEV vid 10
		flood "${c}j. $what: once it is in that VLAN" new 1 "81:00 00:0a "
		bridge vlan del dev $DEV vid 10
		flood "${c}k. $what: and out of it again" new 0 "81:00 00:0a "; cpu_idle ${c}k
	fi
done

cap_end "$TDS" "$T/h2err" "$T/deverr" "$T/cpuerr"; TDS=
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
