#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# The route table of the switch is full and a route waits in software. Does it get the row that becomes free?
#
# RTL838x and RTL839x hold all IPv4 routes on the CPU while one is missing in the switch, so to miss the free row costs the
# throughput of every route, until somebody deletes one by chance.
#
# Routes that need the CPU fill the table, no gateway has to answer. 0.0.0.0/8 stands for the 0.0.0.0/1 of VPN clients, a route
# that rtl_otto has no row for unless it needs the CPU.
#   1  control: a route is deleted, the waiting one gets its row
#   2  a multipath route to 0.0.0.0/8 has a row, a plain one replaces it: the waiting one gets the row
#   3  the multipath route itself found no row, a plain one replaces it: nothing is missing any more, and the driver looks again
#   4  the same while the driver is entering all routes again: it must not take the change for a part of what it reads. Here the route
#      is one to 127.77.0.0/16, which it reads last and has no row for either, and there are more IPv4 routes than rows
#
# Usage: bash l3-table-full.sh     no cables needed
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

ip -V 2>&1 | grep -q iproute2 || { echo "ABORT: needs ip from iproute2 (ip-full)"; exit 1; }
DEV=tf_br
Z=0.0.0.0/8
MAX=600
PASS=0
FAIL=0
MON=
T=$(mktemp -d)
NOTIFY=$(cat /proc/sys/net/ipv4/fib_notify_on_flag_change)
pfx() { echo "10.77.$(($1 / 64)).$(($1 % 64 * 4))/30"; }
# <add or del> <first> <last>
fill() { local i; for i in $(seq "$2" "$3"); do echo "route $1 blackhole 10.77.$((i / 64)).$((i % 64 * 4))/30"; done | ip -force -batch - 2>/dev/null; }
cleanup() {
	trap "" INT TERM
	[ -z "$MON" ] || kill "$MON" 2>/dev/null
	fill del 0 $MAX
	ip link del $DEV 2>/dev/null
	echo "$NOTIFY" >/proc/sys/net/ipv4/fib_notify_on_flag_change
	sleep 3	# the driver fills the table again 1 s after the last delete
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM
check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then PASS=$((PASS + 1)); printf "PASS: %-60s  %s\n" "$1" "$3"; else FAIL=$((FAIL + 1)); printf "FAIL: %-60s  %s\n" "$1" "$3"; fi
}
end() { echo "SUMMARY: PASS=$PASS FAIL=$FAIL"; [ "$FAIL" -eq 0 ]; exit; }
FULL=rt_offload_failed
waits() {	# <prefix>: it has no row, and that is still so after the driver has tried again
	sleep 2; route_wait -4 "$1" $FULL 10 && sleep 1 && route_wait -4 "$1" $FULL 10
}
LAST=127.77.0.0/16
multipath() { ip route add "${1:-$Z}" nexthop via 198.51.100.2 dev $DEV onlink nexthop via 198.51.100.3 dev $DEV onlink; }
plain() { ip route replace "${1:-$Z}" via 198.51.100.2 dev $DEV onlink; }

echo "# l3-table-full ($(uname -r), $(date '+%F %T'))"
ip link add $DEV type bridge && ip addr add 198.51.100.1/24 dev $DEV && ip link set $DEV up && multipath ||
	{ echo "ABORT: no device or no multipath route"; exit 1; }
route_wait -4 $Z rt_trap 5 || { echo "SKIP: the driver takes no row for a multipath route to $Z: $(route_flag -4 $Z)"; exit 0; }

# 16 at a time, to learn how many fit
n=0
while [ $n -lt $MAX ]; do
	fill add $n $((n + 15)); n=$((n + 16))
	p=$(pfx $((n - 1))); fl=
	for _ in $(seq 1 100); do
		[ -z "${NOHW:-}" ] || { fl=none; break; }
		fl=$(route_flag -4 "$p")
		case $fl in rt_trap|rt_offload|"$FULL") break ;; esac
		sleep 0.1
	done
	[ -n "$fl" ] || { echo "ABORT: no answer from the driver for $p"; exit 1; }
	[ "$fl" != $FULL ] || break
