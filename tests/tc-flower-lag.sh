#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does an offloaded tc flower rule on a member of a bond act on that member, and on no other?
#
# A switch may give frames from a bond the number of the bond instead of that of the port, and a rule on the port then
# matches nothing, or every member. A driver that cannot tell them apart has to refuse the rule, and a port that has rules
# already must not leave the bond half in the switch and half with the CPU. All rules have skip_sw, so only the switch can act.
#
# Runs ON the switch with three cable loops: R1 <-> P1 and R2 <-> P2 (the bond) and R3 <-> P3. The same frames go into
# both members, to three addresses X, Y and Z, and are counted at P3.
#   1  no rules                                    2  drop X on R1
#   3  and drop Y on R2                            4  R1 loses its link and gets it back
#   5  R1 leaves the bond, a port of the bridge by itself
#   6  R1 joins again with its rule: refused, as R2 is in hardware, or the rule acts on R1 only
#      where the driver refuses rules on a member, R1 gets its rule in 5, and 2 to 4 are left out
#   7  a rule on the bond itself: refused, or it acts on both members        8  all deleted
#   9  a rule on R2 with a MAC and an IPv4 address: refused, or it acts on R2 only. A switch may have the real port in some
#      rules only: RTL838x has no room for it next to these two keys
#   10 R2 leaves the bond, gets that rule and joins again: refused, as R1 is in hardware, or the rule acts on R2 only. That
#      the driver keeps R1 in hardware and R2 in software does not show here, look for "Offloading not supported"
#   11 R2 joins the empty bond first, then R1: refused, or both in the switch, or both with the CPU. "ip" prints a warning for a
#      port that the driver leaves to the CPU
#   12 a rule on R2 for an IPv6 destination, 13 for an IPv6 source and destination: refused, or it acts on R2 only
#
# Usage: bash tc-flower-lag.sh <r1> <p1> <r2> <p2> <r3> <p3>
#   NOHW=1: rules without skip_sw (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}; R3=${5:-}; P3=${6:-}
if [ -z "$P3" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2> <r3> <p3>"
	echo "  Cable loops required: r1-p1, r2-p2 and r3-p3 (all 6 outside any bridge)"
	exit 2
fi
for cmd in ip bridge tc awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$R1" "$P1" "$R2" "$P2" "$R3" "$P3"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge or a bond"; exit 1; }
done

BR=br_tcl
BOND=lag_tcl
N=5
SW=skip_sw; [ -n "${NOHW:-}" ] && SW=
PASS=0
FAIL=0
T=$(mktemp -d); TD=
X=198.51.100.1; Y=198.51.100.2; Z=198.51.100.3
M3=02:00:00:00:0e:03

