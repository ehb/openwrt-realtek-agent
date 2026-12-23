#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the switch forget what it has learnt on a port in a VLAN when the port leaves that VLAN?
#
# The bridge deletes its learnt addresses then. The switch has a table of its own: while an address there still points to the
# old port, frames for it end at a port that is no member any more. A host that has moved to another port and is silent does not
# get them until the entry ages out, 300 s by default.
#
# Runs ON the switch with two cable loops, better three: H1 <-> S1, H2 <-> S2 and H3 <-> S3, the S ports in one bridge with
# VLANs 10 and 20, tagged. The hosts are only addresses, H1 sends the frames of host A.
#
#   1  A is learnt in both VLANs
#   2  S1 leaves VLAN 10: A is forgotten there
#   3  ... but not in VLAN 20, and a static entry in VLAN 10 stays
#   4  A has moved to H2 and is silent: a frame from H3 in VLAN 10 arrives there (three loops)
#   5  S1 gets VLAN 20 untagged instead of tagged, without leaving it: A is still known
#   6  S1 leaves the bridge: nothing learnt is left
#
# Usage: bash bridge-vlan-leave.sh <s1> <h1> <s2> <h2> [<s3> <h3>]
#   NOHW=1: ask the bridge instead of the switch (veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

S1=${1:-}; H1=${2:-}; S2=${3:-}; H2=${4:-}; S3=${5:-}; H3=${6:-}
if [ $# != 4 ] && [ $# != 6 ]; then
	echo "Usage: $0 <s1> <h1> <s2> <h2> [<s3> <h3>]"
	echo "  Cable loops required: s1-h1 and s2-h2, better s3-h3 as well (all outside any bridge)"
	exit 2
fi
for cmd in ip bridge awk tcpdump mausezahn; do command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }; done
for p in "$@"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_vlv
A=02:00:00:00:3d:0a; C=02:00:00:00:3d:0c; ST=02:00:00:00:3d:5f
PASS=0
FAIL=0
T=$(mktemp -d); TD=
V6=$(for p in "$@"; do echo "$p:$(cat "/proc/sys/net/ipv6/conf/$p/disable_ipv6" 2>/dev/null)"; done)

cleanup() {
	trap "" INT TERM
	[ -n "$TD" ] && kill "$TD" 2>/dev/null
	ip link del $BR 2>/dev/null
	for v in $V6; do echo "${v#*:}" 2>/dev/null >"/proc/sys/net/ipv6/conf/${v%:*}/disable_ipv6"; done
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then PASS=$((PASS + 1)); printf "PASS: %-52s %s\n" "$1" "$3"; else FAIL=$((FAIL + 1)); printf "FAIL: %-52s %s\n" "$1" "$3"; fi
}
# The table of the switch is what the driver dumps, those lines end in "self". Without a switch: the bridge
fdb() { if [ -n "${NOHW:-}" ]; then bridge fdb show br $BR | grep " dev $S1 "; else bridge fdb show dev "$S1" | grep -w self; fi; }
known() { fdb | grep -i "^$1 " | grep -qE "vlan $2( |\$)"; }	# <address> <vid>
yes_no() { if known "$1" "$2"; then echo known; else echo gone; fi; }
# <port> <destination> <source> <vid> <count>
send() { mausezahn "$1" -q -c "$5" "$2 $3 81:00 00 $(printf %02x "$4") 88:b5 56:4c:41:4e" >/dev/null 2>&1; }
speak() { for v in 10 20; do send "$H1" ff:ff:ff:ff:ff:ff $A $v 2; done; sleep 1; }

echo "# bridge-vlan-leave on $S1-$H1 / $S2-$H2${S3:+ / $S3-$H3} ($(uname -r), $(date '+%F %T'))"
for p in "$@"; do
	echo 1 2>/dev/null >"/proc/sys/net/ipv6/conf/$p/disable_ipv6"
	ip link set "$p" up
done
ip link add $BR type bridge vlan_filtering 1 vlan_default_pvid 0 mcast_snooping 0
for p in $S1 $S2 $S3; do
	ip link set "$p" master $BR || { echo "ABORT: $p does not join a bridge"; exit 1; }
	bridge vlan add dev "$p" vid 10; bridge vlan add dev "$p" vid 20
done
ip link set $BR up
bridge fdb add $ST dev "$S1" master static vlan 10 || { echo "ABORT: no static entry"; exit 1; }
need_link "$@"; sleep 1

speak
known $A 10 && known $A 20 && ok=1 || ok=0
check "1. learnt in both VLANs" $ok "VLAN 10: $(yes_no $A 10), VLAN 20: $(yes_no $A 20)"
[ $ok = 1 ] || { echo "ABORT: nothing to forget"; exit 1; }

bridge vlan del dev "$S1" vid 10; sleep 1
known $A 10 && ok=0 || ok=1
check "2. $S1 left VLAN 10" $ok "$(yes_no $A 10)"
known $A 20 && known $ST 10 && ok=1 || ok=0
check "3. the rest stays" $ok "VLAN 20: $(yes_no $A 20), the static entry: $(yes_no $ST 10)"

if [ -n "$S3" ]; then
	tcpdump -l -nn -e -i "$H2" -Q in "ether proto 0x8100 or ether proto 0x88b5" >"$T/h2" 2>"$T/err" & TD=$!
	for _ in 1 2 3 4 5 6 7 8 9 10; do grep -q listening "$T/err" && break; sleep 1; done
	send "$H3" $A $C 10 5; sleep 1; n=$(grep -c "$C > $A" "$T/h2")
	# The control: to an address nobody has ever used
	send "$H3" 02:00:00:00:3d:77 $C 10 5; sleep 1; c=$(grep -c "$C > 02:00:00:00:3d:77" "$T/h2")
	kill "$TD"; wait "$TD" 2>/dev/null; TD=
	[ "$c" = 5 ] || echo "NOTE: 4. only $c of 5 frames for an unknown address arrived at $H2"
	[ "$n" = 5 ] && ok=1 || ok=0
	check "4. a frame for A arrives at its new port" $ok "$n of 5, control $c of 5"
else
	echo "SKIP: 4. needs a third cable loop"
fi

bridge vlan add dev "$S1" vid 20 untagged; sleep 1
known $A 20 && ok=1 || ok=0
check "5. VLAN 20 untagged instead of tagged" $ok "$(yes_no $A 20)"
bridge vlan add dev "$S1" vid 10; speak
n=$(fdb | grep -ci "^$A ")
ip link set "$S1" nomaster; sleep 1
k=$(fdb | grep -ci "^$A ")
[ "$n" -ge 1 ] && [ "$k" = 0 ] && ok=1 || ok=0
check "6. $S1 left the bridge" $ok "$n entries before, $k after"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
