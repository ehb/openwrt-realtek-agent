#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the switch forward IPv6 host routes that name a device and no gateway? (RTL838x / RTL839x / RTL930x)
#
# "ip -6 route add <host>/128 dev <vlan>" says that the host is a neighbour on that device, so the destination is its own
# next hop. odhcpd sets such routes for the hosts it learns behind a relay, other daemons do it for every neighbour. Each
# direction is checked by itself: what the CPU sends on the VLAN, and the hop limit the packets arrive with.
#
# Proposed by Yamar50 in https://github.com/ehb/openwrt-realtek-agent/issues/5, for openwrt/openwrt#27611. Without that
# change the CPU forwards, and all cases but 1, 6, 7 and 8 fail.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (host A, VLAN 10) and R2 <-> P2 (host B, VLAN 20).
#
# Usage: bash l3-ipv6-host-route.sh <r1> <p1> <r2> <p2>
#   NOHW=1: accept forwarding by the CPU (reference run on veth pairs)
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
for cmd in ip bridge ping awk tcpdump; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second and no -b or -M
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

N=20
MAXCPU=2	# packets the CPU may send where the switch should, for neighbour discovery
PASS=0
FAIL=0
BR=br_l3h
A=2001:db8:10::2	# on P1
B=2001:db8:20::2	# on P2
BEHIND=2001:db8:113::1	# on host A, reached through it
LOW="proto 201 metric 42700"
WORSE="proto 201 metric 50000"
L3MDEV=0
TDS=
T=$(mktemp -d)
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
	for i in $TDS; do kill "$i" 2>/dev/null; done
	ip -n l3h_c link del l3h_c30 2>/dev/null || true
	for ns in l3h_c l3h_a l3h_b; do ip netns del $ns 2>/dev/null || true; done
	netns_wait "$P1" "$P2"
	ip link set "$P1" address "$MAC1" 2>/dev/null || true
	ip link set "$P2" address "$MAC2" 2>/dev/null || true
	ip link del l3h_none 2>/dev/null || true
	ip link del $BR 2>/dev/null || true
	for p in "$R1" "$R2"; do ip link set "$p" nomaster 2>/dev/null || true; done
	[ -n "${FWD6:-}" ] && sysctl -qw net.ipv6.conf.all.forwarding="$FWD6"
	[ "$L3MDEV" = 1 ] && ip -6 rule add pref 1000 l3mdev 2>/dev/null || true
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

tx() { cat "/sys/class/net/$1/statistics/tx_packets"; }
cpu_ok() { [ -n "${NOHW:-}" ] || [ "$1" -le "$MAXCPU" ]; }
hops() { sed -n 's/.*hlim \([0-9]*\).*/\1/p' "$T/$1" | sort -u | tr "\n" " " | sed "s/ $//"; }

# <destination>: B pings it, at A or behind it. Sets rx, per direction what the CPU sent (to A, to B) and the hop limits
# the packets arrived with (at A, at B)
measure() {
	local a b
	: >"$T/a.err"; : >"$T/b.err"
	ip netns exec l3h_a tcpdump -l -n -v -Q in -i "$P1" "icmp6 and ip6[40] = 128 and dst $1" >"$T/a" 2>"$T/a.err" & TDS=$!
	ip netns exec l3h_b tcpdump -l -n -v -Q in -i "$P2" "icmp6 and ip6[40] = 129 and src $1" >"$T/b" 2>"$T/b.err" & TDS="$TDS $!"
	cap_wait "$T/a.err" || true; cap_wait "$T/b.err" || true
	a=$(tx $BR.10); b=$(tx $BR.20)
	rx=$(ip netns exec l3h_b ping -6 -c "$N" -i 0.05 -W 1 -t 64 "$1" 2>/dev/null |
		awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2}'); rx=${rx:-0}
	toA=$(($(tx $BR.10) - a)); toB=$(($(tx $BR.20) - b))
	sleep 0.25
	for i in $TDS; do kill "$i" 2>/dev/null; wait "$i" 2>/dev/null; done
	TDS=
	hopA=$(hops a); hopB=$(hops b)
}
by_switch() {	# <name>: all of it, in both directions
	local ok=0
	[ "$rx" -ge "$N" ] && cpu_ok "$toA" && cpu_ok "$toB" && [ "$hopA" = 63 ] && [ "$hopB" = 63 ] && ok=1
	check "$1" "$ok" "rx=$rx/$N cpu_tx=$toA/$toB hlim=${hopA:-none}/${hopB:-none}"
}

