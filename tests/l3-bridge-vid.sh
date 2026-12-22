#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Do routes through a bridge stay right when the bridge's VID changes?
#
# The switch finds the next hop of a hardware route by MAC and VID. For a route
# through a bridge that VID is the one the bridge forwards in, and it changes:
# with VLAN filtering on or off, for a VLAN upper of the bridge, and where a
# driver gives each VLAN-unaware bridge a reserved VID of its own, when bridges
# are torn down and built again. A route that keeps the old VID sends frames
# into a VLAN the gateway is not in (a black hole), or to another bridge. One
# added before its bridge has a switch port must come into hardware later.
#
# The rule checked in every case holds on every family: what the kernel says
# and what happens must agree. A route reported rt_offload must be routed by
# the hardware, any other must be routed by the CPU; either way every echo
# request reaches the gateway. A route that stays with the CPU is reported with
# a NOTE, not as a failure. The gateway has no route back, so that the packets the
# CPU sends to it are requests only.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (gateway) and R2 <-> P2
# (client). An optional free switch port R3 (no cable needed) gives a second
# bridge for case 4. Cases 6 and 7 need a driver whose standalone ports take
# tagged frames (P1.10 and P2.20 are VLAN uppers of standalone ports).
#
# Usage: bash l3-bridge-vid.sh <r1> <p1> <r2> <p2> [r3]
#   DUMP=1: print the driver's route rows after every case (rtl_otto debugfs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}; R3=${5:-}
if [ -z "$R1" ] || [ -z "$P1" ] || [ -z "$R2" ] || [ -z "$P2" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2> [r3]"
	echo "  Cable loops required: r1-p1 and r2-p2; r3 free (all outside any bridge)"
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
for p in "$R1" "$P1" "$R2" "$P2" $R3; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

N=20
PASS=0
FAIL=0
BR=br_vid0
DST=203.0.113.1
NET6=2001:db8:113::/48
DST6=2001:db8:113::1
RMAC=$(cat "/sys/class/net/$R1/address")
P1MAC=$(cat "/sys/class/net/$P1/address"); P2MAC=$(cat "/sys/class/net/$P2/address")

check() {
	local name=$1 ok=$2 detail=${3:-}
	if [ "$ok" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s %s\n" "$name" "$detail"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s %s\n" "$name" "$detail"
	fi
	if [ -n "${DUMP:-}" ]; then
		grep -E '203\.0\.113' /sys/kernel/debug/realtek_otto_l3/routes 2>/dev/null | sed 's/^/   pie: /'
	fi
}

echos() { ip netns exec vid_gw awk '/^Icmp:/{if (!h) {split($0, k); h = 1} else {for (i in k) if (k[i] == "InEchos") print $i}}' /proc/net/snmp; }
state() { ip route show 203.0.113.0/24 | grep -o "rt_offload_failed\|rt_offload\|rt_trap" | head -1; }
tx() { cat "/sys/class/net/$1/statistics/tx_packets" 2>/dev/null || echo 0; }

# The switch has to do the routing, or the test says nothing about it. A driver that offloads no routes leaves no
# flag on them; any other flag than rt_offload means that it does offload routes, but not this one.
need_offload() {
	[ -n "${NOHW:-}" ] && return
	for i in $(seq 1 10); do [ "$(state)" = rt_offload ] && return; sleep 1; done
	[ -n "$(state)" ] || { echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0; }
	echo "FAIL: 0. the route is not offloaded: $(state)"
	exit 1
}

measure() {	# <name> <egress device> <hw: the switch has to route|any: the CPU may, if nothing is lost>
	local e0 c0 s ok=0
	ping -c 2 -W 1 198.51.100.2 >/dev/null 2>&1; ip netns exec vid_cl ping -c 2 -W 1 192.0.2.1 >/dev/null 2>&1
	# the driver may take a moment to move the route
	for i in $(seq 1 10); do [ "$(state)" = rt_offload ] && break; sleep 1; done
	sleep 1
	s=$(state); e0=$(echos); c0=$(tx "$2")
	ip netns exec vid_cl ping -c "$N" -i 0.05 -W 1 -q $DST >/dev/null 2>&1 || true
	sleep 1
	GOT=$(($(echos) - e0)); CPU=$(($(tx "$2") - c0))
	if [ "$GOT" -ge "$N" ]; then
		case "${NOHW:+any}${NOHW:-$3}:$s" in
		# the bridge sends some ARP, ND and MLD of its own; routed by the CPU, it would be all $N and more
		hw:rt_offload|any:rt_offload) [ "$CPU" -le 5 ] && ok=1 ;;
		hw:*) ;;
		*) ok=1 ;;
		esac
	fi
	check "$1" "$ok" "gw=$GOT/$N cpu_tx=$CPU route=${s:-none}"
	[ "$s" = rt_offload ] || [ "$3" = hw ] || echo "NOTE: ${1%% *} the route stays with the CPU (${s:-no flag})"
}

