#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does a route go to the switch soon after its gateway has spoken up, whatever other routes wait for?
#
# The switch can only route to a gateway it has learnt. Until then the CPU routes, and as nothing tells the driver when an
# address is learnt it has to look again. A driver that looks less and less often must not let a new route inherit the
# long pause of one that has waited for minutes: rtl_otto did that to a route that began to wait in the last second
# before such a look, and its traffic went through the CPU for up to a minute more.
#
# Runs ON the switch with one cable loop: R1 <-> P1. R1 is a port of a VLAN-aware bridge, the gateways are addresses behind
# P1. Their neighbour entries are permanent, so neither the kernel nor the gateways say a word: no update of a neighbour
# places the route, only the driver itself. Then one of them sends a frame, and the time until rt_offload is taken, IPv4
# and IPv6 at once. A new address each time, or the switch would know it.
#   0  the switch offloads such a route at all        1  no other route waits
#   2  the route of a gateway that never speaks has waited for a while, in steps of less than a second around the times at
#      which a driver that doubles its pause may look: whichever step comes just before a look must not be slower
#
# Usage: bash l3-gateway-late.sh <r1> <p1>
#   LIMIT=<s>   the longest time a route may take (default 4)
#   NOHW=1      ask whether the bridge has learnt the address instead (reference run on a veth pair)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}
if [ -z "$P1" ]; then
	echo "Usage: $0 <r1> <p1>"
	echo "  Cable loop required: r1-p1 (both outside any bridge)"
	exit 2
fi
for cmd in ip bridge awk mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$R1" "$P1"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

LIMIT=${LIMIT:-4}
QUIET=130	# 1/100 s the new gateway stays silent: a look that was due anyway comes before it speaks
BR=br_late
KNOWN=02:00:00:00:1e:01
N=0
PASS=0
FAIL=0
L3MDEV=
FWD4=$(sysctl -n net.ipv4.ip_forward); FWD6=$(sysctl -n net.ipv6.conf.all.forwarding)

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-52s %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-52s %s\n" "$1" "$3"
	fi
}

