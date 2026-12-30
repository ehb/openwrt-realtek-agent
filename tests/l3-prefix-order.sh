#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the longest prefix win in the switch, whatever order the routes came and went in?
#
# The table of prefix routes answers with the lowest row that matches. The driver has to keep it sorted by prefix length, and
# moves other routes to open a row and to close one. A route in the wrong place sends frames to the gateway of another one.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (host A, the gateway, VLAN 10) and R2 <-> P2 (host B, VLAN 20). Host A
# answers for every address behind it. Routes that cover each other come and go in random order, some through host A and some
# through a gateway nobody is. After each step host B pings two addresses in it: they have to answer exactly if the route that
# Linux names for them (ip route get) goes through host A.
#   1  IPv4     2  IPv6     a  every answer as Linux has it     b  it was the switch that forwarded
#
# Usage: bash l3-prefix-order.sh <r1> <p1> <r2> <p2>
#   STEPS=<n>: steps for each IP version (default 40)     SEED=<n>: another order (default 1)     NOHW=1: the CPU may forward
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}
if [ -z "$P2" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2>"
	echo "  Cable loops required: r1-p1 and r2-p2 (all 4 outside any bridge)"
	exit 2
fi
if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall forward hook is active (OpenWrt: /etc/init.d/firewall stop)"; exit 1
fi
for cmd in ip bridge ping awk; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
ip -V 2>&1 | grep -q iproute2 || { echo "ABORT: needs ip from iproute2 (ip-full)"; exit 1; }
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

STEPS=${STEPS:-40}
RANDOM=${SEED:-1}
PASS=0
FAIL=0
BR=br_lpo
NOMAC=02:00:00:00:10:77
T=$(mktemp -d)
MAC1=$(cat "/sys/class/net/$P1/address"); MAC2=$(cat "/sys/class/net/$P2/address")
FWD4=$(sysctl -n net.ipv4.ip_forward); FWD6=$(sysctl -n net.ipv6.conf.all.forwarding)

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-50s  %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-50s  %s\n" "$1" "$3"
	fi
}
cleanup() {
	trap "" INT TERM
	for ns in lpo_a lpo_b; do ip netns del $ns 2>/dev/null; done
	netns_wait "$P1" "$P2"
	ip link set "$P1" address "$MAC1" 2>/dev/null
	ip link set "$P2" address "$MAC2" 2>/dev/null
	for p in "$R1" "$R2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null	# takes the routes along
	sysctl -qw net.ipv4.ip_forward="$FWD4"; sysctl -qw net.ipv6.conf.all.forwarding="$FWD6"
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

echo "# l3-prefix-order on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T'))"
sysctl -qw net.ipv4.ip_forward=1; sysctl -qw net.ipv6.conf.all.forwarding=1

host() {	# <namespace> <port> <MAC address> <network 1 or 2>
	ip netns add "$1"; ip link set "$2" netns "$1"
	ip -n "$1" link set lo up; ip -n "$1" link set "$2" address "$3" up
	ip -n "$1" addr add "192.0.2.$((64 * $4 + 2))/26" dev "$2"; ip -n "$1" addr add "2001:db8:$4::2/64" dev "$2" nodad
	ip -n "$1" route add default via "192.0.2.$((64 * $4 + 1))"; ip -n "$1" route add default via "2001:db8:$4::1"
}
host lpo_a "$P1" 02:00:00:00:10:02 1; host lpo_b "$P2" 02:00:00:00:20:02 2
ip -n lpo_a route add local 198.18.0.0/15 dev lo; ip -n lpo_a route add local fd00:db8::/32 dev lo
ip link add $BR address "$(cat "/sys/class/net/$R1/address")" type bridge vlan_filtering 1 vlan_default_pvid 0 mcast_snooping 0
n=0
for p in "$R1" "$R2"; do
	n=$((n + 1)); v=${n}0
	ip link set "$p" master $BR; ip link set "$p" up; ip link set $BR up
	bridge vlan add dev "$p" vid $v pvid untagged; bridge vlan add dev $BR vid $v self
	ip link add link $BR name $BR.$v type vlan id $v; ip link set $BR.$v up
	ip addr add "192.0.2.$((64 * n + 1))/26" dev $BR.$v; ip addr add "2001:db8:$n::1/64" dev $BR.$v nodad
done
need_link "$R1" "$R2" "lpo_a:$P1" "lpo_b:$P2"
# Known to Linux and to the switch, so that a route through it can be offloaded: host A drops what goes to its address
bridge fdb replace $NOMAC dev "$R1" master static vlan 10
ip neigh replace 192.0.2.77 lladdr $NOMAC dev $BR.10 nud permanent
ip neigh replace 2001:db8:1::77 lladdr $NOMAC dev $BR.10 nud permanent
for d in 192.0.2.66 192.0.2.130 2001:db8:1::2 2001:db8:2::2; do
	for _ in 1 2 3 4 5 6; do ping -c 1 -W 1 $d >/dev/null 2>&1 && continue 2; sleep 0.3; done
	echo "ABORT: the router cannot reach $d"; exit 1
done

addr() {	# <32 bits>: the address of this IP version
	if [ $V = 4 ]; then echo "$(($1 >> 24)).$(($1 >> 16 & 255)).$(($1 >> 8 & 255)).$(($1 & 255))"
	else printf 'fd00:db8:%x:%x::1\n' $(($1 >> 16)) $(($1 & 65535)); fi
}
net() {	# <32 bits> <length>
	local a=$(($1 >> (32 - $2) << (32 - $2)))
	if [ $V = 4 ]; then echo "$(addr $a)/$2"; else a=$(addr $a); echo "${a%1}/$((32 + $2))"; fi
}
forwarded() {	# packets that the CPU has forwarded
	if [ $V = 4 ]; then awk '/^Ip: [0-9]/ {print $7}' /proc/net/snmp; else awk '$1 == "Ip6OutForwDatagrams" {print $2}' /proc/net/snmp6; fi
}
ask() {	# <32 bits>: compare what arrives with what Linux says
	local a gw want got
	a=$(addr "$1"); gw=$(ip -$V route get "$a" 2>/dev/null | grep -o "via [^ ]*")
	case $gw in "via $GOOD") want=2 ;; "via $NOBODY") want=0 ;; *) return ;; esac
	got=$(ip netns exec lpo_b ping -$V -c 2 -i 0.05 -W 0.3 "$a" 2>/dev/null | awk -F', ' '/received/ {n = $2 + 0} END {print n + 0}')
	ASKED=$((ASKED + 1)); SENT=$((SENT + 2)); ANSWERS=$((ANSWERS + got))
	[ "$got" = $want ] || WRONG="$WRONG step$step:$a($got of 2, ${gw#via })"
}

