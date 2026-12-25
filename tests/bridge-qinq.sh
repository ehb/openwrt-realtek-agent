#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does an 802.1ad bridge push and pop the service tag and leave the customer's tag alone? (RTL838x / RTL839x / RTL930x)
#
# On a bridge with vlan_protocol 802.1ad the PVID of a customer port is a
# service VLAN: what comes in gets an S-tag (0x88a8) towards the provider port,
# whatever C-tag (0x8100) it carries, and loses it again on the way back. If the
# switch classifies by the C-tag instead, or rewrites it, customers end up in
# each other's VLANs, and no test that sends untagged frames notices.
#
# Runs ON the switch with two cable loops: R1 <-> P1 and R2 <-> P2.
#   R1  customer port, PVID 100 untagged        P1  the customer (qq_cu)
#   R2  provider port, 100 and 200 tagged       P2  the provider side (qq_pr)
# The far ends use stacked VLAN devices, which take a frame only if every tag is
# right. A leak is counted on the device of the other service VLAN.
#
#   1-3  untagged, C-tag 10, C-tag 200 (the number of the other S-VLAN), both ways
#   4    full-size frames with both tags
#   5    the customer's C-tag 200 does not reach S-VLAN 200
#   6    a frame with S-tag 200 sent into the customer port does not either
#   7    S-VLAN 200 does not reach the customer
#   8    two customer ports of one S-VLAN: the C-tag goes through
#   9    an 802.1Q bridge with the same VID: refused, or kept apart
#   10   back on an ordinary 802.1Q bridge the port filters by C-tag again
#   11   an 802.1ad bridge whose VLAN filtering is turned off passes every frame as it is: untagged, C-tag, S-tag, both
#   12-14  turned on again: as 1, 2 and 6
#
# Usage: bash bridge-qinq.sh <r1> <p1> <r2> <p2>
#   NOHW=1: do not ask for hardware forwarding (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}
if [ -z "$R1" ] || [ -z "$P1" ] || [ -z "$R2" ] || [ -z "$P2" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2>"
	echo "  Cable loops required: r1-p1 and r2-p2 (all 4 outside any bridge)"
	exit 2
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
PASS=0
FAIL=0
BR=br_qq
BRQ=br_qq8
P1MAC=$(cat "/sys/class/net/$P1/address"); P2MAC=$(cat "/sys/class/net/$P2/address")
CAP=$(mktemp); TD=

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-62s %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-62s %s\n" "$1" "$3"
	fi
}

cleanup() {
	trap "" INT TERM
	[ -n "$TD" ] && kill "$TD" 2>/dev/null
	rm -f "$CAP" "$CAP.err"
	for ns in qq_cu qq_pr; do ip netns del "$ns" 2>/dev/null || true; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$P1" ] && [ -d "/sys/class/net/$P2" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	ip link set "$P1" address "$P1MAC" 2>/dev/null || true
	ip link set "$P2" address "$P2MAC" 2>/dev/null || true
	for p in "$R1" "$R2"; do ip link set "$p" nomaster 2>/dev/null || true; done
	for b in $BR $BRQ; do ip link del "$b" 2>/dev/null || true; done
}
trap cleanup EXIT
trap "exit 130" INT TERM

cu() { ip netns exec qq_cu "$@"; }
pr() { ip netns exec qq_pr "$@"; }
replies() { awk -F', ' '/received/{split($2, f, " "); n = f[1]} END {print n + 0}'; }
dev_rx() { ip netns exec "$1" cat "/sys/class/net/$2/statistics/rx_packets"; }
dev_tx() { ip netns exec "$1" cat "/sys/class/net/$2/statistics/tx_packets"; }

# Frames the CPU gets on the bridge ports: none, once the switch has learnt both ends. No promiscuous
# mode (-p), which could change what the switch sends to the CPU.
cpu_start() {	# "cpu=0" would prove nothing without a capture
	: >"$CAP.err"	# the last one says "listening" as well
	tcpdump -p -l -n -i "$R1" -Q in >"$CAP" 2>"$CAP.err" & TD=$!
	for _ in $(seq 1 15); do grep -q listening "$CAP.err" && return; sleep 1; done
	echo "ABORT: no capture on $R1: $(head -1 "$CAP.err")"; exit 1
}
cpu_stop() { sleep 1; kill "$TD" 2>/dev/null; wait "$TD" 2>/dev/null; TD=; CPU=$(grep -c "echo request" "$CAP"); }

