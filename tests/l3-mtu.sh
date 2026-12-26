#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does hardware routing respect the MTU? (RTL838x / RTL839x / RTL930x)
#
# A router must not send a packet that is larger than the MTU of the way out: it fragments it, or drops it and says so
# (ICMP "fragmentation needed", ICMPv6 "packet too big"). That MTU is the one of the device, or that of the route if it
# names one. A switch that forwards a route without looking at it puts frames into a network that cannot carry them, and
# the sender never learns why they vanish. It shows where the networks differ: jumbo frames on one side, a tunnel or a
# provider VLAN on the other. Once the MTU is back, the switch has to forward again, without anyone touching the route.
#
# On RTL838x with main of December 2026 cases 2a to 2c, 4a to 4c and 6 fail: the driver does not look at the MTU.
#
# 7: a direct IPv6 host route with a locked MTU (openwrt/openwrt#27611 offloads direct host routes; until the switch can
# honour the MTU, such a route has to stay with the CPU). Linux honours only a locked route MTU when it forwards IPv6.
# 8: IPv6 has an MTU of its own for each device (net.ipv6.conf.<device>.mtu), which a router advertisement can lower as well.
# The kernel tells nobody when it changes, so the route is added anew here. Whether the driver notices by itself is only noted.
#
# Path MTU exceptions are not tested: Linux does not use them for forwarding by default (ip_forward_use_pmtu).
#
# Runs ON the switch with two cable loops: R1 <-> P1 (gateway, VLAN 10) and R2 <-> P2 (client, VLAN 20).
# Works with veth pairs as well, which shows what Linux does: NOHW=1, all cases pass there.
#
# Usage: bash l3-mtu.sh <r1> <p1> <r2> <p2>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}
if [ -z "$R1" ] || [ -z "$P1" ] || [ -z "$R2" ] || [ -z "$P2" ]; then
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
# busybox ping takes no intervals below a second and no -b or -M
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

N=10
SMALL=1400	# the MTU of the way out, where it is not 1500
JUMBO=9000	# and of the way in, for the last case
MAXCPU=2	# packets the CPU may send where the switch should, for neighbour discovery
PASS=0
FAIL=0
BR=br_l3m
NET4=203.0.113.0/24; DST4=203.0.113.1; GW4=198.51.100.2
NET6=2001:db8:113::/64; DST6=2001:db8:113::1; GW6=2001:db8:10::2
L3MDEV=
MAC1=$(cat "/sys/class/net/$P1/address"); MAC2=$(cat "/sys/class/net/$P2/address")

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s %s\n" "$1" "$3"
	fi
}
cleanup() {
	trap "" INT TERM
	ip -n l3m_gw link set "$P1" netns 1 2>/dev/null; ip -n l3m_cl link set "$P2" netns 1 2>/dev/null
	for ns in l3m_gw l3m_cl; do ip netns del $ns 2>/dev/null || true; done
	ip link set "$P1" address "$MAC1" 2>/dev/null || true; ip link set "$P2" address "$MAC2" 2>/dev/null || true
	ip route del $NET4 2>/dev/null || true; ip -6 route del $NET6 2>/dev/null || true
	ip -6 route del $GW6/128 2>/dev/null || true
	ip link del $BR 2>/dev/null || true
	ip link set "$R2" mtu 1500 2>/dev/null || true; ip link set "$P2" mtu 1500 2>/dev/null || true
	for p in "$R1" "$R2"; do ip link set "$p" nomaster 2>/dev/null || true; done
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	[ -n "${FWD6:-}" ] && sysctl -qw net.ipv6.conf.all.forwarding="$FWD6"
	for f in $L3MDEV; do ip "$f" rule add pref 1000 l3mdev 2>/dev/null || true; done
}
trap cleanup EXIT
trap "exit 130" INT TERM

