#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does "action mirred egress redirect" of a flower rule bring a frame to the other port, wherever the two ports are?
#
# For Linux the target of a redirect is just a device: the frame leaves through it once and unchanged, whether the ports
# share a bridge, a VLAN or nothing at all. A switch may apply port isolation and VLAN membership to a redirected frame too
# and drop it. A driver that takes such a rule loses the traffic. The rules here carry skip_sw: to refuse one is a fair
# answer and passes, to take it and not to deliver is not. The same for a copy ("mirror") where the bridge itself brings
# nothing to the target. If the driver takes none of them there is nothing to judge, and they are listed as SKIP.
# "Unchanged" includes the VLAN tag, also where the target sends that VLAN in another way, or changes how after the rule was
# made. 3c to 3e, 4h, 4i and 7 change the bridge while the rule stands, 3e with frames on their way.
# 9a to 9d do the same with a bond: whether a port may get redirected frames can change when it joins one.
# 3f and 3g use a rule for an IPv6 address after such a change. It may take two entries, one of them for the port: a driver
# that writes only half of it again redirects the frames of all ports, here those that come in through the target itself.
# 8 is about congestion: bursts to a port with 10 Mbit/s, which a switch buffers when it forwards. RTL838x makes no copies
# while a queue of the target is above its threshold: a rule that drops and mirrors lost a third of a burst that way. 8b is for
# ports where a driver may have no other way, with fewer frames in the queue: 24 need 144 pages of 256 bytes there.
# 1d has no skip_sw. Between ports in no bridge the CPU gets the frames of a promiscuous port, so a rule the driver refuses
# still has to work. Behind a bridge port that is different: Linux does not see what the switch forwards.
#
# Runs ON the switch with two cable loops: H1 <-> S1 and S2 <-> H2, the hosts in namespaces. The rule is on S1, its target
# is S2. In a bridge the destination of the frames is a static entry on S1, so without the rule they go nowhere.
#
# Usage: bash tc-redirect.sh <h1> <s1> <s2> <h2>
#   NOHW=1: rules with skip_hw (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

H1=${1:-}; S1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$H2" ]; then
	echo "Usage: $0 <h1> <s1> <s2> <h2>"
	echo "  Cable loops required: h1-s1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
for cmd in ip bridge tc awk tcpdump mausezahn ethtool; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$H1" "$S1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_tcr; BOND=bo_tcr
M=02:00:00:00:0d:0d	# where the frames want to go
SKIP=skip_sw; [ -n "${NOHW:-}" ] && SKIP=skip_hw
T=$(mktemp -d); TD=; TD1=
ID=0
PAD=128	# hex digits behind the number of a frame
L3=	# what a frame has between its addresses and its number
: >"$T/expect"

cleanup() {
	trap "" INT TERM
	for p in $TD $TD1; do kill "$p" 2>/dev/null; done
	tc qdisc del dev "$S1" clsact 2>/dev/null
	for n in 1 2; do ip netns del tcr_$n 2>/dev/null; done
	netns_wait "$H1" "$H2"
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BOND 2>/dev/null
	ip link del $BR 2>/dev/null
	link_restore "$H1" "$S1" "$S2" "$H2"
	ip link set "$S1" promisc off 2>/dev/null
	rm -rf "${T:?}"
}
link_save "$H1" "$S1" "$S2" "$H2"
trap cleanup EXIT
trap "exit 130" INT TERM

