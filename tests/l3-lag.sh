#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Is a packet routed out of a bond, by the switch and exactly once, while members of the bond come and go?
#
# A route needs the port of its gateway in hardware. Ports in no bridge learn no addresses, so the driver has to write the
# entry itself, and for a bond it has to follow the members: an entry that names a member without a link, or one that left,
# makes the route a black hole, although Linux still shows it as offloaded.
#
# Runs ON the switch with three cable loops: R1 <-> P1 and R2 <-> P2 (the bond) and R3 <-> P3. The bond ll_sw (R1, R2) is
# balance-xor with layer2+3, which every family offloads, and is in no bridge. The far bond (P1, P2) hashes with encap2+3,
# which none does, so it stays in software and takes frames on either link. Behind the far bond are a client in VLAN 20, a
# gateway in VLAN 10 and an untagged one. Behind R3 is another client, in VLAN 30.
#
#   1      from VLAN 20 of the bond to its VLAN 10, IPv4 and IPv6        2   both members are used
#   1a     the same, with a route that is older than the first member of the bond
#   3      from VLAN 20 of the bond to the untagged gateway
#   3a     a frame addressed to a gateway itself does not come back through the other member
#   3b     a gateway whose address another port of the switch had when the route came, and gives up
#   4, 5   from R3 to the bond, and from the bond to R3
#   6, 7   a member goes down, on this side and on the far one           8   both do, and come back
#   9, 10  the first member leaves the bond, stays up, and joins again
#   11     the bond joins a bridge and leaves it
#   12     the bond is gone: its gateway's address is learnt on another port
#
# The gateways do not answer: they count the requests that arrive. Requests the CPU routed are those Linux counts as
# forwarded. The counters of the bond do not tell: it adds up those of its ports, which come from the switch. The untagged gateway exists only as a neighbour entry, with an address that no port of this switch has. All ports
# outside a bridge share VID 0, where DSA keeps their own addresses for the CPU, and the far ends of the loops are such ports:
# a route to one of them rightly stays with the CPU. Its requests are counted by the far ports, which then drop them. On RTL838x and RTL839x port isolation holds for routed frames too, so the CPU routes in 4 and 5, for a single port as
# for a bond; there only the packets count.
#
# Usage: bash l3-lag.sh <r1> <p1> <r2> <p2> <r3> <p3>
#   NOHW=1: do not ask for hardware forwarding (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}; R3=${5:-}; P3=${6:-}
if [ -z "$P3" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2> <r3> <p3>"
	echo "  Cable loops required: r1-p1, r2-p2 and r3-p3 (all 6 outside any bridge)"
	exit 2
fi
if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall forward hook is active (OpenWrt: /etc/init.d/firewall stop)"; exit 1
fi
for cmd in ip bridge ping awk mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge or a bond"; exit 1; }
done

FLOWS=16
PER=4
TOTAL=$((FLOWS * PER))
BR=br_ll
GMAC=02:00:00:00:1a:10
UMAC=02:00:00:00:1a:11
WMAC=02:00:00:00:1a:12
PASS=0
FAIL=0
L3MDEV4=
L3MDEV6=
NS="ll_pe ll_gw ll_cl ll_c3"

cleanup() {
	trap "" INT TERM
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	[ -n "${FWD6:-}" ] && sysctl -qw net.ipv6.conf.all.forwarding="$FWD6"
	for r in 203.0.113.0/24 203.0.114.0/24 203.0.115.0/24 203.0.116.0/24; do ip route del $r 2>/dev/null; done
	for r in 2001:db8:113::/64 2001:db8:114::/64 2001:db8:115::/64 2001:db8:116::/64; do ip -6 route del $r 2>/dev/null; done
	ip -n ll_pe link del bond_far 2>/dev/null
	for ns in $NS; do ip netns del $ns 2>/dev/null; done
	netns_wait "$P1" "$P2" "$P3"
	bridge fdb del $WMAC dev "$R3" self 2>/dev/null
	for d in "$R3.30" ll_sw.10 ll_sw.20 ll_sw; do ip link del "$d" 2>/dev/null; done
	for p in "$R1" "$R2" "$R3"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	ip link set "$P3" address "$MAC3" 2>/dev/null
	ip link set "$P1" address "$MAC1" 2>/dev/null; ip link set "$P2" address "$MAC2" 2>/dev/null
	for p in "$R1" "$R2"; do ip link set "$p" up 2>/dev/null; done	# a bond leaves its members down
	[ -n "$L3MDEV4" ] && ip -4 rule add pref 1000 l3mdev 2>/dev/null
	[ -n "$L3MDEV6" ] && ip -6 rule add pref 1000 l3mdev 2>/dev/null
	true
}
MAC1=$(cat "/sys/class/net/$P1/address"); MAC2=$(cat "/sys/class/net/$P2/address"); MAC3=$(cat "/sys/class/net/$P3/address")
trap cleanup EXIT
trap "exit 130" INT TERM

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-64s  %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-64s  %s\n" "$1" "$3"
	fi
}
pe() { ip netns exec ll_pe "$@"; }
echos4() { ip netns exec "$1" awk '/^Icmp:/ {if (!h) {split($0, k); h = 1} else for (i in k) if (k[i] == "InEchos") print $i}' /proc/net/snmp; }
echos6() { ip netns exec "$1" awk '$1 == "Icmp6InEchos" {print $2}' /proc/net/snmp6; }
routed() {	# by Linux, IPv4 and IPv6
	awk '/^Ip:/ {if (!h) {split($0, k); h = 1} else for (i in k) if (k[i] == "ForwDatagrams") n += $i}
		$1 == "Ip6OutForwDatagrams" {n += $2} END {print n + 0}' /proc/net/snmp /proc/net/snmp6
}
far() { pe cat "/sys/class/net/$1/statistics/rx_${2:-packets}"; }
far_all() { echo $(($(far "$P1" "$1") + $(far "$P2" "$1"))); }	# <packets|bytes>, both members

