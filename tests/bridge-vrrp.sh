#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Can two routers on one bridge take turns with a virtual MAC address? (RTL838x / RTL839x / RTL93xx)
#
# VRRP with a virtual MAC address, as keepalived does it with "use_vmac": both routers have a macvlan with the same
# address, and it is up on the backup as well. One of them is this switch, with its macvlan on the bridge. A Linux
# bridge gives frames for that address to the port it was seen on and to the macvlan, so it does not matter who is
# master. A switch that knows one place for an address sends them to the wrong router in one of the two roles.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (client) and R2 <-> P2 (the other router). The client pings the
# virtual address, which only the master has. Its neighbour entry is permanent, so ARP cannot hide anything.
# Everything in one go for a bridge without and one with VLAN filtering:
#   1  we are master from the start, the other router has not said a word
#   2  the other one takes over, we are backup         4  our macvlan restarts while we are backup
#   3  we take over, the other one stays as backup     5  the other one is unplugged, we take over
#   6  as 3, with a tc rule on the port of the client that lets its frames go on: "ok", and police far below its limit. The
#      other router still gets each frame once: none is missing, and the bridge sends no second one
#   7  VLAN filtering only: our macvlan is on VLAN 100 of the bridge, and in the PVID the address is that of the other router, which
#      has not said a word. VRRP numbers its addresses by group, so the same one in two VLANs is common. The bridge does not know
#      the address in the PVID and floods the frames: the other router gets them
# "changing" is how many of 50 pings in 5 s got lost while the roles changed.
#
# Works with veth pairs as well, which shows what a Linux bridge does: all cases pass there.
#
# Usage: bash bridge-vrrp.sh <r1> <p1> <r2> <p2>
#   NOHW=1: the tc rules of 6 may stay in software (veth pairs)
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
BR=br_vr
VMAC=00:00:5e:00:01:33
VIP=192.0.2.254
CIP=192.0.2.1
CMAC=02:00:00:00:c1:01
MAC1=$(cat "/sys/class/net/$P1/address"); MAC2=$(cat "/sys/class/net/$P2/address")
T=$(mktemp -d); ADV=; TD=

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "$1" "$3"
	fi
}
apart() {
	[ -n "$ADV" ] && { kill "$ADV" 2>/dev/null; wait "$ADV" 2>/dev/null; }; ADV=
	ip -n vr_client link set "$P1" netns 1 2>/dev/null; ip -n vr_other link set "$P2" netns 1 2>/dev/null	# veth would go with it
	for ns in vr_us vr_other vr_client; do ip netns del $ns 2>/dev/null || true; done
	netns_wait "$P1" "$P2"
	ip link del vr_own 2>/dev/null || true
	tc qdisc del dev "$R1" clsact 2>/dev/null || true
	for p in "$R1" "$R2"; do ip link set "$p" nomaster 2>/dev/null || true; done
	ip link del $BR 2>/dev/null || true
}
cleanup() {
	trap "" INT TERM
	[ -n "$TD" ] && kill "$TD" 2>/dev/null
	apart
	ip link set "$P1" address "$MAC1" 2>/dev/null || true; ip link set "$P2" address "$MAC2" 2>/dev/null || true
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

quiet() { ip netns exec "$1" sh -c "echo 1 > /proc/sys/net/ipv6/conf/$2/disable_ipv6" 2>/dev/null; }	# <namespace> <device>
pings() { awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2 + 0; f = 1} END{if (!f) print 0}'; }
# What the master says every second: from the virtual address, to the VRRP group
master() {	# <namespace> <its macvlan> <the other namespace> <its macvlan>
	[ -n "$ADV" ] && { kill "$ADV" 2>/dev/null; wait "$ADV" 2>/dev/null; }
	ip -n "$3" addr flush dev "$4" 2>/dev/null
	ip -n "$1" addr replace $VIP/24 dev "$2"
	ip -n "$1" neigh replace $CIP lladdr $CMAC dev "$2" nud permanent
	ip netns exec "$1" ping -q -i 1 -t 1 -I "$2" 224.0.0.18 >/dev/null 2>&1 & ADV=$!
}
we() { master vr_us vr_own vr_other vr_oth; }
other() { master vr_other vr_oth vr_us vr_own; }
answered() { ip netns exec vr_client ping -c "$N" -i 0.05 -W 1 $VIP 2>/dev/null | pings; }
# <name> [<command>]: run the command while the client pings, wait, and then every ping has to be answered
case_() {
	local lost= rx
	if [ -n "${2:-}" ]; then
		ip netns exec vr_client ping -c 50 -i 0.1 -W 1 $VIP >"$T/change" 2>/dev/null & local p=$!
		sleep 1; $2; wait $p
		lost=", $((50 - $(pings <"$T/change"))) lost changing"
	fi
	rx=$(answered)
	[ "$rx" = "$N" ] && check "$1" 1 "$rx/$N$lost" || check "$1" 0 "$rx/$N answered$lost"
}
restart() { ip -n vr_us link set vr_own down; sleep 1; ip -n vr_us link set vr_own up; }
unplug() { ip -n vr_other link set "$P2" down; we; }
SW=skip_sw; [ -n "${NOHW:-}" ] && SW=
ruled() {	# <bridge> <name> <action ...>: both routers get every ping once
	local w=$1 a=$2 rx n ok=0; shift 2
	tc qdisc add dev "$R1" clsact 2>/dev/null
	# shellcheck disable=SC2086
	if ! tc filter add dev "$R1" ingress pref 1 protocol all flower $SW action "$@" 2>"$T/tc"; then
		echo "NOTE: 6. $w: tc $a refused: $(head -1 "$T/tc")"; tc qdisc del dev "$R1" clsact 2>/dev/null; return
	fi
	: >"$T/e"
	ip netns exec vr_other tcpdump -l -n -e -i "$P2" -Q in "ether src $CMAC and ether dst $VMAC and icmp" >"$T/twice" 2>"$T/e" & TD=$!
	cap_wait "$T/e"; rx=$(answered)
	cap_end "$TD" "$T/e"; TD=
	n=$(grep -c "$CMAC > $VMAC" "$T/twice")
	[ "$rx" = "$N" ] && [ "$n" = "$N" ] && ok=1
	check "6. $w: as 3, tc $a on the port" $ok "$rx/$N answered, $n of $N at the other router"
	tc qdisc del dev "$R1" clsact
}

setup() {	# <vlan_filtering>
	ip link add $BR type bridge vlan_filtering "$1" vlan_default_pvid 77	# VLAN 1 may be that of another bridge
	echo 1 >/proc/sys/net/ipv6/conf/$BR/disable_ipv6 2>/dev/null
	ip link set "$R1" master $BR; ip link set "$R2" master $BR
	for p in "$R1" "$R2" $BR; do ip link set "$p" up; done

	ip netns add vr_client; ip link set "$P1" down; ip link set "$P1" address $CMAC; ip link set "$P1" netns vr_client
	quiet vr_client "$P1"; ip -n vr_client link set "$P1" up
	ip -n vr_client addr add $CIP/24 dev "$P1"
	ip -n vr_client neigh replace $VIP lladdr $VMAC dev "$P1" nud permanent

	ip netns add vr_other; ip link set "$P2" down; ip link set "$P2" address 02:00:00:00:c1:02; ip link set "$P2" netns vr_other
	quiet vr_other "$P2"; ip -n vr_other link set "$P2" up
	ip -n vr_other link add link "$P2" name vr_oth address $VMAC type macvlan mode private
	quiet vr_other vr_oth; ip -n vr_other link set vr_oth up

	ip netns add vr_us
	ip link add link $BR name vr_own address $VMAC type macvlan mode private; ip link set vr_own netns vr_us
	quiet vr_us vr_own; ip -n vr_us link set vr_own up
	need_link "$R1" "$R2" "vr_client:$P1" "vr_other:$P2"
	for p in "$R1" "$R2"; do	# forwarding
		for _ in $(seq 1 50); do [ "$(cat "/sys/class/net/$p/brport/state")" = 3 ] && break; sleep 0.1; done
	done
	sleep 0.5
}

echo "# bridge-vrrp on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T'))"
ip link add link "$R1" name vr_own type macvlan mode private 2>/dev/null ||
	{ echo "ABORT: cannot create a macvlan device (kmod-macvlan)"; exit 1; }
ip link del vr_own

for f in 0 1; do
	[ $f = 0 ] && w="VLAN-unaware" || w="VLAN-aware"
	setup $f
	we; sleep 1
	# The other port should not see what is for us alone
	: >"$T/e"
	ip netns exec vr_other tcpdump -l -n -e -i "$P2" -Q in "ether src $CMAC and ether dst $VMAC and icmp" >"$T/flood" 2>"$T/e" & TD=$!
	cap_wait "$T/e"
	case_ "1. $w: we are master, the other is silent"
	cap_end "$TD" "$T/e"; TD=
	n=$(grep -c "$CMAC > $VMAC" "$T/flood")
	[ "$n" -gt 0 ] && echo "NOTE: 1. $w: $n of $N pings went to the other port as well"
	case_ "2. $w: the other takes over" other
	case_ "3. $w: we take over, the other stays" we
	if command -v tc >/dev/null 2>&1; then
		ruled "$w" ok ok
		ruled "$w" police police rate 100mbit burst 100k conform-exceed drop/pipe
	else
		echo "NOTE: 6. $w: left out, no tc"
	fi
	other; sleep 2
	case_ "4. $w: our macvlan restarts as backup" restart
	case_ "5. $w: the other is unplugged, we take over" unplug
	apart
done

setup 1
ip -n vr_us link del vr_own
for p in "$R1" "$R2"; do bridge vlan add dev "$p" vid 100; done; bridge vlan add dev $BR vid 100 self
ip link add link $BR name $BR.100 type vlan id 100; ip link set $BR.100 up
ip link add link $BR.100 name vr_own address $VMAC type macvlan mode private; ip link set vr_own netns vr_us
quiet vr_us vr_own; ip -n vr_us link set vr_own up
ip -n vr_other addr add $VIP/24 dev vr_oth; ip -n vr_other neigh replace $CIP lladdr $CMAC dev vr_oth nud permanent
sleep 1
case_ "7. VLAN-aware: ours in VLAN 100, theirs in the PVID"
apart

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
