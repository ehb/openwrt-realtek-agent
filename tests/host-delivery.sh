#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the CPU get what is meant for it? (RTL838x / RTL839x / RTL93xx)
#
# The same question as the kernel selftest local_termination, in a fraction of
# the time: every kind of frame has a destination of its own, so all of them go
# out at once and one capture answers everything. Added are the protocols a real
# switch depends on (STP, LLDP, 802.1X, with their real EtherTypes: chips tell
# them apart from other frames to the same addresses).
#
# Runs ON the switch with one cable loop: S <-> H. Eight set-ups, five checks each:
#   1 the port alone                     5 VLAN upper of a port in a VLAN-unaware bridge
#   2 VLAN upper of the port             6 VLAN upper of a port in a VLAN-aware bridge
#   3 VLAN-unaware bridge                7 VLAN upper of a VLAN-unaware bridge
#   4 VLAN-aware bridge                  8 VLAN upper of a VLAN-aware bridge
#   a  addresses: its own, before and after the device has sent something; a second one (macvlan on top), broadcast
#   b  an unknown unicast address while it is promiscuous
#   c  multicast, IPv4 and IPv6: a joined group; any group while promiscuous or allmulticast
#   d  STP, LLDP, 802.1X and PTP on the port itself
#   e  the second address follows a change, and the switch forgets it with its device
# "others" counts frames the CPU got although nobody asked for them (unknown unicast and multicast, 2 and 4 sent): not
# an error, but load.
#
# A driver that keeps unknown unicast away from the CPU in a bridge fails 3b to 8b, as it fails the same cases of
# local_termination.
#
# Usage: bash host-delivery.sh <s> <h>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

S=${1:-}; H=${2:-}
if [ -z "$S" ] || [ -z "$H" ]; then
	echo "Usage: $0 <s> <h>"
	echo "  Cable loop required: s-h (both outside any bridge)"
	exit 2
fi
for cmd in ip bridge awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$S" "$H"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

PASS=0
FAIL=0
BR=br_hd
HMAC=02:00:00:00:a1:01
BMAC=02:00:00:00:b0:01	# the bridge's own, not that of the port
SMAC=02:00:00:00:b0:05	# the port's own: a switch knows its one base address everywhere, any other has to be entered
SECOND=02:00:00:00:b0:02
THIRD=02:00:00:00:b0:03
UNKNOWN=02:00:00:00:b0:11
PROMISC=02:00:00:00:b0:12
OLD=$(cat "/sys/class/net/$H/address"); OLDS=$(cat "/sys/class/net/$S/address")
T=$(mktemp -d); TDS=

apart() {
	ip link del hd_mv 2>/dev/null || true
	ip addr del 225.1.2.3/32 dev "$S" 2>/dev/null || true; ip -6 addr del ff2e::102:303/128 dev "$S" 2>/dev/null || true
	ip maddr del 01:1b:19:00:00:00 dev "$S" 2>/dev/null || true
	ip link del $BR.100 2>/dev/null || true
	ip link del hd_s100 2>/dev/null || true
	ip link set "$S" nomaster 2>/dev/null || true
	ip link del $BR 2>/dev/null || true
}
cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	[ -n "${BH:-}" ] && ip route del blackhole 192.0.2.2/32 2>/dev/null
	ip -n hd_h link set "$H" netns 1 2>/dev/null	# a namespace may outlive its deletion by a while, and the port with it
	ip netns del hd_h 2>/dev/null || true
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$H" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	ip link set "$H" address "$OLD" 2>/dev/null || true
	ip link set "$S" down; ip link set "$S" address "$OLDS" 2>/dev/null || true; ip link set "$S" up
	ip link set "$S" promisc off 2>/dev/null || true; ip link set "$S" allmulticast off 2>/dev/null || true
	apart
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

