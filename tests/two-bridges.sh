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
#   7  as 3, while the other bridge gets the VLAN tagged, untagged, loses it, and goes away
#   8  as 3, but the other bridge was there first; static entries and groups while ports change to tagged and back
#   9  as 3, after 14 more VLANs were in both bridges for a while (rtl_otto has 16 VIDs to keep bridges and VLANs apart);
#      then both have the same static entry and group while their ports are tagged, and untagged after that
#  10  as 3, but VLAN filtering is only switched on later, off in the other bridge, and on again
#  11  as 5, but the other bridge has a static entry for M: without a VLAN in the command Linux enters it for all VLANs of the
#      port, also while the bridge does not filter VLANs. Then the filtering changes, and the bridge loses the VLAN
#  12  as 4, both have the same static entry and group, and the other bridge deletes its own: those of this bridge have to stay
#  13  as 4, but M is on an access port of the VLAN, and both ports of bridge A have VLAN 1 without a tag as well: are the tags right,
#      in both directions, also after the link went down, and does a frame in a VLAN that its port is not in stay outside?
#  14  as 13, the router answers in the VLAN of both bridges, with one address, and routes between them
#  15  as 4, routes between the VLANs of bridge A, one untagged and one tagged at its gateway: are the tags right, and does the
#      switch still route where it says so? NOHW=1 leaves out the last question
#  16  as 4, bridge A itself is in the VLANs, so the CPU gets their broadcasts too: does each arrive once? A driver that takes a
#      frame which hit a rule for one the switch did not forward has Linux send it a second time
#
# A switch with one table per VID can pass 3 if it keeps the VLAN of one bridge in another VID. Then entries have to
# move with it: 6 to 10. "bridge fdb show" must not show that VID. To pass 4 it has to look up the tagged frames of
# one bridge in the other VID without showing it. RTL838x can do that in the VID of an outer tag that no frame leaves with.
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
if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall is active (hook forward)"; exit 1
fi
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
G=03:00:00:00:77:01	# a group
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
	netns_wait "$P1" "$P2" "$P3"
	ip link set "$P1" address "$OLD1" 2>/dev/null || true
	ip link set "$P2" address "$OLD2" 2>/dev/null || true
	ip link set "$P3" address "$OLD3" 2>/dev/null || true
	apart
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

host() {	# <number> <port> <MAC>
	ip netns add "tb_$1"; ip link set "$2" netns "tb_$1"
	# OpenWrt forwards, and a namespace takes that over: the host would send back what is not for it
	ip netns exec "tb_$1" sh -c 'echo 0 > /proc/sys/net/ipv4/ip_forward; echo 1 > /proc/sys/net/ipv6/conf/all/disable_ipv6; echo 1 > /proc/sys/net/ipv6/conf/default/disable_ipv6'
	ip -n "tb_$1" link set "$2" down; ip -n "tb_$1" link set "$2" address "$3"; ip -n "tb_$1" link set "$2" up
}
send() {	# <host> <port> <source> <destination> <count> [tag bytes]
	ip netns exec "tb_$1" mausezahn "$2" -q -c "$5" "$4 $3 ${6:-} 88:b5 54:57:4f" >/dev/null 2>&1 || echo "$CASE" >>"$T/failed"
}
speak() { send "$1" "$2" $M $BC 2 "$TAG"; sleep 0.15; }	# <host> <port>: M, or its twin, gets learnt
count() { grep -c "$FROM > $2," "$T/$1"; }	# <host> <destination>

