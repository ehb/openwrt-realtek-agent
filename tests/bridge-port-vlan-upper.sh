#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does a VLAN device on a port of a VLAN-unaware bridge keep its frames to itself?
#
# Linux gives a frame with the tag of S1.10 to that device before the bridge S1 is in sees it. All other frames of S1, with
# other tags or none, are the bridge's. Documentation/networking/switchdev.rst asks a switch driver to do the same or to refuse
# the setup. DSA does not tell a driver about the VLAN device; one that forwards all tagged frames in the VLAN of the bridge
# floods the broadcast of VLAN 10 to the other ports.
#
# Runs ON the switch with two cable loops: S1 <-> H1 and S2 <-> H2; S1 and S2 are in the bridge, H1 and H2 the hosts.
# 1 creates S1.10 before S1 joins the bridge, 2 after that. Refusing one of them with a message is fine as well.
#   a  tagged broadcast from H1: at S1.10, not at H2        e  untagged broadcast from H1: at H2, not at S1.10
#   b  tagged unicast to S1.10: there, not at H2            f  broadcast with another tag: at H2, not at S1.10
#   c  tagged, to an unknown address: not at H2             g  tagged broadcast from H2: the bridge sends it to H1
#   d  tagged, to the address of H2: not at H2              h  what S1.10 sends: at H1 with the tag, not at H2
# 3  S1.10 has a MAC address of its own and answers a ping
# 3a a macvlan on S1.10 has the address of a station behind S2, as two routers with one VRRP address in two VLANs
# 3b a station behind S2 has spoken, then one with its address in VLAN 10 behind S1: the bridge still sends to S2
# 3e the tag reaches Linux with the priority it came with
# 3c, 3d  tc on S1 comes before the VLAN device: a rule that drops all frames, and one that redirects them to S2
# 4  S1.10 and S2.10 are in a second bridge: H2 gets a tagged broadcast from H1 once
# 5  S1.10 is down: Linux drops its frames, so not at H2    6  S1.10 is gone: its frames are the bridge's again
#
# Usage: bash bridge-port-vlan-upper.sh <s1> <h1> <s2> <h2>
#   NOHW=1: the tc rules may stay in software (veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

S1=${1:-}; H1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$H2" ]; then
	echo "Usage: $0 <s1> <h1> <s2> <h2>"
	echo "  Cable loops required: s1-h1 and s2-h2 (all of them outside any bridge)"
	exit 2
fi
for cmd in ip bridge ping awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$S1" "$H1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
	[ ! -e "/sys/class/net/$p.10" ] || { echo "ABORT: $p.10 exists"; exit 1; }
done

BR=br_bvu
BR2=br_bvu2
N=3	# frames per case
PASS=0
FAIL=0
ID=0
T=$(mktemp -d); TDS=

cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	for ns in bvu_1 bvu_2; do ip netns del $ns 2>/dev/null; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$H1" ] && [ -d "/sys/class/net/$H2" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	tc qdisc del dev "$S1" clsact 2>/dev/null
	for p in "$S1" "$S2"; do ip link del "$p.10" 2>/dev/null; ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	ip link del $BR2 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s %s\n" "$1" "$3"
	fi
}
listen() {	# captures on S1.10 if it is up, H1 and H2 until quiet
	local w=
	: >"$T/up"; : >"$T/h1"; : >"$T/h2"
	if [ -n "$(ip -o link show dev "$S1.10" up 2>/dev/null)" ]; then
		: >"$T/up.err"; tcpdump -l -nn -e -i "$S1.10" -Q in >"$T/up" 2>"$T/up.err" & TDS="$TDS $!"; w=up.err
	fi
	: >"$T/h1.err"; : >"$T/h2.err"
	ip netns exec bvu_1 tcpdump -l -nn -e -i "$H1" -Q in >"$T/h1" 2>"$T/h1.err" & TDS="$TDS $!"
	ip netns exec bvu_2 tcpdump -l -nn -e -i "$H2" -Q in >"$T/h2" 2>"$T/h2.err" & TDS="$TDS $!"
	for f in $w h1.err h2.err; do
		for _ in $(seq 1 30); do grep -q listening "$T/$f" && continue 2; sleep 0.5; done
		echo "ABORT: tcpdump does not start: $(cat "$T/$f")"; exit 1
	done
}
quiet() { for i in $TDS; do kill "$i" 2>/dev/null; wait "$i" 2>/dev/null; done; TDS=; }