# The same for an IPv6 route, where the switch has to route
echos6() { ip netns exec vid_gw awk '/^Icmp6InEchos /{print $2}' /proc/net/snmp6; }
state6() { ip -6 route show $NET6 | grep -o "rt_offload_failed\|rt_offload\|rt_trap" | head -1; }
measure6() {	# <name> <egress device>
	local e0 c0 s ok=0
	ping -6 -c 2 -W 1 2001:db8:51::2 >/dev/null 2>&1; ip netns exec vid_cl ping -6 -c 2 -W 1 2001:db8:52::1 >/dev/null 2>&1
	for i in $(seq 1 10); do [ "$(state6)" = rt_offload ] && break; sleep 1; done
	sleep 1
	s=$(state6); e0=$(echos6); c0=$(tx "$2")
	ip netns exec vid_cl ping -6 -c "$N" -i 0.05 -W 1 -q $DST6 >/dev/null 2>&1 || true
	sleep 1
	GOT=$(($(echos6) - e0)); CPU=$(($(tx "$2") - c0))
	[ "$GOT" -ge "$N" ] && { [ -n "${NOHW:-}" ] || { [ "$s" = rt_offload ] && [ "$CPU" -le 5 ]; }; } && ok=1
	check "$1" "$ok" "gw=$GOT/$N cpu_tx=$CPU route=${s:-none}"
}

bridge_new() {	# <name>: VLAN-unaware, with the switch MAC, up, no ports yet
	ip link add "$1" address "$RMAC" type bridge vlan_filtering 0
	ip link set "$1" up
}

join() { for p in "$@"; do ip link set "$p" master $BR; done; }	# <port>...

cleanup() {
	trap "" INT TERM
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	[ -n "${FWD6:-}" ] && sysctl -qw net.ipv6.conf.all.forwarding="$FWD6"
	ip route del 203.0.113.0/24 2>/dev/null || true
	for ns in vid_gw vid_cl; do ip netns del "$ns" 2>/dev/null || true; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$P1" ] && [ -d "/sys/class/net/$P2" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	ip link set "$P1" address "$P1MAC" 2>/dev/null || true
	ip link set "$P2" address "$P2MAC" 2>/dev/null || true
	for l in $BR br_vid1 vid_d0; do ip link del "$l" 2>/dev/null || true; done
	for p in "$R1" "$R2" $R3; do ip link set "$p" nomaster 2>/dev/null || true; done
	[ "${L3MDEV_V4:-0}" = 1 ] && ip -4 rule add pref 1000 l3mdev 2>/dev/null || true
	[ "${L3MDEV_V6:-0}" = 1 ] && ip -6 rule add pref 1000 l3mdev 2>/dev/null || true
}
trap cleanup EXIT
trap "exit 130" INT TERM