cleanup() {
	trap "" INT TERM
	[ -n "$TD" ] && kill "$TD" 2>/dev/null
	for p in "$R1" "$R2" $BOND; do tc qdisc del dev "$p" clsact 2>/dev/null; done
	for n in tcl_tx tcl_rx; do ip netns del $n 2>/dev/null; done
	netns_wait "$P1" "$P2" "$P3"
	for p in "$R1" "$R2" "$R3"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BOND 2>/dev/null; ip link del $BR 2>/dev/null
	for p in "$R1" "$R2"; do ip link set "$p" up 2>/dev/null; done	# a bond leaves its members down
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

wait_link() { need_link "$R1" "$R2" "$R3" "tcl_tx:$P1" "tcl_tx:$P2" "tcl_rx:$P3"; bond_ready $BOND; }
# <name> <want> [6]: N frames to each of X, Y and Z into both members, or to 2001:db8:5::1 to 3. <want> and what is found:
# the copies of each at P3, those into R1 first
probe() {
	local got i d a s=192.0.2. to="$X $Y $Z" v6=
	[ -z "${3:-}" ] || { s=2001:db8:4:: to="2001:db8:5::1 2001:db8:5::2 2001:db8:5::3" v6=-6; }
	: >"$T/caperr"	# the last one says "listening" as well
	ip netns exec tcl_rx tcpdump -l -nn -i "$P3" -Q in "udp and dst port 9" >"$T/cap" 2>"$T/caperr" & TD=$!
	cap_wait "$T/caperr"
	for i in 1 2; do
		d=$P1; [ $i = 2 ] && d=$P2
		for a in $to; do
			# shellcheck disable=SC2086
			ip netns exec tcl_tx mausezahn "$d" $v6 -q -c $N -d 5m -a 02:00:00:00:0e:0$i -b $M3 -A $s$i -B $a \
				-t udp "sp=2000,dp=9" >/dev/null 2>&1 || { echo "ABORT: mausezahn failed on $d"; exit 1; }
		done
	done
	cap_end "$TD" "$T/caperr"; TD=
	got=$(for i in 1 2; do for a in $to; do grep -c "$s$i.2000 > $a.9:" "$T/cap"; done; done | tr '\n' ' ')
	got=$(echo "$got" | awk '{print $1, $2, $3, "/", $4, $5, $6}')
	if [ "$got" = "$2" ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "$1" "$got"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "$1" "$got (want $2)"
	fi
}
drop() {	# <device> <address> [<MAC>]
	# shellcheck disable=SC2086
	tc filter add dev "$1" ingress pref 1 handle 1 protocol ip flower $SW ${3:+dst_mac "$3"} dst_ip "$2" action drop 2>"$T/err"
}

echo "# tc-flower-lag on $R1-$P1 / $R2-$P2 / $R3-$P3 ($(uname -r), $(date '+%F %T')), copies of X Y Z into $R1 / $R2"
tc qdisc add dev "$R1" clsact || { echo "ABORT: no clsact (kmod-sched)"; exit 1; }
drop "$R1" $X || { echo "SKIP: the driver takes no flower rule: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"; exit 0; }
tc qdisc del dev "$R1" clsact
for p in "$R1" "$R2"; do ip link set "$p" down; done	# a bond takes only ports that are down
ip link add $BOND type bond mode balance-xor miimon 100 xmit_hash_policy layer2+3 ||
	{ echo "ABORT: cannot create a bond (kmod-bonding)"; exit 1; }
for p in "$R1" "$R2"; do ip link set "$p" master $BOND || { echo "ABORT: $p does not join the bond"; exit 1; }; done
ip link add $BR type bridge vlan_filtering 1 mcast_snooping 0
ip link set $BOND master $BR; ip link set "$R3" master $BR
for p in "$R1" "$R2" "$R3" $BOND $BR; do ip link set "$p" up; done
ip netns add tcl_tx; ip netns add tcl_rx
for n in tcl_tx tcl_rx; do
	ip netns exec $n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
done
for p in "$P1" "$P2"; do ip link set "$p" netns tcl_tx; ip -n tcl_tx link set "$p" up; done
ip link set "$P3" netns tcl_rx; ip -n tcl_rx link set "$P3" up
wait_link
bridge fdb add $M3 dev "$R3" master static vlan 1
for p in "$R1" "$R2"; do tc qdisc add dev "$p" clsact || { echo "ABORT: no clsact (kmod-sched)"; exit 1; }; done

probe "1. no rules" "$N $N $N / $N $N $N"
[ $FAIL = 0 ] || { echo "SUMMARY: PASS=$PASS FAIL=$FAIL"; exit 1; }
INTO2="$N 0 $N"
if drop "$R1" $X; then
	probe "2. X dropped on $R1" "0 $N $N / $N $N $N"
	drop "$R2" $Y || echo "NOTE: 3. no rule on $R2: $(head -1 "$T/err" | cut -c1-90)"
	probe "3. and Y dropped on $R2" "0 $N $N / $INTO2"

	ip -n tcl_tx link set "$P1" down
	for _ in $(seq 1 30); do [ "$(grep -c "MII Status: up" /proc/net/bonding/$BOND)" -le 2 ] && break; sleep 0.1; done; sleep 0.2
	ip -n tcl_tx link set "$P1" up; wait_link
	probe "4. $R1 lost its link and has it back" "0 $N $N / $INTO2"
else
	echo "NOTE: 2. to 4. no rule on a member of a bond: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"
	INTO2="$N $N $N"
fi

ip link set "$R1" nomaster; ip link set "$R1" master $BR; ip link set "$R1" up; wait_link
[ "$INTO2" = "$N 0 $N" ] || drop "$R1" $X || { echo "ABORT: no rule on $R1 outside the bond: $(head -1 "$T/err" | cut -c1-90)"; exit 1; }
probe "5. $R1 left the bond" "0 $N $N / $INTO2"

ip link set "$R1" nomaster; ip link set "$R1" down
X1=0
if ip link set "$R1" master $BOND 2>"$T/err"; then
	ip link set "$R1" up; wait_link
	probe "6. $R1 joined again" "0 $N $N / $INTO2"
else
	PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "6. $R1 may not join $R2 with that rule" "$(head -1 "$T/err" | cut -c1-90)"
	tc filter del dev "$R1" ingress 2>/dev/null; X1=$N
	ip link set "$R1" master $BOND || { echo "ABORT: $R1 does not join the bond without a rule either"; exit 1; }
	ip link set "$R1" up; wait_link
fi

if tc qdisc add dev $BOND clsact 2>"$T/err" && drop $BOND $Z; then
	probe "7. Z dropped on the bond" "$X1 $N 0 / ${INTO2% *} 0"
	tc qdisc del dev $BOND clsact
else
	echo "NOTE: 7. no rule on the bond itself: $(head -1 "$T/err" | cut -c1-90)"
fi

for p in "$R1" "$R2"; do tc filter del dev "$p" ingress 2>/dev/null; done
probe "8. all deleted" "$N $N $N / $N $N $N"

WANT="$N $N $N / 0 $N $N"
if drop "$R2" $X $M3; then
	probe "9. X dropped on $R2 by MAC and address" "$WANT"
else
	echo "NOTE: 9. no rule with a MAC and an IPv4 address on $R2: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"
fi
tc filter del dev "$R2" ingress 2>/dev/null
ip link set "$R2" nomaster; ip link set "$R2" down
drop "$R2" $X $M3 || { echo "ABORT: no rule on $R2 outside the bond: $(head -1 "$T/err" | cut -c1-90)"; exit 1; }
if ip link set "$R2" master $BOND 2>"$T/err"; then
	ip link set "$R2" up; wait_link
	probe "10. $R2 joined again with that rule" "$WANT"
	ip link set "$R2" nomaster; ip link set "$R2" down
else
	PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "10. $R2 may not join $R1 with that rule" "$(head -1 "$T/err" | cut -c1-90)"
fi

ip link set "$R1" nomaster; ip link set "$R1" down
: >"$T/r2"
if ! ip link set "$R2" master $BOND 2>"$T/err"; then
	PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "11. $R2 may not join the empty bond with that rule" "$(head -1 "$T/err" | cut -c1-90)"
	tc filter del dev "$R2" ingress 2>/dev/null
	ip link set "$R2" master $BOND || { echo "ABORT: $R2 does not join the empty bond without a rule either"; exit 1; }
else
	echo "$R2" >"$T/r2"; cp "$T/err" "$T/err2"
fi
ip link set "$R1" master $BOND 2>"$T/err" || { echo "ABORT: $R1 does not join the bond, $R2 first"; exit 1; }
for p in "$R1" "$R2"; do ip link set "$p" up; done; wait_link
if [ -s "$T/r2" ]; then
	if [ "$(grep -l Warning "$T/err" "$T/err2" | wc -l)" -eq 1 ]; then
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "11. $R2 joined first, with that rule, then $R1" "one of them is in the switch, the other is not"
	else
		probe "11. $R2 joined first, with that rule, then $R1" "$WANT"
	fi
fi

tc filter del dev "$R2" ingress 2>/dev/null
for c in 12 13; do
	src= name="an IPv6 destination"
	[ $c = 12 ] || src="src_ip 2001:db8:4::2" name="an IPv6 source and destination"
	# shellcheck disable=SC2086
	if tc filter add dev "$R2" ingress pref 1 handle 1 protocol ipv6 flower $SW $src dst_ip 2001:db8:5::1 action drop 2>"$T/err"; then
		probe "$c. $name dropped on $R2" "$WANT" 6
	else
		echo "NOTE: $c. no rule for $name on $R2: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"
	fi
	tc filter del dev "$R2" ingress 2>/dev/null
done

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