listen() {
	local n
	: >"$T/e2"; : >"$T/e3"	# the last ones say "listening" as well
	ip netns exec tb_2 tcpdump -l -n -e -i "$P2" -Q in "ether src $FROM" >"$T/2" 2>"$T/e2" & TDS=$!
	ip netns exec tb_3 tcpdump -l -n -e -i "$P3" -Q in "ether src $FROM" >"$T/3" 2>"$T/e3" & TDS="$TDS $!"
	for n in 2 3; do	# "nothing in the other bridge" would prove nothing without a capture
		need_cap "$T/e$n"
	done
}
hush() {
	cap_end "$TDS" "$T/e2" "$T/e3"; TDS=
}
round() {	# <when>: the sender sends N frames to M; keeps what went wrong in BAD
	local g x o2 o3
	o2=$(wc -l <"$T/2"); o3=$(wc -l <"$T/3")
	send 1 "$P1" $FROM $M $N "$TAG"; send 1 "$P1" $FROM $BC 2 "$TAG"
	for _ in $(seq 1 20); do [ "$(tail -n +$((o2 + 1)) "$T/2" | grep -c "$FROM > $BC,")" -ge 2 ] && break; sleep 0.05; done
	sleep 0.15
	g=$(tail -n +$((o2 + 1)) "$T/2" | grep -c "$FROM > $M,")
	[ "$g" -eq $N ] || BAD="$BAD      - $1: $g of $N arrived\n"
	g=$(tail -n +$((o2 + 1)) "$T/2" | grep -c "$FROM > $BC,")
	[ "$g" -eq 2 ] || BAD="$BAD      - $1: $g of 2 broadcasts arrived\n"
	x=$(tail -n +$((o3 + 1)) "$T/3" | grep -c "$FROM >"); [ "$x" -eq 0 ] || BAD="$BAD      - $1: $x frames in the other bridge\n"
}
both() {	# <when> [tag bytes of the twin]: M has spoken, then its twin
	speak 2 "$P2"; TAG=${2:-} speak 3 "$P3"; round "$1"
}
pinned() {	# <when> <expected>: M and G have entries for the port of the sender, so that nothing may arrive
	local d g o2
	o2=$(wc -l <"$T/2")
	for d in $M $G; do send 1 "$P1" $FROM $d $N "$TAG"; done
	send 1 "$P1" $FROM $BC 2 "$TAG"
	for _ in $(seq 1 20); do [ "$(tail -n +$((o2 + 1)) "$T/2" | grep -c "$FROM > $BC,")" -ge 2 ] && break; sleep 0.05; done
	sleep 0.15
	for d in $M $G; do
		g=$(tail -n +$((o2 + 1)) "$T/2" | grep -c "$FROM > $d,"); [ "$g" -eq "$2" ] || BAD="$BAD      - $1: $g of $N to $d arrived, not $2\n"
	done
	g=$(tail -n +$((o2 + 1)) "$T/2" | grep -c "$FROM > $BC,")
	[ "$g" -eq 2 ] || BAD="$BAD      - $1: $g of 2 broadcasts arrived\n"
}
way() {	# <when> <host> <port> <source> <destination> <tag bytes> <host> <port> <what arrives there: "vlan <id>", untagged or nothing>
	local got want="$N $9"
	[ "$9" != nothing ] || want=
	: >"$T/e$7"
	ip netns exec "tb_$7" tcpdump -l -n -e -i "$8" -Q in "ether src $4" >"$T/$7" 2>"$T/e$7" & TDS=$!
	need_cap "$T/e$7"
	send "$2" "$3" "$4" "$5" $N "$6"
	cap_end "$TDS" "$T/e$7"; TDS=
	got=$(tags "$4 > $5," "$T/$7")
	[ "$got" = "$want" ] || BAD="$BAD      - $1: ${got:-nothing} arrived, not ${want:-nothing}\n"
}
tags() {	# <pattern> <capture>: how many of these frames came with which tag
	grep "$1" "$2" | awk '{ t = "untagged"; if (match($0, /vlan [0-9]+/)) t = substr($0, RSTART, RLENGTH); n[t]++ }
		END { for (t in n) { printf "%s%d %s", s, n[t], t; s = ", " } }'
}
routed() {	# <when> <host> <network> <device it leaves by> <gateway's host> <port> <what arrives there>
	local got cpu flag
	flag=$(route_flag -4 "$3.0/24")
	: >"$T/e$5"
	ip netns exec "tb_$5" tcpdump -l -n -e -i "$6" -Q in "ether src $MAC" >"$T/$5" 2>"$T/e$5" & TDS=$!
	need_cap "$T/e$5"
	cpu=$(cat "/sys/class/net/$4/statistics/tx_packets")
	ip netns exec "tb_$2" ping -q -c $N -i 0.05 -W 0.1 "$3.9" >/dev/null 2>&1
	cap_end "$TDS" "$T/e$5"; TDS=
	cpu=$(($(cat "/sys/class/net/$4/statistics/tx_packets") - cpu))
	got=$(tags "> $3.9: ICMP echo request" "$T/$5")
	[ "$got" = "$N $7" ] || BAD="$BAD      - $1: ${got:-nothing} arrived, not $N $7\n"
	[ -n "${NOHW:-}" ] || ROUTES="${ROUTES:-}$1: ${flag:-no flag}, $cpu of $N by the CPU; "
	[ -n "${NOHW:-}" ] || [ "$flag" != rt_offload ] || [ "$cpu" -lt $N ] || BAD="$BAD      - $1: rt_offload, but the CPU sent $cpu of $N\n"
}
mixed() {	# VLAN 10: tagged at the sender and the twin of M, untagged at M, whose port stays in VLAN 1
	bridge vlan add dev "$R1" vid 10; bridge vlan add dev "$R3" vid 10; bridge vlan add dev "$R2" vid 10 pvid untagged
	sleep 0.25
}
shown() {	# <when>: M is only known in VLAN 1, the switch's own VIDs do not show
	local x
	x=$(for p in "$R1" "$R2" "$R3"; do bridge fdb show dev "$p"; done | awk -v m=$M '{
		v = 0; for (i = 1; i < NF; i++) if ($i == "vlan") v = $(i + 1)
		if ($1 == m && v == 1) ok = 1; else if ($1 == m || v >= 4080) print
	} END { if (!ok) print m, "not in VLAN 1" }')
	[ -z "$x" ] || BAD="$BAD      - $1: fdb show: $(echo "$x" | head -n 3 | tr '\n' ';')\n"
}
result() {	# <name> <failed checks> <of>
	if [ -z "$2" ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "$1" "$3 checks"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "$1" "$(printf "$2" | wc -l) of $3 checks failed"
		printf "$2"
	fi
}
twins() {	# <name>: the bridges are set up, TAG is set
	CASE=$1; BAD=
	sleep 0.25
	speak 2 "$P2"; round "alone"
	speak 3 "$P3"; round "after its twin has spoken"
	speak 2 "$P2"; round "after it has spoken again"
	result "$1" "$BAD" 9
	apart
}
bridges() {	# <vlan_filtering of A> <of B> [the port that joins first]
	ip link add $A type bridge vlan_filtering "$1" mcast_snooping 0; ip link add $B type bridge vlan_filtering "$2" mcast_snooping 0
	[ -z "${3:-}" ] || ip link set "$3" master $B
	ip link set "$R1" master $A && ip link set "$R2" master $A && ip link set "$R3" master $B ||
		{ echo "ABORT: a port does not join its bridge"; exit 1; }
	ip link set $A up; ip link set $B up
}

echo "# two-bridges on $R1-$P1 / $R2-$P2 / $R3-$P3 ($(uname -r), $(date '+%F %T'))"
: >"$T/failed"
for p in "$R1" "$R2" "$R3"; do ip link set "$p" up; done
host 1 "$P1" $FROM; host 2 "$P2" $M; host 3 "$P3" $M
need_link "$R1" "$R2" "$R3" "tb_1:$P1" "tb_2:$P2" "tb_3:$P3"
listen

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
	sleep 0.5
	for i in 1 2 3; do
		if [ $i -eq 3 ]; then	# with VLAN filtering, the VLANs of the bridges change places
			[ $vf -eq 1 ] || break
			bridge vlan add dev "$R3" vid 1; sleep 0.25; bridge vlan add dev "$R3" vid 1 pvid untagged; sleep 0.25
		fi
		g=$(ip netns exec tb_1 ping -c 5 -i 0.05 -W 1 198.18.1.1 2>/dev/null | awk -F', ' '/received/{split($2, f, " "); print f[1]}')
		[ "${g:-0}" -eq 5 ] || BAD="$BAD      - vlan_filtering=$vf, bridge A: ${g:-0} of 5 answers\n"
		g=$(ip netns exec tb_3 ping -c 5 -i 0.05 -W 1 198.18.2.1 2>/dev/null | awk -F', ' '/received/{split($2, f, " "); print f[1]}')
		[ "${g:-0}" -eq 5 ] || BAD="$BAD      - vlan_filtering=$vf, bridge B: ${g:-0} of 5 answers\n"
	done
	ip -n tb_1 addr del 198.18.1.2/24 dev "$P1"; ip -n tb_3 addr del 198.18.2.2/24 dev "$P3"
	apart
done
result "$CASE" "$BAD" 10

V1="81:00 00:01"
CASE="7. as 3, the VLAN of the other bridge changes"; BAD=
bridges 1 1; sleep 0.25
both "alone and untagged"
bridge vlan add dev "$R3" vid 1; both "tagged in the other bridge" "$V1"
bridge vlan add dev "$R3" vid 1 pvid untagged; both "untagged again"; shown "untagged again"
bridge vlan del dev "$R3" vid 1; speak 2 "$P2"; round "gone from the other bridge"
bridge vlan add dev "$R3" vid 1 pvid untagged; both "back in the other bridge"
ip link del $B; speak 2 "$P2"; round "the other bridge is deleted"
result "$CASE" "$BAD" 19
apart

CASE="8. as 3, the other bridge was first; static entries"; BAD=
bridges 1 1 "$R3"; sleep 0.25
both "untagged"; shown "untagged"
ip link set $A type bridge mcast_snooping 1
bridge fdb replace $M dev "$R1" master static vlan 1 && bridge mdb add dev $A port "$R1" grp $G permanent vid 1 ||
	{ echo "ABORT: no static entry or group"; exit 1; }
sleep 0.4; pinned "static" 0
bridge vlan add dev "$R1" vid 1; sleep 0.25; TAG=$V1; pinned "static, a port tagged" 0; TAG=
bridge vlan add dev "$R1" vid 1 pvid untagged; bridge vlan add dev "$R3" vid 1; sleep 0.25
pinned "static, the other bridge tagged" 0; shown "static"
bridge fdb del $M dev "$R1" master static vlan 1; bridge mdb del dev $A port "$R1" grp $G permanent vid 1
sleep 0.4; pinned "static entries deleted" $N
both "static entries deleted" "$V1"
result "$CASE" "$BAD" 20
apart

CASE="9. as 3, after 14 VLANs in both; the same static entry"; BAD=
bridges 1 1
bridge vlan add dev "$R3" vid 101-114 untagged; bridge vlan add dev "$R1" vid 101-114 untagged
bridge vlan del dev "$R3" vid 101-114
for p in "$R1" "$R2" "$R3"; do bridge vlan add dev "$p" vid 10 pvid untagged; done
sleep 0.25; both "VLAN 10"
for p in "$R1" "$R3"; do bridge vlan add dev "$p" vid 1; done
for i in "$A $R1" "$B $R3"; do
	ip link set "${i% *}" type bridge mcast_snooping 1
	bridge fdb replace $M dev "${i#* }" master static vlan 1 && bridge mdb add dev "${i% *}" port "${i#* }" grp $G permanent vid 1 ||
		{ echo "ABORT: no static entry or group"; exit 1; }
done
sleep 0.4	# DSA enters them in a work
for p in "$R1" "$R3"; do bridge vlan add dev "$p" vid 1 pvid untagged; done
sleep 0.25; pinned "static in both" 0
result "$CASE" "$BAD" 6
apart

CASE="10. as 3, VLAN filtering is switched while running"; BAD=
bridges 0 0; sleep 0.25
for b in $A $B; do ip link set $b type bridge vlan_filtering 1; done
sleep 0.25; both "switched on"; shown "switched on"
ip link set $B type bridge vlan_filtering 0; sleep 0.25; both "off in the other bridge"
ip link set $A type bridge vlan_filtering 0; ip link set $B type bridge vlan_filtering 1; ip link set $A type bridge vlan_filtering 1
sleep 0.25; both "on again, the other bridge first"	# M still has entries without a VLAN here
result "$CASE" "$BAD" 10
apart

CASE="11. as 5, a static entry in the other bridge"; BAD=
bridges 1 0; sleep 0.25; speak 2 "$P2"; round "before"
bridge fdb add $M dev "$R3" master static || { echo "ABORT: no static entry"; exit 1; }
sleep 0.4; round "right after it"
speak 2 "$P2"; round "after it has spoken again"
ip link set $B type bridge vlan_filtering 1; sleep 0.25; speak 2 "$P2"; round "the other bridge filters"
ip link set $B type bridge vlan_filtering 0; sleep 0.25; speak 2 "$P2"; round "no longer"
ip link set $B type bridge vlan_filtering 1; bridge vlan del dev "$R3" vid 1; sleep 0.25
speak 2 "$P2"; round "it has left the VLAN"
result "$CASE" "$BAD" 18
apart

CASE="12. as 4, the same static entry, one is deleted"; BAD=
bridges 1 1
for p in "$R1" "$R2" "$R3"; do bridge vlan add dev "$p" vid 10; done
for i in "$A $R1" "$B $R3"; do
	ip link set "${i% *}" type bridge mcast_snooping 1
	bridge fdb replace $M dev "${i#* }" master static vlan 10 && bridge mdb add dev "${i% *}" port "${i#* }" grp $G permanent vid 10 ||
		{ echo "ABORT: no static entry or group"; exit 1; }
done
TAG="81:00 00:0a"
sleep 0.4; pinned "static in both" 0
bridge fdb del $M dev "$R3" master static vlan 10; bridge mdb del dev $B port "$R3" grp $G permanent vid 10
sleep 0.4; pinned "deleted in the other bridge" 0
bridge fdb del $M dev "$R1" master static vlan 10; bridge mdb del dev $A port "$R1" grp $G permanent vid 10
sleep 0.4; pinned "deleted in both" $N
TAG=
result "$CASE" "$BAD" 9
apart
hush

V10="81:00 00:0a"
CASE="13. as 4, M is on an access port"; BAD=
bridges 1 1; mixed
speak 2 "$P2"; TAG=$V10 speak 3 "$P3"
way "to the access port" 1 "$P1" $FROM $M "$V10" 2 "$P2" untagged
send 1 "$P1" $FROM $BC 2 "$V10"; send 3 "$P3" $FROM $BC 2 "$V10"; sleep 0.15
way "from the access port" 2 "$P2" $M $FROM "" 1 "$P1" "vlan 10"
way "VLAN 1" 1 "$P1" $FROM $BC "" 2 "$P2" untagged
way "VLAN 1, sent with a tag" 2 "$P2" $M $BC "$V1" 1 "$P1" untagged
bridge fdb show dev "$R2" | grep -q "^$M .*vlan 1 " || BAD="$BAD      - VLAN 1, sent with a tag: Linux saw it in another VLAN\n"
way "VLAN 20, which nobody has" 1 "$P1" $FROM $BC "81:00 00:14" 2 "$P2" nothing
way "into the other bridge" 1 "$P1" $FROM $BC "$V10" 3 "$P3" nothing
ip link set "$R2" down; ip link set "$R2" up; need_link "$R2" "tb_2:$P2"
speak 2 "$P2"; TAG=$V10 speak 3 "$P3"
way "after the link was down" 1 "$P1" $FROM $M "$V10" 2 "$P2" untagged
result "$CASE" "$BAD" 8
apart

CASE="14. as 13, the router in both"; BAD=
FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1
bridges 1 1
for i in "$A 1" "$B 2"; do
	b=${i% *}
	ip link set $b address "$MAC"; bridge vlan add dev $b vid 10 self
	ip link add link $b name $b.10 type vlan id 10; ip link set $b.10 up; ip addr add 198.18.${i#* }.1/24 dev $b.10
done
mixed
for i in "1 $P1 1.2" "3 $P3 2.2"; do
	read -r n p x <<<"$i"
	ip -n "tb_$n" link add link "$p" name v10 type vlan id 10; ip -n "tb_$n" link set v10 up
	ip -n "tb_$n" addr add 198.18.$x/24 dev v10; ip -n "tb_$n" route add default via "198.18.${x%.*}.1"
done
ip -n tb_2 addr add 198.18.1.3/24 dev "$P2"; ip -n tb_2 route add default via 198.18.1.1
for i in "1 1.1" "2 1.1" "3 2.1" "1 1.3" "1 2.2" "2 2.2" "3 1.2" "3 1.3"; do
	g=$(ip netns exec "tb_${i% *}" ping -c 5 -i 0.2 -W 1 "198.18.${i#* }" 2>/dev/null | awk -F', ' '/received/{split($2, f, " "); print f[1]}')
	[ "${g:-0}" -eq 5 ] || BAD="$BAD      - host ${i% *} to 198.18.${i#* }: ${g:-0} of 5 answers\n"
done
result "$CASE" "$BAD" 8
for n in tb_1 tb_3; do ip -n $n link del v10; done
apart

CASE="15. as 4, routes between the VLANs of one bridge"; BAD=
bridges 1 1
ip link set $A address "$MAC"
bridge vlan add dev "$R3" vid 10; bridge vlan add dev "$R2" vid 20 pvid untagged; bridge vlan add dev "$R1" vid 30
for v in 10 20 30; do
	bridge vlan add dev $A vid $v self
	ip link add link $A name $A.$v type vlan id $v; ip link set $A.$v up; ip addr add 198.18.$v.1/24 dev $A.$v
done
bridge vlan add dev "$R1" vid 10	# the last one, as rtl_otto moves the VLAN of the bridge that changes
for v in 10 30; do
	ip -n tb_1 link add link "$P1" name v$v type vlan id $v; ip -n tb_1 link set v$v up; ip -n tb_1 addr add 198.18.$v.2/24 dev v$v
done
ip -n tb_1 route add 203.0.113.0/24 via 198.18.10.1
ip -n tb_2 addr flush dev "$P2"; ip -n tb_2 addr add 198.18.20.2/24 dev "$P2"; ip -n tb_2 route add default via 198.18.20.1
for i in "1 10" "1 30" "2 20"; do
	ip netns exec "tb_${i% *}" ping -c 3 -i 0.2 -W 1 "198.18.${i#* }.1" >/dev/null 2>&1 || BAD="$BAD      - the router does not answer in VLAN ${i#* }\n"
done
ip route add 203.0.113.0/24 via 198.18.20.2; ip route add 203.0.114.0/24 via 198.18.30.2; ip route add 203.0.115.0/24 via 198.18.10.2
for i in 113 114; do route_wait -4 203.0.$i.0/24 "rt_offload|rt_trap" 5; done; sleep 0.5
routed "VLAN 10 to 20, untagged" 1 203.0.113 $A.20 2 "$P2" untagged
routed "VLAN 20 to 30, tagged" 2 203.0.114 $A.30 1 "$P1" "vlan 30"
routed "VLAN 20 to 10, tagged" 2 203.0.115 $A.10 1 "$P1" "vlan 10"
way "bridged, after the routes" 1 "$P1" $FROM $BC "$V10" 3 "$P3" nothing
result "$CASE" "$BAD" 7
[ -z "${ROUTES:-}" ] || echo "NOTE: ${ROUTES%; }"
apart

CASE="16. as 4, the CPU gets the broadcasts as well"; BAD=
bridges 1 1
for p in "$R3" "$R1" "$R2"; do bridge vlan add dev "$p" vid 10; done	# bridge A last, see 15
for p in "$R1" "$R2"; do bridge vlan add dev "$p" vid 30; done
for v in 10 30; do bridge vlan add dev $A vid $v self; done; sleep 0.25
way "in the VLAN of both bridges" 1 "$P1" $FROM $BC "$V10" 2 "$P2" "vlan 10"
way "in a VLAN of this bridge" 1 "$P1" $FROM $BC "81:00 00:1e" 2 "$P2" "vlan 30"
way "without a tag" 1 "$P1" $FROM $BC "" 2 "$P2" untagged
result "$CASE" "$BAD" 3
apart

[ -s "$T/failed" ] && { echo "ABORT: not everything was sent, the result above does not count:"; sort "$T/failed" | uniq -c; FAIL=$((FAIL + 1)); }
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
