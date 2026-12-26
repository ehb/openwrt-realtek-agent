#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does hardware routing stop where Linux does not forward? (RTL838x / RTL839x / RTL930x)
#
# A switch that is only meant to switch still has addresses and routes of its own. With forwarding off
# (net.ipv4.ip_forward=0, net.ipv4.conf.<device>.forwarding=0, net.ipv6.conf.all.forwarding=0) Linux does not route a
# packet that comes in for its MAC address, and neither may the switch, whichever came first: the setting or the route.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (gateway, VLAN 10) and R2 <-> P2 (client, VLAN 20). The client sends
# to an address behind the gateway, through the switch as its router.
#   1  control: forwarding on, the route is forwarded
#   2  ip_forward=0 before the route comes (as at boot)          3  ip_forward 1 -> 0 while the route exists
#   4  forwarding off only on the device the client comes in on   5  IPv6: all.forwarding=0
#   6  everything forwarded again once forwarding is back on
#   7  IPv6 comes in on a device without IPv6 (MTU below 1280 removes it; Linux drops every IPv6 packet there),
#      IPv4 on the same device is still forwarded
# Works with veth pairs as well, which shows what Linux does: NOHW=1, all cases pass there.
#
# Usage: bash l3-forwarding-off.sh <r1> <p1> <r2> <p2>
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
for cmd in ip bridge ping awk sysctl tcpdump; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