# <VLAN tag or -> <copies at the other host> [<frames> [<mausezahn options>]]: one frame out of H1, or several alike. FROM=2: out of H2
frame() {
	local tag=$1 want=$2 n=${3:-1} hex from=$H1
	[ "${FROM:-1}" = 1 ] || from=$H2
	shift 2; [ $# = 0 ] || shift
	[ "$tag" = - ] && tag= || tag=8100$(printf %04x "$tag")
	ID=$((ID + 1))
	# long enough that nobody pads it
	hex=${M//:/}0200000c0c01${tag}${L3}88b5f10e5b5b$(printf %04x $ID)$(printf "%0${PAD}d" 0)
	colons "$hex"
	ip netns exec "tcr_${FROM:-1}" mausezahn "$from" -q -c "$n" "$@" "$HEX" >/dev/null 2>&1 ||
		{ echo "ABORT: mausezahn failed"; exit 1; }
	echo "$(printf %04x $ID);$CASE;$want;${hex:0:400}" >>"$T/expect"	# as much as the capture holds
}
rule() {	# <redirect|mirror>: 1 if the driver refuses it
	tc filter del dev "$S1" ingress pref 1 2>/dev/null
	# shellcheck disable=SC2086
	tc filter add dev "$S1" ingress pref 1 protocol all flower $SKIP dst_mac $M action mirred egress "$1" dev "$S2" 2>"$T/err"
}
# <name> <tag> [<redirect|mirror|keep>]: three frames with the rule. "keep": the rule that is there already
try() {
	if [ "${3:-redirect}" != keep ] && ! rule "${3:-redirect}"; then
		echo "-;$1  refused, $(grep -v '^We have an error' "$T/err" | head -1 | sed 's/;/,/g' | cut -c1-60);0;" >>"$T/expect"
		return
	fi
	CASE="$1, $(tc filter show dev "$S1" ingress 2>/dev/null | grep -qw in_hw && echo "by the switch" || echo "in software")"
	frame "$2" 1; frame "$2" 1; frame "$2" 1
	sleep 0.15	# what was sent has to be through
}
isolated() { bridge link set dev "$S1" isolated "$1"; bridge link set dev "$S2" isolated "$1"; }
us() { local t=$EPOCHREALTIME; echo "${t/[.,]/}"; }
# Note how many full frames the CPU sends per second, then set S2 and H2 to 10 Mbit/s
slow() {
	local t x p one=99999999 all=99999999
	PAD=2960
	CASE="8. 201 frames at full speed"
	# 200 frames take 0.1 s, so whatever else runs meanwhile counts a lot. It can only make them slower: the shortest of three
	for _ in 1 2 3; do
		t=$(us); frame - 1; x=$(($(us) - t)); [ $x -ge $one ] || one=$x
		t=$(us); frame - 200 200; x=$(($(us) - t)); [ $x -ge $all ] || all=$x
	done
	[ $all -gt $one ] && RATE=$((200000000 / (all - one))) || RATE=0
	for p in "$S1" "$S2"; do ethtool -A "$p" autoneg off rx off tx off 2>/dev/null; done
	ip netns exec tcr_1 ethtool -A "$H1" autoneg off rx off tx off 2>/dev/null
	ip netns exec tcr_2 ethtool -A "$H2" autoneg off rx off tx off 2>/dev/null
	if ! ethtool -s "$S2" speed 10 duplex full autoneg off 2>/dev/null ||
		! ip netns exec tcr_2 ethtool -s "$H2" speed 10 duplex full autoneg off 2>/dev/null; then
		echo "NOTE: 8. bursts: left out, $S2 cannot be set to 10 Mbit/s"
		return 1
	fi
	sleep 0.5
	# No ABORT here: the verdicts of the cases before come from the capture, at the end
	linked "$S1" "$S2" "tcr_1:$H1" "tcr_2:$H2" || { echo "NOTE: 8. bursts: left out, no link at 10 Mbit/s"; return 1; }
	if [ "$(cat "/sys/class/net/$S2/speed")" != 10 ]; then echo "NOTE: 8. bursts: left out, $S2 is not at 10 Mbit/s"; return 1; fi
	if [ $RATE -lt 940 ]; then echo "NOTE: 8. bursts: left out, the CPU sends only $RATE frames/s, too few to fill a queue"; return 1; fi
	echo "# bursts at $RATE frames/s"
}
# So many frames that <queued> of them wait at S2 in the end: 813 leave per second meanwhile
burst() {	# <name> <queued>
	local n=$(($2 * RATE / (RATE - 813)))
	CASE="$1, a burst to 10 Mbit/s"
	frame - $n $n
	sleep 2
}
join() {	# <port> ...
	local p
	for p in "$@"; do ip link set "$p" master $BR; ip link set "$p" up; done
	case " $* " in *" $S1 "*) bridge fdb replace $M dev "$S1" master static; bridge fdb replace $M dev "$S1" master static vlan 100 2>/dev/null ;; esac
	for p in "$@"; do
		for _ in $(seq 1 20); do bridge link show dev "$p" | grep -q "state forwarding" && break; sleep 0.1; done
	done
	sleep 0.1
}
into_bond() {
	ip link set "$1" nomaster; ip link set "$1" down
	ip link set "$1" master $BOND && ip link set "$1" up && ip link set $BOND up || { echo "ABORT: $1 not in the bond"; exit 1; }
	linked "$S1" "$S2" "tcr_1:$H1" "tcr_2:$H2" || { echo "ABORT: no link in the bond"; exit 1; }
	join $BOND
	[ "$1" != "$S1" ] || bridge fdb replace $M dev $BOND master static	# or the bridge floods the frame to the target
	sleep 0.5	# miimon
}
out_of_bond() {
	ip link set $BOND nomaster; ip link set "$1" nomaster; join "$1"
	linked "$S1" "$S2" "tcr_1:$H1" "tcr_2:$H2" || { echo "ABORT: no link after the bond"; exit 1; }
}
new_bridge() {	# <vlan_filtering>
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	ip link add $BR type bridge vlan_filtering "$1" mcast_snooping 0; ip link set $BR up
}

echo "# tc-redirect on $H1-$S1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
for x in "1 $H1" "2 $H2"; do
	n=${x%% *}; d=${x#* }
	ip netns add tcr_$n; ip link set "$d" netns tcr_$n
	ip netns exec tcr_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n tcr_$n link set "$d" up
done
for p in "$S1" "$S2"; do ip link set "$p" up; done
need_link "$S1" "$S2" "tcr_1:$H1" "tcr_2:$H2"
tc qdisc add dev "$S1" clsact || { echo "ABORT: no clsact (kmod-sched)"; exit 1; }
ip netns exec tcr_2 tcpdump -i "$H2" -Q in -s 200 -w "$T/cap" 2>"$T/caperr" & TD=$!
need_cap "$T/caperr"

CASE="0. no rule, no bridge (control)"
frame - 0
try "1a. two ports in no bridge" -
try "1b. the same with a VLAN tag" 100
try "1c. a copy" - mirror
SW=$SKIP; [ -n "${NOHW:-}" ] || SKIP=
ip link set "$S1" promisc on; sleep 0.4
try "1d. whoever does it" -
ip link set "$S1" promisc off; SKIP=$SW

new_bridge 0; join "$S1" "$S2"
tc filter del dev "$S1" ingress pref 1 2>/dev/null
CASE="0. no rule, one bridge (control)"
frame - 0
try "2a. one bridge without VLANs" -
try "2b. the same with a VLAN tag" 100
if bridge link set dev "$S2" state 4 2>/dev/null; then	# 4: blocking
	try "2c. the target is blocked, as STP does it" -
	bridge link set dev "$S2" state 3
	# tc comes before the bridge: neither the state of the port nor its VLANs (4j, 4k) keep a frame from the rule
	bridge link set dev "$S1" state 4
	try "2d. the port with the rule is blocked" -
	try "2e. the port with the rule is blocked, a copy" - mirror
	bridge link set dev "$S1" state 3
fi
isolated on
try "3a. both isolated" -
try "3b. both isolated, a copy" - mirror
isolated off
if rule redirect; then
	isolated on
	try "3c. isolated after the rule was made" - keep
	isolated off
	try "3d. and no longer" - keep
	CASE="3e. a stream while that changes"
	frame - 300 300 -d 5msec & P=$!
	sleep 0.4; for _ in 1 2 3; do isolated on; sleep 0.2; isolated off; sleep 0.2; done
	wait $P || exit 1
	ID=$((ID + 1)); sleep 0.4	# the number was used in the background
fi
tc filter del dev "$S1" ingress pref 1 2>/dev/null
# shellcheck disable=SC2086
if tc filter add dev "$S1" ingress pref 1 protocol ipv6 flower $SKIP dst_ip 2001:db8:5::1 \
	action mirred egress redirect dev "$S2" 2>"$T/err"; then
	isolated on; sleep 0.2; isolated off; sleep 0.2
	# IPv6 and UDP headers for the 8 bytes up to the number and the padding
	L3=86dd60000000$(printf %04x $((16 + PAD / 2)))114020010db800040000000000000000000120010db8000500000000000000000001
	L3=${L3}07d00009$(printf %04x $((16 + PAD / 2)))0000
	try "3f. a rule for an IPv6 address after that" - keep
	CASE="3g. that address into the other port goes its own way"
	ip netns exec tcr_1 tcpdump -i "$H1" -Q in -s 200 -w "$T/cap1" 2>"$T/cap1err" & TD1=$!
	need_cap "$T/cap1err"
	FROM=2 frame - 1; FROM=2 frame - 1; FROM=2 frame - 1
	cap_end -w "$TD1" "$T/cap1err"; TD1=
	L3=
else
	echo "NOTE: 3f. 3g. no redirect for an IPv6 address: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"
fi

new_bridge 1; join "$S1" "$S2"
try "4a. one bridge with VLANs" -
try "4g. with the tag of the untagged VLAN" 1
try "4j. a VLAN neither port is in" 200
try "4k. a VLAN neither port is in, a copy" 200 mirror
bridge vlan add dev "$S1" vid 100
bridge fdb replace $M dev "$S1" master static vlan 100
try "4b. a VLAN the target is not in" 100
try "4c. a VLAN the target is not in, a copy" 100 mirror
bridge vlan add dev "$S2" vid 100
try "4d. a VLAN both have with a tag" 100
if rule redirect; then
	bridge vlan add dev "$S2" vid 100 untagged
	try "4h. without a tag on the target since the rule was made" 100 keep
	ip link set $BR type bridge vlan_filtering 0; sleep 0.3
	try "4i. no VLAN filtering any more" 100 keep
	ip link set $BR type bridge vlan_filtering 1; sleep 0.3
fi
bridge vlan add dev "$S2" vid 100 untagged
try "4e. a VLAN the target has without a tag" 100
bridge vlan add dev "$S2" vid 1	# no PVID and with a tag
try "4f. untagged, the target has the VLAN with a tag" -

new_bridge 1; join "$S1"
try "5a. the target is in no bridge" -
try "5b. the target is in no bridge, a copy" - mirror
new_bridge 1; join "$S2"
try "6. only the target is in a bridge" -
new_bridge 0; join "$S1" "$S2"
if rule redirect; then
	ip link set "$S1" nomaster; sleep 0.3
	try "7. the port left the bridge after the rule was made" - keep
	join "$S1"
	try "7a. and joined it again" - keep
fi
# A bond takes a port only while that is down and in no bridge. One member: whatever a driver does with the frame, it has one way
new_bridge 0; join "$S1" "$S2"
if rule redirect && ip link add $BOND type bond mode balance-xor miimon 100 2>/dev/null; then
	into_bond "$S2"; try "9a. the target joined a bond after the rule was made" - keep
	out_of_bond "$S2"; try "9b. and left it again" - keep
	into_bond "$S1"; try "9c. the port itself joined a bond" - keep
	out_of_bond "$S1"; try "9d. and left it again" - keep
	ip link del $BOND
else
	echo "NOTE: 9. bond: left out, no rule or no kmod-bonding"
fi
new_bridge 0; join "$S1" "$S2"
if rule redirect && slow; then
	burst "8a. a burst" 60
	isolated on
	burst "8b. both isolated" 24
	isolated off
fi

cap_end -w "$TD" "$T/caperr"; TD=
for c in "$T/cap" "$T/cap1"; do [ ! -s "$c" ] || tcpdump -nn -xx -r "$c" 2>/dev/null; done | awk '
	/^[ \t]+0x/ { sub(/^[ \t]+0x[0-9a-f]+:/, ""); gsub(/[ \t]/, ""); h = h $0; next }
	{ if (h != "") print h; h = "" }
	END { if (h != "") print h }' >"$T/seen"
awk -F';' -v seen="$T/seen" -v nohw="${NOHW:-}" '
	BEGIN {
		while ((getline line < seen) > 0) {
			if (!match(line, /88b5f10e5b5b..../)) continue
			id = substr(line, RSTART + 12, 4); got[id]++; bytes[id] = line
		}
	}
	{
		if (!($2 in n)) order[++cases] = $2
		n[$2]++
		if ($1 == "-") next
		g = got[$1] + 0
		if (g != $3) bad[$2] = bad[$2] sprintf(" %d instead of %d", g, $3)
		else if (g && bytes[$1] != $4) bad[$2] = bad[$2] " changed: " substr(bytes[$1], 25, 12)
	}
	END {
		for (i = 1; i <= cases; i++) if (order[i] ~ /, by the switch$/) taken = 1
		for (i = 1; i <= cases; i++) {
			c = order[i]
			if (c in bad) { f++; printf "FAIL: %-66s %s\n", c, bad[c] }
			else if (c ~ /  refused, / && !taken && nohw == "") printf "SKIP: %s\n", c
			else if (c ~ /  refused, /) { p++; printf "PASS: %s\n", c }
			else { p++; printf "PASS: %-66s  %d frames\n", c, n[c] }
		}
		printf "SUMMARY: PASS=%d FAIL=%d\n", p, f
		exit f > 0
	}' "$T/expect"
