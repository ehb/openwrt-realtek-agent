#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Do tc flower rules and offloaded routes get along? (RTL838x / RTL839x / RTL930x)
#
# tc rules and, on RTL838x and RTL839x, offloaded routes sit in the same packet
# inspection engine. A rule on the ingress port comes before routing in Linux,
# so it has to win over the route in hardware too, whichever was added first,
# and the route has to come back once the rule is gone. tc must not take entries
# the routes need either, however many rules there are.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (gateway) and R2 <-> P2
# (client), R1 and R2 in a VLAN-aware bridge with VLAN 10 and 20. The gateway
# counts the echo requests that arrive and does not answer, so what br.10 sends
# is what the CPU forwarded.
#
#   1      the route alone is done by the switch
#   2-4    drop for one address: wins, counts, leaves the other address alone, and the route comes back
#   5      a rule that takes the place of a deleted one starts counting at 0
#   6      trap: the frames go through the CPU
#   7      the rule is there before the route
#   8      IPv6: drop wins over the route
#   9, 10  pref: trap before drop and drop before trap, the later one added first
#   11, 12 with as many rules as the driver takes: routes and VLAN separation still hold
#
# Cases 9 and 10 fail on a driver that keeps rules in the order they were added.
#
# Usage: bash tc-vs-l3.sh <r1> <p1> <r2> <p2>
#   FILL=<n>: rules to try in case 11 (default 1500)
#   NOHW=1: skip_sw off and no check for hardware forwarding (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}
if [ -z "$R1" ] || [ -z "$P1" ] || [ -z "$R2" ] || [ -z "$P2" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2>"
	echo "  Cable loops required: r1-p1 and r2-p2 (all 4 outside any bridge)"
	exit 2
fi
if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall forward hook is active (OpenWrt: /etc/init.d/firewall stop)"; exit 1
fi
for cmd in ip bridge ping awk tc; do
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
L3MDEV_V4=0
L3MDEV_V6=0
BR=br_tcl
A=203.0.113.1
B=203.0.113.2
A6=2001:db8:113::1
SKIP_SW=skip_sw; [ -n "${NOHW:-}" ] && SKIP_SW=
RMAC=$(cat "/sys/class/net/$R1/address")
P1MAC=$(cat "/sys/class/net/$P1/address"); P2MAC=$(cat "/sys/class/net/$P2/address")
BATCH=$(mktemp)

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s %s\n" "$1" "$3"
	fi
}

cleanup() {
	trap "" INT TERM
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	[ -n "${FWD6:-}" ] && sysctl -qw net.ipv6.conf.all.forwarding="$FWD6"
	rm -f "$BATCH"
	[ -n "${CLSACT:-}" ] && tc qdisc del dev "$R2" clsact 2>/dev/null
	ip route del 203.0.113.0/24 2>/dev/null || true
	ip -6 route del 2001:db8:113::/64 2>/dev/null || true
	for ns in tcl_gw tcl_cl; do ip netns del "$ns" 2>/dev/null || true; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$P1" ] && [ -d "/sys/class/net/$P2" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	ip link set "$P1" address "$P1MAC" 2>/dev/null || true
	ip link set "$P2" address "$P2MAC" 2>/dev/null || true
	for p in "$R1" "$R2"; do ip link set "$p" nomaster 2>/dev/null || true; done
	ip link del $BR 2>/dev/null || true
	[ "$L3MDEV_V4" = 1 ] && ip -4 rule add pref 1000 l3mdev 2>/dev/null || true
	[ "$L3MDEV_V6" = 1 ] && ip -6 rule add pref 1000 l3mdev 2>/dev/null || true
}
trap cleanup EXIT
trap "exit 130" INT TERM

echos() {	# echo requests the gateway received, both families
	{ ip netns exec tcl_gw awk '/^Icmp:/{if (!h) {split($0, k); h = 1} else {for (i in k) if (k[i] == "InEchos") print $i}}' /proc/net/snmp
	  ip netns exec tcl_gw awk '$1 == "Icmp6InEchos" {print $2}' /proc/net/snmp6; } | awk '{s += $1} END {print s + 0}'
}
tx() { cat /sys/class/net/$BR.10/statistics/tx_packets; }