both_ways() {	# <name> <address> [ping options]: from the customer to the provider side and back
	local name=$1 dst=$2 rx ok=0
	shift 2
	cu ping -c 2 -W 1 -q "$dst" >/dev/null 2>&1
	cpu_start
	rx=$(cu ping -c "$N" -i 0.05 -W 1 -q "$@" "$dst" 2>/dev/null | replies)
	cpu_stop
	[ "$rx" -ge "$N" ] && { [ -n "${NOHW:-}" ] || [ "$CPU" -le 2 ]; } && ok=1
	check "$name" $ok "replies=$rx/$N cpu=$CPU"
}

# Broadcast that no one answers: ARP requests for an address that does not exist
shout() { ip netns exec "$1" ping -c 3 -W 1 -q -I "$2" "$3" >/dev/null 2>&1 || true; sleep 1; }

echo "# bridge-qinq on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T'))"
ip link add $BR type bridge vlan_filtering 1 vlan_protocol 802.1ad vlan_default_pvid 0 mcast_snooping 0 ||
	{ echo "ABORT: cannot create an 802.1ad bridge"; exit 1; }
if ! err=$(ip link set "$R1" master $BR 2>&1); then
	echo "SKIP: the driver does not take ports into an 802.1ad bridge: $err"
	echo "SUMMARY: PASS=0 FAIL=0"
	exit 0
fi
ip link set "$R2" master $BR
for p in "$R1" "$P1" "$R2" "$P2" $BR; do ip link set "$p" up; done
bridge vlan add dev "$R1" vid 100 pvid untagged || { echo "ABORT: no VLAN 100 on $R1"; exit 1; }
bridge vlan add dev "$R2" vid 100; bridge vlan add dev "$R2" vid 200

ip netns add qq_cu; ip link set "$P1" netns qq_cu
ip netns add qq_pr; ip link set "$P2" netns qq_pr
for ns in qq_cu qq_pr; do
	ip netns exec $ns sh -c 'echo 1 > /proc/sys/net/ipv6/conf/all/disable_ipv6; echo 1 > /proc/sys/net/ipv6/conf/default/disable_ipv6' 2>/dev/null
	ip -n $ns link set lo up
done
ip -n qq_cu link set "$P1" address 02:00:00:00:01:01; ip -n qq_cu link set "$P1" up
ip -n qq_pr link set "$P2" address 02:00:00:00:02:02; ip -n qq_pr link set "$P2" up

# Customer: untagged, C-tags 10 and 200, and an S-tag it should not send
ip -n qq_cu addr add 192.0.2.1/24 dev "$P1"
ip -n qq_cu link add link "$P1" name qq_c10 type vlan id 10
ip -n qq_cu link add link "$P1" name qq_c200 type vlan id 200
ip -n qq_cu link add link "$P1" name qq_bad200 type vlan proto 802.1ad id 200
ip -n qq_cu addr add 192.0.10.1/24 dev qq_c10; ip -n qq_cu addr add 192.0.200.1/24 dev qq_c200
ip -n qq_cu addr add 192.0.201.1/24 dev qq_bad200
for d in qq_c10 qq_c200 qq_bad200; do ip -n qq_cu link set $d up; done

# Provider side: S-VLAN 100 with the customer's C-tags inside, S-VLAN 200 of somebody else
for s in 100 200; do
	ip -n qq_pr link add link "$P2" name qq_s$s type vlan proto 802.1ad id $s; ip -n qq_pr link set qq_s$s up
done
for c in 10 200; do
	ip -n qq_pr link add link qq_s100 name qq_s100c$c type vlan id $c; ip -n qq_pr link set qq_s100c$c up
done
ip -n qq_pr addr add 192.0.2.2/24 dev qq_s100
ip -n qq_pr addr add 192.0.10.2/24 dev qq_s100c10; ip -n qq_pr addr add 192.0.200.2/24 dev qq_s100c200
ip -n qq_pr addr add 192.0.202.2/24 dev qq_s200

