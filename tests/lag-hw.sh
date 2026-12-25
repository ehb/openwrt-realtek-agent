#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does an offloaded bond carry traffic through member changes, once and only once? (RTL838x / RTL839x / RTL93xx)
#
# The kernel's LAG selftests for DSA look at FDB and MDB entries and at joining
# and leaving. This one sends frames: the switch has to spread them over the
# members, send each broadcast to one member only and not back through the other,
# and forget a member that loses its link or leaves the bond. An address learnt
# through such a member must not keep pointing at it. The peer sends nothing
# while that is tested, so that it cannot repair the table by being learnt again.
#
# Runs ON the switch with three cable loops: R1 <-> P1, R2 <-> P2 (the bond) and
# R3 <-> P3. The bond lag_sw (R1, R2) is balance-xor with layer2+3, which every
# family offloads. The far bond (P1, P2) hashes with encap2+3, which none does,
# so it stays in software and takes frames on either link.
#
#   1, 2   client behind R3 -> bond, forwarded by the switch; 16 flows use both members
#   3, 4   a broadcast arrives once, and does not come back to the bond it came from
#   5-8    a member goes down, locally and by losing the link, and comes back
#   8a     the bond stops forwarding for a moment: what the switch learnt behind it is forgotten
#   9      frames lost while a member goes down under traffic
#   10, 11 a member leaves the bond and joins again
#   11a    layer2+3: flows that differ only in their UDP ports share a member
#   11b    layer3+4, which RTL838x and RTL839x offload as well: the same flows use both
#   11c    layer2, the default of Linux: IP frames of 16 stations use both
#   12, 13 the bond as a router port: routed from its VLAN upper, not from a VLAN without one
#
# Usage: bash lag-hw.sh <r1> <p1> <r2> <p2> <r3> <p3>
#   NOHW=1: do not ask for hardware forwarding (reference run on veth pairs)
#   HASH=encap2+3 NOHW=1: with a policy no family offloads, the bond runs in software and has to work all the same
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}; R3=${5:-}; P3=${6:-}
if [ -z "$R1" ] || [ -z "$P1" ] || [ -z "$R2" ] || [ -z "$P2" ] || [ -z "$R3" ] || [ -z "$P3" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2> <r3> <p3>"
	echo "  Cable loops required: r1-p1, r2-p2 and r3-p3 (all 6 outside any bridge)"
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
for p in "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge or a bond"; exit 1; }
done

PASS=0
FAIL=0
FLOWS=16
HASH=${HASH:-layer2+3}
PER=4
TOTAL=$((FLOWS * PER))
BR=br_lag
L3MDEV_V4=0
CLMAC=02:00:00:00:03:03
PEMAC=02:00:00:00:12:02
MAC1=$(cat "/sys/class/net/$P1/address"); MAC2=$(cat "/sys/class/net/$P2/address"); MAC3=$(cat "/sys/class/net/$P3/address")
RMAC=$(cat "/sys/class/net/$R1/address")
T=$(mktemp -d); TDS=

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s %s\n" "$1" "$3"
	fi
}

