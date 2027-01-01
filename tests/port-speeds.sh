#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does a port carry frames of every length at 100 and at 10 Mbit/s?
#
# A small ping may pass where long frames or a short burst do not. The tests that make a port slow (port-congestion, qos-*,
# tc-redirect 8) then blame the queues. This one sends so little that no queue fills: if something is missing here, look at the
# MAC, the PHY and the link between them first.
#
# Runs ON the switch with two cable loops, H1 <-> S1 and S2 <-> H2. S1 and S2 are in a bridge, the hosts in namespaces, flow
# control is off. H1 and S1 keep their speed; S2 and H2 have 1. the one they come up with (control), 2. 100, 3. 10 Mbit/s.
#   a  the CPU sends out of S2                  10 frames each of 60, 300, 700 and 1514 bytes, 50 ms apart
#   b  the switch forwards from H1 to H2        the same
#   c  the switch forwards from H2 to H1        the same
#   d  as b, three bursts of 5 frames of 1514 bytes
#   e  the same with 20: 30 kB, far less than the buffer of the switch
# After a red case a NOTE lists the error and drop counters that went up at this speed.
#
# Usage: bash port-speeds.sh <h1> <s1> <s2> <h2>     on veth pairs only the control runs
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

H1=${1:-}; S1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$H2" ]; then
	echo "Usage: $0 <h1> <s1> <s2> <h2>"
	echo "  Cable loops required: h1-s1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
for cmd in ip bridge ethtool tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$H1" "$S1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_psp
M1=02:00:00:00:6c:01; M2=02:00:00:00:6c:02
PASS=0
FAIL=0
ID=0
T=$(mktemp -d); TDS=

link_save "$H1" "$S1" "$S2" "$H2"
cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	for n in 1 2; do ip netns del psp_$n 2>/dev/null; done
	netns_wait "$H1" "$H2"
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	link_restore "$H1" "$S1" "$S2" "$H2"
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

