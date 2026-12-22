#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Are two bridges on one switch really two? (RTL838x / RTL839x / RTL93xx)
#
# The same MAC address can turn up in both: another switch or router cabled to
# each of them, a VRRP address, a virtual machine. Linux keeps an address table
# per bridge (and VLAN). A switch that shares one between bridges sends frames
# for the host in this bridge to the port of the other one, where port isolation
# drops them: the host goes silent whenever its twin speaks.
#
# Runs ON the switch with three cable loops:
#   bridge A: R1 <-> P1 (sender) and R2 <-> P2 (host, address M)
#   bridge B: R3 <-> P3 (another host with the same address M)
# In every case the sender sends to M: after M has spoken in A only, after its
# twin has spoken in B, and after M has spoken again. All of it has to arrive at
# P2, and nothing of the sender may show up at P3, not even broadcasts.
#
#   1  both VLAN-unaware                          4  both VLAN-aware, the same VLAN, tagged
#   2  both VLAN-aware, different VLANs           5  A VLAN-aware, B not
#   3  both VLAN-aware, the same VLAN, untagged   6  the router answers in both bridges, with one address
#      (what two bridges look like by default)
#
# Usage: bash two-bridges.sh <r1> <p1> <r2> <p2> <r3> <p3>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}; R3=${5:-}; P3=${6:-}
if [ -z "$R1" ] || [ -z "$P1" ] || [ -z "$R2" ] || [ -z "$P2" ] || [ -z "$R3" ] || [ -z "$P3" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2> <r3> <p3>"
	echo "  Cable loops required: r1-p1, r2-p2 and r3-p3 (all 6 outside any bridge)"
	exit 2
fi
for cmd in ip bridge ping awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second and no -b or -M
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

N=10
PASS=0
FAIL=0
A=br_tba
B=br_tbb
FROM=02:00:00:00:77:aa
M=02:00:00:00:77:01
BC=ff:ff:ff:ff:ff:ff
OLD1=$(cat "/sys/class/net/$P1/address"); OLD2=$(cat "/sys/class/net/$P2/address"); OLD3=$(cat "/sys/class/net/$P3/address")
T=$(mktemp -d); TDS=

apart() {
	for p in "$R1" "$R2" "$R3"; do ip link set "$p" nomaster 2>/dev/null || true; done
	for b in $A $B; do ip link del $b 2>/dev/null || true; done
}
cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	for n in tb_1 tb_2 tb_3; do ip netns del $n 2>/dev/null || true; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$P1" ] && [ -d "/sys/class/net/$P2" ] && [ -d "/sys/class/net/$P3" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	ip link set "$P1" address "$OLD1" 2>/dev/null || true
	ip link set "$P2" address "$OLD2" 2>/dev/null || true
	ip link set "$P3" address "$OLD3" 2>/dev/null || true
	apart
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

host() {	# <number> <port> <MAC>
	ip netns add "tb_$1"; ip link set "$2" netns "tb_$1"
	ip netns exec "tb_$1" sh -c 'echo 1 > /proc/sys/net/ipv6/conf/all/disable_ipv6; echo 1 > /proc/sys/net/ipv6/conf/default/disable_ipv6'
	ip -n "tb_$1" link set "$2" down; ip -n "tb_$1" link set "$2" address "$3"; ip -n "tb_$1" link set "$2" up
}
send() {	# <host> <port> <source> <destination> <count> [tag bytes]
	ip netns exec "tb_$1" mausezahn "$2" -q -c "$5" "$4 $3 ${6:-} 88:b5 54:57:4f" >/dev/null 2>&1 || echo "$CASE" >>"$T/failed"
}
speak() { send "$1" "$2" $M $BC 2 "$TAG"; sleep 1; }	# <host> <port>: M, or its twin, gets learnt
count() { grep -c "$FROM > $2," "$T/$1"; }	# <host> <destination>

round() {	# <when>: the sender sends N frames to M; keeps what went wrong in BAD
	local g x
	ip netns exec tb_2 tcpdump -l -n -e -i "$P2" -Q in "ether src $FROM" >"$T/2" 2>/dev/null & TDS=$!
	ip netns exec tb_3 tcpdump -l -n -e -i "$P3" -Q in "ether src $FROM" >"$T/3" 2>/dev/null & TDS="$TDS $!"
	sleep 2
	send 1 "$P1" $FROM $M $N "$TAG"; send 1 "$P1" $FROM $BC 2 "$TAG"
	sleep 1
	for x in $TDS; do kill "$x" 2>/dev/null; wait "$x" 2>/dev/null; done
	TDS=
	g=$(count 2 $M)
	[ "$g" -eq $N ] || BAD="$BAD      - $1: $g of $N arrived\n"
	[ "$(count 2 $BC)" -eq 2 ] || BAD="$BAD      - $1: $(count 2 $BC) of 2 broadcasts arrived\n"
	x=$(grep -c "$FROM >" "$T/3"); [ "$x" -eq 0 ] || BAD="$BAD      - $1: $x frames in the other bridge\n"
}
result() {	# <name> <failed checks> <of>
	if [ -z "$2" ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s %s\n" "$1" "$3 checks"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s %s\n" "$1" "$(printf "$2" | wc -l) of $3 checks failed"
		printf "$2"
	fi
}
twins() {	# <name>: the bridges are set up, TAG is set
	CASE=$1; BAD=
	sleep 1
	speak 2 "$P2"; round "alone"
	speak 3 "$P3"; round "after its twin has spoken"
	speak 2 "$P2"; round "after it has spoken again"
	result "$1" "$BAD" 9
	apart
}
bridges() {	# <vlan_filtering of A> <of B>
	ip link add $A type bridge vlan_filtering "$1" mcast_snooping 0; ip link add $B type bridge vlan_filtering "$2" mcast_snooping 0
	ip link set "$R1" master $A && ip link set "$R2" master $A && ip link set "$R3" master $B ||
		{ echo "ABORT: a port does not join its bridge"; exit 1; }
	ip link set $A up; ip link set $B up
}

echo "# two-bridges on $R1-$P1 / $R2-$P2 / $R3-$P3 ($(uname -r), $(date '+%F %T'))"
: >"$T/failed"
for p in "$R1" "$R2" "$R3"; do ip link set "$p" up; done
host 1 "$P1" $FROM; host 2 "$P2" $M; host 3 "$P3" $M
need_link "$R1" "$R2" "$R3" "tb_1:$P1" "tb_2:$P2" "tb_3:$P3"

TAG=
bridges 0 0; twins "1. both VLAN-unaware"
bridges 1 1
for p in "$R1" "$R2"; do bridge vlan add dev "$p" vid 10 pvid untagged; done; bridge vlan add dev "$R3" vid 20 pvid untagged
for p in "$R1" "$R2" "$R3"; do bridge vlan del dev "$p" vid 1; done
twins "2. both VLAN-aware, different VLANs"
bridges 1 1; twins "3. both VLAN-aware, the same VLAN, untagged"
bridges 1 1; for p in "$R1" "$R2" "$R3"; do bridge vlan add dev "$p" vid 10; done
TAG="81:00 00:0a"; twins "4. both VLAN-aware, the same VLAN, tagged"
TAG=
bridges 1 0; twins "5. one VLAN-aware, one not"

# The usual set-up of a router: both bridges have the address of the switch, and its hosts are different
CASE="6. the router answers in both"; BAD=
MAC=$(cat "/sys/class/net/$R1/address")
for vf in 0 1; do
	bridges $vf $vf
	for b in $A $B; do ip link set $b address "$MAC"; done
	ip addr add 198.18.1.1/24 dev $A; ip addr add 198.18.2.1/24 dev $B
	ip -n tb_1 addr add 198.18.1.2/24 dev "$P1"; ip -n tb_3 addr add 198.18.2.2/24 dev "$P3"
	sleep 2
	for i in 1 2; do
		g=$(ip netns exec tb_1 ping -c 5 -i 0.2 -W 1 198.18.1.1 2>/dev/null | awk -F', ' '/received/{split($2, f, " "); print f[1]}')
		[ "${g:-0}" -eq 5 ] || BAD="$BAD      - vlan_filtering=$vf, bridge A: ${g:-0} of 5 answers\n"
		g=$(ip netns exec tb_3 ping -c 5 -i 0.2 -W 1 198.18.2.1 2>/dev/null | awk -F', ' '/received/{split($2, f, " "); print f[1]}')
		[ "${g:-0}" -eq 5 ] || BAD="$BAD      - vlan_filtering=$vf, bridge B: ${g:-0} of 5 answers\n"
	done
	ip -n tb_1 addr del 198.18.1.2/24 dev "$P1"; ip -n tb_3 addr del 198.18.2.2/24 dev "$P3"
	apart
done
result "$CASE" "$BAD" 8

[ -s "$T/failed" ] && { echo "ABORT: not everything was sent, the result above does not count:"; sort "$T/failed" | uniq -c; FAIL=$((FAIL + 1)); }
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
