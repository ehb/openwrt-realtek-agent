#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the switch take a longer ageing time after a short one?
#
# A switch has one ageing time for all bridges, and DSA gives it the shortest that any port asks for. Up to Linux 7.4 it
# counted the old value of the port it was just changing, and that of ports which had left their bridge: after a short time
# (a test, or a topology change with STP) the switch went on forgetting hosts early, whatever the bridge asked for.
#
# Runs ON the switch with two cable loops: S1 <-> H1 and S2 <-> H2; S1 and S2 are in the bridge, H1 and H2 the hosts. S1 does
# not get frames for unknown addresses (flood off), so what H2 sends to a silent host behind S1 arrives only while the
# switch knows it. Each case lets it learn a new address, waits three times the short ageing time and asks.
#   1  a short ageing time: forgotten
#   2  the same bridge with 300 s, set once: still known
#   3  short again, the bridge deleted, then a new one with the default of 300 s but without the third port: still known
#
# Usage: bash bridge-ageing.sh <s1> <h1> <s2> <h2> [<port>]
#   <port>: any other port of the switch, no link needed. Without it case 3 does not cover a port that stays away
#   AGE=<s>: the short ageing time (default 5)     NOHW=1: the CPU may forward (veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

S1=${1:-}; H1=${2:-}; S2=${3:-}; H2=${4:-}; X=${5:-}
if [ -z "$S1" ] || [ -z "$H1" ] || [ -z "$S2" ] || [ -z "$H2" ]; then
	echo "Usage: $0 <s1> <h1> <s2> <h2> [<port>]"
	echo "  Cable loops required: s1-h1 and s2-h2 (all of them outside any bridge)"
	exit 2
fi
for cmd in ip bridge awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$S1" "$H1" "$S2" "$H2" $X; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_age
AGE=${AGE:-5}
PASS=0
FAIL=0
IDS=0
T=$(mktemp -d); TDS=

cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	for ns in age_1 age_2; do ip netns del $ns 2>/dev/null; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$H1" ] && [ -d "/sys/class/net/$H2" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	# Without the fix it takes all ports and two attempts to get rid of the short time
	ip link add $BR type bridge 2>/dev/null
	for p in "$S1" "$S2" $X; do ip link set "$p" master $BR 2>/dev/null; done
	for i in 1 2; do ip link set $BR type bridge ageing_time 30000 2>/dev/null; done
	for p in "$S1" "$S2" $X; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

new_bridge() {	# <ports...>
	ip link del $BR 2>/dev/null
	ip link add $BR type bridge vlan_filtering 0 mcast_snooping 0
	for p in "$@"; do ip link set "$p" master $BR || { echo "ABORT: $p does not join a bridge"; exit 1; }; done
	ip link set $BR up
	bridge link set dev "$S1" flood off 2>/dev/null || { echo "SKIP: the driver refuses \"flood off\""; exit 0; }
	sleep 1
}
age() { ip link set $BR type bridge ageing_time $(($1 * 100)); }	# <seconds>
new() { IDS=$((IDS + 1)); printf -v A '02:0a:00:00:01:%02x' $IDS; }	# A: an unused address
send() {	# <from host> <destination> <source> <count>
	local d=$H1
	[ "$1" = 2 ] && d=$H2
	ip netns exec "age_$1" mausezahn "$d" -q -c "$4" "$2 $3 88:b5 41:47:45" >/dev/null 2>"$T/err" ||
		{ echo "ABORT: not sent: $(head -1 "$T/err")"; exit 1; }
}
learn() { new; send 1 ff:ff:ff:ff:ff:ff "$A" 1; }
arrived() { grep -c "> $A" "$T/$1"; }	# <capture>
ask() { send 2 "$A" 02:0a:00:00:02:01 3; sleep 2; }
result() {	# <name> <known or forgotten>
	local n c is=forgotten
	ask; n=$(arrived h1); c=$(arrived cpu)
	[ "$n" -gt 0 ] && is=known
	if [ "$n" -gt 0 ] && [ "$c" -gt 0 ] && [ -z "${NOHW:-}" ]; then is="known to the CPU only"; fi
	if [ "$is" = "$2" ]; then
		PASS=$((PASS + 1)); echo "PASS: $1: $is"
	else
		FAIL=$((FAIL + 1)); echo "FAIL: $1: $is, $n of 3 frames arrived, $c sent by the CPU"
	fi
}

echo "# bridge-ageing on $S1-$H1 / $S2-$H2 ${X:+and $X }($(uname -r), $(date '+%F %T')), short time $AGE s"
for n in 1 2; do
	d=$H1; [ $n = 2 ] && d=$H2
	ip netns add age_$n; ip link set "$d" netns age_$n
	ip netns exec age_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n age_$n link set "$d" up
done
for p in "$S1" "$S2" $X; do ip link set "$p" up; done
new_bridge "$S1" "$S2" $X
need_link "$S1" "$S2" "age_1:$H1" "age_2:$H2"
: >"$T/h1err"; : >"$T/cpuerr"
ip netns exec age_1 tcpdump -l -nn -e -i "$H1" -Q in "ether proto 0x88b5" >"$T/h1" 2>"$T/h1err" & TDS="$TDS $!"
tcpdump -l -nn -e -p -i "$S1" -Q out "ether proto 0x88b5" >"$T/cpu" 2>"$T/cpuerr" & TDS="$TDS $!"
for f in h1err cpuerr; do
	for _ in 1 2 3 4 5 6 7 8 9 10; do grep -q listening "$T/$f" && break; sleep 1; done
	grep -q listening "$T/$f" || { echo "ABORT: no capture: $(head -1 "$T/$f")"; exit 1; }
done

new; ask
[ "$(arrived h1)" = 0 ] || { echo "SKIP: frames for unknown addresses arrive in spite of \"flood off\", see bridge-basics"; exit 0; }
learn; ask
[ "$(arrived h1)" = 3 ] || { echo "ABORT: a host that just sent gets $(arrived h1) of 3 frames"; exit 1; }

age "$AGE"; learn; sleep $((3 * AGE))
result "1. $AGE s, after $((3 * AGE)) s" forgotten

age 300; learn; sleep $((3 * AGE))
result "2. then 300 s on the same bridge, after $((3 * AGE)) s" known

age "$AGE"
new_bridge "$S1" "$S2"
learn; sleep $((3 * AGE))
result "3. $AGE s, then a new bridge${X:+ without $X}, after $((3 * AGE)) s" known
[ -n "$X" ] || echo "NOTE: no third port, so nothing is said about ports that left and stay away"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