need_link "$R1" "$R2" "qq_cu:$P1" "qq_pr:$P2"
sleep 3

both_ways "1. untagged frames get the S-tag and lose it again" 192.0.2.2
both_ways "2. C-tag 10 stays inside the S-tag" 192.0.10.2
both_ways "3. C-tag 200 stays inside S-tag 100" 192.0.200.2
both_ways "4. full-size frames with both tags" 192.0.10.2 -s 1472 -M do

# The same broadcast must show up in S-VLAN 100, or a count of 0 in S-VLAN 200 says nothing
a0=$(dev_rx qq_pr qq_s100c200); b0=$(dev_rx qq_pr qq_s200)
shout qq_cu qq_c200 192.0.200.9
a=$(($(dev_rx qq_pr qq_s100c200) - a0)); b=$(($(dev_rx qq_pr qq_s200) - b0))
[ "$a" -ge 1 ] && [ "$b" -eq 0 ] && ok=1 || ok=0
check "5. broadcast with C-tag 200 not in S-VLAN 200" $ok "S100/C200=$a S200=$b (want >0, 0)"

b0=$(dev_rx qq_pr qq_s200); c0=$(dev_tx qq_cu qq_bad200)
shout qq_cu qq_bad200 192.0.201.9
b=$(($(dev_rx qq_pr qq_s200) - b0)); c=$(($(dev_tx qq_cu qq_bad200) - c0))
[ "$c" -ge 1 ] && [ "$b" -eq 0 ] && ok=1 || ok=0
check "6. S-tag 200 sent into the customer port is dropped" $ok "sent=$c S200=$b (want >0, 0)"

ip netns exec qq_cu tcpdump -l -n -i "$P1" -Q in >"$CAP" 2>/dev/null & TD=$!
sleep 2
shout qq_pr qq_s100 192.0.2.9
shout qq_pr qq_s200 192.0.202.9
kill "$TD" 2>/dev/null; wait "$TD" 2>/dev/null; TD=
a=$(grep -c "who-has 192.0.2.9" "$CAP"); b=$(grep -c "who-has 192.0.202.9" "$CAP")
[ "$a" -ge 1 ] && [ "$b" -eq 0 ] && ok=1 || ok=0
check "7. S-VLAN 200 does not reach the customer" $ok "S100=$a S200=$b (want >0, 0)"

# R2 becomes a second customer port of S-VLAN 100; the far end now sees the C-tag only
bridge vlan del dev "$R2" vid 200
bridge vlan add dev "$R2" vid 100 pvid untagged
ip -n qq_pr link del qq_s100; ip -n qq_pr link del qq_s200
ip -n qq_pr link add link "$P2" name qq_p10 type vlan id 10; ip -n qq_pr link set qq_p10 up
ip -n qq_pr addr add 192.0.10.2/24 dev qq_p10
sleep 2
both_ways "8. customer port to customer port, C-tag 10 goes through" 192.0.10.2

# R2 in an 802.1Q bridge with the VID that is an S-VLAN on R1. A switch with one VLAN table cannot hold both and has
# to refuse the second one; if it takes both, nothing may pass between them.
ip link set "$R2" nomaster
ip link add $BRQ type bridge vlan_filtering 1 vlan_default_pvid 0 mcast_snooping 0; ip link set $BRQ up
ip link set "$R2" master $BRQ
ip -n qq_pr addr add 192.0.2.2/24 dev "$P2"
if bridge vlan add dev "$R2" vid 100 pvid untagged 2>/dev/null; then
	sleep 2
	b=$(cu ping -c 5 -i 0.05 -W 1 -q 192.0.2.2 2>/dev/null | replies)
	[ "$b" -eq 0 ] && ok=1 || ok=0
	check "9. VID 100 in an 802.1Q bridge at the same time" $ok "accepted, replies=$b/5 (want 0)"
	bridge vlan del dev "$R2" vid 100
else
	check "9. VID 100 in an 802.1Q bridge at the same time" 1 "refused"
fi