# <client ns> <v4 prefix of its sources> <v6 prefix> <gateway ns> <v4 target> <v6 target>
# PER requests from each of FLOWS sources, IPv4 and IPv6 at the same time. Sets G4 G6 (arrived), CPU (routed by the CPU),
# M1 M2 (frames at the far end of either member)
flows() {
	local i pids= g4 g6 c0
	M1=$(far "$P1") M2=$(far "$P2") g4=$(echos4 "$4") g6=$(echos6 "$4") c0=$(routed)
	for i in $(seq 101 $((100 + FLOWS))); do
		ip netns exec "$1" ping -c $PER -i 0.05 -W 0.2 -q -I "$2.$i" "$5" >/dev/null 2>&1 & pids="$pids $!"
		ip netns exec "$1" ping -6 -c $PER -i 0.05 -W 0.2 -q -I "$3::$i" "$6" >/dev/null 2>&1 & pids="$pids $!"
	done
	for i in $pids; do wait "$i"; done
	sleep 0.25
	G4=$(($(echos4 "$4") - g4)) G6=$(($(echos6 "$4") - g6)) CPU=$(($(routed) - c0))
	M1=$(($(far "$P1") - M1)) M2=$(($(far "$P2") - M2))
}
# The first packets after a change may still be the CPU's
once() { [ "$G4" -eq $TOTAL ] && [ "$G6" -eq $TOTAL ]; }
hard() { [ -n "${NOHW:-}" ] || [ "$CPU" -le 8 ]; }
D() { echo "v4 $G4 v6 $G6 of $TOTAL, CPU $CPU, $P1=$M1 $P2=$M2"; }
stick() { flows ll_cl 192.0.20 2001:db8:20 ll_gw 203.0.113.1 2001:db8:113::1; }
# The first packet after a change has to find the gateway again, and the route takes a moment to follow
offload_pair() {	# <v4 prefix> <v6 prefix> [<seconds>]
	[ -n "${NOHW:-}" ] && return 0
	for _ in $(seq 1 $((${3:-2} * 5))); do
		route_flags -4 "$1" | grep -qx rt_offload && route_flags -6 "$2" | grep -qx rt_offload &&
			{ sleep 0.3; return 0; }
		sleep 0.2
	done
	return 1
}
settle() {
	local p4 p6
	ping -c 2 -i 0.1 -W 0.2 198.51.100.2 >/dev/null 2>&1 & p4=$!
	ping -6 -c 2 -i 0.1 -W 0.2 2001:db8:10::2 >/dev/null 2>&1 & p6=$!
	wait "$p4" "$p6" 2>/dev/null || :
	offload_pair 203.0.113.0/24 2001:db8:113::/64 2
	sleep 1	# for a member of the bond the driver may need a retry of 1 s
}
wait_link() { linked "$R1" "$R2" "$R3" "ll_pe:$P1" "ll_pe:$P2" "ll_c3:$P3" && bond_ready ll_sw ll_pe:bond_far; }

