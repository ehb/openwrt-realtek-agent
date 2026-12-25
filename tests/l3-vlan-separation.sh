#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does hardware routing respect VLAN separation? (RTL838x / RTL839x / RTL930x)
#
# Once a prefix route is offloaded, the switch routes every frame to its router
# MAC that matches the prefix. Linux routes a frame only if it reaches a device
# of its own: a VLAN the bridge itself is a member of, through br.<vid> or, where
# untagged on the bridge, through the bridge, or a VLAN upper of a standalone
# port. A VLAN that is only bridged (say, a guest VLAN without an interface on
# the router), or a tag without a VLAN upper, must not be routed. If the
# hardware does not check the ingress VID, a host in such a VLAN reaches routed
# networks by sending to the router MAC, past the VLAN separation.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (gateway) and R2 <-> P2
# (client). R1 and R2 are ports of a VLAN-aware bridge br_sep, except in case 10.
# The client sends to the router MAC with a static neighbour entry, as a host
# that tries to get out of its VLAN would. The gateway counts the echo requests
# it receives, so that ARP and the like do not blur the result.
#
# Usage: bash l3-vlan-separation.sh <r1> <p1> <r2> <p2>
#   DUMP=1: print the driver's route rows after every case (rtl_otto debugfs)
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

# A firewall (fw4) rejects input and forwarding on ports outside its zones: every case then fails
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

N=20
PASS=0
FAIL=0
L3MDEV_V4=0
L3MDEV_V6=0
DST=203.0.113.1
BR=br_sep
RMAC=$(cat "/sys/class/net/$R1/address"); RMAC2=$(cat "/sys/class/net/$R2/address")
P1MAC=$(cat "/sys/class/net/$P1/address"); P2MAC=$(cat "/sys/class/net/$P2/address")

check() {	# <name> <want: all|hw|none>; the echo requests the gateway received during send()
	local name=$1 want=$2 ok=0
	case $want in
	all) [ "$GOT" -ge "$N" ] && ok=1 ;;
	# routed, and by the switch: a VLAN missing in the hardware falls back to the CPU
	hw) [ "$GOT" -ge "$N" ] && { [ -n "${NOHW:-}" ] || { [ "$(state)" = rt_offload ] && [ "$CPU" -le 2 ]; }; } && ok=1 ;;
	none) [ "$GOT" -eq 0 ] && ok=1 ;;
	esac
	[ "$SENT" -ge "$N" ] || ok=0	# nothing arrived because nothing was sent
	if [ "$ok" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-62s %s\n" "$name" "gw=$GOT/$N sent=$SENT cpu_tx=$CPU (want $want)"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-62s %s\n" "$name" "gw=$GOT/$N sent=$SENT cpu_tx=$CPU (want $want)"
	fi
	if [ -n "${DUMP:-}" ]; then
		grep -E '203\.0\.113' /sys/kernel/debug/realtek_otto_l3/routes 2>/dev/null | sed 's/^/   pie: /'
	fi
}

echos() { ip netns exec sep_gw awk '/^Icmp:/{if (!h) {split($0, k); h = 1} else {for (i in k) if (k[i] == "InEchos") print $i}}' /proc/net/snmp; }

state() { ip route show 203.0.113.0/24 | grep -o "rt_offload_failed\|rt_offload\|rt_trap" | head -1; }
tx() { cat "/sys/class/net/$BR.10/statistics/tx_packets" 2>/dev/null || echo 0; }

left() { ip netns exec sep_cl cat "/sys/class/net/$1/statistics/tx_packets"; }	# <client device>: frames it sent
send() {	# <client device>: N echo requests through it, sets SENT, GOT and CPU (what the CPU sent towards the gateway)
	local e0 e1 c0 s0
	e0=$(echos); c0=$(tx); s0=$(left "$1")
	# -S: with its own small buffer ping stops when the driver does not free what it has sent (eth-tx-reclaim.sh)
	ip netns exec sep_cl ping -S 200000 -c "$N" -i 0.05 -W 1 -q -I "$1" $DST >/dev/null 2>&1 || true
	sleep 1
	e1=$(echos)
	GOT=$((e1 - e0)); CPU=$(($(tx) - c0))
	for _ in 1 2 3 4 5; do SENT=$(($(left "$1") - s0)); [ "$SENT" -ge "$N" ] && break; sleep 1; done	# RTL931x reads its counters every 3 s
}