echo "# l3-bridge-vid on $R1-$P1 / $R2-$P2${R3:+ / $R3} ($(uname -r), $(date '+%F %T'))"
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	ip -4 rule | grep -q l3mdev && { L3MDEV_V4=1; while ip -4 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
	ip -6 rule | grep -q l3mdev && { L3MDEV_V6=1; while ip -6 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
fi
if [ "$(ip -4 rule | grep -c -v -E 'lookup (local|main|default)')" != 0 ]; then
	echo "ABORT: non-default IPv4 policy rules active (disables L3 offload)"; exit 1
fi
FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1
for p in "$R1" "$P1" "$R2" "$P2" $R3; do ip link set "$p" up; done

# Gateway and client in namespaces, untagged first, with a tagged device each for cases 6 and 7
ip netns add vid_gw; ip netns add vid_cl
ip link set "$P1" netns vid_gw; ip link set "$P2" netns vid_cl
ip -n vid_gw link set lo up; ip -n vid_gw link set "$P1" address 02:00:00:00:10:44 up
ip -n vid_cl link set lo up; ip -n vid_cl link set "$P2" address 02:00:00:00:20:66 up
ip -n vid_gw link add link "$P1" name "$P1.10" type vlan id 10
ip -n vid_cl link add link "$P2" name "$P2.20" type vlan id 20
ip -n vid_gw addr add $DST/32 dev lo
# The gateway gets no way back (see legs), which a reverse path check would take as a reason to drop the requests
ip netns exec vid_gw sh -c "for f in /proc/sys/net/ipv4/conf/*/rp_filter; do echo 0 > \$f; done"
legs() {	# <gateway device> <client device>: put the two legs there
	for d in "$P1" "$P1.10"; do ip -n vid_gw addr flush dev "$d" 2>/dev/null; done
	for d in "$P2" "$P2.20"; do ip -n vid_cl addr flush dev "$d" 2>/dev/null; done
	ip -n vid_gw link set "$1" up; ip -n vid_cl link set "$2" up
	# no way back for the gateway: its replies would leave through the same bridge as the requests and count
	# as requests the CPU routed
	ip -n vid_gw addr add 198.51.100.2/24 dev "$1"
	ip -n vid_cl addr add 192.0.2.2/24 dev "$2"; ip -n vid_cl route replace default via 192.0.2.1
}
legs "$P1" "$P2"

# 1 to 3: a bridge without VLAN filtering, with it (untagged frames in its default PVID 1), and without again
bridge_new $BR; join "$R1" "$R2"
ip addr add 198.51.100.1/24 dev $BR; ip addr add 192.0.2.1/24 dev $BR
need_link "$R1" "$R2" "vid_gw:$P1" "vid_cl:$P2"
sleep 2
ping -c 3 -W 1 198.51.100.2 >/dev/null || { echo "ABORT: the router does not reach the gateway"; exit 1; }
ip netns exec vid_cl ping -c 3 -W 1 192.0.2.1 >/dev/null || { echo "ABORT: the client does not reach the router"; exit 1; }
ip route add 203.0.113.0/24 via 198.51.100.2 dev $BR
need_offload
measure "1. VLAN-unaware bridge" $BR hw
ip link set $BR type bridge vlan_filtering 1; sleep 3
measure "2. VLAN filtering turned on" $BR any
ip link set $BR type bridge vlan_filtering 0; sleep 3
measure "3. VLAN filtering turned off again" $BR hw

# 4: two bridges built again in the other order, so that reserved VIDs change hands
if [ -n "$R3" ]; then
	bridge_new br_vid1; ip link set "$R3" master br_vid1; sleep 2
	for p in "$R1" "$R2" "$R3"; do ip link set "$p" nomaster; done; sleep 2
	ip link set "$R3" master br_vid1; sleep 1; join "$R1" "$R2"; sleep 4
	measure "4. two bridges built again in the other order" $BR hw
	ip link del br_vid1
else
	echo "SKIP: 4. two bridges built again in the other order (no fifth port given)"
fi

# 5: the route comes before the bridge has a switch port; a dummy port keeps the bridge's carrier up, so that
# no link event of the kernel announces the route again
ip route del 203.0.113.0/24; ip link del $BR
bridge_new $BR; ip link add vid_d0 type dummy || echo "NOTE: 5. no dummy device (kmod-dummy): the bridge gets its carrier late, the kernel announces the route again"
ip link set vid_d0 master $BR; ip link set vid_d0 up
ip link set $BR address "$RMAC"
ip addr add 198.51.100.1/24 dev $BR; ip addr add 192.0.2.1/24 dev $BR
ip route add 203.0.113.0/24 via 198.51.100.2 dev $BR
FWD6=$(sysctl -n net.ipv6.conf.all.forwarding); sysctl -qw net.ipv6.conf.all.forwarding=1
ip -6 addr add 2001:db8:51::1/64 dev $BR nodad; ip -6 addr add 2001:db8:52::1/64 dev $BR nodad
ip -n vid_gw -6 addr add 2001:db8:51::2/64 dev "$P1" nodad; ip -n vid_gw -6 addr add $DST6/128 dev lo nodad
ip -n vid_cl -6 addr add 2001:db8:52::2/64 dev "$P2" nodad; ip -n vid_cl -6 route add $NET6 via 2001:db8:52::1
ip -6 route add $NET6 via 2001:db8:51::2 dev $BR; sleep 2
echo "NOTE: 5. before a port joined: IPv4 $(state | grep . || echo none), IPv6 $(state6 | grep . || echo none)"
join "$R1" "$R2"; sleep 4
measure "5a. route added before the first switch port joined" $BR hw
measure6 "5b. the same for an IPv6 route" $BR
sysctl -qw net.ipv6.conf.all.forwarding="$FWD6"; FWD6=
ip route del 203.0.113.0/24; ip link del $BR; ip link del vid_d0

# 6 and 7: a route through a VLAN upper, first without VLAN filtering (no VLAN of its own in the switch)
legs "$P1.10" "$P2.20"
bridge_new $BR; join "$R1" "$R2"
for v in 10 20; do ip link add link $BR name $BR.$v type vlan id $v; ip link set $BR.$v up; done
ip addr add 198.51.100.1/24 dev $BR.10; ip addr add 192.0.2.1/24 dev $BR.20
sleep 4
if ping -c 3 -W 1 198.51.100.2 >/dev/null && ip netns exec vid_cl ping -c 3 -W 1 192.0.2.1 >/dev/null; then
	ip route add 203.0.113.0/24 via 198.51.100.2 dev $BR.10
	measure "6. VLAN upper, bridge without VLAN filtering" $BR.10 any
	bridge vlan add dev "$R1" vid 10; bridge vlan add dev "$R2" vid 20
	bridge vlan add dev $BR vid 10 self; bridge vlan add dev $BR vid 20 self
	ip link set $BR type bridge vlan_filtering 1; sleep 3
	measure "7. VLAN upper, VLAN filtering turned on" $BR.10 hw
else
	echo "SKIP: 6. and 7. tagged legs do not work (standalone ports that filter by VLAN drop tagged frames)"
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