done
[ $n -lt $MAX ] || { echo "SKIP: the table takes $MAX routes and more"; exit 0; }
last=$((n - 1)); n=$((n - 16))
while [ "$(route_flag -4 "$(pfx $n)")" != $FULL ]; do n=$((n + 1)); done
W=$(pfx $n)
# Then exactly one too many. To delete only the others is not enough: after a delete the driver enters all routes again, IPv4
# first, and it would be an IPv6 route that finds no row
ok=0
for _ in 1 2 3; do
	fill del 0 $last; sleep 4
	fill add 0 $n
	waits "$W" && { ok=1; break; }
done
[ $ok = 1 ] || { echo "ABORT: $W does not wait for a row: $(route_flag -4 "$W")"; exit 1; }
echo "NOTE: the table is full with $n routes and $Z"

ip route del "$(pfx 0)"
route_wait -4 "$W" rt_trap 10 && ok=1 || ok=0
check "1. control: a route is deleted" $ok "the waiting one: $(route_flag -4 "$W")"
[ $ok = 1 ] || { echo "SKIP: 2 and 3: the driver does not try again after a delete either"; end; }

fill add 0 0; W=$(pfx 0)
waits "$W" || { echo "ABORT: $W does not wait for a row: $(route_flag -4 "$W")"; exit 1; }
plain
route_wait -4 "$W" rt_trap 10 && ok=1 || ok=0
check "2. $Z, multipath, is replaced by a plain route" $ok "the waiting one: $(route_flag -4 "$W")"

# Back to a full table with nobody waiting, whatever case 2 left
ip route del "$W"; sleep 2; fill add 0 0
route_wait -4 "$W" rt_trap 10 || { echo "ABORT: no row for $W: $(route_flag -4 "$W")"; exit 1; }
ip route del $Z; multipath
waits $Z || { echo "ABORT: $Z does not wait for a row: $(route_flag -4 $Z)"; exit 1; }
# When the driver looks again it takes the flags of all routes back and sets them anew
echo 1 >/proc/sys/net/ipv4/fib_notify_on_flag_change
ip -4 monitor route >"$T/mon" & MON=$!
sleep 2
if grep -q "10\.77\." "$T/mon"; then
	echo "ABORT: the driver changes the routes without a reason"; exit 1
fi
plain
ok=0
for _ in $(seq 1 50); do grep -q "10\.77\..*rt_trap" "$T/mon" && { ok=1; break; }; sleep 0.2; done
check "3. $Z found no row and is replaced by a plain route" $ok "$([ $ok = 1 ] && echo "the driver looks again" || echo "nothing happens within 10 s")"

sleep 3; kill $MON; wait $MON 2>/dev/null; MON=
fill add $((n + 1)) $((n + 16)); multipath $LAST
waits $LAST || { echo "ABORT: $LAST does not wait for a row: $(route_flag -4 $LAST)"; exit 1; }
ip -4 monitor route >"$T/mon" & MON=$!
sleep 1; ip route del blackhole "$(pfx $((n + 1)))"
# The first route with a row again is the sign that the driver has read all of them and is still writing
for _ in $(seq 1 100); do grep -q "10\.77\..*rt_trap" "$T/mon" && break; sleep 0.05; done
plain $LAST
P=$(pfx 9); P=${P//./\\.}
ok=0
for _ in $(seq 1 75); do [ "$(grep -c "$P.*rt_trap" "$T/mon")" -ge 2 ] && { ok=1; break; }; sleep 0.2; done
check "4. as 3 with $LAST, while it enters all routes again" $ok "$([ $ok = 1 ] && echo "the driver looks once more" || echo "nothing happens within 15 s")"
end