left() { ip netns exec tcl_cl cat "/sys/class/net/$P2/statistics/tx_packets"; }
send() {	# <address> [count]: sets SENT, GOT (arrived at the gateway) and CPU (forwarded by the CPU)
	local e0 c0 s0 n=${2:-$N} fam=
	case $1 in *:*) fam=-6 ;; esac
	e0=$(echos); c0=$(tx); s0=$(left)
	# -S: with its own small buffer ping stops when the driver does not free what it has sent (eth-tx-reclaim.sh)
	ip netns exec tcl_cl ping $fam -S 200000 -c "$n" -i 0.05 -W 1 -q "$1" >/dev/null 2>&1 || true
	sleep 1
	GOT=$(($(echos) - e0)); CPU=$(($(tx) - c0)); SENT=$(($(left) - s0))
	# a drop that is only a client that did not send would pass as one
	[ "$SENT" -ge "$n" ] || { echo "ABORT: the client sent $SENT of $n frames"; exit 1; }
}
state() { ip $1 route show "$2" | grep -o "rt_offload_failed\|rt_offload\|rt_trap" | head -1; }	# <-4|-6> <prefix>
in_hw() { [ -n "${NOHW:-}" ] || [ "$CPU" -le 2 ]; }

rule() {	# <pref> <address> <action>
	local proto=ip
	case $2 in *:*) proto=ipv6 ;; esac
	tc filter add dev "$R2" ingress protocol $proto pref "$1" handle 1 flower $SKIP_SW dst_ip "$2" action "$3" 2>/dev/null
}
unrule() { tc filter del dev "$R2" ingress pref "$1"; }
hits() { tc -s filter show dev "$R2" ingress pref "$1" | sed -n 's/.*Sent [0-9]* bytes \([0-9]*\) pkt.*/\1/p' | head -1; }
route() { ip route replace 203.0.113.0/24 via 198.51.100.2 dev $BR.10; }