echo "# l3-ipv6-host-route on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T'))"
# The rule of a VRF that is gone keeps the driver from offloading
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	ip -6 rule | grep -q l3mdev && { L3MDEV=1; while ip -6 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
fi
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
	ip -6 addr add 2001:db8:$v::1/64 dev $BR.$v nodad
done
host() {	# <namespace> <port> <VLAN>
	ip netns add "$1"; ip link set "$2" netns "$1"
	ip -n "$1" link set lo up; ip -n "$1" link set "$2" up
	ip -n "$1" -6 addr add "2001:db8:$3::2/64" dev "$2" nodad
	ip -n "$1" -6 route add default via "2001:db8:$3::1"
}
host l3h_a "$P1" 10; host l3h_b "$P2" 20
ip -n l3h_a -6 addr add $BEHIND/128 dev lo nodad

need_link "$R1" "$R2" "l3h_a:$P1" "l3h_b:$P2"
sleep 0.5
for d in $A $B; do ping -6 -c 2 -W 1 $d >/dev/null || { echo "ABORT: the router cannot reach $d"; exit 1; }; done

# A route through a gateway gets a flag from every driver that offloads routes at all
ip -6 route add 2001:db8:113::/64 via $A dev $BR.10; route_wait -6 2001:db8:113::/64 "rt_" 2 || true
if [ -z "${NOHW:-}" ] && ! ip -6 route show 2001:db8:113::/64 | grep -q rt_; then
	echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0
fi
ip -6 route del 2001:db8:113::/64 via $A dev $BR.10

# 1. The control: who forwards without host routes
cpu_calm $BR.10 $BR.20 || true
measure $A
[ "$rx" -ge "$N" ] && ok=1 || ok=0
check "1. without host routes: all arrive" "$ok" "rx=$rx/$N cpu_tx=$toA/$toB"
[ "$ok" = 1 ] || { echo "SUMMARY: PASS=$PASS FAIL=$FAIL"; exit 1; }
BYCPU=1
if [ "$toA" -lt "$N" ] || [ "$toB" -lt "$N" ]; then
	BYCPU=0
	echo "NOTE: 1. the switch forwards to its neighbours without host routes: the cases below do not show what the routes change"
fi

# 2. A host route for each host. One direction may work without the other.
ip -6 route add $A/128 dev $BR.10 $LOW; ip -6 route add $B/128 dev $BR.20 $LOW
route_wait -6 $A/128 || true; route_wait -6 $B/128 || true
fA=$(ip -6 route show $A/128 | grep -o "rt_[a-z_]*"); fB=$(ip -6 route show $B/128 | grep -o "rt_[a-z_]*")
measure $A
[ "$rx" -ge "$N" ] && cpu_ok "$toA" && [ "$hopA" = 63 ] && ok=1 || ok=0
check "2a. host route to A: the switch forwards" "$ok" "rx=$rx/$N cpu_tx=$toA hlim=${hopA:-none} ${fA:-no flag}"
[ "$rx" -ge "$N" ] && cpu_ok "$toB" && [ "$hopB" = 63 ] && ok=1 || ok=0
check "2b. host route to B: the switch forwards" "$ok" "rx=$rx/$N cpu_tx=$toB hlim=${hopB:-none} ${fB:-no flag}"

# 3. A prefix through the same host, which is a gateway then
ip -6 route add 2001:db8:113::/64 via $A dev $BR.10; route_wait -6 2001:db8:113::/64 || true
measure $BEHIND; by_switch "3. a prefix through host A as well"
ip -6 route del 2001:db8:113::/64 via $A dev $BR.10

# 4. A second route to A that the kernel does not use: deleting it must not take out the one in use
ip -6 route add $A/128 dev $BR.20 $WORSE; sleep 0.4
ip -6 route del $A/128 dev $BR.20 $WORSE; sleep 0.4
measure $A; by_switch "4. a worse route to A came and went"

# 5. The neighbour goes and is resolved again by the first packets
ip -6 neigh del $A dev $BR.10; sleep 0.4
ip netns exec l3h_b ping -6 -c 3 -W 1 $A >/dev/null 2>&1
sleep 1; route_wait -6 $A/128 || true	# the driver follows the neighbour in a work, which it may retry after 1 s
measure $A; by_switch "5. neighbour A deleted and resolved again"

# 6. Host routes on a device without a port of the switch stay in software, and must leave nothing in its tables:
# afterwards there has to be room for a new route
ip link add l3h_none type dummy; ip link set l3h_none up
for i in $(seq 1 1200); do
	printf 'route add 2001:db8:dead::%x/128 dev l3h_none\nroute del 2001:db8:dead::%x/128 dev l3h_none\n' "$i" "$i"
done >"$T/batch"
ip -6 route del $B/128 dev $BR.20 $LOW
ip -6 -batch "$T/batch" >/dev/null 2>"$T/err" || { echo "ABORT: $(head -1 "$T/err")"; exit 1; }
sleep 2
ip -6 route add $B/128 dev $BR.20 $LOW; route_wait -6 $B/128 rt_offload 8 || true	# it may still work through the 2400 changes
fB2=$(ip -6 route show $B/128 | grep -o "rt_[a-z_]*")
measure $A
[ "$rx" -ge "$N" ] && [ "$fB2" = "$fB" ] && { [ "$toB" -le "$MAXCPU" ] || [ "$fB" != rt_offload ]; } && ok=1 || ok=0
check "6. 1200 routes elsewhere came and went" "$ok" "rx=$rx/$N cpu_tx=$toA/$toB ${fB:-no flag} before, ${fB2:-no flag} after"

# 7. Without the routes the CPU forwards again, if it did in the beginning: nothing is left in the tables
ip -6 route del $A/128 dev $BR.10 $LOW; ip -6 route del $B/128 dev $BR.20 $LOW; sleep 1
measure $A
[ "$rx" -ge "$N" ] && { [ "$BYCPU" = 0 ] || { [ "$toA" -ge "$N" ] && [ "$toB" -ge "$N" ]; }; } && ok=1 || ok=0
check "7. host routes deleted: forwarded as in the beginning" "$ok" "rx=$rx/$N cpu_tx=$toA/$toB"

# 8. The switch has room for some router MAC addresses (16 on RTL83xx, 64 on RTL93xx). With all of them taken it cannot
# forward out of one more device. A host route there has to send the frames to the CPU: a shorter prefix in hardware
# would take them to another router. Found by plappermaul in the review of openwrt/openwrt#27611.
C=2001:db8:66::2	# host C, VLAN 30 on P2
bridge vlan add dev "$R2" vid 30; bridge vlan add dev $BR vid 30 self; bridge vlan add dev $BR vid 1001-1070 self
ip netns add l3h_c; ip -n l3h_b link add link "$P2" name l3h_c30 type vlan id 30; ip -n l3h_b link set l3h_c30 netns l3h_c
ip -n l3h_c link set lo up; ip -n l3h_c link set l3h_c30 up
ip -n l3h_c -6 addr add 2001:db8:30::2/64 dev l3h_c30 nodad; ip -n l3h_c -6 addr add $C/128 dev l3h_c30 nodad
ip -n l3h_c -6 route add default via 2001:db8:30::1
ip -6 route add 2001:db8:66::/48 via $A dev $BR.10; route_wait -6 2001:db8:66::/48 "rt_" 2 || true
for i in $(seq 1 70); do
	x=$(printf %02x "$i")
	printf "link add link %s name l3h_f%s address 02:00:00:00:f0:%s type vlan id %s\n" $BR "$i" "$x" $((1000 + i))
	printf "link set l3h_f%s addrgenmode none\nlink set l3h_f%s up\naddr add 2001:db8:f0%s::1/64 dev l3h_f%s nodad\n" "$i" "$i" "$x" "$i"
done >"$T/batch"
ip -batch "$T/batch" 2>"$T/err" || { echo "ABORT: $(head -1 "$T/err")"; exit 1; }
sleep 5	# nothing shows when the driver has taken their MAC addresses
ip link add link $BR name $BR.30 address 02:00:00:00:f1:30 type vlan id 30; ip link set $BR.30 up
ip -6 addr add 2001:db8:30::1/64 dev $BR.30 nodad
full() {	# <name> [via <gateway>]
	local name=$1 f p wrong ok
	shift
	ip -6 route replace $C/128 "$@" dev $BR.30 $LOW; route_wait -6 $C/128 "rt_offload|rt_trap" 3 || true
	ping -6 -c 2 -W 1 $C >/dev/null || { echo "ABORT: the router cannot reach $C"; exit 1; }
	f=$(ip -6 route show $C/128 | grep -o "rt_[a-z_]*" | tr "\n" " " | sed "s/ $//")
	# Only a /48 in hardware could take the frames to A: in software the case shows nothing
	p=$(ip -6 route show 2001:db8:66::/48 | grep -o "rt_[a-z_]*" | tr "\n" " " | sed "s/ $//")
	: >"$T/a.err"
	ip netns exec l3h_a tcpdump -l -n -i "$P1" -Q in "icmp6 and dst $C" >"$T/a" 2>"$T/a.err" & TDS=$!
	cap_wait "$T/a.err" || true
	rx=$(ip netns exec l3h_b ping -6 -c "$N" -i 0.05 -W 1 $C 2>/dev/null |
		awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2}'); rx=${rx:-0}
	sleep 0.25; kill "$TDS" 2>/dev/null; wait "$TDS" 2>/dev/null; TDS=
	wrong=$(grep -c "$C" "$T/a")
	[ "$rx" -ge "$N" ] && [ "$wrong" = 0 ] && ok=1 || ok=0
	check "$name" "$ok" "rx=$rx/$N, $wrong to the wrong router, /128 ${f:-no flag}, /48 ${p:-no flag}"
	case "${NOHW:+rt_offload}$p" in *rt_offload*) ;; *) echo "NOTE: ${name%%.*}. the /48 through A is not offloaded: the case shows nothing" ;; esac
}
full "8a. no router MAC address left: host route to C"
full "8b. no router MAC address left: C through a gateway" via 2001:db8:30::2

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