# The switch has to do the routing, or the test says nothing about it. A driver that offloads no routes leaves no
# flag on them; any other flag than rt_offload means that it does offload routes, but not this one.
need_offload() {
	[ -n "${NOHW:-}" ] && return
	for i in $(seq 1 10); do [ "$(state)" = rt_offload ] && return; sleep 1; done
	[ -n "$(state)" ] || { echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0; }
	echo "FAIL: 0. the route is not offloaded: $(state)"
	exit 1
}

route() { ip route replace 203.0.113.0/24 via 198.51.100.2 dev $BR.10; }

via() {	# <router address> <client device>: the client's route to the destination
	ip -n sep_cl route replace $DST/32 via "$1" dev "$2"
}

cleanup() {
	trap "" INT TERM
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	ip route del 203.0.113.0/24 2>/dev/null || true
	for ns in sep_gw sep_cl; do ip netns del "$ns" 2>/dev/null || true; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$P1" ] && [ -d "/sys/class/net/$P2" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	ip link set "$P1" address "$P1MAC" 2>/dev/null || true
	ip link set "$P2" address "$P2MAC" 2>/dev/null || true
	ip link del $BR 2>/dev/null || true
	ip link del "$R2.20" 2>/dev/null || true
	ip addr del 192.0.99.1/24 dev "$R2" 2>/dev/null || true
	for p in "$R1" "$R2"; do ip link set "$p" nomaster 2>/dev/null || true; done
	[ -n "${RPF:-}" ] && sysctl -qw "net.ipv4.conf.all.rp_filter=$RPF"
	[ "$L3MDEV_V4" = 1 ] && ip -4 rule add pref 1000 l3mdev 2>/dev/null || true
	[ "$L3MDEV_V6" = 1 ] && ip -6 rule add pref 1000 l3mdev 2>/dev/null || true
}
trap cleanup EXIT
trap "exit 130" INT TERM