echo "# l3-lag on $R1-$P1 / $R2-$P2 / $R3-$P3 ($(uname -r), $(date '+%F %T'))"
# The rule of a VRF that is gone keeps the driver from offloading
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	ip -4 rule | grep -q l3mdev && { L3MDEV4=1; while ip -4 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
	ip -6 rule | grep -q l3mdev && { L3MDEV6=1; while ip -6 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
fi
FWD4=$(sysctl -n net.ipv4.ip_forward); FWD6=$(sysctl -n net.ipv6.conf.all.forwarding)
sysctl -qw net.ipv4.ip_forward=1; sysctl -qw net.ipv6.conf.all.forwarding=1

for p in "$R1" "$R2"; do ip link set "$p" down; done	# a bond takes only ports that are down
ip link add ll_sw type bond mode balance-xor miimon 100 xmit_hash_policy layer2+3 ||
	{ echo "ABORT: cannot create a bond (kmod-bonding)"; exit 1; }
ip link set ll_sw address "$(cat "/sys/class/net/$R1/address")" up
for v in 10 20; do ip link add link ll_sw name ll_sw.$v type vlan id $v; ip link set ll_sw.$v up; done
ip addr add 198.51.100.1/24 dev ll_sw.10; ip addr add 2001:db8:10::1/64 dev ll_sw.10 nodad
ip route add 203.0.116.0/24 via 198.51.100.2 dev ll_sw.10 && ip -6 route add 2001:db8:116::/64 via 2001:db8:10::2 dev ll_sw.10 ||
	{ echo "ABORT: no route through a bond without members"; exit 1; }
sleep 0.4
for p in "$R1" "$R2"; do ip link set "$p" master ll_sw || { echo "ABORT: $p does not join the bond"; exit 1; }; done
for p in "$R1" "$R2" "$R3"; do ip link set "$p" up; done
ip link add link "$R3" name "$R3.30" type vlan id 30; ip link set "$R3.30" up
ip addr add 192.0.20.1/24 dev ll_sw.20
ip addr add 198.51.101.1/24 dev ll_sw; ip addr add 192.0.30.1/24 dev "$R3.30"
ip addr add 2001:db8:20::1/64 dev ll_sw.20 nodad
ip addr add 2001:db8:11::1/64 dev ll_sw nodad; ip addr add 2001:db8:30::1/64 dev "$R3.30" nodad

for ns in $NS; do
	ip netns add $ns; ip -n $ns link set lo up
	ip netns exec $ns sysctl -qw net.ipv4.icmp_echo_ignore_all=1 net.ipv6.icmp.echo_ignore_all=1 net.ipv6.conf.default.accept_dad=0
done
for p in "$P1" "$P2"; do ip link set "$p" down; ip link set "$p" netns ll_pe; done
ip -n ll_pe link add bond_far type bond mode balance-xor miimon 100 xmit_hash_policy encap2+3
for p in "$P1" "$P2"; do ip -n ll_pe link set "$p" master bond_far; done
ip -n ll_pe link set bond_far address 02:00:00:00:1a:01
for p in "$P1" "$P2" bond_far; do ip -n ll_pe link set "$p" up; done
host() {	# <ns> <device> <v4 net> <v6 net>: the addresses .2 and .101 to .116, and the way back
	local i
	ip -n "$1" link set "$2" up
	for i in 2 $(seq 101 $((100 + FLOWS))); do
		ip -n "$1" addr add "$3.$i/24" dev "$2"; ip -n "$1" addr add "$4::$i/64" dev "$2" nodad
	done
	ip -n "$1" route add default via "$3.1"; ip -n "$1" -6 route add default via "$4::1"
}
ip -n ll_pe link add link bond_far name ll_f10 address $GMAC type vlan id 10; ip -n ll_pe link set ll_f10 netns ll_gw
ip -n ll_pe link add link bond_far name ll_f20 address 02:00:00:00:1a:20 type vlan id 20; ip -n ll_pe link set ll_f20 netns ll_cl
ip link set "$P3" netns ll_c3; ip -n ll_c3 link set "$P3" address 02:00:00:00:1a:03; ip -n ll_c3 link set "$P3" up
ip -n ll_c3 link add link "$P3" name ll_f30 type vlan id 30
host ll_gw ll_f10 198.51.100 2001:db8:10; host ll_cl ll_f20 192.0.20 2001:db8:20
host ll_c3 ll_f30 192.0.30 2001:db8:30; host ll_pe bond_far 198.51.101 2001:db8:11
for i in 113 116; do ip -n ll_gw addr add 203.0.$i.1/32 dev lo; ip -n ll_gw addr add 2001:db8:$i::1/128 dev lo nodad; done
ip -n ll_pe addr add 203.0.114.1/32 dev lo; ip -n ll_pe addr add 2001:db8:114::1/128 dev lo nodad
ip -n ll_c3 addr add 203.0.115.1/32 dev lo; ip -n ll_c3 addr add 2001:db8:115::1/128 dev lo nodad
wait_link || { echo "ABORT: no link on one of $R1 $P1 $R2 $P2 $R3 $P3"; exit 1; }

ip route add 203.0.113.0/24 via 198.51.100.2 dev ll_sw.10; ip -6 route add 2001:db8:113::/64 via 2001:db8:10::2 dev ll_sw.10
ip route add 203.0.114.0/24 via 198.51.101.2 dev ll_sw; ip -6 route add 2001:db8:114::/64 via 2001:db8:11::2 dev ll_sw
ip route add 203.0.115.0/24 via 192.0.30.2 dev "$R3.30"; ip -6 route add 2001:db8:115::/64 via 2001:db8:30::2 dev "$R3.30"
pids=
for a in 198.51.101.2 192.0.30.2 192.0.20.2; do ping -c 1 -W 0.2 $a >/dev/null 2>&1 & pids="$pids $!"; done
for a in 2001:db8:11::2 2001:db8:30::2 2001:db8:20::2; do ping -6 -c 1 -W 0.2 $a >/dev/null 2>&1 & pids="$pids $!"; done
# shellcheck disable=SC2086
wait $pids 2>/dev/null || :
settle
known() { ip neigh show dev "$2" to "$1" | grep -q lladdr; }
known 198.51.100.2 ll_sw.10 && known 2001:db8:10::2 ll_sw.10 && known 198.51.101.2 ll_sw && known 192.0.20.2 ll_sw.20 &&
	known 192.0.30.2 "$R3.30" || { echo "ABORT: the router does not find its neighbours"; ip neigh; exit 1; }
flag() { ip route show "$1" | grep -o "rt_[a-z_]*" | head -1; }
if [ -z "${NOHW:-}" ] && [ -z "$(flag 203.0.113.0/24)$(flag 203.0.114.0/24)$(flag 203.0.115.0/24)" ]; then
	echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0
fi

stick
once && hard && ok=1 || ok=0
check "1. VLAN 20 to VLAN 10 of the bond" $ok "$(D) $(flag 203.0.113.0/24)"
[ "$M1" -gt $((TOTAL / 8)) ] && [ "$M2" -gt $((TOTAL / 8)) ] && ok=1 || ok=0
check "2. ... through both members" $ok "$P1=$M1 $P2=$M2"
flows ll_cl 192.0.20 2001:db8:20 ll_gw 203.0.116.1 2001:db8:116::1
once && hard && ok=1 || ok=0
check "1a. ... with a route older than the first member" $ok "$(D) $(flag 203.0.116.0/24)"
# Half of the requests have 98 bytes and half 118, a tag would add 4. An ARP or ND frame in between is shorter.
ip neigh replace 198.51.101.2 lladdr $UMAC nud permanent dev ll_sw; ip neigh replace 2001:db8:11::2 lladdr $UMAC nud permanent dev ll_sw
offload_pair 203.0.114.0/24 2001:db8:114::/64 2
b=$(far_all bytes)
flows ll_cl 192.0.20 2001:db8:20 ll_pe 203.0.114.1 2001:db8:114::1
n=$((M1 + M2)); b=$(($(far_all bytes) - b)); [ $n -gt 0 ] && b=$((b * 10 / n))
[ $n -ge $((2 * TOTAL)) ] && [ $n -le $((2 * TOTAL + 8)) ] && [ $b -le 1085 ] && hard && ok=1 || ok=0
check "3. VLAN 20 of the bond to its untagged gateway" $ok \
	"$n of $((2 * TOTAL)) at the far end, $((b / 10)).$((b % 10)) bytes each (108 untagged), CPU $CPU, $P1=$M1 $P2=$M2 $(flag 203.0.114.0/24)"
# The switch knows that gateway on the bond: for a frame from the bond the other member is no way there. Ports outside a
# bridge look up tagged frames in VID 0 as well. The broadcasts show that the counters work.
PAD=$(printf '42:%.0s' $(seq 1 63))42
# Nothing else may be on the way: the router asks its neighbours again some seconds after it used them
was=x; quiet=0
for _ in $(seq 1 10); do
	n=$(far_all packets)
	[ "$n" = "$was" ] && quiet=$((quiet + 1)) || quiet=0
	[ $quiet -ge 2 ] && break
	was=$n; sleep 0.3
done
n=$(far_all packets)
mausezahn ll_sw -q -c 10 "ff:ff:ff:ff:ff:ff 02:00:00:00:1a:98 88:b5 $PAD" >/dev/null 2>&1
for _ in $(seq 1 10); do [ $(($(far_all packets) - n)) -ge 10 ] && break; sleep 0.1; done
sleep 0.15
control=$(($(far_all packets) - n)); n=$(far_all packets)
for p in "$P1" "$P2"; do
	pe mausezahn "$p" -q -c 10 "$UMAC 02:00:00:00:1a:99 81:00 00:0a 88:b5 $PAD" >/dev/null 2>&1
	pe mausezahn "$p" -q -c 10 "$UMAC 02:00:00:00:1a:99 88:b5 $PAD" >/dev/null 2>&1
done
sleep 0.5; back=$(($(far_all packets) - n))
[ $control -ge 10 ] && [ $control -le 14 ] && [ $back -le 4 ] && ok=1 || ok=0
check "3a. a frame for that gateway does not come back" $ok "$back of 40 came back, control $control of 10"
# As long as $R3 receives that address, the switch has it for the CPU and the route has to stay there. Nothing reports the end
# of that: the neighbour is permanent and says nothing, and no port outside a bridge learns.
bridge fdb add $WMAC dev "$R3" self 2>/dev/null
ip neigh replace 198.51.101.2 lladdr $WMAC nud permanent dev ll_sw; ip neigh replace 2001:db8:11::2 lladdr $WMAC nud permanent dev ll_sw
sleep 0.5; first=$(flag 203.0.114.0/24)
bridge fdb del $WMAC dev "$R3" self 2>/dev/null
for t in $(seq 1 100); do [ -n "${NOHW:-}" ] || [ "$(flag 203.0.114.0/24)" = rt_offload ] && break; sleep 0.2; done
t=$((t / 5))
flows ll_cl 192.0.20 2001:db8:20 ll_pe 203.0.114.1 2001:db8:114::1
n=$((M1 + M2))
[ $n -ge $((2 * TOTAL)) ] && [ $n -le $((2 * TOTAL + 8)) ] && hard && ok=1 || ok=0
check "3b. a gateway whose address $R3 had before" $ok \
	"$n of $((2 * TOTAL)) at the far end, CPU $CPU, first ${first:-no flag}, after $t s $(flag 203.0.114.0/24)"
flows ll_c3 192.0.30 2001:db8:30 ll_gw 203.0.113.1 2001:db8:113::1
once && ok=1 || ok=0
check "4. $R3 to VLAN 10 of the bond" $ok "$(D)"
flows ll_cl 192.0.20 2001:db8:20 ll_c3 203.0.115.1 2001:db8:115::1
once && ok=1 || ok=0
check "5. VLAN 20 of the bond to $R3" $ok "$(D)"

ip link set "$R1" down
for _ in $(seq 1 30); do [ "$(grep -c "MII Status: up" /proc/net/bonding/ll_sw)" -le 2 ] && break; sleep 0.1; done; sleep 0.2
settle; stick
once && hard && [ "$M1" -eq 0 ] && ok=1 || ok=0
check "6. $R1 down: everything through $R2" $ok "$(D)"
ip link set "$R1" up; wait_link; settle; stick
once && hard && [ "$M1" -gt 0 ] && [ "$M2" -gt 0 ] && ok=1 || ok=0
check "6a. $R1 up again" $ok "$(D)"
ip -n ll_pe link set "$P2" down
for _ in $(seq 1 30); do [ "$(grep -c "MII Status: up" /proc/net/bonding/ll_sw)" -le 2 ] && [ "$(pe grep -c "MII Status: up" /proc/net/bonding/bond_far)" -le 2 ] && break; sleep 0.1; done; sleep 0.2
settle; stick
once && hard && [ "$M2" -eq 0 ] && ok=1 || ok=0
check "7. $R2 loses its link: everything through $R1" $ok "$(D)"
ip link set "$R1" down
for _ in $(seq 1 30); do [ "$(grep -c "MII Status: up" /proc/net/bonding/ll_sw)" -le 1 ] && break; sleep 0.1; done; sleep 0.2
ip -n ll_pe link set "$P2" up; linked "$R2" "ll_pe:$P2"; bond_ready ll_sw ll_pe:bond_far; settle; stick
once && hard && [ "$M1" -eq 0 ] && ok=1 || ok=0
check "8. no member had a link, now $R2 has one again" $ok "$(D)"
ip link set "$R1" up; wait_link; settle

ip link set "$R1" nomaster; ip link set "$R1" up
ip -n ll_pe link set "$P1" nomaster; ip -n ll_pe link set "$P1" up	# or the client would go on sending there
wait_link; settle; stick
once && hard && [ "$M1" -le 5 ] && ok=1 || ok=0
check "9. $R1 leaves the bond, stays up: everything through $R2" $ok "$(D)"
ip link set "$R1" down; ip link set "$R1" master ll_sw; ip link set "$R1" up
ip -n ll_pe link set "$P1" down; ip -n ll_pe link set "$P1" master bond_far; ip -n ll_pe link set "$P1" up
wait_link; settle; stick
once && hard && [ "$M1" -gt 0 ] && [ "$M2" -gt 0 ] && ok=1 || ok=0
check "10. $R1 joins again" $ok "$(D)"

ip link add $BR type bridge vlan_filtering 0 mcast_snooping 0; ip link set $BR up
ip link set ll_sw master $BR
for _ in $(seq 1 20); do bridge link show dev ll_sw | grep -q "state forwarding" && break; sleep 0.1; done; sleep 0.2
ip link set ll_sw nomaster; sleep 0.3; settle; stick
once && hard && ok=1 || ok=0
check "11. the bond was in a bridge and left it" $ok "$(D)"
ip link del $BR

# Whatever the driver wrote for the gateway has to go with the bond: now a station behind R3 has that address, in the same
# VLAN of a bridge, and answers one behind R1
for r in 203.0.113.0/24 203.0.114.0/24 203.0.115.0/24 203.0.116.0/24; do ip route del $r; done
for d in ll_sw.10 ll_sw.20 ll_sw "$R3.30"; do ip link del "$d"; done
ip -n ll_pe link del bond_far	# and with it both VLAN devices of the far side
ip -n ll_c3 link del ll_f30; ip -n ll_c3 link set "$P3" address $GMAC
ip link add $BR type bridge vlan_filtering 1 mcast_snooping 0; ip link set $BR up
for p in "$R1" "$R3"; do
	ip link set "$p" master $BR; ip link set "$p" up
	bridge vlan del dev "$p" vid 1; bridge vlan add dev "$p" vid 10 pvid untagged
done
ip -n ll_pe link set "$P1" address 02:00:00:00:1a:05; ip -n ll_pe link set "$P1" up; ip -n ll_c3 link set "$P3" up
ip -n ll_pe addr add 192.0.2.1/24 dev "$P1"; ip -n ll_c3 addr add 192.0.2.2/24 dev "$P3"
for ns in ll_pe ll_c3; do ip netns exec $ns sysctl -qw net.ipv4.icmp_echo_ignore_all=0; done
linked "$R1" "$R3" "ll_pe:$P1" "ll_c3:$P3"; sleep 0.5
got=$(pe ping -c 10 -i 0.1 -W 1 192.0.2.2 2>&1 | awk -F', ' '/received/ {gsub(/[^0-9]/, "", $2); print $2 + 0; f = 1} END {if (!f) print 0}')
[ "$got" -ge 9 ] && ok=1 || ok=0
check "12. the bond is gone: the address of its gateway behind $R3" $ok "answers $got/10"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