run() {	# <4 or 6> <case>
	local step r l x p gw i seen0 ok have=()
	V=$1; ASKED=0; SENT=0; ANSWERS=0; WRONG=; MOST=0
	if [ $V = 4 ]; then GOOD=192.0.2.66; NOBODY=192.0.2.77; LEN=(17 20 22 24 24 26 28 30); BASE=$((0xc6120000)); BITS=0x1ffff
	else GOOD=2001:db8:1::2; NOBODY=2001:db8:1::77; LEN=(4 8 12 16 16 20 24 32); BASE=$((0x10000000)); BITS=0xfffffff; fi
	x=$((BASE | BITS & 0x5a5a5a5a)); l=${LEN[0]}; p=$(net $x $l)
	ip -$V route add "$p" via $GOOD dev $BR.10
	[ -n "${NOHW:-}" ] || need_offload -$V "$p" 10
	have+=("$p")
	seen0=$(forwarded)
	for step in $(seq "$STEPS"); do
		if [ ${#have[@]} -lt 4 ] || [ $((RANDOM % 100)) -lt $((step * 3 < STEPS * 2 ? 88 : 25)) ]; then
			# most of them close to each other, so that they cover each other
			r=$((RANDOM << 15 | RANDOM)); [ $((RANDOM % 4)) = 0 ] || r=$((r & 0x3ff | BITS & 0x5a5a5800))
			x=$((BASE | r & BITS)); l=${LEN[RANDOM % ${#LEN[@]}]}; p=$(net $x $l)
			gw=$GOOD; [ $((RANDOM % 2)) = 0 ] || gw=$NOBODY
			[[ " ${have[*]} " == *" $p "* ]] || have+=("$p")
			ip -$V route replace "$p" via $gw dev $BR.10
			route_wait -$V "$p" || { WRONG="$WRONG step$step:$p(not offloaded)"; continue; }
		else
			i=$((RANDOM % ${#have[@]})); p=${have[i]}
			ip -$V route del "$p"; unset "have[i]"; have=("${have[@]}")
			sleep 0.3	# nothing tells when it is out of the switch
		fi
		[ ${#have[@]} -le $MOST ] || MOST=${#have[@]}
		ask $x; ask $((BASE | (RANDOM << 15 | RANDOM) & BITS))
	done
	[ -z "$WRONG" ] && [ $ASKED -ge "$STEPS" ] && ok=1 || ok=0
	check "$2a. IPv$V: the longest prefix wins" $ok "$ASKED addresses, up to $MOST routes, wrong:${WRONG:- none}"
	# Host B's replies come back over a connected network, which may stay with the CPU
	seen0=$(($(forwarded) - seen0 - ANSWERS)); [ $seen0 -gt 0 ] || seen0=0
	if [ -z "${NOHW:-}" ]; then
		[ $((seen0 * 10)) -le $SENT ] && ok=1 || ok=0
		check "$2b. and the switch forwards" $ok "the CPU forwarded $seen0 of $SENT requests"
	fi
	for p in "${have[@]}"; do ip -$V route del "$p"; done
}
run 4 1
run 6 2

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