echo "# l3-vlan-separation on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T'))"
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	ip -4 rule | grep -q l3mdev && { L3MDEV_V4=1; while ip -4 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
	ip -6 rule | grep -q l3mdev && { L3MDEV_V6=1; while ip -6 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
fi
if [ "$(ip -4 rule | grep -c -v -E 'lookup (local|main|default)')" != 0 ]; then
	echo "ABORT: non-default IPv4 policy rules active (disables L3 offload)"
	exit 1
fi
FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1
# A strict reverse path check would drop what case 8 wants routed
RPF=$(sysctl -n net.ipv4.conf.all.rp_filter); sysctl -qw net.ipv4.conf.all.rp_filter=0

# Bridge with VLAN filtering: 10 to the gateway, 20 with an upper, 30 and 40 only bridged. The bridge
# takes the lowest MAC of its ports unless told: fix it, or a frame to the router MAC may miss the switch's.
ip link add $BR address "$RMAC" type bridge vlan_filtering 1 vlan_default_pvid 0
sysctl -qw net.ipv4.conf.$BR.rp_filter=0
ip link set "$R1" master $BR; ip link set "$R2" master $BR
for p in "$R1" "$P1" "$R2" "$P2" $BR; do ip link set "$p" up; done
bridge vlan add dev "$R1" vid 10 pvid untagged
bridge vlan add dev "$R2" vid 20 pvid untagged; bridge vlan add dev "$R2" vid 40
bridge vlan add dev $BR vid 10 self; bridge vlan add dev $BR vid 20 self
for v in 10 20; do ip link add link $BR name $BR.$v type vlan id $v; ip link set $BR.$v up; done
ip addr add 198.51.100.1/24 dev $BR.10; ip addr add 192.0.20.1/24 dev $BR.20

ip netns add sep_gw; ip link set "$P1" netns sep_gw
ip -n sep_gw link set lo up; ip -n sep_gw addr add $DST/32 dev lo
ip -n sep_gw link set "$P1" address 02:00:00:00:10:02; ip -n sep_gw link set "$P1" up
ip -n sep_gw addr add 198.51.100.2/24 dev "$P1"; ip -n sep_gw route add default via 198.51.100.1

# Client: untagged, and tagged in 40 and 99; no router answers in 30, 40 and 99
ip netns add sep_cl; ip link set "$P2" netns sep_cl
ip -n sep_cl link set lo up; ip -n sep_cl link set "$P2" address 02:00:00:00:04:02; ip -n sep_cl link set "$P2" up
for v in 20 40 99; do
	ip -n sep_cl link add link "$P2" name "$P2.$v" type vlan id $v
	ip -n sep_cl link set "$P2.$v" up
done
for a in 20 30; do ip -n sep_cl addr add 192.0.$a.2/24 dev "$P2"; done
for v in 40 99; do ip -n sep_cl addr add 192.0.$v.2/24 dev "$P2.$v"; done
ip -n sep_cl addr add 192.0.21.2/24 dev "$P2.20"
ip -n sep_cl neigh replace 192.0.30.1 lladdr "$RMAC" dev "$P2" nud permanent
ip -n sep_cl neigh replace 192.0.40.1 lladdr "$RMAC" dev "$P2.40" nud permanent
ip -n sep_cl neigh replace 192.0.99.1 lladdr "$RMAC2" dev "$P2.99" nud permanent

need_link "$R1" "$R2" "sep_gw:$P1" "sep_cl:$P2"
sleep 3
ping -c 2 -W 1 198.51.100.2 >/dev/null || { echo "ABORT: the router does not reach the gateway on $P1"; exit 1; }
# Requests are counted where they arrive. Replies would only make the CPU send: in case 8 it has no route to the client
ip netns exec sep_gw sysctl -qw net.ipv4.icmp_echo_ignore_all=1
ip netns exec sep_cl ping -c 2 -W 1 -I "$P2" 192.0.20.1 >/dev/null || { echo "ABORT: the client on $P2 does not reach $BR.20"; exit 1; }
route; sleep 3
need_offload

via 192.0.20.1 "$P2"; send "$P2"
check "1. VLAN 20, $BR.20 up, untagged on the port" hw

bridge vlan add dev "$R2" vid 30 pvid untagged; sleep 1
via 192.0.30.1 "$P2"; send "$P2"
check "2. VLAN 30 only bridged, untagged on the port" none
via 192.0.40.1 "$P2.40"; send "$P2.40"
check "3. VLAN 40 only bridged, tagged" none

ip link add link $BR name $BR.30 type vlan id 30; ip addr add 192.0.30.1/24 dev $BR.30; ip link set $BR.30 up; sleep 1
via 192.0.30.1 "$P2"; send "$P2"
check "4. $BR.30 up, but $BR no member of VLAN 30" none
bridge vlan add dev $BR vid 30 self; sleep 2; send "$P2"
check "5. $BR joins VLAN 30" hw
bridge vlan del dev $BR vid 30 self; sleep 2; send "$P2"
check "6. $BR leaves VLAN 30" none
bridge vlan add dev $BR vid 30 self; ip link set $BR.30 down; sleep 2; send "$P2"
check "7. $BR in VLAN 30, $BR.30 down" none
# Only flags change: DSA passes such a change of the bridge's own VLANs on to no driver
bridge vlan add dev $BR vid 30 pvid untagged self; sleep 2; send "$P2"
check "8. VLAN 30 becomes the untagged PVID of $BR" hw
# Bridge down and up: the kernel takes the routes out with it, and brings up every VLAN device of the bridge
# with it, the one case 7 took down included
ip link set $BR down; sleep 2; send "$P2"
check "8b. $BR down" none
ip link set $BR up; ip link set $BR.30 down; sleep 3
ping -c 2 -W 1 198.51.100.2 >/dev/null; route; sleep 3; send "$P2"
check "8c. $BR up again, its untagged PVID back in hardware" hw
bridge vlan add dev $BR vid 30 self; sleep 2; send "$P2"
check "9. VLAN 30 tagged on $BR again, $BR.30 down" none

# Standalone port: only the tags of its VLAN uppers are Linux's
ip link set "$R2" nomaster; ip link add link "$R2" name "$R2.20" type vlan id 20
ip addr add 192.0.99.1/24 dev "$R2"; ip addr add 192.0.21.1/24 dev "$R2.20"; ip link set "$R2.20" up
sleep 4
via 192.0.99.1 "$P2.99"; send "$P2.99"
check "10. standalone $R2, tag 99 without $R2.99" none
via 192.0.21.1 "$P2.20"; send "$P2.20"
check "11. standalone $R2, tag 20 with $R2.20 up" all

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