# <destination> <packet size> <dont|probe> [<MTU>]: the client pings. "dont" allows fragments, "probe" sets DF and does not mind
# what it learnt before. Sets rx (answers), big (packets over the limit that reached the gateway), told (the router named the
# right MTU), cpu (what the CPU sent towards the gateway)
pings() {
	local hdr=28 out a b
	case $1 in *:*) hdr=48 ;; esac
	a=$(cat "/sys/class/net/$BR.10/statistics/tx_packets"); b=$(big_seen)
	out=$(ip netns exec l3m_cl ping -c $N -i 0.1 -W 1 -s $(($2 - hdr)) -M "$3" "$1" 2>&1)
	rx=$(echo "$out" | awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2 + 0; f = 1} END{if (!f) print 0}')
	told=$(echo "$out" | grep -ci "mtu *= *${4:-$SMALL}")
	cpu=$(($(cat "/sys/class/net/$BR.10/statistics/tx_packets") - a)); big=$(($(big_seen) - b))
}
# Packets over <bytes> that come in at the gateway, counted there by the length field of the IP header
over() {
	ip netns exec l3m_gw tc filter del dev "$P1" ingress 2>/dev/null
	ip netns exec l3m_gw tc filter add dev "$P1" ingress protocol ip pref 1 basic match "cmp(u16 at 2 layer network gt $1)" action pass &&
	ip netns exec l3m_gw tc filter add dev "$P1" ingress protocol ipv6 pref 2 basic match "cmp(u16 at 4 layer network gt $(($1 - 40)))" action pass
}
big_seen() { ip netns exec l3m_gw tc -s filter show dev "$P1" ingress 2>/dev/null | awk '/Sent/{n += $4} END{print n + 0}'; }
by() { [ "$cpu" -le $MAXCPU ] && echo "by the switch" || echo "by the CPU"; }
flagged() {	# <-4|-6> <route> <pattern>: until the route shows it, or for 3 s; veth pairs have no flags
	[ -n "${NOHW:-}" ] && { sleep 0.3; return; }
	for _ in $(seq 1 15); do
		ip "$1" route show "$2" | grep -q "$3" && break
		sleep 0.2
	done
	sleep 0.3	# the flag may come before the entry is written
}
# A route with an MTU may well stay with the CPU: either flag will do there
routes() {
	local want=rt_offload
	[ -z "${1:-}" ] || want="rt_offload\|rt_trap"
	ip route replace $NET4 via $GW4 dev $BR.10 ${1:-}; ip -6 route replace $NET6 via $GW6 dev $BR.10 ${2:-}
	flagged -4 $NET4 "$want"; flagged -6 $NET6 "$want"
}

# <name>: a way out with the small MTU, in four checks
small_mtu() {
	pings $DST4 1500 probe
	[ "$rx" = 0 ] && [ "$big" = 0 ] && [ "$told" -ge 1 ] && ok=1 || ok=0
	check "$1a. $2: IPv4 with DF is refused" "$ok" "answers $rx, too large at the gateway $big, told $told times"
	pings $DST4 1500 dont
	[ "$rx" = $N ] && [ "$big" = 0 ] && ok=1 || ok=0
	check "$1b. $2: IPv4 without DF is fragmented" "$ok" "answers $rx/$N, too large at the gateway $big"
	pings $DST6 1500 probe
	[ "$rx" = 0 ] && [ "$big" = 0 ] && [ "$told" -ge 1 ] && ok=1 || ok=0
	check "$1c. $2: IPv6 is refused" "$ok" "answers $rx, too large at the gateway $big, told $told times"
	pings $DST4 $SMALL probe
	[ "$rx" = $N ] && ok=1 || ok=0
	check "$1d. $2: what fits arrives" "$ok" "answers $rx/$N, $(by)"
}
# <number> <name>: 1500 bytes pass, and the switch forwards them
full_mtu() {
	local v=IPv4 x=a d ok
	for d in $DST4 $DST6; do
		pings $d 1500 probe
		[ "$rx" = $N ] && { [ -n "${NOHW:-}" ] || [ "$cpu" -le $MAXCPU ]; } && ok=1 || ok=0
		check "$1$x. $2: $v" "$ok" "answers $rx/$N, $(by)"
		v=IPv6; x=b
	done
}

