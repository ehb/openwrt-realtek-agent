#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the box take IPv4 routes with an IPv6 gateway, and forward by them? ("ip route add ... via inet6 ...", RFC 5549)
#
# Routing daemons install such routes for BGP unnumbered and for Babel. A switch need not offload them, but the driver must
# not keep Linux from having them: a FIB notifier that returns an error makes the kernel refuse the route, for every device
# of the box. The switch must not go on with an older route in their place either.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (host A, the gateway, VLAN 10) and R2 <-> P2 (host B, VLAN 20). B pings an
# address behind A.
#   1  the control: the same with an IPv4 gateway     2  the route is taken and works
#   3  one out of a device that is no switch port     4  a shorter route in the switch leads nowhere: the longer one counts
#   5  a better route to nowhere is deleted: the route with the IPv6 gateway follows it
#   6  the routes are gone: nothing arrives any more
#   7  the switch forwards by such a route, not the CPU (skipped where the driver leaves them to the CPU)
#   8  the gateway is a link-local address     9  the gateway gets another MAC address
#   10 an IPv6 route through the same gateway comes and goes
#   11 the gateway is gone: the switch stops, nothing goes to its old address     12  it is back
#   13 the route is replaced by one with an IPv4 gateway     14  and that by one with the IPv6 gateway
#   From 7 on, where the switch has the route, the CPU may not be the one that forwards.
#
# Usage: bash l3-ipv4-via-ipv6.sh <r1> <p1> <r2> <p2>
#   Runs on veth pairs as well (NOHW=1 leaves out case 7)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}
if [ -z "$P2" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2>"
	echo "  Cable loops required: r1-p1 and r2-p2 (all 4 outside any bridge)"
	exit 2
fi
if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall forward hook is active (OpenWrt: /etc/init.d/firewall stop)"; exit 1
fi
for cmd in ip bridge ping awk; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
ip -V 2>&1 | grep -q iproute2 || { echo "ABORT: needs ip from iproute2 (ip-full)"; exit 1; }
# busybox ping takes no intervals below a second
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

N=20
PASS=0
FAIL=0
BR=br_l46
A4=198.51.100.2; A6=2001:db8:10::2; ALL=fe80::a	# host A
NOWHERE=198.51.100.77; NOMAC=02:00:00:00:10:77	# a gateway nobody is: host A drops what goes to its address
NET=203.0.113.0/24; BEHIND=203.0.113.1	# behind host A
NET6=2001:db8:99::/64
HW=	# 1: the switch takes such routes
WIDE=203.0.112.0/20
T=$(mktemp -d)
MAC1=$(cat "/sys/class/net/$P1/address"); MAC2=$(cat "/sys/class/net/$P2/address")

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "$1" "$3"
	fi
}
cleanup() {
	trap "" INT TERM
	for ns in l46_a l46_b; do ip netns del $ns 2>/dev/null; done
	netns_wait "$P1" "$P2"
	ip link set "$P1" address "$MAC1" 2>/dev/null
	ip link set "$P2" address "$MAC2" 2>/dev/null
	ip link del l46_other 2>/dev/null
	for p in "$R1" "$R2"; do ip link set "$p" nomaster 2>/dev/null; done
	# A driver that missed the end of a route still holds its device, and this command never returns
	ip link del $BR 2>/dev/null & DEL=$!
	for _ in $(seq 1 60); do kill -0 $DEL 2>/dev/null || break; sleep 0.2; done
	kill -0 $DEL 2>/dev/null && echo "NOTE: $BR cannot be deleted, the driver still holds a route through it. Reboot before the next test"
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	[ -n "${FWD6:-}" ] && sysctl -qw net.ipv6.conf.all.forwarding="$FWD6"
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

flags() { ip route show "$1" | grep -o "rt_[a-z_]*" | sort -u | tr "\n" " " | sed "s/ $//"; }
why() { head -1 "$T/err" | cut -c1-80; }
rx() {
	ip netns exec l46_b ping -c $N -i 0.05 -W 1 $BEHIND 2>/dev/null |
		awk -F', ' '/received/{gsub(/[^0-9]/, "", $2); n = $2} END {print n + 0}'
}
decided() { route_wait -4 "$1" "rt_.*"; sleep 0.3; }	# <prefix>: until the driver has said something about its route
judge() {	# <name> <answers wanted>
	local r ok=0
	decided $NET
	r=$(rx)
	[ "$r" = "$2" ] && ok=1
	check "$1" $ok "rx=$r/$N$([ "$2" = 0 ] && echo ", none wanted") $(flags $NET)"
}

hw() {	# <name>: all arrive, and if the switch takes such routes, the CPU sends next to none
	local c r ok=0
	if [ -n "$HW" ]; then route_wait -4 $NET rt_offload 5; else decided $NET; fi
	c=$(cat "/sys/class/net/$BR.10/statistics/tx_packets"); r=$(rx)
	c=$(($(cat "/sys/class/net/$BR.10/statistics/tx_packets") - c))
	[ "$r" = $N ] && { [ -z "$HW" ] || [ $c -le $((N / 4)) ]; } && ok=1
	check "$1" $ok "rx=$r/$N, the CPU sent $c $(flags $NET)"
}

echo "# l3-ipv4-via-ipv6 on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T'))"
FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1

# The hosts first, with addresses of their own
host() {	# <namespace> <port> <MAC address> <address> <router>
	ip netns add "$1"; ip link set "$2" netns "$1"
	ip -n "$1" link set lo up; ip -n "$1" link set "$2" address "$3" up
	ip -n "$1" addr add "$4/24" dev "$2"; ip -n "$1" route add default via "$5"
}
host l46_a "$P1" 02:00:00:00:10:02 $A4 198.51.100.1; host l46_b "$P2" 02:00:00:00:20:02 192.0.2.2 192.0.2.1
ip -n l46_a addr add $A6/64 dev "$P1" nodad
ip -n l46_a addr add $BEHIND/32 dev lo
ip link add $BR address "$(cat "/sys/class/net/$R1/address")" type bridge vlan_filtering 1 vlan_default_pvid 0 mcast_snooping 0
for p in "$R1" "$R2"; do ip link set "$p" master $BR; ip link set "$p" up; done
ip link set $BR up
bridge vlan add dev "$R1" vid 10 pvid untagged; bridge vlan add dev "$R2" vid 20 pvid untagged
for v in 10 20; do
	bridge vlan add dev $BR vid $v self
	ip link add link $BR name $BR.$v type vlan id $v; ip link set $BR.$v up
done
ip addr add 198.51.100.1/24 dev $BR.10; ip addr add 192.0.2.1/24 dev $BR.20
ip addr add 2001:db8:10::1/64 dev $BR.10 nodad
need_link "$R1" "$R2" "l46_a:$P1" "l46_b:$P2"
# Known to Linux and to the switch, so that a route through it can be offloaded
bridge fdb replace $NOMAC dev "$R1" master static vlan 10
ip neigh replace $NOWHERE lladdr $NOMAC dev $BR.10 nud permanent
OTHER=; ip link add l46_other type dummy 2>/dev/null && ip link set l46_other up && OTHER=1
for _ in $(seq 1 30); do	# until DAD is done with the link-local address
	ip -6 addr show dev $BR.10 scope link | grep inet6 | grep -qv "tentative\|dadfailed" && break
	sleep 0.1
done
for d in $A4 192.0.2.2 $A6; do
	ping -c 1 -W 1 $d >/dev/null || ping -c 3 -W 1 $d >/dev/null ||
		{ echo "ABORT: the router cannot reach $d"; exit 1; }
done

ip route add $NET via $A4 dev $BR.10 || { echo "ABORT: no route at all"; exit 1; }
judge "1. an IPv4 gateway (control)" $N
[ "$FAIL" = 0 ] || { echo "ABORT: host B does not reach what is behind host A"; exit 1; }
ip route del $NET

if ip route add $NET via inet6 $A6 dev $BR.10 2>"$T/err"; then
	judge "2. an IPv6 gateway" $N
else
	check "2. an IPv6 gateway" 0 "refused: $(why)"
fi

if [ -n "$OTHER" ]; then
	ip route add 192.88.99.0/24 via inet6 fe80::1 dev l46_other 2>"$T/err" && ok=1 || ok=0
	check "3. out of a device that is no switch port" $ok "$([ $ok = 1 ] && echo taken || echo "refused: $(why)")"
else
	echo "SKIP: 3. out of a device that is no switch port: no dummy device (kmod-dummy)"
fi

if [ -n "$(ip route show $NET)" ]; then
	ip route add $WIDE via $NOWHERE dev $BR.10; decided $WIDE
	[ -z "${NOHW:-}" ] && echo "NOTE: 4. the shorter route: $(flags $WIDE)"
	judge "4. a shorter route in the switch leads nowhere" $N
	ip route del $WIDE
	ip route del $NET
else
	echo "NOTE: 4. left out, there is no route from case 2"
fi

# The kernel does not tell drivers of the worse route, only that it takes over
ip route add $NET via $NOWHERE dev $BR.10 metric 10
if ip route add $NET via inet6 $A6 dev $BR.10 metric 20 2>"$T/err"; then
	decided $NET
	r=$(rx)
	[ "$r" = 0 ] || echo "NOTE: 5. $r answers while the better route leads nowhere"
	ip route del $NET via $NOWHERE dev $BR.10 metric 10
	judge "5. it follows a better route that is deleted" $N
else
	check "5. it follows a better route that is deleted" 0 "refused: $(why)"
fi

while ip route del $NET 2>/dev/null; do :; done
judge "6. the routes are gone" 0

ip route add $NET via inet6 $A6 dev $BR.10 2>/dev/null
[ -n "${NOHW:-}" ] || route_wait -4 $NET rt_offload 5
if [ "$(flags $NET)" = rt_offload ]; then
	HW=1; hw "7. the switch forwards"
else
	echo "SKIP: 7. the switch forwards: the driver leaves the route to the CPU ($(flags $NET))"
fi
ip route del $NET 2>/dev/null

ip -n l46_a addr add $ALL/64 dev "$P1" nodad
if ip route add $NET via inet6 $ALL dev $BR.10 2>"$T/err"; then
	ping -c 1 -W 1 "$ALL%$BR.10" >/dev/null	# resolves it
	hw "8. a link-local gateway"
	ip -n l46_a link set "$P1" address 02:00:00:00:10:12
	# Its next neighbour solicitation tells the router
	ip -n l46_a neigh flush dev "$P1" 2>/dev/null
	ip netns exec l46_a ping -c 3 -i 0.2 -W 1 -I "$P1" 2001:db8:10::1 >/dev/null 2>&1
	ip netns exec l46_a ping -c 3 -i 0.2 -W 1 "$(ip -6 addr show dev $BR.10 scope link | awk '/inet6/{sub(/\/.*/, "", $2); print $2; exit}')%$P1" >/dev/null 2>&1
	hw "9. the gateway gets another MAC address"

	FWD6=$(sysctl -n net.ipv6.conf.all.forwarding); sysctl -qw net.ipv6.conf.all.forwarding=1
	ip -6 route add $NET6 via $ALL dev $BR.10
	[ -z "$HW" ] || route_wait -6 $NET6 rt_offload 5 || echo "NOTE: 10. the switch does not have the IPv6 route"
	ip -6 route del $NET6; sleep 0.3
	hw "10. an IPv6 route through the same gateway comes and goes"

	ip -n l46_a addr del $ALL/64 dev "$P1"; ip neigh del $ALL dev $BR.10
	if [ -n "$HW" ]; then route_wait -4 $NET rt_trap 5; fi
	r=$(rx); f=$(flags $NET)
	[ "$r" = 0 ] && [ "$f" != rt_offload ] && ok=1 || ok=0
	check "11. the gateway is gone" $ok "rx=$r/$N, none wanted $f"
	ip -n l46_a addr add $ALL/64 dev "$P1" nodad
	for _ in $(seq 1 10); do ping -c 1 -W 1 "$ALL%$BR.10" >/dev/null && break; done
	hw "12. the gateway is back"

	ip neigh del $A4 dev $BR.10; ping -c 1 -W 1 $A4 >/dev/null	# its address has changed for ARP as well
	ip route replace $NET via $A4 dev $BR.10; hw "13. replaced by a route with an IPv4 gateway"
	ip route replace $NET via inet6 $ALL dev $BR.10; hw "14. and that by one with the IPv6 gateway"
else
	check "8. a link-local gateway" 0 "refused: $(why)"
fi
while ip route del $NET 2>/dev/null; do :; done

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
