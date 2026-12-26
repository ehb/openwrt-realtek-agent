#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does hardware routing stay right with more VLANs than the switch has room for?
#
# Whatever tells the switch which VLANs it may route from takes an entry for each of them: 64 router MAC entries on
# RTL930x and RTL931x, 126 rules in front of the routes on RTL839x, 254 on RTL838x. A VLAN that gets none has to be
# routed by the CPU. One that is only bridged must not be routed, least of all because the table is full.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (gateway) and R2 <-> P2 (client). R1 and R2 are ports of a
# VLAN-aware bridge, R2 is a trunk with all the VLANs. The client sends tagged frames to the router MAC, to an address
# of its own per VLAN, so the gateway sees which VLAN each one came from. P2 gets no VLAN devices: on some families
# they would take the entries this test wants to run out of.
#
# Usage: bash l3-vlan-many.sh <r1> <p1> <r2> <p2>
#   VLANS=300: how many VLANs the bridge has a device for, 2 to 900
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
for cmd in ip bridge ping awk tcpdump socat; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$R1" "$P1" "$R2" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

VLANS=${VLANS:-300}
HALF=$((VLANS / 2))
ROUNDS=3
PASS=0
FAIL=0
L3MDEV_V4=0
L3MDEV_V6=0
BR=br_many
GWMAC=02:00:00:00:10:02
RMAC=$(cat "/sys/class/net/$R1/address")
P1MAC=$(cat "/sys/class/net/$P1/address")
W=$(mktemp -d) || exit 1

# Index -> VLAN. 1 to VLANS have a device on the bridge; 1001 to 1020 are only bridged, half of them below the others,
# and the bridge itself is a member of 1021 to 1030, but has no device for them
vid() {
	if [ "$1" -le 1000 ]; then VID=$((100 + $1))
	elif [ "$1" -le 1010 ]; then VID=$(($1 - 950))
	else VID=$((2000 + $1)); fi
}

state() { ip route show 203.0.96.0/20 | grep -o "rt_offload_failed\|rt_offload\|rt_trap" | head -1; }
tx() { cat "/sys/class/net/$BR.10/statistics/tx_packets" 2>/dev/null || echo 0; }
left() { ip netns exec many_cl cat "/sys/class/net/$P2/statistics/tx_packets"; }

# Frames of 64 bytes, one per index: UDP from 198.18.0.2 to 203.0.(100 + index / 256).(index % 256). In files of 32, as
# a pipe takes up to 4096 bytes in one piece, so that socat reads frame by frame
frames() {	# <name> <first> <last>
	local i n=0 sum mac hi lo
	mac=$(printf '%s' "$RMAC" | sed 's/^/\\x/; s/:/\\x/g')
	for ((i = $2; i <= $3; i++)); do
		vid "$i"; hi=$((100 + i / 256)); lo=$((i % 256))
		# 4500 002e 0000 0000 4011 <sum> c612 0002 cb00 <hi lo>
		sum=$((0x4500 + 0x002e + 0x4011 + 0xc612 + 0x0002 + 0xcb00 + (hi << 8) + lo))
		sum=$(((sum & 0xffff) + (sum >> 16))); sum=$(((sum & 0xffff) + (sum >> 16))); sum=$((~sum & 0xffff))
		printf -v F '%s\\x02\\x00\\x00\\x00\\x04\\x02\\x81\\x00\\x%02x\\x%02x\\x08\\x00' "$mac" $((VID >> 8)) $((VID & 255))
		printf -v F '%s\\x45\\x00\\x00\\x2e\\x00\\x00\\x00\\x00\\x40\\x11\\x%02x\\x%02x' "$F" $((sum >> 8)) $((sum & 255))
		printf -v F '%s\\xc6\\x12\\x00\\x02\\xcb\\x00\\x%02x\\x%02x' "$F" "$hi" "$lo"
		printf "$F"'\x10\x00\x10\x00\x00\x1a\x00\x00manyVLANsmanyVLANs' >>"$W/$1.$(printf %03d $((n / 32)))"
		n=$((n + 1))
	done
}