# <namespace or -> <port> <destination> <vid or -> [<source>]: N frames from a new source address, which sets SA
# PCP=<first byte of the tag>: with that priority
frames() {
	local tag= in=
	ID=$((ID + 1)); SA=${5:-$(printf '02:00:00:00:cc:%02x' $ID)}
	[ "$4" = - ] || tag="81:00 ${PCP:-00}:$(printf %02x "$4") "
	[ "$1" = - ] || in="ip netns exec $1"
	$in mausezahn "$2" -q -c $N "$3 $SA ${tag}88:b5 $(printf '42:%.0s' $(seq 1 63))42" >/dev/null 2>&1 ||
		{ echo "ABORT: mausezahn failed on $2"; exit 1; }
	sleep 0.7
}
got() { grep "$SA > " "$T/$1" | grep -c "${2:-$SA}"; }	# <capture> [<pattern>]: frames of the last call
expect() {	# <name> <at S1.10> <at H1> <at H2> [<pattern at the hosts>]: - for "does not matter"
	local u a b ok=1
	u=$(got up); a=$(got h1 "${5:-}"); b=$(got h2 "${5:-}")
	[ "$2" = - ] || [ "$u" = "$2" ] || ok=0
	[ "$3" = - ] || [ "$a" = "$3" ] || ok=0
	[ "$4" = - ] || [ "$b" = "$4" ] || ok=0
	check "$1" $ok "at $S1.10 $u (${2}), $H1 $a (${3}), $H2 $b (${4})"
}
add_upper() {	# S1.10; 1 if it is refused
	OUT=$(ip link add link "$S1" name "$S1.10" type vlan id 10 2>&1) || return 1
	ip link set "$S1.10" up
}
SW=skip_sw; [ -n "${NOHW:-}" ] && SW=
ruled() {	# <case> <name> <at H2> <action ...>: all frames from H1 meet a tc rule on S1 first
	local c=$1 name=$2 n=$3; shift 3
	tc qdisc add dev "$S1" clsact 2>/dev/null
	# shellcheck disable=SC2086
	if tc filter add dev "$S1" ingress pref 1 protocol all flower $SW action "$@" 2>"$T/tc"; then
		sleep 1; listen
		frames bvu_1 "$H1" ff:ff:ff:ff:ff:ff 10
		expect "$c. $name" 0 0 "$n" "vlan 10,"
		quiet
	else
		echo "NOTE: $c. $name: refused: $(head -1 "$T/tc")"
	fi
	tc qdisc del dev "$S1" clsact 2>/dev/null
}
join() { OUT=$(ip link set "$S1" master $BR 2>&1); }
gone() { ip link del "$S1.10" 2>/dev/null; ip link set "$S1" nomaster 2>/dev/null; }

both_ways() {	# <case>
	local up
	up=$(cat "/sys/class/net/$S1.10/address")
	sleep 2; listen
	frames bvu_1 "$H1" ff:ff:ff:ff:ff:ff 10
	expect "$1a. tagged broadcast stays with the VLAN device" $N 0 0
	frames bvu_1 "$H1" "$up" 10
	expect "$1b. tagged unicast to the VLAN device" $N 0 0
	frames bvu_1 "$H1" 02:00:00:00:dd:01 10
	expect "$1c. tagged unicast to an unknown address" $N 0 0
	frames bvu_2 "$H2" ff:ff:ff:ff:ff:ff - 02:00:00:00:b2:02	# the bridge learns it
	frames bvu_1 "$H1" 02:00:00:00:b2:02 10
	expect "$1d. tagged unicast to a station of the bridge" $N 0 0
	frames bvu_1 "$H1" ff:ff:ff:ff:ff:ff -
	expect "$1e. untagged broadcast crosses the bridge" 0 0 $N
	frames bvu_1 "$H1" ff:ff:ff:ff:ff:ff 20
	expect "$1f. broadcast with another tag crosses it" 0 0 $N "vlan 20,"
	frames bvu_2 "$H2" ff:ff:ff:ff:ff:ff 10
	expect "$1g. tagged broadcast from the other port" 0 $N 0 "vlan 10,"
	frames - "$S1.10" ff:ff:ff:ff:ff:ff -
	expect "$1h. broadcast sent by the VLAN device" - $N 0 "vlan 10,"
	quiet
}

echo "# bridge-port-vlan-upper on $S1-$H1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
for ns in bvu_1 bvu_2; do
	ip netns add $ns; ip -n $ns link set lo up
	ip netns exec $ns sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
done
ip link set "$H1" netns bvu_1; ip -n bvu_1 link set "$H1" up
ip link set "$H2" netns bvu_2; ip -n bvu_2 link set "$H2" up
ip link add $BR type bridge vlan_filtering 0 mcast_snooping 0
ip link set $BR up
for p in "$S1" "$S2"; do ip link set "$p" up; done
ip link set "$S2" master $BR || { echo "ABORT: $S2 cannot join a bridge"; exit 1; }
need_link "$S1" "$S2" "bvu_1:$H1" "bvu_2:$H2"