echo "# tc-vs-l3 on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T'))"
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	ip -4 rule | grep -q l3mdev && { L3MDEV_V4=1; while ip -4 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
	ip -6 rule | grep -q l3mdev && { L3MDEV_V6=1; while ip -6 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
fi
if [ "$(ip -4 rule | grep -c -v -E 'lookup (local|main|default)')" != 0 ]; then
	echo "ABORT: non-default IPv4 policy rules active (disables L3 offload)"; exit 1
fi
FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1
FWD6=$(sysctl -n net.ipv6.conf.all.forwarding); sysctl -qw net.ipv6.conf.all.forwarding=1
ip link add $BR address "$RMAC" type bridge vlan_filtering 1 vlan_default_pvid 0
ip link set "$R1" master $BR; ip link set "$R2" master $BR
# The far ends get an address of their own before anything comes up. With the switch's they would share the IPv6
# link-local address with the router: whoever loses it is chance, and a router without it finds no client.
for p in "$P1 02:00:00:00:10:02" "$P2 02:00:00:00:20:02"; do
	ip link set "${p% *}" down; ip link set "${p% *}" address "${p#* }"
done
for p in "$R1" "$P1" "$R2" "$P2" $BR; do ip link set "$p" up; done
bridge vlan add dev "$R1" vid 10 pvid untagged; bridge vlan add dev "$R2" vid 20 pvid untagged
for v in 10 20; do
	bridge vlan add dev $BR vid $v self
	ip link add link $BR name $BR.$v type vlan id $v; ip link set $BR.$v up
done
ip addr add 198.51.100.1/24 dev $BR.10; ip -6 addr add 2001:db8:10::1/64 dev $BR.10 nodad
ip addr add 192.0.20.1/24 dev $BR.20; ip -6 addr add 2001:db8:20::1/64 dev $BR.20 nodad

ip netns add tcl_gw; ip link set "$P1" netns tcl_gw
ip -n tcl_gw link set lo up
ip -n tcl_gw addr add $A/32 dev lo; ip -n tcl_gw addr add $B/32 dev lo; ip -n tcl_gw -6 addr add $A6/128 dev lo nodad
ip -n tcl_gw link set "$P1" address 02:00:00:00:10:02; ip -n tcl_gw link set "$P1" up
ip -n tcl_gw addr add 198.51.100.2/24 dev "$P1"; ip -n tcl_gw -6 addr add 2001:db8:10::2/64 dev "$P1" nodad
ip -n tcl_gw route add default via 198.51.100.1; ip -n tcl_gw -6 route add default via 2001:db8:10::1

ip netns add tcl_cl; ip link set "$P2" netns tcl_cl
ip -n tcl_cl link set lo up
ip -n tcl_cl link set "$P2" address 02:00:00:00:20:02; ip -n tcl_cl link set "$P2" up
ip -n tcl_cl addr add 192.0.20.2/24 dev "$P2"; ip -n tcl_cl -6 addr add 2001:db8:20::2/64 dev "$P2" nodad
ip -n tcl_cl route add default via 192.0.20.1; ip -n tcl_cl -6 route add default via 2001:db8:20::1

# All four ends: a switch port still shows its old link for a second after the move of the other end took it down
links() {
	{ cat "/sys/class/net/$R1/carrier" "/sys/class/net/$R2/carrier"
	ip netns exec tcl_gw cat "/sys/class/net/$P1/carrier"; ip netns exec tcl_cl cat "/sys/class/net/$P2/carrier"; } 2>/dev/null | tr -d '\n'
}
for _ in $(seq 1 20); do [ "$(links)" = 1111 ] && break; sleep 1; done
[ "$(links)" = 1111 ] || { echo "ABORT: no link on $P1, $R1, $R2 or $P2"; exit 1; }
sleep 3
for d in $BR.10 $BR.20; do
	ip -6 addr show dev $d dadfailed 2>/dev/null | grep -q inet6 && { echo "ABORT: $d lost its IPv6 link-local address to a duplicate"; exit 1; }
done
ping -c 2 -W 1 198.51.100.2 >/dev/null || { echo "ABORT: the router does not reach the gateway on $P1"; exit 1; }
ping -6 -c 2 -W 1 2001:db8:10::2 >/dev/null || { echo "ABORT: the router does not reach the gateway on $P1 with IPv6"; exit 1; }
ip netns exec tcl_cl ping -c 2 -W 1 192.0.20.1 >/dev/null || { echo "ABORT: the client on $P2 does not reach the router"; exit 1; }
ip netns exec tcl_cl ping -6 -c 2 -W 1 2001:db8:20::1 >/dev/null || { echo "ABORT: the client on $P2 does not reach the router with IPv6"; exit 1; }
# The gateway keeps its way back, or a reverse path check would drop the requests before they are counted
ip netns exec tcl_gw sh -c "echo 1 > /proc/sys/net/ipv4/icmp_echo_ignore_all; echo 1 > /proc/sys/net/ipv6/icmp/echo_ignore_all"
# From here on the client asks no one for the router's MAC, also not from VLAN 30 in case 12
ip -n tcl_cl neigh replace 192.0.20.1 lladdr "$RMAC" dev "$P2" nud permanent
ip -n tcl_cl -6 neigh replace 2001:db8:20::1 lladdr "$RMAC" dev "$P2" nud permanent

route; ip -6 route replace 2001:db8:113::/64 via 2001:db8:10::2 dev $BR.10
sleep 3
send $A
if [ "$GOT" -ge "$N" ] && ! in_hw; then
	# no flag at all: a driver that offloads no routes
	[ -n "$(state -4 203.0.113.0/24)" ] || { echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0; }
	echo "FAIL: 1. the route alone: not done by the switch, gw=$GOT/$N cpu_tx=$CPU $(state -4 203.0.113.0/24)"
	exit 1
fi
[ "$GOT" -ge "$N" ] && ok=1 || ok=0
check "1. the route alone" $ok "gw=$GOT/$N cpu_tx=$CPU"

tc qdisc show dev "$R2" | grep -q clsact && { echo "ABORT: $R2 has tc rules already"; exit 1; }
tc qdisc add dev "$R2" clsact || { echo "ABORT: no clsact qdisc (kmod-sched-core)"; exit 1; }
CLSACT=1
if ! rule 10 $A drop; then
	echo "SKIP: 2. to 12.: the driver does not take a flower drop rule: $(tc filter add dev "$R2" ingress protocol ip pref 10 flower $SKIP_SW dst_ip $A action drop 2>&1 | head -1)"
	echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
	[ "$FAIL" -eq 0 ]; exit
fi

send $A; h=$(hits 10)
[ "$GOT" -eq 0 ] && [ "${h:-0}" -eq "$N" ] && ok=1 || ok=0
check "2. drop for one address wins over its route, and counts" $ok "gw=$GOT/$N hits=${h:-none} (want 0, $N)"
send $B
[ "$GOT" -ge "$N" ] && in_hw && ok=1 || ok=0
check "3. another address of the same route is left alone" $ok "gw=$GOT/$N cpu_tx=$CPU"
unrule 10; send $A
[ "$GOT" -ge "$N" ] && in_hw && ok=1 || ok=0
check "4. rule deleted, the switch routes again" $ok "gw=$GOT/$N cpu_tx=$CPU"

rule 10 $A drop; h0=$(hits 10); send $A 5; h=$(hits 10)
[ "${h0:-1}" -eq 0 ] && [ "${h:-0}" -eq 5 ] && ok=1 || ok=0
check "5. a new rule in the place of the old one counts from 0" $ok "hits=${h0:-none}, then ${h:-none} (want 0, 5)"
unrule 10

if rule 10 $A trap; then
	send $A
	[ "$GOT" -ge "$N" ] && { [ -n "${NOHW:-}" ] || [ "$CPU" -ge "$N" ]; } && ok=1 || ok=0
	# In software a trap takes the frame away from the stack, so there is nothing to see on veth pairs
	[ -n "${NOHW:-}" ] && ok=1
	check "6. trap: routed, but by the CPU" $ok "gw=$GOT/$N cpu_tx=$CPU (want $N, $N)"
	unrule 10
else
	echo "SKIP: 6. trap: the driver does not take the rule"
fi

ip route del 203.0.113.0/24; rule 10 $A drop; route; sleep 3
send $A; ga=$GOT; send $B
[ "$ga" -eq 0 ] && [ "$GOT" -ge "$N" ] && in_hw && ok=1 || ok=0
check "7. route added after the rule: same result" $ok "dropped gw=$ga/$N, other gw=$GOT/$N cpu_tx=$CPU (want 0, $N)"
unrule 10

send $A6; g0=$GOT; c0=$CPU
if [ "$g0" -lt "$N" ] || ! in_hw; then
	check "8. IPv6: the route alone, without a rule" 0 "gw=$g0/$N cpu_tx=$c0"
elif rule 10 $A6 drop; then
	send $A6; h=$(hits 10)
	unrule 10
	[ "$GOT" -eq 0 ] && [ "${h:-0}" -eq "$N" ] && ok=1 || ok=0
	check "8. IPv6: drop wins over the route, and counts" $ok "gw=$GOT/$N hits=${h:-none} (want 0, $N)"
else
	echo "SKIP: 8. IPv6: the driver does not take the rule"
fi

# The rule with the lower pref decides, also when it comes second. Refusing it is fine: then nothing is wrong.
order() {	# <name> <action pref 20, added first> <action pref 10, added second> <all|none>
	local ok=0 d
	rule 20 $A "$2" || { echo "SKIP: $1: the driver does not take the rule"; return; }
	if ! rule 10 $A "$3"; then
		check "$1" 1 "second rule refused"
	else
		send $A
		case $4 in all) [ "$GOT" -ge "$N" ] && ok=1 ;; none) [ "$GOT" -eq 0 ] && ok=1 ;; esac
		d="gw=$GOT/$N hits pref 10=$(hits 10) pref 20=$(hits 20) (want $4)"
		[ -n "${NOHW:-}" ] && [ "$4" = all ] && ok=1	# a software trap, see case 6
		check "$1" $ok "$d"
		unrule 10
	fi
	unrule 20
}
order "9. pref 10 trap, added after pref 20 drop" drop trap all
order "10. pref 10 drop, added after pref 20 trap" trap drop none