send() {	# <frames> ..: each ROUNDS times. $W/seen: "<index> <times>" of what the gateway got; CPU: sent by the CPU
	local f r c0 s0 cap want
	c0=$(tx); s0=$(left)
	: >"$W/err"
	ip netns exec many_gw tcpdump -nn -l -B 4096 -i "$P1" "ether dst $GWMAC and udp and dst net 203.0.96.0/20" >"$W/cap" 2>"$W/err" &
	cap=$!
	cap_wait "$W/err"
	for r in $(seq 1 $ROUNDS); do
		for f in "$@"; do for f in "$W/$f".[0-9]*; do cat "$f"; sleep 0.1; done; done
	done | ip netns exec many_cl socat -u -b 64 - "INTERFACE:$P2" 2>"$W/socat" ||
		{ echo "ABORT: socat: $(tail -1 "$W/socat")"; exit 1; }
	quiet=0; was=x	# until nothing has come for 0.6 s: the CPU may still have frames to route
	for _ in $(seq 1 30); do
		now=$(wc -l <"$W/cap")
		[ "$now" = "$was" ] && quiet=$((quiet + 1)) || quiet=0
		[ $quiet = 2 ] && break
		was=$now; sleep 0.3
	done
	kill "$cap"; wait "$cap" 2>/dev/null
	CPU=$(($(tx) - c0))
	# What was never sent does not arrive either
	want=0; for f in "$@"; do want=$((want + $(cat "$W/$f".[0-9]* | wc -c) / 64 * ROUNDS)); done
	for _ in $(seq 1 25); do [ $(($(left) - s0)) -ge $want ] && break; sleep 0.2; done	# RTL931x reads its counters every 3 s
	[ $(($(left) - s0)) -ge $want ] || { echo "ABORT: $P2 sent $(($(left) - s0)) of $want frames"; exit 1; }
	awk '{ for (i = 1; i < NF; i++) if ($i == ">") { split($(i + 1), a, "."); n[(a[3] - 100) * 256 + a[4]]++ } }
		END { for (i in n) print i, n[i] }' "$W/cap" >"$W/seen"
}

