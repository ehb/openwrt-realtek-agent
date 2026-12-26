#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does a bridge port with "hairpin on" send a frame back out of the port it came in on, once, and only then?
#
# Two stations behind one port need that when they cannot reach each other on their own: the clients of an access point that
# isolates them, or macvlan devices in vepa mode. In Linux it holds for known addresses and for everything that is flooded,
# as far as the flood flags of the port let it out, and an isolated port gets nothing back. A switch drops such frames
# unless it is told otherwise, and Linux does not see that it does. So the driver has to do the same or refuse the flag.
#
# Runs ON the switch with two cable loops: S1 <-> H1 and S2 <-> H2. S1 and S2 are in the bridge. H1 plays the stations A and
# B, H2 the station C, each in a namespace. Every frame has a number and is counted at both ends.
#   1  a bridge without VLANs      2  with VLANs, untagged      3  with VLANs, tagged
#      each: off, on, on without flooding, on but isolated, off again, and after S1 left the bridge
#   4  a multicast group with a member behind S1 only
#   5  a LAG that is switched on in the bridge, and one that has the flag before S1 joins (needs bonding). 5b loses the broadcast
#      of the other host up to Linux 7.x: the bridge takes the LAG for offloaded after its last switch port has left
#
# Usage: bash bridge-hairpin.sh <s1> <h1> <s2> <h2>
#   NOHW=1: do not say when the CPU sent the frames back (veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

S1=${1:-}; H1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$H2" ]; then
	echo "Usage: $0 <s1> <h1> <s2> <h2>"
	echo "  Cable loops required: s1-h1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
for cmd in ip bridge awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$S1" "$H1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p has a master already"; exit 1; }
done

BR=br_hp; BOND=bond_hp
A=02:00:00:00:4a:0a; B=02:00:00:00:4a:0b; C=02:00:00:00:4a:0c
NOBODY=02:00:00:00:4a:ff; ALL=ff:ff:ff:ff:ff:ff; GROUP=01:00:5e:01:02:03
VID=100
ID=0; CASE=
T=$(mktemp -d); TDS=
: >"$T/expect"

cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	for n in 1 2; do ip netns del hp_$n 2>/dev/null; done
	netns_wait "$H1" "$H2"
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BOND 2>/dev/null; ip link del $BR 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