send() {	# <a, b or c> <length> <number> [mausezahn options]: with a number of their own
	local ns=() dev=$H1 dst=$M2 src=$M1 hex
	case $1 in
	a) dev=$S2 src=02:00:00:00:6c:0a ;;
	b) ns=(ip netns exec psp_1) ;;
	c) ns=(ip netns exec psp_2); dev=$H2 dst=$M1 src=$M2 ;;
	esac
	hex=${dst//:/}${src//:/}88b50000f10e6c6c$(printf %04x $ID)$(printf "%0$((($2 - 22) * 2))d" 0)
	colons "$hex"
	"${ns[@]}" mausezahn "$dev" -q -c "$3" "${@:4}" "$HEX" >/dev/null 2>"$T/err" ||
		{ echo "ABORT: not sent: $(head -1 "$T/err")"; exit 1; }
}
verdict() {	# <name> <host that gets them> <frames sent of each> <what>=<number> ...
	local name=$1 host=$2 want=$3 x g ok=1 s= ids= all_ok counts line k
	shift 3
	for x in "$@"; do ids="$ids $(printf %04x "${x#*=}")"; done
	for _ in $(seq 1 15); do
		counts=$(tcpdump -nn -xx -r "$T/$host" 2>/dev/null | awk -v ids="$ids" '
			BEGIN { m = split(ids, a, " "); for (i = 1; i <= m; i++) need[a[i]] = 1 }
			/0x0010:  f10e 6c6c / { k = substr($0, index($0, "f10e 6c6c ") + 10, 4); if (k in need) n[k]++ }
			END { for (i = 1; i <= m; i++) printf "%s=%d ", a[i], n[a[i]] + 0 }')
		all_ok=1
		for x in $counts; do [ "${x#*=}" -ge "$want" ] || { all_ok=0; break; }; done
		[ $all_ok = 1 ] && break
		sleep 0.1
	done
	for x in "$@"; do
		k=$(printf %04x "${x#*=}")
		g=0
		for line in $counts; do [ "${line%=*}" = "$k" ] && g=${line#*=}; done
		s="$s ${x%=*}:$g"
		[ "$g" -eq "$want" ] || ok=0
	done
	if [ $ok = 1 ]; then PASS=$((PASS + 1)); printf "PASS: %-54s  %s of %d\n" "$name" "${s# }" "$want"
	else FAIL=$((FAIL + 1)); BAD=1; printf "FAIL: %-54s  %s of %d\n" "$name" "${s# }" "$want"; fi
}
errors() {
	{ ethtool -S "$S1" | sed "s/^ */$S1 /"; ethtool -S "$S2" | sed "s/^ */$S2 /"
	  ip netns exec psp_1 ethtool -S "$H1" | sed "s/^ */$H1 /"; ip netns exec psp_2 ethtool -S "$H2" | sed "s/^ */$H2 /"; } 2>/dev/null |
		grep -iE "err|drop|discard|crc|fcs|frag|jabber|under|over|collision|pause"
}
round() {	# <number and name of the speed>
	local w l l5 l20 ids name
	BAD=0
	errors >"$T/before"
	for w in a b c; do
		ids=
		for l in 60 300 700 1514; do ID=$((ID + 1)); send $w $l 10 -d 50msec; ids="$ids $l=$ID"; done
		case $w in a) name="the CPU sends" ;; b) name="$S1 to $S2" ;; c) name="$S2 to $S1" ;; esac
		# shellcheck disable=SC2086
		verdict "$1$w. $2: $name" "$([ $w = c ] && echo h1 || echo h2)" 10 $ids
	done
	ID=$((ID + 1)); l5=$ID; for _ in 1 2 3; do send b 1514 5; sleep 0.3; done
	verdict "$1d. $2: $S1 to $S2, bursts of 5" h2 15 "1514=$l5"
	ID=$((ID + 1)); l20=$ID; for _ in 1 2 3; do send b 1514 20; sleep 0.3; done
	verdict "$1e. $2: $S1 to $S2, bursts of 20" h2 60 "1514=$l20"
	[ $BAD = 1 ] || return 0
	sleep 3	# RTL931x reads its counters every 3 s
	errors | awk -F': *' 'FILENAME == ARGV[1] {a[$1] = $2; next} $2 != a[$1] {print $1 " +" $2 - a[$1]}' "$T/before" - >"$T/changed"
	if [ -s "$T/changed" ]; then sed "s|^|NOTE: $1. counted at $2: |" "$T/changed"; else echo "NOTE: $1. no error or drop counter went up at $2"; fi
}
speed() {	# <Mbit/s>: S2 and H2, 1 if they do not take it
	ethtool -s "$S2" speed "$1" duplex full autoneg off 2>"$T/err" && ip netns exec psp_2 ethtool -s "$H2" speed "$1" duplex full autoneg off 2>"$T/err" ||
		{ echo "cannot be set: $(head -1 "$T/err")"; return 1; }
	linked "$S1" "$S2" "psp_1:$H1" "psp_2:$H2" || { echo "no link"; return 1; }
	[ "$(cat "/sys/class/net/$S2/speed" 2>/dev/null)" = "$1" ] || { echo "$S2 runs at $(cat "/sys/class/net/$S2/speed" 2>/dev/null)"; return 1; }
	for _ in $(seq 1 20); do bridge link show dev "$S2" | grep -q "state forwarding" && break; sleep 0.1; done
	sleep 0.2	# forwarding again
}

echo "# port-speeds on $H1-$S1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
ip link add $BR type bridge vlan_filtering 0 mcast_snooping 0
echo 1 2>/dev/null >/proc/sys/net/ipv6/conf/$BR/disable_ipv6
for p in "$S1" "$S2"; do ip link set "$p" master $BR; ip link set "$p" up; ethtool -A "$p" autoneg off rx off tx off 2>/dev/null; done
ip link set $BR up
for x in "1 $H1" "2 $H2"; do
	n=${x%% *}; d=${x#* }
	ip netns add psp_$n; ip link set "$d" netns psp_$n
	ip netns exec psp_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n psp_$n link set "$d" up
	ip netns exec psp_$n ethtool -A "$d" autoneg off rx off tx off 2>/dev/null
done
need_link "$S1" "$S2" "psp_1:$H1" "psp_2:$H2"
bridge fdb replace $M1 dev "$S1" master static && bridge fdb replace $M2 dev "$S2" master static || { echo "ABORT: no static entries"; exit 1; }
for x in "1 $H1" "2 $H2"; do
	n=${x%% *}; d=${x#* }
	ip netns exec psp_$n tcpdump -U -i "$d" -Q in -s 64 -w "$T/h$n" "ether proto 0x88b5" 2>"$T/h$n.err" & TDS="$TDS $!"
	need_cap "$T/h$n.err"
done
sleep 0.5

s=$(cat "/sys/class/net/$S2/speed" 2>/dev/null)
round 1 "$s Mbit/s (control)"
n=1
for s in 100 10; do
	n=$((n + 1))
	if why=$(speed $s); then round $n "$s Mbit/s"; else echo "SKIP: $n. $s Mbit/s: $S2 $why"; fi
done

cap_end "$TDS" "$T/h1.err" "$T/h2.err"; TDS=
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