check() {	# <name> <all|none> <first> <last> of the VLANs that send() just sent for
	local r
	r=$(awk -v want="$2" -v a="$3" -v b="$4" -v rounds="$ROUNDS" '
		{ n[$1] = $2 }
		END {
			for (i = a; i <= b; i++) {
				got += n[i] > 0
				if (want == "all" ? n[i] != rounds : n[i] > 0) { bad++; if (bad <= 5) l = l " " i ":" n[i] + 0 }
			}
			printf "%d %d of %d VLANs routed", bad, got, b - a + 1
			if (bad) printf ", wrong (number:frames of %d)%s%s", rounds, l, (bad > 5 ? " .." : "")
		}' "$W/seen")
	if [ "${r%% *}" = 0 ]; then PASS=$((PASS + 1)); printf 'PASS: %-58s %s\n' "$1" "${r#* }"
	else FAIL=$((FAIL + 1)); printf 'FAIL: %-58s %s\n' "$1" "${r#* }"; fi
}

share() {	# <VLANs that are routed>: how many of them the switch did
	[ -n "${NOHW:-}" ] || echo "NOTE: the switch routed about $((($1 * ROUNDS - CPU) / ROUNDS)) of $1 VLANs, the CPU the rest"
}

# One address for all of them: networks of their own would fill the 255 route rows of RTL838x, and then the CPU routes everything
uppers() {	# <first> <last>
	local i
	for ((i = $1; i <= $2; i++)); do
		vid "$i"
		echo "link add link $BR name $BR.$VID type vlan id $VID"
		echo "addr add 198.18.16.1/32 dev $BR.$VID"
		echo "link set $BR.$VID up"
	done | ip -batch - 2>"$W/err" || { echo "ABORT: VLAN devices: $(head -1 "$W/err")"; exit 1; }
}

cleanup() {
	trap "" INT TERM
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	ip route del 203.0.96.0/20 2>/dev/null || true
	for ns in many_gw many_cl; do ip netns del "$ns" 2>/dev/null || true; done
	netns_wait "$P1" "$P2"	# until the ports are back from the namespaces
	ip link set "$P1" address "$P1MAC" 2>/dev/null || true
	ip link del $BR 2>/dev/null || true	# and its VLAN devices
	for p in "$R1" "$R2"; do ip link set "$p" nomaster 2>/dev/null || true; done
	[ -n "${RPF:-}" ] && sysctl -qw "net.ipv4.conf.all.rp_filter=$RPF"
	[ -n "${RPFD:-}" ] && sysctl -qw "net.ipv4.conf.default.rp_filter=$RPFD"
	[ "$L3MDEV_V4" = 1 ] && ip -4 rule add pref 1000 l3mdev 2>/dev/null || true
	[ "$L3MDEV_V6" = 1 ] && ip -6 rule add pref 1000 l3mdev 2>/dev/null || true
	rm -rf "$W"
}
trap cleanup EXIT
trap "exit 130" INT TERM

echo "# l3-vlan-many on $R1-$P1 / $R2-$P2, $VLANS VLANs ($(uname -r), $(date '+%F %T'))"
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	ip -4 rule | grep -q l3mdev && { L3MDEV_V4=1; while ip -4 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
	ip -6 rule | grep -q l3mdev && { L3MDEV_V6=1; while ip -6 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
fi
if [ "$(ip -4 rule | grep -c -v -E 'lookup (local|main|default)')" != 0 ]; then
	echo "ABORT: non-default IPv4 policy rules active (disables L3 offload)"
	exit 1
fi
FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1
# The client's address belongs to none of the VLANs: a reverse path check would drop all it sends
RPF=$(sysctl -n net.ipv4.conf.all.rp_filter); sysctl -qw net.ipv4.conf.all.rp_filter=0
RPFD=$(sysctl -n net.ipv4.conf.default.rp_filter); sysctl -qw net.ipv4.conf.default.rp_filter=0

# No snooping: the bridge would put the IPv6 groups of every VLAN device into the switch, three per VLAN. Once its table is
# full, the kernel reports each of them on the serial console, for 40 s at 115200 baud, and the watchdog reboots the switch
ip link add $BR address "$RMAC" type bridge vlan_filtering 1 vlan_default_pvid 0 mcast_snooping 0
ip link set "$R1" master $BR; ip link set "$R2" master $BR
ip netns add many_gw; ip link set "$P1" netns many_gw
ip -n many_gw link set "$P1" address $GWMAC; ip -n many_gw link set "$P1" up
ip -n many_gw addr add 198.51.100.2/24 dev "$P1"
ip netns add many_cl; ip link set "$P2" netns many_cl; ip -n many_cl link set "$P2" up
for p in "$R1" "$R2" $BR; do ip link set "$p" up; done
bridge vlan add dev "$R1" vid 10 pvid untagged; bridge vlan add dev $BR vid 10 self
ip link add link $BR name $BR.10 type vlan id 10; ip addr add 198.51.100.1/24 dev $BR.10; ip link set $BR.10 up
bridge vlan add dev "$R2" vid 101-$((100 + VLANS)); bridge vlan add dev $BR vid 101-$((100 + VLANS)) self
bridge vlan add dev "$R2" vid 51-60; bridge vlan add dev "$R2" vid 3011-3030
bridge vlan add dev $BR vid 3021-3030 self
uppers 1 "$VLANS"
frames first 1 $HALF; frames second $((HALF + 1)) "$VLANS"; frames bridged 1001 1030

need_link "$R1" "$R2" "many_gw:$P1" "many_cl:$P2"
sleep 0.5
for _ in $(seq 1 10); do ping -c 1 -W 1 198.51.100.2 >/dev/null && break; sleep 0.2; done
ping -c 1 -W 1 198.51.100.2 >/dev/null || { echo "ABORT: the router does not reach the gateway on $P1"; exit 1; }
ip route replace 203.0.96.0/20 via 198.51.100.2 dev $BR.10
if [ -z "${NOHW:-}" ]; then
	for _ in $(seq 1 65); do [ "$(state)" = rt_offload ] && break; sleep 0.2; done
	[ -n "$(state)" ] || { echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0; }
	[ "$(state)" = rt_offload ] || { echo "FAIL: 0. the route is not offloaded: $(state)"; exit 1; }
fi
sleep 1	# the flag does not tell about the VLANs: their entries may still be in the works of the driver

send first second; share "$VLANS"
check "1. every VLAN with a device is routed, each frame once" all 1 "$VLANS"
send bridged
check "2. VLANs that are only bridged" none 1001 1020
check "3. VLANs the bridge is in, without a device" none 1021 1030

for ((i = 1; i <= HALF; i++)); do vid "$i"; echo "link del $BR.$VID"; done | ip -batch -
sleep 1	# nothing shows when the driver has taken their entries out
send first second; share $((VLANS - HALF))
check "4. the first half of the devices deleted" none 1 $HALF
check "5. the second half is still routed" all $((HALF + 1)) "$VLANS"

uppers 1 $HALF
sleep 1
send first second; share "$VLANS"
check "6. the first half is back" all 1 "$VLANS"
send bridged
check "7. VLANs that are only bridged, once more" none 1001 1030

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
