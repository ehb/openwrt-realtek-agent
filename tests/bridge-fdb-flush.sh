#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does a switch forget its learnt addresses when somebody flushes the FDB of the bridge?
#
# After a change in a ring an RSTP daemon (ustp, mstpd) writes to brport/flush of ports that stay in forwarding. If only Linux
# forgets, the switch goes on sending frames for a silent host to the port where it was, until the entry ages out after up to
# five minutes. The switch learns by itself, so mostly Linux never knew these addresses, and there is no entry to delete.
#
# Runs ON the switch with two cable loops: S1 <-> H1 and S2 <-> H2; S1 and S2 are in a bridge with VLANs 10 and 20, H1 and H2 the
# hosts. S1 and S2 do not get frames for unknown addresses (flood off), so a frame arrives only while the switch knows its
# destination. Before each case the switch learns A10 and A20 on S1, in VLAN 10 and 20, and B in VLAN 10 on S2; C is a static
# entry on S1. The frames for that go to static addresses, so the CPU does not see them.
#   1  brport/flush of S1: A10 and A20 are forgotten, B and C are not
#   2  "ip link set S1 type bridge_slave fdb_flush": the same
#   3  "bridge fdb flush dev S1 master vlan 10 dynamic": only A10
#   4  "ip link set BRIDGE type bridge fdb_flush": A10, A20 and B
#   5  all of them can be learnt again
# OpenWrt needs openwrt#27759 for 1 and 2. As of December 2026 no kernel tells the switch about 3 and 4: while nothing at all is
# forgotten there, that is a NOTE.
#
# Usage: bash bridge-fdb-flush.sh <s1> <h1> <s2> <h2>
#   STRICT=1: 3 and 4 have to work as well (always so on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

S1=${1:-}; H1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$H2" ]; then
	echo "Usage: $0 <s1> <h1> <s2> <h2>"
	echo "  Cable loops required: s1-h1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
for cmd in ip bridge tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$S1" "$H1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_ff
A10=02:0a:00:00:0f:10 A20=02:0a:00:00:0f:20 B=02:0a:00:00:0f:0b C=02:0a:00:00:0f:0c D=02:0a:00:00:0f:0d
PASS=0
FAIL=0
T=$(mktemp -d); TD=
[ -e "/sys/class/net/$S1/phys_switch_id" ] && cat "/sys/class/net/$S1/phys_switch_id" >/dev/null 2>&1 || STRICT=1

