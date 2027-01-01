#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the switch drop frames with a source address no station can have?
#
# A Linux bridge drops a frame whose source is a group address, the broadcast address or all zeros, and never learns such an address. A
# switch that forwards it does more than Linux, and one that learns it sends a group to a single port from then on.
#
# Runs ON the switch with two cable loops: H1 <-> S1, S2 <-> H2, S1 and S2 in a bridge, first without VLAN filtering (1), then with it (2).
# H1 sends 20 frames each to broadcast, to an unknown address and to one that is entered on S2, H2 counts:
#   a  an ordinary source, all arrive   b  a group address   c  broadcast   d  all zeros: none arrives, and "bridge fdb" does not list it
#
# Usage: bash bridge-bad-source.sh <h1> <s1> <s2> <h2>     passes on veth pairs as well
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

H1=${1:-}; S1=${2:-}; S2=${3:-}; H2=${4:-}
if [ $# != 4 ]; then echo "Usage: $0 <h1> <s1> <s2> <h2>"; echo "  Cable loops required: h1-s1 and s2-h2 (all outside any bridge)"; exit 2; fi
for cmd in ip bridge mausezahn tcpdump awk; do command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }; done
for p in "$@"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

N=20; BR=br_badsrc; W=$(mktemp -d)
BC=ff:ff:ff:ff:ff:ff UNKNOWN=02:00:00:00:5d:0e KNOWN=02:00:00:00:5d:02
PASS=0
FAIL=0
CAP=
V6=$(for p in "$@"; do echo "$p:$(cat "/proc/sys/net/ipv6/conf/$p/disable_ipv6" 2>/dev/null)"; done)

cleanup() {
	trap "" INT TERM
	[ -n "$CAP" ] && kill "$CAP" 2>/dev/null
	ip link del $BR 2>/dev/null
	for v in $V6; do echo "${v#*:}" 2>/dev/null >"/proc/sys/net/ipv6/conf/${v%:*}/disable_ipv6"; done
	rm -rf "$W"
}
trap cleanup EXIT
trap "exit 130" INT TERM

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then PASS=$((PASS + 1)); printf "PASS: %-44s  %s\n" "$1" "$3"; else FAIL=$((FAIL + 1)); printf "FAIL: %-44s  %s\n" "$1" "$3"; fi
}
colons "$(printf '42%.0s' {1..60})"
PAD=$HEX
send() {	# <source>
	local d
	for d in $BC $UNKNOWN $KNOWN; do
		mausezahn "$H1" -q -c $N "$d $1 88:b5 $PAD" >/dev/null 2>&1
	done
}
got() { grep -c "$1 > $2" "$W/cap"; }
judge() {	# <name> <source> <frames that should arrive of each kind>
	local b u k ok=1 l=0
	b=$(got "$2" $BC); u=$(got "$2" $UNKNOWN); k=$(got "$2" $KNOWN)
	[ "$b" = "$3" ] && [ "$u" = "$3" ] && [ "$k" = "$3" ] || ok=0
	if [ "$3" = 0 ]; then l=$(bridge fdb show br $BR | grep -v permanent | grep -c -i "^$2 "); [ "$l" = 0 ] || ok=0; fi
	check "$1" $ok "arrived: broadcast $b, unknown $u, known $k of $N$([ "$l" = 0 ] || echo ", and learnt")"
}

echo "# bridge-bad-source on $H1-$S1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
for p in "$@"; do echo 1 2>/dev/null >"/proc/sys/net/ipv6/conf/$p/disable_ipv6"; ip link set "$p" up; done
need_link "$@"
for f in 0 1; do
	ip link add $BR type bridge vlan_filtering $f mcast_snooping 0
	for p in "$S1" "$S2"; do ip link set "$p" master $BR; done
	ip link set $BR up
	sleep 0.2
	bridge fdb replace $KNOWN dev "$S2" master static || { echo "ABORT: no static entry"; exit 1; }
	: >"$W/err"
	tcpdump -i "$H2" -nne -l ether proto 0x88b5 >"$W/cap" 2>"$W/err" & CAP=$!
	need_cap "$W/err"
	rx=$(cat "/sys/class/net/$S1/statistics/rx_packets")
	for s in 01:00:5e:00:5d:01 $BC 00:00:00:00:00:00 02:00:00:00:5d:01; do send $s; done
	for _ in $(seq 1 20); do [ "$(got 02:00:00:00:5d:01 $KNOWN)" -ge $N ] && break; sleep 0.05; done
	cap_end $CAP "$W/err"; CAP=
	m=$((f + 1)); [ $f = 0 ] && t="no VLANs" || t="VLANs"
	judge "${m}a. ordinary source, $t" 02:00:00:00:5d:01 $N
	judge "${m}b. group address, $t" 01:00:5e:00:5d:01 0
	judge "${m}c. broadcast, $t" $BC 0
	judge "${m}d. all zeros, $t" 00:00:00:00:00:00 0
	for _ in $(seq 1 50); do	# the counters of a port in sysfs may be up to 3 s behind
		[ $(($(cat "/sys/class/net/$S1/statistics/rx_packets") - rx)) -ge $((N * 12)) ] && break
		sleep 0.1
	done
	rx=$(($(cat "/sys/class/net/$S1/statistics/rx_packets") - rx))
	[ $rx -ge $((N * 12)) ] || check "$m. all frames reached $S1" 0 "$rx of $((N * 12))"
	ip link del $BR
done

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