# R1 leaves the 802.1ad bridge: nothing of it may stay behind in the port
ip link set "$R1" nomaster; ip link del $BR
ip link set "$R1" master $BRQ
bridge vlan add dev "$R1" vid 10; bridge vlan add dev "$R2" vid 10
bridge vlan add dev "$R1" vid 20
ip -n qq_pr link add link "$P2" name qq_p200 type vlan id 200; ip -n qq_pr link set qq_p200 up
sleep 3
b0=$(dev_rx qq_pr qq_p200)
shout qq_cu qq_c200 192.0.200.9
b=$(($(dev_rx qq_pr qq_p200) - b0))
rx=$(cu ping -c "$N" -i 0.05 -W 1 -q 192.0.10.2 2>/dev/null | replies)
[ "$rx" -ge "$N" ] && [ "$b" -eq 0 ] && ok=1 || ok=0
check "10. 802.1Q bridge afterwards: VLAN 10 passes, 200 does not" $ok "replies=$rx/$N vid200=$b (want $N, 0)"

# VLAN filtering off and on with the ports in the bridge. Both ends get the same devices, each with a subnet of its own: untagged, C-tag 10,
# S-tag 200, S-tag 100 with C-tag 10
for p in "$R1" "$R2"; do ip link set "$p" nomaster; done
ip link del $BRQ
ip -n qq_pr link del qq_p10; ip -n qq_pr link del qq_p200; ip -n qq_pr addr flush dev "$P2"
ip link add $BR type bridge vlan_filtering 1 vlan_protocol 802.1ad vlan_default_pvid 0 mcast_snooping 0; ip link set $BR up
for p in "$R1" "$R2"; do ip link set "$p" master $BR; done
bridge vlan add dev "$R1" vid 100 pvid untagged; bridge vlan add dev "$R2" vid 100
ip -n qq_cu link add link "$P1" name qq_c100 type vlan proto 802.1ad id 100; ip -n qq_cu link set qq_c100 up
ip -n qq_cu link add link qq_c100 name qq_c100c10 type vlan id 10; ip -n qq_cu link set qq_c100c10 up
ip -n qq_pr link add link "$P2" name qq_u10 type vlan id 10; ip -n qq_pr link set qq_u10 up
for s in 100 200; do ip -n qq_pr link add link "$P2" name qq_u$s type vlan proto 802.1ad id $s; ip -n qq_pr link set qq_u$s up; done
ip -n qq_pr link add link qq_u100 name qq_u100c10 type vlan id 10; ip -n qq_pr link set qq_u100c10 up
pair() { ip -n qq_cu addr add "192.0.$1.1/24" dev "$2"; ip -n qq_pr addr add "192.0.$1.2/24" dev "$3"; }
pair 30 "$P1" "$P2"; pair 31 qq_c10 qq_u10; pair 32 qq_bad200 qq_u200; pair 33 qq_c100c10 qq_u100c10
pair 34 "$P1" qq_u100; pair 35 qq_c10 qq_u100c10
sleep 2

ip link set $BR type bridge vlan_filtering 0
sleep 2
both_ways "11a. filtering off: untagged frames stay untagged" 192.0.30.2
both_ways "11b. filtering off: C-tag 10 stays" 192.0.31.2
both_ways "11c. filtering off: S-tag 200 stays" 192.0.32.2
both_ways "11d. filtering off: S-tag 100 and C-tag 10 stay" 192.0.33.2

ip link set $BR type bridge vlan_filtering 1
sleep 2
both_ways "12. filtering on again: untagged frames get the S-tag" 192.0.34.2
both_ways "13. filtering on again: C-tag 10 stays inside the S-tag" 192.0.35.2
b0=$(dev_rx qq_pr qq_u200); c0=$(dev_tx qq_cu qq_bad200)
shout qq_cu qq_bad200 192.0.32.9
b=$(($(dev_rx qq_pr qq_u200) - b0)); c=$(($(dev_tx qq_cu qq_bad200) - c0))
[ "$c" -ge 1 ] && [ "$b" -eq 0 ] && ok=1 || ok=0
check "14. filtering on again: S-tag 200 is dropped" $ok "sent=$c S200=$b (want >0, 0)"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