N=10
MAXCPU=2	# packets the CPU may send where the switch should, for neighbour discovery
PASS=0
FAIL=0
BR=br_l3f
NET4=203.0.113.0/24; DST4=203.0.113.1; GW4=198.51.100.2
NET6=2001:db8:113::/64; DST6=2001:db8:113::1; GW6=2001:db8:10::2
L3MDEV=
T=$(mktemp -d)
MAC1=$(cat "/sys/class/net/$P1/address"); MAC2=$(cat "/sys/class/net/$P2/address")
FWD4=$(sysctl -n net.ipv4.ip_forward); FWD6=$(sysctl -n net.ipv6.conf.all.forwarding)

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s %s\n" "$1" "$3"
	fi
}
cleanup() {
	trap "" INT TERM
	ip -n l3f_gw link set "$P1" netns 1 2>/dev/null; ip -n l3f_cl link set "$P2" netns 1 2>/dev/null
	for ns in l3f_gw l3f_cl; do ip netns del $ns 2>/dev/null || true; done
	ip link set "$P1" address "$MAC1" 2>/dev/null || true; ip link set "$P2" address "$MAC2" 2>/dev/null || true
	ip route del $NET4 2>/dev/null || true; ip -6 route del $NET6 2>/dev/null || true
	ip link del $BR 2>/dev/null || true
	for p in "$R1" "$R2"; do ip link set "$p" nomaster 2>/dev/null || true; done
	sysctl -qw net.ipv4.ip_forward="$FWD4" net.ipv6.conf.all.forwarding="$FWD6"
	for f in $L3MDEV; do ip "$f" rule add pref 1000 l3mdev 2>/dev/null || true; done
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

# <destination>: the client pings through the switch. Sets rx (answers), req (requests that reached the gateway: the answers
# need the way back as well, which the CPU may route or not) and cpu (what the CPU sent towards the gateway)
pings() {
	local a td
	: >"$T/req.err"	# the last one says "listening" as well
	ip netns exec l3f_gw tcpdump -p -l -n -i "$P1" "dst host $1 and (icmp or icmp6)" >"$T/req" 2>"$T/req.err" & td=$!
	cap_wait "$T/req.err" || { echo "ABORT: no capture at the gateway: $(head -1 "$T/req.err")"; exit 1; }
	a=$(cat "/sys/class/net/$BR.10/statistics/tx_packets")
	rx=$(ip netns exec l3f_cl ping -c $N -i 0.05 -W 1 "$1" 2>&1 |
		awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2 + 0; f = 1} END{if (!f) print 0}')
	cpu=$(($(cat "/sys/class/net/$BR.10/statistics/tx_packets") - a))
	sleep 0.25; kill $td 2>/dev/null; wait $td 2>/dev/null
	req=$(grep -c "echo request" "$T/req")
}
by() { [ "$cpu" -le $MAXCPU ] && echo "by the switch" || echo "by the CPU"; }
flag() { ip "$1" route show "$2" | grep -o "rt_[a-z_]*" | tr "\n" " " | sed "s/ $//"; }
routes() {	# [<pattern>]: rt_offload unless the CPU may keep them
	ip route replace $NET4 via $GW4 dev $BR.10; ip -6 route replace $NET6 via $GW6 dev $BR.10
	route_wait -4 $NET4 "${1:-rt_offload}" || true; route_wait -6 $NET6 "${1:-rt_offload}" || true
}
# Forwarding is on again: the switch has to forward before the next case tells it to stop. The flags may never have changed, so a
# fixed time comes first
again() { sleep 2; route_wait -4 $NET4 || true; route_wait -6 $NET6 || true; }
noroutes() { ip route del $NET4 2>/dev/null; ip -6 route del $NET6 2>/dev/null; sleep 0.4; }
forwarded() {	# <name> <destination>: forwarded, and by the switch
	pings "$2"
	[ "$rx" = $N ] && [ "$req" -ge $N ] && { [ -n "${NOHW:-}" ] || [ "$cpu" -le $MAXCPU ]; } && ok=1 || ok=0
	check "$1" "$ok" "answers $rx/$N, requests at the gateway $req/$N, $(by)"
}
blocked() {	# <name> <destination> <family flag>: nothing comes back
	pings "$2"
	[ "$req" = 0 ] && ok=1 || ok=0
	check "$1" "$ok" "requests at the gateway $req/$N, answers $rx/$N, ${3:-no flag}"
}

# The rule of a VRF that is gone keeps the driver from offloading
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	for f in -4 -6; do
		ip $f rule | grep -q l3mdev && { L3MDEV="$L3MDEV $f"; while ip $f rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
	done
fi
sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1

ip link add $BR address "$(cat "/sys/class/net/$R1/address")" type bridge vlan_filtering 1 vlan_default_pvid 0
ip link set "$R1" master $BR; ip link set "$R2" master $BR
# Addresses of their own for the hosts: with that of the switch they would share its IPv6 link-local address
ip link set "$P1" down; ip link set "$P1" address 02:00:00:00:10:03
ip link set "$P2" down; ip link set "$P2" address 02:00:00:00:20:03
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
host l3f_gw "$P1" $GW4 198.51.100.1 $GW6 2001:db8:10::1
host l3f_cl "$P2" 192.0.20.2 192.0.20.1 2001:db8:20::2 2001:db8:20::1
ip -n l3f_gw addr add $DST4/32 dev lo; ip -n l3f_gw -6 addr add $DST6/128 dev lo nodad
need_link "$R1" "$R2" "l3f_gw:$P1" "l3f_cl:$P2"
sleep 0.5
for d in $GW4 $GW6 192.0.20.2 2001:db8:20::2; do
	ping -c 2 -W 1 $d >/dev/null || { echo "ABORT: the router cannot reach $d"; exit 1; }
done

echo "# l3-forwarding-off on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T'))"
routes
[ -n "${NOHW:-}" ] || ip route show $NET4 | grep -q "rt_offload\|rt_trap" ||
	{ echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0; }
cpu_calm $BR.10 $BR.20 || true
forwarded "1a. control: IPv4 forwarded" $DST4
forwarded "1b. control: IPv6 forwarded" $DST6

noroutes; sysctl -qw net.ipv4.ip_forward=0; routes "rt_offload|rt_trap"
blocked "2. ip_forward=0 before the route came" $DST4 "$(flag -4 $NET4)"

sysctl -qw net.ipv4.ip_forward=1; noroutes; routes
pings $DST4
sysctl -qw net.ipv4.ip_forward=0; sleep 0.5
blocked "3. ip_forward 1 -> 0 while the route exists" $DST4 "$(flag -4 $NET4)"
sysctl -qw net.ipv4.ip_forward=1; again

sysctl -qw "net.ipv4.conf.$BR/20.forwarding=0" 2>/dev/null || sysctl -qw "net.ipv4.conf.${BR}.20.forwarding=0"
sleep 0.5
blocked "4. forwarding off on the device the client comes in on" $DST4 "$(flag -4 $NET4)"
sysctl -qw "net.ipv4.conf.$BR/20.forwarding=1" 2>/dev/null || sysctl -qw "net.ipv4.conf.${BR}.20.forwarding=1"
again

sysctl -qw net.ipv6.conf.all.forwarding=0; sleep 0.5
blocked "5. IPv6 all.forwarding=0" $DST6 "$(flag -6 $NET6)"
sysctl -qw net.ipv6.conf.all.forwarding=1; again

forwarded "6a. forwarding on again: IPv4" $DST4
forwarded "6b. forwarding on again: IPv6" $DST6

# The router no longer answers neighbour solicitations on the device: the client keeps a fixed entry for it
ip -n l3f_cl -6 neigh replace 2001:db8:20::1 lladdr "$(cat "/sys/class/net/$BR.20/address")" dev "$P2" nud permanent
ip link set $BR.20 mtu 1200; sleep 0.5
if [ -e "/proc/sys/net/ipv6/conf/$BR.20" ] || [ -e "/proc/sys/net/ipv6/conf/$BR/20" ]; then
	echo "ABORT: $BR.20 kept IPv6 with MTU 1200"; exit 1
fi
blocked "7a. IPv6 in on a device without IPv6" $DST6 "$(flag -6 $NET6)"
forwarded "7b. IPv4 in on that device" $DST4
ip link set $BR.20 mtu 1500; ip -6 addr add 2001:db8:20::1/64 dev $BR.20 nodad; sleep 0.5
ip -n l3f_cl -6 neigh del 2001:db8:20::1 dev "$P2" 2>/dev/null

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