echo "# l3-mtu on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T'))"
# The rule of a VRF that is gone keeps the driver from offloading
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	for f in -4 -6; do
		ip $f rule | grep -q l3mdev && { L3MDEV="$L3MDEV $f"; while ip $f rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
	done
fi
FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1
FWD6=$(sysctl -n net.ipv6.conf.all.forwarding); sysctl -qw net.ipv6.conf.all.forwarding=1

ip link add $BR address "$(cat "/sys/class/net/$R1/address")" type bridge vlan_filtering 1 vlan_default_pvid 0
ip link set "$R1" master $BR; ip link set "$R2" master $BR
# Addresses of their own for the hosts: with that of the switch they would share its IPv6 link-local address
ip link set "$P1" down; ip link set "$P1" address 02:00:00:00:10:02
ip link set "$P2" down; ip link set "$P2" address 02:00:00:00:20:02
for p in "$R1" "$R2" $BR; do ip link set "$p" up; done
bridge vlan add dev "$R1" vid 10 pvid untagged; bridge vlan add dev "$R2" vid 20 pvid untagged
for v in 10 20; do
	bridge vlan add dev $BR vid $v self
	ip link add link $BR name $BR.$v type vlan id $v; ip link set $BR.$v up
done
ip addr add 198.51.100.1/24 dev $BR.10; ip -6 addr add 2001:db8:10::1/64 dev $BR.10 nodad
ip addr add 192.0.20.1/24 dev $BR.20; ip -6 addr add 2001:db8:20::1/64 dev $BR.20 nodad
host() {	# <namespace> <port> <IPv4> <IPv4 router> <IPv6> <IPv6 router>
	ip netns add "$1"; ip link set "$2" netns "$1"
	ip -n "$1" link set lo up; ip -n "$1" link set "$2" up
	ip -n "$1" addr add "$3/24" dev "$2"; ip -n "$1" route add default via "$4"
	ip -n "$1" -6 addr add "$5/64" dev "$2" nodad; ip -n "$1" -6 route add default via "$6"
}
host l3m_gw "$P1" $GW4 198.51.100.1 $GW6 2001:db8:10::1
host l3m_cl "$P2" 192.0.20.2 192.0.20.1 2001:db8:20::2 2001:db8:20::1
ip -n l3m_gw addr add $DST4/32 dev lo; ip -n l3m_gw -6 addr add $DST6/128 dev lo nodad
ip netns exec l3m_gw tc qdisc add dev "$P1" clsact || { echo "ABORT: no clsact (kmod-sched)"; exit 1; }
over $SMALL || { echo "ABORT: no basic filter with cmp (kmod-sched, em_cmp)"; exit 1; }

need_link "$R1" "$R2" "l3m_gw:$P1" "l3m_cl:$P2"
sleep 0.5
for d in $GW4 $GW6 192.0.20.2 2001:db8:20::2; do
	for _ in $(seq 1 10); do ping -c 1 -W 1 $d >/dev/null && break; sleep 0.2; done
	ping -c 1 -W 1 $d >/dev/null || { echo "ABORT: the router cannot reach $d"; exit 1; }
done
routes
[ -n "${NOHW:-}" ] || ip route show $NET4 | grep -q "rt_offload\|rt_trap" ||
	{ echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0; }

cpu_calm $BR.10 $BR.20 || true
full_mtu 1 "the same MTU everywhere"
ip link set $BR.10 mtu $SMALL; sleep 0.5	# nothing shows when the driver has followed
small_mtu 2 "device with MTU $SMALL"
# Nobody touches the routes here: the driver has to notice by itself
ip link set $BR.10 mtu 1500; sleep 0.5
flagged -4 $NET4 rt_offload; flagged -6 $NET6 rt_offload
full_mtu 3 "the device back at 1500"
routes "mtu $SMALL" "mtu lock $SMALL"
small_mtu 4 "route with MTU $SMALL"
routes
full_mtu 5 "the route without an MTU again"

# A direct host route to the gateway itself, with the small MTU locked
ip -6 route replace $GW6/128 dev $BR.10 mtu lock $SMALL; flagged -6 $GW6/128 "rt_offload\|rt_trap"
flag=$(ip -6 route show $GW6/128 | grep -o "rt_[a-z_]*" | tr "\n" " " | sed "s/ $//")
pings $GW6 1500 probe
[ "$rx" = 0 ] && [ "$big" = 0 ] && [ "$told" -ge 1 ] && ok=1 || ok=0
check "7a. direct IPv6 host route, MTU lock $SMALL: refused" "$ok" "answers $rx, too large at the gateway $big, told $told times, ${flag:-no flag}"
pings $GW6 $SMALL probe
[ "$rx" = $N ] && ok=1 || ok=0
check "7b. direct IPv6 host route, MTU lock $SMALL: what fits arrives" "$ok" "answers $rx/$N"
ip -6 route del $GW6/128 dev $BR.10 2>/dev/null

# The IPv6 MTU of the device alone: IPv4 does not care
mtu6() { echo "$1" >"/proc/sys/net/ipv6/conf/$BR.10/mtu"; sleep 0.5; }
again() { ip -6 route del $NET6; ip -6 route add $NET6 via $GW6 dev $BR.10; flagged -6 $NET6 "$1"; }
if mtu6 $SMALL 2>/dev/null; then
	pings $DST6 1500 probe
	[ "$big" = 0 ] || echo "NOTE: 8. the route does not follow the IPv6 MTU of the device until something else changes ($big too large)"
	again "rt_offload\|rt_trap"
	pings $DST6 1500 probe
	[ "$rx" = 0 ] && [ "$big" = 0 ] && [ "$told" -ge 1 ] && ok=1 || ok=0
	check "8a. device with IPv6 MTU $SMALL: IPv6 is refused" "$ok" "answers $rx, too large at the gateway $big, told $told times"
	pings $DST6 $SMALL probe
	[ "$rx" = $N ] && ok=1 || ok=0
	check "8b. device with IPv6 MTU $SMALL: what fits arrives" "$ok" "answers $rx/$N, $(by)"
	pings $DST4 1500 probe
	[ "$rx" = $N ] && { [ -n "${NOHW:-}" ] || [ "$cpu" -le $MAXCPU ]; } && ok=1 || ok=0
	check "8c. device with IPv6 MTU $SMALL: IPv4 as before" "$ok" "answers $rx/$N, $(by)"
	mtu6 1500; again rt_offload
	pings $DST6 1500 probe
	[ "$rx" = $N ] && { [ -n "${NOHW:-}" ] || [ "$cpu" -le $MAXCPU ]; } && ok=1 || ok=0
	check "8d. the IPv6 MTU back at 1500: IPv6" "$ok" "answers $rx/$N, $(by)"
else
	echo "NOTE: 8. the device takes no IPv6 MTU of $SMALL"
fi

# The usual place for this: jumbo frames in one network, 1500 in the other
if ip link set "$R2" mtu $JUMBO 2>/dev/null && ip link set $BR mtu $JUMBO 2>/dev/null && ip link set $BR.20 mtu $JUMBO 2>/dev/null &&
   ip -n l3m_cl link set "$P2" mtu $JUMBO 2>/dev/null; then
	# What the client was told in case 4 would have it fragment by itself in 6c, and the router had nothing to do
	ip -n l3m_cl route flush cache; ip -n l3m_cl -6 route flush cache
	ip link set $BR.10 mtu 1500; over 1500
	linked "$R2" "l3m_cl:$P2"; sleep 1	# the driver may need a retry of 1 s for the new MTUs
	pings 192.0.20.1 4000 probe 1500
	if [ "$rx" != $N ]; then
		echo "NOTE: 6. jumbo frames do not get as far as the router ($rx/$N), see bridge-jumbo"
	else
		pings $DST4 4000 probe 1500
		[ "$rx" = 0 ] && [ "$big" = 0 ] && [ "$told" -ge 1 ] && ok=1 || ok=0
		check "6a. from MTU $JUMBO to 1500: IPv4 with DF is refused" "$ok" "answers $rx, too large at the gateway $big, told $told times"
		pings $DST6 4000 probe 1500
		[ "$rx" = 0 ] && [ "$big" = 0 ] && [ "$told" -ge 1 ] && ok=1 || ok=0
		check "6b. from MTU $JUMBO to 1500: IPv6 is refused" "$ok" "answers $rx, too large at the gateway $big, told $told times"
		pings $DST4 4000 dont 1500
		[ "$rx" = $N ] && [ "$big" = 0 ] && ok=1 || ok=0
		check "6c. from MTU $JUMBO to 1500: IPv4 without DF is fragmented" "$ok" "answers $rx/$N, too large at the gateway $big"
	fi
else
	echo "NOTE: 6. the ports take no MTU of $JUMBO"
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