# <from host> <to> <from> <tag or -> <copies at H1> <copies at H2>: three frames, long enough that nobody pads them
send() {
	local d=$H1 tag= hex
	[ "$1" = 2 ] && d=$H2
	[ "$4" = - ] || tag=8100$(printf %04x "$4")
	for _ in 1 2 3; do
		ID=$((ID + 1))
		if [ "$2" = $GROUP ]; then	# the bridge looks at groups of IP only: UDP to 239.1.2.3
			hex=080045000054000000000811ab880a0c0c01ef01020304d204d200400000
		else
			hex=88b5
		fi
		hex=${2//:/}${3//:/}$tag${hex}f10e4a4a$(printf %04x $ID)$(printf "%0100d" 0)
		ip netns exec "hp_$1" mausezahn "$d" -q -c 1 "$(echo "$hex" | sed 's/../&:/g; s/:$//')" >/dev/null 2>"$T/err" ||
			{ echo "ABORT: not sent: $(head -1 "$T/err")"; exit 1; }
		echo "$(printf %04x $ID);$CASE;$5;$6;$hex" >>"$T/expect"
	done
}
settle() { sleep 0.4; }	# what was sent has to be through before something changes
flag() {	# <port> <flag> <on or off>
	settle
	bridge link set dev "$1" "$2" "$3" 2>"$T/err" && return
	return 1
}
must() { flag "$@" || { echo "ABORT: $1 does not take \"$2 $3\": $(head -1 "$T/err")"; exit 1; }; }
new_bridge() {	# <vlan_filtering>
	settle
	for p in "$S1" "$S2"; do ip link set "$p" nomaster; done
	ip link del $BR 2>/dev/null
	ip link add $BR type bridge vlan_filtering "$1" mcast_snooping 0
	ip link set $BR up
}
# <port>: until the bridge forwards on it (a LAG only once it uses its member), then time for the driver
forwarding() {
	for _ in $(seq 1 100); do
		[ "$(cat "/sys/class/net/$1/brport/state" 2>/dev/null)" = 3 ] && break
		sleep 0.1
	done
	sleep 0.5
}
join() {	# <port> ...
	local p
	for p in "$@"; do ip link set "$p" master $BR || { echo "ABORT: $p does not join the bridge"; exit 1; }; done
	for p in "$@"; do forwarding "$p"; done
}
learn() { send 1 $ALL $A "$1" "$2" 1; send 1 $ALL $B "$1" "$2" 1; send 2 $ALL $C "$1" 1 0; settle; }	# <tag> <copies back>

suite() {	# <number and name> <vlan_filtering> <tag or ->
	new_bridge "$2"; join "$S1" "$S2"
	if [ "$3" != - ]; then for p in "$S1" "$S2"; do bridge vlan add dev "$p" vid "$3"; done; fi

	CASE="$1, off"
	learn "$3" 0
	send 1 $A $B "$3" 0 0; send 1 $NOBODY $B "$3" 0 1; send 1 $GROUP $B "$3" 0 1; send 1 $C $B "$3" 0 1

	if ! flag "$S1" hairpin on; then
		echo "SKIP: $1: the driver refuses \"hairpin on\": $(head -1 "$T/err")"
		case $1 in 1.*) exit 0 ;; esac
		return	# the verdicts of the suites before come at the end
	fi
	CASE="$1, on: to a station behind the same port"
	send 1 $A $B "$3" 1 0; send 1 $B $A "$3" 1 0
	CASE="$1, on: unknown address"
	send 1 $NOBODY $B "$3" 1 1
	CASE="$1, on: broadcast"
	send 1 $ALL $B "$3" 1 1
	CASE="$1, on: multicast"
	send 1 $GROUP $B "$3" 1 1
	CASE="$1, on: to and from the other port"
	send 1 $C $B "$3" 0 1; send 2 $A $C "$3" 1 0; send 2 $ALL $C "$3" 1 0

	if flag "$S1" flood off; then
		CASE="$1, on without flooding"
		send 1 $NOBODY $B "$3" 0 1; send 1 $A $B "$3" 1 0
		must "$S1" flood on
	fi
	if flag "$S1" isolated on; then
		CASE="$1, on but isolated"
		send 1 $A $B "$3" 0 0; send 1 $ALL $B "$3" 0 1
		must "$S1" isolated off
		CASE="$1, on and no longer isolated"
		send 1 $A $B "$3" 1 0; send 1 $ALL $B "$3" 1 1
	fi

	must "$S1" hairpin off
	CASE="$1, off again"
	send 1 $A $B "$3" 0 0; send 1 $ALL $B "$3" 0 1

	must "$S1" hairpin on; ip link set "$S1" nomaster; sleep 0.5
	CASE="$1, on, then out of the bridge"
	send 1 $ALL $B "$3" 0 0; settle
	join "$S1"
	[ "$3" = - ] || bridge vlan add dev "$S1" vid "$3"
	CASE="$1, back in the bridge, off"
	learn "$3" 0; send 1 $A $B "$3" 0 0
}