cleanup() {
	trap "" INT TERM
	# shellcheck disable=SC2086
	[ -n "$TD" ] && kill $TD 2>/dev/null
	for ns in ff_1 ff_2; do ip netns del $ns 2>/dev/null; done
	netns_wait "$H1" "$H2"
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

send() {	# <from host> <destination> <source> <vid> <count>
	local d=$H1
	[ "$1" = 2 ] && d=$H2
	ip netns exec "ff_$1" mausezahn "$d" -q -c "$5" "$2 $3 81:00 $(printf '%02x:%02x' $(($4 >> 8)) $(($4 & 255))) 88:b5 41:47" \
		>/dev/null 2>"$T/err" || { echo "ABORT: not sent: $(head -1 "$T/err")"; exit 1; }
}
learn() {
	send 1 $D $A10 10 1; send 1 $D $A20 20 1; send 2 $C $B 10 1
	sleep 0.15
}
look() {	# KNOWN: which of A10, A20, B and C the switch has
	local x n dwas
	declare -A was
	for x in "1 $A10" "1 $A20" "2 $B" "1 $C"; do was[$x]=$(grep -c "> ${x#* }" "$T/h${x% *}"); done
	dwas=$(grep -c "> $D" "$T/h2")
	send 2 $A10 02:0a:00:00:0f:f2 10 3; send 2 $A20 02:0a:00:00:0f:f2 20 3; send 2 $C 02:0a:00:00:0f:f2 10 3
	send 1 $B 02:0a:00:00:0f:f1 10 3; send 1 $D 02:0a:00:00:0f:f1 10 1
	for _ in $(seq 1 20); do
		[ $(($(grep -c "> $C" "$T/h1") - ${was["1 $C"]})) -ge 3 ] &&
			[ $(($(grep -c "> $D" "$T/h2") - dwas)) -ge 1 ] && break
		sleep 0.05
	done
	sleep 0.1
	KNOWN=
	for x in "A10 1 $A10" "A20 1 $A20" "B 2 $B" "C 1 $C"; do
		n=${x#* }
		[ $(($(grep -c "> ${n#* }" "$T/h${n% *}") - ${was[$n]})) -gt 0 ] && KNOWN="$KNOWN ${x%% *}"
	done
	KNOWN=${KNOWN# }
}
try() {	# <name> <hard|soft> <what stays known> <command> ...
	local name=$1 kind=$2 want=$3
	shift 3
	learn; look
	[ "$KNOWN" = "A10 A20 B C" ] || { echo "ABORT: $name: the switch knows only \"$KNOWN\" before the flush"; exit 1; }
	if ! "$@" 2>"$T/err"; then echo "SKIP: $name: $(head -1 "$T/err")"; return; fi
	sleep 0.2; look
	if [ "$KNOWN" = "$want" ]; then
		PASS=$((PASS + 1)); printf "PASS: %-36s  still known: %s\n" "$name" "$KNOWN"
	elif [ "$kind" = soft ] && [ -z "${STRICT:-}" ] && [ "$KNOWN" = "A10 A20 B C" ]; then
		echo "NOTE: $name: Linux does not tell the switch, it still knows all of them"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-36s  still known: %s (expected: %s)\n" "$name" "$KNOWN" "$want"
		bridge fdb show dev "$S1" | grep -i "02:0a:00:00:0f:[12]0" | sed 's/^/      /'
	fi
}
sysfs() { echo 1 >"/sys/class/net/$S1/brport/flush"; }

echo "# bridge-fdb-flush on $S1-$H1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
for n in 1 2; do
	d=$H1; [ $n = 2 ] && d=$H2
	ip netns add ff_$n; ip link set "$d" netns ff_$n
	ip netns exec ff_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n ff_$n link set "$d" up
done
ip link add $BR type bridge vlan_filtering 1 mcast_snooping 0
for p in "$S1" "$S2"; do
	ip link set "$p" master $BR; ip link set "$p" up
	for v in 10 20; do bridge vlan add dev "$p" vid $v; done
	bridge link set dev "$p" flood off 2>/dev/null || { echo "SKIP: the driver refuses \"flood off\""; exit 0; }
done
ip link set $BR up
bridge fdb replace $C dev "$S1" master static vlan 10 &&
	for v in 10 20; do bridge fdb replace $D dev "$S2" master static vlan $v; done || { echo "ABORT: no static entries"; exit 1; }
need_link "$S1" "$S2" "ff_1:$H1" "ff_2:$H2"
sleep 0.2
for n in 1 2; do
	d=$H1; [ $n = 2 ] && d=$H2
	: >"$T/e$n"	# a capture says "listening" once it runs
	ip netns exec ff_$n tcpdump -l -nn -e -i "$d" -Q in >"$T/h$n" 2>"$T/e$n" & TD="$TD $!"
done
need_cap "$T/e1" "at host 1"; need_cap "$T/e2" "at host 2"

look
[ "$KNOWN" = C ] || { echo "ABORT: before anything is learnt \"$KNOWN\" is known, not only C (flood off, see bridge-basics?)"; exit 1; }
try "1. brport/flush" hard "B C" sysfs
try "2. bridge_slave fdb_flush" hard "B C" ip link set dev "$S1" type bridge_slave fdb_flush
try "3. bridge fdb flush of one VLAN" soft "A20 B C" bridge fdb flush dev "$S1" master vlan 10 dynamic
try "4. fdb_flush of the whole bridge" soft C ip link set dev $BR type bridge fdb_flush
learn; look
if [ "$KNOWN" = "A10 A20 B C" ]; then PASS=$((PASS + 1)); printf "PASS: %-36s  %s\n" "5. all learnt again" "$KNOWN"
else FAIL=$((FAIL + 1)); printf "FAIL: %-36s  only %s\n" "5. all learnt again" "$KNOWN"; fi

cap_end "$TD" "$T/e1" "$T/e2"; TD=
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