mz() { ip netns exec hd_h mausezahn "$@" -q >/dev/null 2>&1 || echo "mausezahn $*" >>"$T/failed"; }
uc() { mz "$OUT" -c 2 -a $HMAC -b "$1" -A 192.0.2.1 -B 192.0.2.2 -t udp "sp=2000,dp=4000"; }	# <MAC>
other() { mz "$OUT" -c 2 "$1 $HMAC 88:b5 48:4f:53:54"; }	# <MAC>: the same, but not IP
mc() {	# <last number>: one IPv4 and one IPv6 group
	mz "$OUT" -c 2 -a $HMAC -b "01:00:5e:01:02:0$1" -A 192.0.2.1 -B "225.1.2.$1" -t udp "sp=2000,dp=4000"
	mz -6 "$OUT" -c 2 -a $HMAC -b "33:33:01:02:03:0$1" -A 2001:db8::1 -B "ff2e::102:30$1" -t udp "sp=2000,dp=4000"
}
got() {	# <capture> <MAC>[/<EtherType>]
	awk -v d="${2%/*}" -v e="${2#"${2%/*}"}" 'BEGIN {sub(/^\//, "", e)} e == "" || index($0, e) {for (i = 1; i < NF; i++) if ($i == ">") {x = tolower($(i + 1)); sub(/,$/, "", x); if (x == d) n++; break}} END {print n + 0}' "$T/$1"
}
check() {	# <name> <capture> [<what>=<MAC>[/<EtherType>] ...]: both frames of each have to be in the capture
	local name=$1 cap=$2 miss= w n
	shift 2
	for w in "$@"; do
		n=$(got "$cap" "${w#*=}")
		[ "$n" -ge 2 ] || miss="$miss      - ${w%%=*} ($n of 2)\n"
	done
	if [ -z "$miss" ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s %s\n" "$name" "$#/$#"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s %s\n" "$name" "$(printf "$miss" | wc -l) of $# missing"
		printf "$miss"
	fi
}

run() {	# <number> <receiving device> <sending device> <name>
	local n=$1 rcv=$2 name=$4 own
	OUT=$3
	own=$(cat "/sys/class/net/$rcv/address")
	ip link add link "$rcv" name hd_mv address $SECOND type macvlan mode private && quiet hd_mv
	sleep 2
	# -p: tcpdump must not make the device promiscuous, that is what is being tested
	tcpdump -p -l -n -e -i "$rcv" -Q in "ether src $HMAC" >"$T/rcv" 2>"$T/err" & TDS=$!
	tcpdump -p -l -n -e -i "$S" -Q in "ether src $HMAC" >"$T/port" 2>/dev/null & TDS="$TDS $!"
	sleep 2
	# First without a word from the device: once it has sent something the switch has learnt its address, and a driver
	# that never entered it looks fine
	uc "$own"; uc $SECOND; uc ff:ff:ff:ff:ff:ff; uc $UNKNOWN
	# autojoin: the kernel joins the group itself, as a program would, and reports it
	[ "$rcv" = "$S" ] || echo 0 >"/proc/sys/net/ipv6/conf/$rcv/disable_ipv6"
	ip addr add 225.1.2.3/32 dev "$rcv" autojoin; ip -6 addr add ff2e::102:303/128 dev "$rcv" autojoin
	ip maddr add 01:1b:19:00:00:00 dev "$S"
	sleep 1
	other "$own"; mc 3; mc 4
	mz "$H" -c 2 "01:80:c2:00:00:00 $HMAC 00:26 42:42:03 00:00:00:00:00 80:00:02:00:00:00:a1:01 00:00:00:00 80:00:02:00:00:00:a1:01 80:01 00:00 14:00 02:00 0f:00"
	mz "$H" -c 2 "01:80:c2:00:00:0e $HMAC 88:cc 02:07:04:02:00:00:00:a1:01 04:02:07:31 06:02:00:78 00:00"
	mz "$H" -c 2 "01:80:c2:00:00:03 $HMAC 88:8e 01:01:00:00"
	mz "$H" -c 2 "01:1b:19:00:00:00 $HMAC 88:f7 00:02:00:2c:00:00:02:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:ff:fe:00:00:01:00:01:00:00:00:00:00:00:00:00:00:00:00:00:00:00"
	ip link set "$rcv" promisc on; sleep 1
	uc $PROMISC; mc 5
	ip link set "$rcv" promisc off; ip link set "$rcv" allmulticast on; sleep 1
	mc 6
	sleep 1
	ip link set "$rcv" allmulticast off; sleep 1
	# The second address changes, and then goes with its device: only the first two of these four frames may arrive
	ip link set hd_mv address $THIRD; sleep 1
	uc $THIRD; uc $SECOND
	ip link del hd_mv; sleep 1
	uc $THIRD
	sleep 1
	for i in $TDS; do kill "$i" 2>/dev/null; wait "$i" 2>/dev/null; done
	TDS=
	check "${n}a. $name: addresses" rcv own="$own/0x0800" own-once-it-has-sent="$own/0x88b5" second=$SECOND broadcast=ff:ff:ff:ff:ff:ff
	check "${n}b. $name: promiscuous" rcv unicast=$PROMISC
	check "${n}c. $name: multicast" rcv joined4=01:00:5e:01:02:03 joined6=33:33:01:02:03:03 \
		promisc4=01:00:5e:01:02:05 promisc6=33:33:01:02:03:05 allmulti4=01:00:5e:01:02:06 allmulti6=33:33:01:02:03:06
	check "${n}d. $name: protocols on $S" port stp=01:80:c2:00:00:00 lldp=01:80:c2:00:00:0e \
		802.1x=01:80:c2:00:00:03 ptp=01:1b:19:00:00:00
	local u m s t
	# Counted on the port: a bridge would drop by itself what the switch still sends to the CPU
	u=$(got port $UNKNOWN); s=$(got port $SECOND); t=$(got port $THIRD)
	if [ "$u" -gt 0 ]; then
		echo "NOTE: $n. unknown unicast reaches the CPU as well: that says nothing about an address that is gone"
	elif [ "$t" = 2 ] && [ "$s" -le 2 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s %s\n" "${n}e. $name: second address changed, gone" "2/2, then 0"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s %s\n" "${n}e. $name: second address changed, gone" "new one $t (want 2), old one $s (at most 2)"
	fi
	u=$(got rcv $UNKNOWN); m=$(($(got rcv 01:00:5e:01:02:04) + $(got rcv 33:33:01:02:03:04)))
	echo "      others: unicast=$u/2 multicast=$m/4"
	[ "$m" -gt 0 ] && echo "NOTE: $n. unknown groups reach the CPU as well: that says nothing about joining, \"joined\" and \"ptp\" would arrive without it"
	apart
}
quiet() { echo 1 >"/proc/sys/net/ipv6/conf/$1/disable_ipv6" 2>/dev/null; ip link set "$1" up; }	# <device>: up, but it sends nothing by itself
port100() { ip link add link "$S" name hd_s100 type vlan id 100; quiet hd_s100; }
# A PVID of its own: VLAN 1 is mostly that of the management bridge as well, and bridges that share a VLAN are the subject
# of two-bridges
bridge_new() {	# <vlan_filtering>
	ip link add $BR address $BMAC type bridge vlan_filtering "$1" vlan_default_pvid 77; quiet $BR
	ip link set "$S" master $BR || { echo "ABORT: $S does not join a bridge"; exit 1; }
}

echo "# host-delivery on $S-$H ($(uname -r), $(date '+%F %T'))"
ip link set "$S" down; ip link set "$S" address $SMAC; ip link set "$S" up
ip netns add hd_h; ip link set "$H" netns hd_h
ip netns exec hd_h sh -c 'echo 1 > /proc/sys/net/ipv6/conf/all/disable_ipv6; echo 1 > /proc/sys/net/ipv6/conf/default/disable_ipv6' 2>/dev/null
# The frames for the port itself carry an address nobody has: the switch must not send them on to its default route
ip route add blackhole 192.0.2.2/32 2>/dev/null && BH=1
ip -n hd_h link set "$H" address $HMAC; ip -n hd_h link set "$H" up
ip -n hd_h link add link "$H" name hd_h100 type vlan id 100; ip -n hd_h link set hd_h100 up
for i in $(seq 1 15); do [ "$(cat "/sys/class/net/$S/carrier" 2>/dev/null)" = 1 ] && break; sleep 1; done
[ "$(cat "/sys/class/net/$S/carrier")" = 1 ] || { echo "ABORT: no link on $S"; exit 1; }
ip link add link "$S" name hd_mv address $SECOND type macvlan mode private 2>/dev/null ||
	{ echo "ABORT: cannot create a macvlan device (kmod-macvlan)"; exit 1; }
ip link del hd_mv
sleep 1

run 1 "$S" "$H" "port"
port100; run 2 hd_s100 hd_h100 "VLAN on the port"
bridge_new 0; run 3 $BR "$H" "VLAN-unaware bridge"
bridge_new 1; run 4 $BR "$H" "VLAN-aware bridge"
port100; bridge_new 0; run 5 hd_s100 hd_h100 "VLAN on a port, VLAN-unaware bridge"
port100; bridge_new 1; run 6 hd_s100 hd_h100 "VLAN on a port, VLAN-aware bridge"
bridge_new 0; ip link add link $BR name $BR.100 type vlan id 100; quiet $BR.100
run 7 $BR.100 hd_h100 "VLAN on a VLAN-unaware bridge"
bridge_new 1; ip link add link $BR name $BR.100 type vlan id 100; quiet $BR.100
bridge vlan add dev "$S" vid 100; bridge vlan add dev $BR vid 100 self
run 8 $BR.100 hd_h100 "VLAN on a VLAN-aware bridge"

[ -s "$T/failed" ] && { echo "ABORT: not everything was sent, the result above does not count:"; sort "$T/failed" | uniq -c | head -5; FAIL=$((FAIL + 1)); }
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