cleanup() {
	trap "" INT TERM
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	for i in $TDS; do kill "$i" 2>/dev/null; done
	ip route del 203.0.113.0/24 2>/dev/null || true
	ip -n lag_pe link del bond_pe 2>/dev/null || true
	for ns in lag_pe lag_cl; do ip netns del "$ns" 2>/dev/null || true; done
	netns_wait "$P1" "$P2" "$P3"
	ip link del "$R3.10" 2>/dev/null || true
	ip link del lag_sw.20 2>/dev/null || true
	ip link del lag_sw 2>/dev/null || true
	ip link set "$R3" nomaster 2>/dev/null || true
	ip link del $BR 2>/dev/null || true
	ip link set "$P1" address "$MAC1" 2>/dev/null || true
	ip link set "$P2" address "$MAC2" 2>/dev/null || true
	ip link set "$P3" address "$MAC3" 2>/dev/null || true
	for p in "$R1" "$R2"; do ip link set "$p" up 2>/dev/null || true; done	# a bond leaves its members down
	[ "$L3MDEV_V4" = 1 ] && ip -4 rule add pref 1000 l3mdev 2>/dev/null || true
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

cl() { ip netns exec lag_cl "$@"; }
pe() { ip netns exec lag_pe "$@"; }
# every port has a link again, then wait for both bonds to show no down member (miimon 100)
bond_ready() {
	for _ in $(seq 1 30); do
		! grep -qE "MII Status: (down|going)" /proc/net/bonding/lag_sw 2>/dev/null &&
			grep -q "MII Status: up" /proc/net/bonding/lag_sw 2>/dev/null &&
			! pe grep -qE "MII Status: (down|going)" /proc/net/bonding/bond_pe 2>/dev/null &&
			pe grep -q "MII Status: up" /proc/net/bonding/bond_pe 2>/dev/null &&
			{ sleep 0.2; return 0; }
		sleep 0.1
	done
	return 1
}
wait_link() { linked "$R1" "$R2" "$R3" "lag_pe:$P1" "lag_pe:$P2" "lag_cl:$P3" && bond_ready; }

# Count echo requests per far port, and those the CPU gets on R3 (no promiscuous mode there). No pe() or cl() here:
# $! would be the shell around the function, and tcpdump would outlive the kill.
WHAT=icmp; LINE="echo request"	# what cap_start captures and cap_stop counts
cap_start() {
	local e
	for e in e1 e2 e3 e4; do : >"$T/$e"; done	# the last ones say "listening" as well
	ip netns exec lag_pe tcpdump -l -n -i "$P1" -Q in "$WHAT" >"$T/p1" 2>"$T/e1" & TDS=$!
	ip netns exec lag_pe tcpdump -l -n -i "$P2" -Q in "$WHAT" >"$T/p2" 2>"$T/e2" & TDS="$TDS $!"
	ip netns exec lag_cl tcpdump -l -n -i "$P3" -Q in "$WHAT" >"$T/p3" 2>"$T/e3" & TDS="$TDS $!"
	tcpdump -p -l -n -i "$R3" -Q in "$WHAT" >"$T/cpu" 2>"$T/e4" & TDS="$TDS $!"
	# without a link there is nothing to listen to
	for e in e1 e2 e3 e4; do cap_wait "$T/$e" "listening\|not up" || true; done
	# "cpu=0" would prove nothing without this one
	grep -q listening "$T/e4" || { echo "ABORT: no capture on $R3: $(head -1 "$T/e4")"; exit 1; }
}
cap_stop() {
	sleep 0.25
	for i in $TDS; do kill "$i" 2>/dev/null; wait "$i" 2>/dev/null; done
	TDS=
	C1=$(grep -c "$LINE" "$T/p1"); C2=$(grep -c "$LINE" "$T/p2")
	C3=$(grep -c "$LINE" "$T/p3"); CPU=$(grep -c "$LINE" "$T/cpu")
}

flows() {	# 16 sources behind R3, PER requests each, all at the same time; sets C1, C2, CPU
	local i pids=
	cap_start
	for i in $(seq 1 $FLOWS); do
		cl ping -c $PER -i 0.05 -W 1 -q -I "192.0.2.$((100 + i))" 192.0.2.2 >/dev/null 2>&1 & pids="$pids $!"
	done
	for i in $pids; do wait "$i"; done
	cap_stop
}
D() { echo "$P1=$C1 $P2=$C2 of $TOTAL"; }

echo "# lag-hw on $R1-$P1 / $R2-$P2 / $R3-$P3 ($(uname -r), $(date '+%F %T'))"
for p in "$R1" "$R2"; do ip link set "$p" down; done	# a bond takes only ports that are down
ip link add lag_sw type bond mode balance-xor miimon 100 xmit_hash_policy "$HASH" ||
	{ echo "ABORT: cannot create a bond (kmod-bonding)"; exit 1; }
for p in "$R1" "$R2"; do ip link set "$p" master lag_sw || { echo "ABORT: $p does not join the bond"; exit 1; }; done
ip link add $BR address "$RMAC" type bridge vlan_filtering 0 mcast_snooping 0
ip link set lag_sw master $BR; ip link set "$R3" master $BR
for p in "$R1" "$R2" "$R3" lag_sw $BR; do ip link set "$p" up; done

ip netns add lag_pe; ip netns add lag_cl
for ns in lag_pe lag_cl; do
	ip netns exec $ns sh -c 'echo 1 > /proc/sys/net/ipv6/conf/all/disable_ipv6; echo 1 > /proc/sys/net/ipv6/conf/default/disable_ipv6' 2>/dev/null
	ip -n $ns link set lo up
done
for p in "$P1" "$P2"; do ip link set "$p" down; ip link set "$p" netns lag_pe; done
ip -n lag_pe link add bond_pe type bond mode balance-xor miimon 100 xmit_hash_policy encap2+3
for p in "$P1" "$P2"; do ip -n lag_pe link set "$p" master bond_pe; done
ip -n lag_pe link set bond_pe address $PEMAC
for p in "$P1" "$P2" bond_pe; do ip -n lag_pe link set "$p" up; done
ip -n lag_pe addr add 192.0.2.2/24 dev bond_pe
ip link set "$P3" netns lag_cl
ip -n lag_cl link set "$P3" address $CLMAC; ip -n lag_cl link set "$P3" up
ip -n lag_cl neigh replace 192.0.2.2 lladdr $PEMAC dev "$P3" nud permanent
for i in $(seq 1 $FLOWS); do
	ip -n lag_cl addr add 192.0.2.$((100 + i))/24 dev "$P3"
	ip -n lag_pe neigh replace 192.0.2.$((100 + i)) lladdr $CLMAC dev bond_pe nud permanent
done
wait_link || { echo "ABORT: no link on one of $R1 $P1 $R2 $P2 $R3 $P3"; exit 1; }

# Both ends are learnt here. From now on the peer is silent, see above.
pe ping -c 5 -i 0.2 -W 1 -q 192.0.2.101 >/dev/null || { echo "ABORT: the peer behind the bond does not reach the client on $P3"; exit 1; }
pe sh -c 'echo 1 > /proc/sys/net/ipv4/icmp_echo_ignore_all; echo 0 > /proc/sys/net/ipv4/icmp_echo_ignore_broadcasts'

flows
[ $((C1 + C2)) -eq $TOTAL ] && { [ -n "${NOHW:-}" ] || [ "$CPU" -le 2 ]; } && ok=1 || ok=0
check "1. client to bond, forwarded by the switch" $ok "$(D) cpu=$CPU"
[ "$C1" -gt 0 ] && [ "$C2" -gt 0 ] && ok=1 || ok=0
check "2. $FLOWS flows use both members" $ok "$(D)"

cap_start
cl ping -b -c 5 -i 0.2 -W 1 -q -I 192.0.2.101 192.0.2.255 >/dev/null 2>&1
cap_stop
[ $((C1 + C2)) -eq 5 ] && ok=1 || ok=0
check "3. a broadcast to the bond arrives once" $ok "$P1=$C1 $P2=$C2 of 5"
cap_start
pe ping -b -c 5 -i 0.2 -W 1 -q 192.0.2.255 >/dev/null 2>&1
cap_stop
[ "$C3" -eq 5 ] && [ $((C1 + C2)) -eq 0 ] && ok=1 || ok=0
check "4. a broadcast from the bond does not come back to it" $ok "$P3=$C3 of 5, back on $P1=$C1 $P2=$C2 (want 5, 0, 0)"

ip link set "$R1" down
for _ in $(seq 1 30); do [ "$(grep -c "MII Status: up" /proc/net/bonding/lag_sw)" -le 2 ] && break; sleep 0.1; done; sleep 0.2
flows
[ "$C1" -eq 0 ] && [ "$C2" -eq $TOTAL ] && ok=1 || ok=0
check "5. $R1 down: everything through $R2" $ok "$(D)"
ip link set "$R1" up; wait_link; flows
[ $((C1 + C2)) -eq $TOTAL ] && [ "$C1" -gt 0 ] && [ "$C2" -gt 0 ] && ok=1 || ok=0
check "6. $R1 up again: both members" $ok "$(D)"
ip -n lag_pe link set "$P2" down
for _ in $(seq 1 30); do [ "$(grep -c "MII Status: up" /proc/net/bonding/lag_sw)" -le 2 ] && [ "$(pe grep -c "MII Status: up" /proc/net/bonding/bond_pe)" -le 2 ] && break; sleep 0.1; done; sleep 0.2
flows
[ "$C1" -eq $TOTAL ] && ok=1 || ok=0
check "7. $R2 loses its link: everything through $R1" $ok "$(D)"
ip -n lag_pe link set "$P2" up; wait_link; flows
[ $((C1 + C2)) -eq $TOTAL ] && [ "$C1" -gt 0 ] && [ "$C2" -gt 0 ] && ok=1 || ok=0
check "8. $R2 has a link again: both members" $ok "$(D)"

# The peer is silent, so an address the switch still knows afterwards is a leftover, and frames to it would go nowhere if the
# station had moved to another port
hw_knows() { bridge fdb show br $BR 2>/dev/null | grep -i "^$PEMAC" | grep -cw self; }
if [ -z "${NOHW:-}" ]; then
	before=$(hw_knows)
	if [ "$before" = 0 ]; then
		echo "NOTE: 8a. the switch does not show the address behind the bond"
	elif bridge link set dev lag_sw state 4 2>"$T/state"; then	# blocking, as STP would
		sleep 0.5; after=$(hw_knows)
		bridge link set dev lag_sw state 3
		[ "$after" = 0 ] && ok=1 || ok=0
		check "8a. the bond stops forwarding: address forgotten" $ok "entries $before, then $after"
		pe ping -c 3 -i 0.2 -W 1 -q 192.0.2.101 >/dev/null 2>&1	# learnt again
	else
		echo "NOTE: 8a. $(head -1 "$T/state")"
	fi
fi

# 16 flows of 5 requests/s for 6 s; $R1 goes down after 2 s. Half of the flows may lose up to one second.
cap_start; pids=
for i in $(seq 1 $FLOWS); do
	cl ping -c 30 -i 0.2 -W 1 -q -I "192.0.2.$((100 + i))" 192.0.2.2 >/dev/null 2>&1 & pids="$pids $!"
done
sleep 2; ip link set "$R1" down
for i in $pids; do wait "$i"; done
cap_stop
lost=$((FLOWS * 30 - C1 - C2))
[ "$lost" -ge 0 ] && [ "$lost" -le $((FLOWS / 2 * 5)) ] && ok=1 || ok=0
check "9. $R1 goes down under traffic" $ok "lost=$lost of $((FLOWS * 30)) (want 0 to $((FLOWS / 2 * 5)))"
ip link set "$R1" up; wait_link

ip link set "$R1" nomaster; ip link set "$R1" up; wait_link; flows
[ "$C1" -eq 0 ] && [ "$C2" -eq $TOTAL ] && ok=1 || ok=0
check "10. $R1 leaves the bond, stays up: everything through $R2" $ok "$(D)"
ip link set "$R1" down; ip link set "$R1" master lag_sw; ip link set "$R1" up; wait_link; flows
[ $((C1 + C2)) -eq $TOTAL ] && [ "$C1" -gt 0 ] && [ "$C2" -gt 0 ] && ok=1 || ok=0
check "11. $R1 joins again: both members" $ok "$(D)"

# One pair of addresses, 16 source ports, 4 times
udp() {
	WHAT="udp and dst port 9"; LINE="UDP"
	cap_start
	for i in 1 2 3 4; do cl mausezahn "$P3" -q -c 1 -a $CLMAC -b $PEMAC -A 192.0.2.101 -B 192.0.2.2 -t udp "sp=2000-2015,dp=9" >/dev/null 2>&1; done
	cap_stop
	WHAT=icmp; LINE="echo request"
}
UD() { echo "$P1=$C1 $P2=$C2 of 64 cpu=$CPU"; }
way() {	# frames so far that the bond and its ports sent, and that the far ends received
	local p
	for p in lag_sw "$R1" "$R2"; do cat "/sys/class/net/$p/statistics/tx_packets"; done
	for p in "$P1" "$P2"; do ip netns exec lag_pe cat "/sys/class/net/$p/statistics/rx_packets"; done
}
if command -v mausezahn >/dev/null 2>&1; then
	udp
	[ $((C1 + C2)) -eq 64 ] && { [ "$C1" -eq 0 ] || [ "$C2" -eq 0 ]; } && { [ -n "${NOHW:-}" ] || [ "$CPU" -le 2 ]; } && ok=1 || ok=0
	check "11a. layer2+3: 16 UDP flows of one address pair share a member" $ok "$(UD)"
	for p in "$R1" "$R2"; do ip link set "$p" nomaster; ip link set "$p" down; done
	ip link set lag_sw type bond xmit_hash_policy layer3+4
	for p in "$R1" "$R2"; do ip link set "$p" master lag_sw; ip link set "$p" up; done 2>"$T/l34"
	wait_link
	if [ -z "${NOHW:-}" ] && grep -qi "not supported" "$T/l34"; then
		# What the switch learnt on the bond it had must not get in the way of the one in software
		way >"$T/way"
		udp
		[ $((C1 + C2)) -eq 64 ] && ok=1 || ok=0
		check "11b. layer3+4 is not offloaded: they still arrive" $ok "$(UD)"
		if [ $ok = 0 ]; then	# how far did they get?
			sleep 3	# RTL931x reads its counters every 3 s
			way | paste "$T/way" - | awk -v n="lag_sw sent,$R1 sent,$R2 sent,$P1 received,$P2 received" '
				BEGIN {split(n, a, ",")} {s = s (NR > 1 ? ", " : "") a[NR] " " $2 - $1} END {print "NOTE: 11b. " s}'
			i=$(bridge fdb show br $BR | grep -i "^$PEMAC" | sed 's/^[^ ]* //' | paste -sd ';')
			echo "NOTE: 11b. the bridge has the address of the far end at: ${i:-no port}"
		fi
	else
		udp
		[ $((C1 + C2)) -eq 64 ] && [ "$C1" -gt 0 ] && [ "$C2" -gt 0 ] && { [ -n "${NOHW:-}" ] || [ "$CPU" -le 2 ]; } && ok=1 || ok=0
		check "11b. layer3+4: they use both, forwarded by the switch" $ok "$(UD)"
	fi
	for p in "$R1" "$R2"; do ip link set "$p" nomaster; ip link set "$p" down; done
	ip link set lag_sw type bond xmit_hash_policy layer2
	for p in "$R1" "$R2"; do ip link set "$p" master lag_sw; ip link set "$p" up; done
	wait_link
	WHAT="udp and dst port 9"; LINE="UDP"
	cap_start
	for i in $(seq 1 16); do
		cl mausezahn "$P3" -q -c 4 -a "02:00:00:00:04:$(printf %02x "$i")" -b $PEMAC -A 192.0.2.101 -B 192.0.2.2 -t udp "sp=2000,dp=9" >/dev/null 2>&1
	done
	cap_stop
	WHAT=icmp; LINE="echo request"
	[ $((C1 + C2)) -eq 64 ] && [ "$C1" -gt 0 ] && [ "$C2" -gt 0 ] && { [ -n "${NOHW:-}" ] || [ "$CPU" -le 2 ]; } && ok=1 || ok=0
	check "11c. layer2: 16 stations use both, forwarded by the switch" $ok "$(UD)"
	for p in "$R1" "$R2"; do ip link set "$p" nomaster; ip link set "$p" down; done
	ip link set lag_sw type bond xmit_hash_policy "$HASH"
	for p in "$R1" "$R2"; do ip link set "$p" master lag_sw; ip link set "$p" up; done
	wait_link
else
	echo "SKIP: 11a. to 11c. no mausezahn"
fi

# The bond as a router port, the gateway behind R3: VLAN 20 with an upper on the bond, 99 without one
ip link set lag_sw nomaster; ip link set "$R3" nomaster; ip link del $BR
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	ip -4 rule | grep -q l3mdev && { L3MDEV_V4=1; while ip -4 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
fi
FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1
ip link add link lag_sw name lag_sw.20 type vlan id 20; ip link set lag_sw.20 up; ip addr add 192.0.20.1/24 dev lag_sw.20
ip link add link "$R3" name "$R3.10" type vlan id 10; ip link set "$R3.10" up; ip addr add 198.51.100.1/24 dev "$R3.10"
BMAC=$(cat /sys/class/net/lag_sw/address)
ip -n lag_cl addr add 203.0.113.1/32 dev lo
ip -n lag_cl link add link "$P3" name lag_g10 type vlan id 10; ip -n lag_cl link set lag_g10 up
ip -n lag_cl addr add 198.51.100.2/24 dev lag_g10; ip -n lag_cl route add default via 198.51.100.1
pe sh -c 'echo 0 > /proc/sys/net/ipv4/icmp_echo_ignore_all'
for v in 20 99; do
	ip -n lag_pe link add link bond_pe name lag_c$v type vlan id $v; ip -n lag_pe link set lag_c$v up
	for i in $(seq 1 $FLOWS); do ip -n lag_pe addr add 192.0.$v.$((100 + i))/24 dev lag_c$v; done
	ip -n lag_pe neigh replace 192.0.$v.1 lladdr "$BMAC" dev lag_c$v nud permanent
done
sleep 0.5
if ping -c 3 -W 1 198.51.100.2 >/dev/null && pe ping -c 3 -W 1 -I 192.0.20.101 192.0.20.1 >/dev/null; then
	echos() { cl awk '/^Icmp:/{if (!h) {split($0, k); h = 1} else {for (i in k) if (k[i] == "InEchos") print $i}}' /proc/net/snmp; }
	from_vlan() {	# <vid>: requests of 16 sources through both members to the gateway's address; sets SENT, GOT and CPU
		local e0 c0 s0 i pids=
		ip -n lag_pe route replace 203.0.113.1/32 via 192.0.$1.1 dev lag_c$1
		e0=$(echos); c0=$(cat "/sys/class/net/$R3.10/statistics/tx_packets")
		s0=$(pe cat "/sys/class/net/lag_c$1/statistics/tx_packets")
		for i in $(seq 1 $FLOWS); do
			pe ping -c $PER -i 0.05 -W 1 -q -I "192.0.$1.$((100 + i))" 203.0.113.1 >/dev/null 2>&1 & pids="$pids $!"
		done
		for i in $pids; do wait "$i"; done
		sleep 0.3
		GOT=$(($(echos) - e0)); CPU=$(($(cat "/sys/class/net/$R3.10/statistics/tx_packets") - c0))
		SENT=$(($(pe cat "/sys/class/net/lag_c$1/statistics/tx_packets") - s0))
	}
	ip route replace 203.0.113.0/24 via 198.51.100.2 dev "$R3.10"
	for _ in $(seq 1 15); do ip route show 203.0.113.0/24 | grep -q rt_offload && break; sleep 0.2; done
	sleep 0.2
	from_vlan 20
	[ "$GOT" -eq $TOTAL ] && ok=1 || ok=0
	check "12. routed from VLAN 20 on the bond" $ok "gw=$GOT/$TOTAL cpu_tx=$CPU $(ip route show 203.0.113.0/24 | grep -o "rt_offload_failed\|rt_offload\|rt_trap" | head -1)"
	[ "$CPU" -gt 2 ] && echo "NOTE: 12. the CPU routes what comes in through the bond"
	from_vlan 99
	[ "$GOT" -eq 0 ] && [ "$SENT" -ge $TOTAL ] && ok=1 || ok=0
	check "13. not routed from VLAN 99, which has no upper" $ok "gw=$GOT/$TOTAL sent=$SENT (want 0)"
else
	echo "SKIP: 12. and 13. tagged legs do not work (standalone ports that filter by VLAN drop tagged frames)"
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