# Does the switch keep a VLAN apart that Linux does not route? VLAN 30 is only bridged.
bridge vlan add dev "$R2" vid 30 pvid untagged; sleep 2; send $A; sep=$GOT
bridge vlan add dev "$R2" vid 20 pvid untagged; bridge vlan del dev "$R2" vid 30; sleep 2

for i in $(seq 1 "${FILL:-1500}"); do
	echo "filter add dev $R2 ingress protocol ip pref 50 handle $i flower $SKIP_SW dst_ip 198.18.$((i / 250)).$((i % 250 + 1)) action drop"
done >"$BATCH"
tc -batch "$BATCH" >/dev/null 2>&1	# stops at the first rule the driver refuses
full=$(tc filter show dev "$R2" ingress pref 50 | grep -c "dst_ip")
sleep 2; send $A
[ "$GOT" -ge "$N" ] && in_hw && ok=1 || ok=0
check "11. the route with $full tc rules in place" $ok "gw=$GOT/$N cpu_tx=$CPU"
if [ "$sep" -eq 0 ]; then
	bridge vlan add dev "$R2" vid 30 pvid untagged; sleep 2; send $A
	[ "$GOT" -eq 0 ] && ok=1 || ok=0
	check "12. VLAN separation with $full tc rules in place" $ok "gw=$GOT/$N (want 0)"
else
	echo "SKIP: 12. VLAN separation: missing without any rule already (gw=$sep/$N), see l3-vlan-separation.sh"
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
