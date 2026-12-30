#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Do routes out of devices with a MAC address of their own leave with it, also when the switch has room for only some of them?
#
# A routed frame has to carry the address of the device it leaves by. RTL838x has one such address, RTL839x 16, RTL930x
# and RTL931x one per interface entry. A route out of a device whose address finds no room stays with the CPU. When a
# device goes and its address with it, one of the waiting routes can take the place: nothing else happens to that route
# then, so the driver has to look for itself.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (gateway, a trunk) and R2 <-> P2 (client). R1 is in a VLAN-aware
# bridge with one VLAN device per route, each with an address of its own. The gateway notes the source of each frame.
#
# Usage: bash l3-switch-macs.sh <r1> <p1> <r2> <p2>
#   DEVS=20: how many devices, 4 to 99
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
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

DEVS=${DEVS:-20}
PASS=0
FAIL=0
BR=br_macs
GWMAC=02:00:00:00:20:fe
P1MAC=$(cat "/sys/class/net/$P1/address")
W=$(mktemp -d) || exit 1

cleanup() {
	trap "" INT TERM
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	for ns in macs_gw macs_cl; do ip netns del $ns 2>/dev/null || true; done
	netns_wait "$P1" "$P2"
	ip link set "$P1" address "$P1MAC" 2>/dev/null || true
	ip link del $BR 2>/dev/null || true	# and its VLAN devices with their routes
	ip link set "$R1" nomaster 2>/dev/null || true
	ip addr del 198.18.0.1/24 dev "$R2" 2>/dev/null || true
	rm -rf "${W:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

result() {	# <name> <what is wrong> <what was seen>
	if [ -z "$2" ]; then PASS=$((PASS + 1)); printf 'PASS: %-58s  %s\n' "$1" "$3"
	else FAIL=$((FAIL + 1)); printf 'FAIL: %-58s  %s\n' "$1" "$2"; fi
}
mac() { printf '02:00:00:00:21:%02x' "$1"; }
offloaded() { ip -4 route show root 203.0.113.0/24 | awk '/rt_offload/ && !/rt_offload_failed/ { n++ } END { print n + 0 }'; }
first() { ip -4 route show root 203.0.113.0/24 | awk '/rt_offload/ && !/rt_offload_failed/ { split($1, a, "."); print a[4]; exit }'; }
settle() {	# <routes>: until so many are in the switch, or their number has not changed for 5 s. HW: how many are
	local was=x same=0
	for _ in $(seq 1 60); do
		HW=$(offloaded)
		[ "$HW" -ge "$1" ] && break
		[ "$HW" = "$was" ] && same=$((same + 1)) || same=0
		[ $same -ge 10 ] && break
		was=$HW; sleep 0.5
	done
	sleep 0.3
}
round() {	# <name>: 3 frames to each address in LEFT, each has to leave its device with the address of that
	local i n=0 bad
	: >"$W/err"
	ip netns exec macs_gw tcpdump -nn -l -e -i "$P1" "ether dst $GWMAC" >"$W/cap" 2>"$W/err" &
	cap=$!
	need_cap "$W/err"
	for i in $LEFT; do
		ip netns exec macs_cl ping -q -c 3 -i 0.2 -W 0.2 "203.0.113.$i" >/dev/null 2>&1 &
		pings="${pings:-} $!"
		n=$((n + 1)); [ $((n % 10)) -ne 0 ] || { wait $pings; pings=; }
	done
	[ -z "${pings:-}" ] || wait $pings	# without a number it would wait for tcpdump as well
	pings=
	cap_end "$cap" "$W/err"
	bad=$(for i in $LEFT; do echo "$i $(mac "$i") $((100 + i))"; done | awk '
		FILENAME == "-" { mac[$1] = $2; vid[$1] = $3; next }
		/ICMP echo request/ {
			for (i = 1; i < NF; i++) if ($i == ">" && $(i + 1) ~ /^203\.0\.113\./) { split($(i + 1), a, "."); d = a[4] + 0 }
			v = match($0, /vlan [0-9]+/) ? substr($0, RSTART + 5, RLENGTH - 5) : 0
			if ($2 == mac[d] && v == vid[d]) n[d]++; else other[d] = $2 " in VLAN " v
		}
		END {
			for (d in mac) if (n[d] != 3) { bad++; if (bad <= 3) l = l sprintf(" .%d: %d of 3%s", d, n[d], other[d] ? ", also from " other[d] : "") }
			if (bad) print bad " routes wrong:" l
		}' - "$W/cap")
	result "$1" "$bad" "$(echo "$LEFT" | wc -w) routes"
}

echo "# l3-switch-macs on $R1-$P1 / $R2-$P2, $DEVS devices ($(uname -r), $(date '+%F %T'))"
FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1

ip link add $BR type bridge vlan_filtering 1 vlan_default_pvid 0 mcast_snooping 0
ip link set $BR address "$(cat "/sys/class/net/$R1/address")"
ip link set "$R1" master $BR; ip link set "$R1" up; ip link set $BR up
bridge vlan add dev "$R1" vid 101-$((100 + DEVS)); bridge vlan add dev $BR vid 101-$((100 + DEVS)) self
ip netns add macs_gw; ip link set "$P1" netns macs_gw
ip -n macs_gw link set "$P1" address $GWMAC; ip -n macs_gw link set "$P1" up
ip netns add macs_cl; ip link set "$P2" netns macs_cl; ip -n macs_cl link set "$P2" up
ip link set "$R2" up; ip addr add 198.18.0.1/24 dev "$R2"
ip -n macs_cl addr add 198.18.0.2/24 dev "$P2"; ip -n macs_cl route add default via 198.18.0.1
need_link "$R1" "$R2" "macs_gw:$P1" "macs_cl:$P2"
for _ in $(seq 1 10); do ip netns exec macs_cl ping -c 1 -W 1 198.18.0.1 >/dev/null && break; sleep 0.2; done
ip netns exec macs_cl ping -c 1 -W 1 198.18.0.1 >/dev/null || { echo "ABORT: the client does not reach the router"; exit 1; }

# One address for all devices: networks of their own would take route rows, of which RTL838x has 255. The gateway answers nothing, so
# its address is entered by hand
LEFT=
for i in $(seq 1 "$DEVS"); do
	d=$BR.$((100 + i))
	bridge fdb add $GWMAC dev "$R1" master static vlan $((100 + i)) || { echo "ABORT: no entry for the gateway"; exit 1; }
	ip link add link $BR name $d address "$(mac "$i")" type vlan id $((100 + i))
	ip addr add 198.18.1.1/32 dev $d; ip link set $d up
	ip neigh replace 198.18.1.2 lladdr $GWMAC dev $d nud permanent
	ip route add "203.0.113.$i/32" via 198.18.1.2 dev $d onlink || { echo "ABORT: no route"; exit 1; }
	LEFT="$LEFT $i"
done
settle "$DEVS"
round "1. each frame leaves with the address of its device"

ROOM=$HW
if [ -n "${NOHW:-}" ]; then
	echo "NOTE: NOHW=1, the CPU routes all of them"
	for i in 1 2 3; do ip link del $BR.$((100 + i)); LEFT=${LEFT# $i}; done
elif [ "$ROOM" -eq 0 ]; then
	echo "SKIP: 2. the switch takes no route out of a device with another address than its own"
elif [ "$ROOM" -ge "$DEVS" ]; then
	echo "SKIP: 2. the switch has room for all $DEVS (DEVS= for more)"
else
	echo "NOTE: $ROOM of $DEVS routes are in the switch"
	# Each device that goes makes room for one that waits, until all are in
	bad=
	for _ in $(seq 1 $((DEVS - ROOM))); do
		i=$(first)
		ip link del $BR.$((100 + i)); LEFT=$(echo " $LEFT " | sed "s/ $i / /")
		want=$(echo "$LEFT" | wc -w); [ "$want" -le "$ROOM" ] || want=$ROOM
		settle "$want"
		[ "$HW" -ge "$want" ] || bad="$bad $HW of $want with $(echo "$LEFT" | wc -w) left,"
	done
	result "2. a route that waited takes the place of one that went" "${bad:+in the switch:${bad%,}}" "$HW in the switch"
fi
round "3. the same after some devices went"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