echo "# bridge-hairpin on $S1-$H1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
for x in "1 $H1" "2 $H2"; do
	n=${x%% *}; d=${x#* }
	ip netns add hp_$n; ip link set "$d" netns hp_$n
	ip netns exec hp_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n hp_$n link set "$d" up
done
for p in "$S1" "$S2"; do ip link set "$p" up; done
need_link "$S1" "$S2" "hp_1:$H1" "hp_2:$H2"
for n in h1 h2 cpu; do : >"$T/$n.err"; done
ip netns exec hp_1 tcpdump -U -i "$H1" -Q in -s 200 -w "$T/h1" 2>"$T/h1.err" & TDS="$TDS $!"
ip netns exec hp_2 tcpdump -U -i "$H2" -Q in -s 200 -w "$T/h2" 2>"$T/h2.err" & TDS="$TDS $!"
tcpdump -U -p -i "$S1" -Q out -s 200 -w "$T/cpu" 2>"$T/cpu.err" & TDS="$TDS $!"
for n in h1 h2 cpu; do
	cap_wait "$T/$n.err" || { echo "ABORT: no capture: $(head -1 "$T/$n.err")"; exit 1; }
done

suite "1. no VLANs" 0 -
suite "2. VLANs, untagged" 1 -
suite "3. VLANs, tagged" 1 $VID

new_bridge 0; join "$S1" "$S2"
CASE="4. a group with a member behind the same port"
# Groups count only once a querier has been there for the time of a response
if ip link set $BR type bridge mcast_query_response_interval 100 2>/dev/null &&
	ip link set $BR type bridge mcast_snooping 1 mcast_querier 1 2>/dev/null && sleep 1.5 &&
	bridge mdb add dev $BR port "$S1" grp 239.1.2.3 permanent 2>/dev/null; then
	send 1 $GROUP $B - 0 0
	must "$S1" hairpin on
	CASE="$CASE, on"
	send 1 $GROUP $B - 1 0
else
	echo "NOTE: no case 4, the bridge takes no static group"
fi

new_bridge 0; join "$S2"
if ip link add $BOND type bond mode balance-xor miimon 100 2>/dev/null; then
	ip link set $BOND up; ip link set "$S1" down; ip link set "$S1" master $BOND; ip link set "$S1" up
	need_link "$S1" "hp_1:$H1"
	# that the switch has made the LAG ready cannot be seen
	join $BOND; sleep 1.5
	if flag $BOND hairpin on; then
		CASE="5a. a LAG, on"; n=1
	else
		CASE="5a. a LAG, refused"; n=0
	fi
	learn - $n; send 1 $A $B - $n 0; send 1 $ALL $B - $n 1
	settle; ip link set "$S1" nomaster; sleep 1
	if flag $BOND hairpin on; then
		ip link set "$S1" down; ip link set "$S1" master $BOND; ip link set "$S1" up
		need_link "$S1" "hp_1:$H1"; sleep 2; forwarding $BOND
		CASE="5b. a LAG that was on before the port joined"
		learn - 1; send 1 $A $B - 1 0; send 1 $ALL $B - 1 1
	else
		echo "NOTE: no case 5b, a LAG without a port refuses the flag"
	fi
else
	echo "NOTE: no case 5, no bonding (kmod-bonding)"
fi

sleep 1.5	# tcpdump -w holds frames back for a second, and loses them when it is ended before
for i in $TDS; do kill "$i"; wait "$i" 2>/dev/null; done; TDS=
for n in h1 h2 cpu; do
	tcpdump -nn -xx -r "$T/$n" 2>/dev/null | awk '
		/^[ \t]+0x/ { sub(/^[ \t]+0x[0-9a-f]+:/, ""); gsub(/[ \t]/, ""); h = h $0; next }
		{ if (h != "") print h; h = "" }
		END { if (h != "") print h }' >"$T/$n.hex"
done
awk -F';' -v dir="$T" -v nohw="${NOHW:-}" '
	function load(name,   line, id) {
		while ((getline line < (dir "/" name ".hex")) > 0) {
			if (!match(line, /f10e4a4a..../)) continue
			id = substr(line, RSTART + 8, 4); got[name, id]++; bytes[name, id] = line
		}
	}
	function check(name, where, want,   g) {
		g = got[name, $1] + 0
		if (g != want) bad[$2] = bad[$2] sprintf(" %s got %s %d times instead of %d;", where, $1, g, want)
		else if (g && bytes[name, $1] != $5) bad[$2] = bad[$2] sprintf(" %s got %s changed;", where, $1)
	}
	BEGIN { load("h1"); load("h2"); load("cpu") }
	{
		if (!($2 in n)) order[++cases] = $2
		n[$2]++
		check("h1", "H1", $3); check("h2", "H2", $4)
		if (("cpu", $1) in got) cpu[$2]++
	}
	END {
		for (i = 1; i <= cases; i++) {
			c = order[i]
			if (c in bad) { f++; printf "FAIL: %s:%s\n", c, substr(bad[c], 1, 200) }
			else { p++; printf "PASS: %-64s %d frames%s\n", c, n[c], c in cpu && !nohw ? ", " cpu[c] " by the CPU" : "" }
		}
		printf "SUMMARY: PASS=%d FAIL=%d\n", p, f
		exit f > 0
	}' "$T/expect"