add_upper || { echo "ABORT: no VLAN device on $S1: $OUT"; exit 1; }
if join; then
	both_ways 1
else
	check "1. a port with a VLAN device joins a bridge" 1 "refused: $OUT"
fi
gone

join || { echo "ABORT: $S1 cannot join a bridge: $OUT"; exit 1; }
if add_upper; then
	both_ways 2

	# a MAC address of its own, no capture that would make the port promiscuous
	ip link set "$S1.10" address 02:00:00:00:b1:10
	ip addr add 198.51.100.1/24 dev "$S1.10"
	ip -n bvu_1 link add link "$H1" name "$H1.10" address 02:00:00:00:b1:01 type vlan id 10
	ip -n bvu_1 link set "$H1.10" up; ip -n bvu_1 addr add 198.51.100.2/24 dev "$H1.10"
	sleep 2
	r=$(ip netns exec bvu_1 ping -c 5 -i 0.3 -W 1 198.51.100.1 2>&1 | awk -F', ' '/received/ {print $2 + 0; f = 1} END {if (!f) print 0}')
	[ "$r" -ge 4 ] && ok=1 || ok=0
	check "3. a VLAN device with its own MAC address answers" $ok "$r of 5 pings"
	ip -n bvu_1 link del "$H1.10"; ip addr del 198.51.100.1/24 dev "$S1.10"

	TWIN=00:00:5e:00:01:33
	if ip link add link "$S1.10" name bvu_mv address $TWIN type macvlan mode private 2>/dev/null; then
		ip link set bvu_mv up; listen
		frames bvu_2 "$H2" ff:ff:ff:ff:ff:ff - $TWIN	# the bridge learns it, and the driver hears of it
		sleep 3
		frames bvu_1 "$H1" $TWIN 10
		expect "3a. tagged unicast to an address on both" $N 0 0
		frames bvu_1 "$H1" $TWIN -
		expect "3a. untagged unicast to it" 0 0 $N
		quiet; ip link del bvu_mv
	else
		echo "NOTE: 3a. left out, no macvlan device (kmod-macvlan)"
	fi

	listen
	frames bvu_2 "$H2" ff:ff:ff:ff:ff:ff - 02:00:00:00:b2:03
	frames bvu_1 "$H1" ff:ff:ff:ff:ff:ff 10 02:00:00:00:b2:03
	frames bvu_1 "$H1" 02:00:00:00:b2:03 -
	expect "3b. the bridge does not learn from the frames of VLAN 10" 0 0 $N
	quiet

	: >"$T/s1.err"; tcpdump -l -nn -e -i "$S1" -Q in >"$T/s1" 2>"$T/s1.err" & TDS=$!
	for _ in $(seq 1 30); do grep -q listening "$T/s1.err" && break; sleep 0.5; done
	PCP=a0 frames bvu_1 "$H1" ff:ff:ff:ff:ff:ff 10
	n=$(got s1 "vlan 10, p 5"); [ "$n" = $N ] && ok=1 || ok=0
	check "3e. the priority in the tag arrives" $ok "$n of $N at $S1 with VLAN 10 and priority 5"
	quiet

	if command -v tc >/dev/null 2>&1; then
		ruled 3c "a tc rule on the port drops the frames" 0 drop
		ruled 3d "a tc rule on the port redirects them" $N mirred egress redirect dev "$S2"
	else
		echo "NOTE: 3c, 3d. left out, no tc"
	fi

	if ip link add link "$S2" name "$S2.10" type vlan id 10 2>/dev/null; then
		ip link add $BR2 type bridge vlan_filtering 0 mcast_snooping 0; ip link set $BR2 up
		for p in "$S1.10" "$S2.10"; do ip link set "$p" up; ip link set "$p" master $BR2; done
		sleep 2; listen
		frames bvu_1 "$H1" ff:ff:ff:ff:ff:ff 10
		expect "4. two VLAN devices in a bridge of their own: one copy" - 0 $N "vlan 10,"
		quiet
		ip link del $BR2; ip link del "$S2.10"
	else
		echo "SKIP: 4. no VLAN device on $S2"
	fi

	ip link set "$S1.10" down
	sleep 2; listen
	frames bvu_1 "$H1" ff:ff:ff:ff:ff:ff 10
	expect "5. the VLAN device is down" - 0 0
	quiet
	ip link del "$S1.10"
else
	check "2. a VLAN device on a port of a bridge" 1 "refused: $OUT"
fi
sleep 2; listen
frames bvu_1 "$H1" ff:ff:ff:ff:ff:ff 10
expect "6. without the VLAN device its frames cross the bridge" 0 0 $N "vlan 10,"
quiet

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