cleanup() {
	trap "" INT TERM
	for i in 113 114; do ip route del 203.0.$i.0/24 2>/dev/null; ip -6 route del 2001:db8:$i::/64 2>/dev/null; done
	ip netns del late_gw 2>/dev/null
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the port is back from the namespace
		[ -d "/sys/class/net/$P1" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows it a moment before ip finds it
	ip link set "$R1" nomaster 2>/dev/null
	ip link del $BR 2>/dev/null
	sysctl -qw net.ipv4.ip_forward="$FWD4" net.ipv6.conf.all.forwarding="$FWD6"
	for f in $L3MDEV; do ip "$f" rule add pref 1000 l3mdev 2>/dev/null; done
}
trap cleanup EXIT
trap "exit 130" INT TERM

until_t() { local d=$(($1 - $(hw_now))); [ $d -le 0 ] || sleep "$(sec $d)"; }	# <1/100 s of uptime>
sec() { printf '%d.%02d' $(($1 / 100)) $(($1 % 100)); }
neigh() {	# <2: the new gateway, 3: the one that never speaks> <address>: both families in one go
	printf 'neigh replace %s lladdr %s nud permanent dev %s\n' "198.51.100.$1" "$2" $BR.10 "2001:db8:10::$1" "$2" $BR.10 |
		ip -batch -
	[ "$1" = 3 ] || NEW=$2
}
speak() { ip netns exec late_gw mausezahn "$P1" -q -c 2 "ff:ff:ff:ff:ff:ff $1 88:b5 47:57" >/dev/null 2>&1; }	# <address>
fresh() { N=$((N + 1)); MAC=$(printf '02:00:00:00:1c:%02x' $N); }
state() {	# <4 or 6>: the flag of the route through the new gateway
	if [ -n "${NOHW:-}" ]; then
		bridge fdb show dev "$R1" | grep -q "^$NEW " && echo rt_offload || echo rt_trap
	elif [ "$1" = 4 ]; then
		ip route show 203.0.113.0/24 | grep -o "rt_[a-z_]*" | head -n1
	else
		ip -6 route show 2001:db8:113::/64 | grep -o "rt_[a-z_]*" | head -n1
	fi
}
# Nobody waits any more, and the driver has nothing left to look for: a route that waits for a blink brings the next look
# forward, and after that one there is none
calm() {
	speak $KNOWN; neigh 2 $KNOWN
	fresh; neigh 3 "$MAC"; neigh 3 $KNOWN
	sleep 1.3
}
# A new gateway that says nothing for QUIET. Sets W4, W6 (1/100 s from its frame to rt_offload, 2000: not within 20 s) and
# FIRST (the flags before the frame)
arrive() {
	local t
	fresh; t=$(hw_now); neigh 2 "$MAC"
	until_t $((t + QUIET))
	FIRST=$(state 4)/$(state 6)
	speak "$MAC"; t=$(hw_now)
	W4=; W6=
	while [ $(($(hw_now) - t)) -lt 2000 ]; do
		[ -n "$W4" ] || { [ "$(state 4)" = rt_offload ] && W4=$(($(hw_now) - t)); }
		[ -n "$W6" ] || { [ "$(state 6)" = rt_offload ] && W6=$(($(hw_now) - t)); }
		[ -z "$W4" ] || [ -z "$W6" ] || break
		sleep 0.1
	done
	W4=${W4:-2000}; W6=${W6:-2000}
}
judge() {	# <name>
	[ "$W4" -le $((LIMIT * 100)) ] && [ "$W6" -le $((LIMIT * 100)) ] && [ "$FIRST" = rt_trap/rt_trap ] && ok=1 || ok=0
	check "$1" $ok "in the switch after $(sec "$W4") s (IPv4) and $(sec "$W6") s (IPv6), before ${FIRST:-no flag}"
}

echo "# l3-gateway-late on $R1-$P1 ($(uname -r), $(date '+%F %T')), at most $LIMIT s"
# with an l3mdev rule the driver may offload no routes
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	for f in -4 -6; do ip $f rule del pref 1000 l3mdev 2>/dev/null && L3MDEV="$L3MDEV $f"; done
fi
sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
ip netns add late_gw; ip link set "$P1" netns late_gw
ip netns exec late_gw sh -c "echo 1 >/proc/sys/net/ipv6/conf/$P1/disable_ipv6"	# not a word of its own
ip -n late_gw link set "$P1" up
ip link add $BR address "$(cat "/sys/class/net/$R1/address")" type bridge vlan_filtering 1 vlan_default_pvid 0 mcast_snooping 0
ip link set "$R1" master $BR; ip link set "$R1" up; ip link set $BR up
bridge vlan add dev "$R1" vid 10 pvid untagged; bridge vlan add dev $BR vid 10 self
ip link add link $BR name $BR.10 type vlan id 10; ip link set $BR.10 up
ip addr add 198.51.100.1/24 dev $BR.10; ip addr add 2001:db8:10::1/64 dev $BR.10 nodad
need_link "$R1" "late_gw:$P1"
speak $KNOWN; neigh 2 $KNOWN; neigh 3 $KNOWN
ip route add 203.0.113.0/24 via 198.51.100.2 dev $BR.10 && ip route add 203.0.114.0/24 via 198.51.100.3 dev $BR.10 &&
	ip -6 route add 2001:db8:113::/64 via 2001:db8:10::2 dev $BR.10 &&
	ip -6 route add 2001:db8:114::/64 via 2001:db8:10::3 dev $BR.10 || { echo "ABORT: no routes"; exit 1; }

for _ in $(seq 1 10); do [ "$(state 4)$(state 6)" = rt_offloadrt_offload ] && break; sleep 1; done
[ -n "$(state 4)$(state 6)" ] || { echo "SKIP: the driver offloads no routes"; exit 0; }
[ "$(state 4)$(state 6)" = rt_offloadrt_offload ] && ok=1 || ok=0
check "0. a gateway the switch knows" $ok "$(state 4) (IPv4) and $(state 6) (IPv6)"
[ $ok = 1 ] || { echo "ABORT: the other cases need that"; exit 1; }

calm; arrive; judge "1. a new gateway speaks, no other route waits"
# A pause that doubles from 1 s ends 7 and 15 s after the first route began to wait
for lead in 560 650 740 1360 1450; do
	calm
	fresh; t0=$(hw_now); neigh 3 "$MAC"
	until_t $((t0 + lead))
	arrive; judge "2. ... another one has waited for $(sec $lead) s"
done

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
