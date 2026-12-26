#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does a VRF only change the routing of what is in it? (RTL838x / RTL839x / RTL930x)
#
# The kernel adds an l3mdev rule with the first VRF and never removes it. It only matches packets that come in through a
# device in a VRF, so for all others the switch may go on routing. Packets that do come in through a VRF are looked up in
# the table of that VRF, and a switch with a single table must not route them by the main one.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (gateway, VLAN 10) and R2 <-> P2 (client, VLAN 20). The client sends
# to an address behind the gateway, through the switch as its router.
#   1  control: no l3mdev rule, the switch routes              2  a VRF without devices: the switch still routes
#   3  the client's VLAN device joins the VRF, whose table has no way to the gateway: nothing may get there
#   4  the device leaves the VRF: the switch routes again      5  the VRF is gone, its rule stays: the switch routes
#   6  the device joins while the switch forwards 500 packets/s for it: none may get to the gateway afterwards
# A bridge that is in the VRF already matters to the switch only once it has a port, and nothing about the VRF changes then:
#   7  control: the client behind a bridge of its own, without a VRF. RTL83xx leave that to the CPU, as their port isolation counts
#      for routed frames too. Then 9 and 11 cannot show a leak, only the flags tell whether the driver has noticed
#   8  that bridge is in the VRF, but empty: the switch routes      9  the client's port joins it: nothing may get to the gateway
#   10 the port, its last one, leaves it: the switch routes again   11 the port joins during a stream, as in 6
# Works with veth pairs as well, which shows what Linux does: NOHW=1, all cases pass there.
#
# Usage: bash l3-vrf.sh <r1> <p1> <r2> <p2>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}
if [ -z "$R1" ] || [ -z "$P1" ] || [ -z "$R2" ] || [ -z "$P2" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2>"
	echo "  Cable loops required: r1-p1 and r2-p2 (all 4 outside any bridge)"
	exit 2
fi
if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall forward hook is active (OpenWrt: /etc/init.d/firewall stop)"; exit 1
fi
for cmd in ip bridge ping awk sysctl tcpdump; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done
if [ -n "$(ip -d link show type vrf 2>/dev/null)" ]; then
	echo "ABORT: there is a VRF already"; exit 1
fi

N=10
MAXCPU=2	# packets the CPU may send where the switch should, for neighbour discovery
PASS=0
FAIL=0
BR=br_l3v; BR2=br_l3v2
VRF=vrf_l3v
TABLE=1013
NET4=203.0.113.0/24; DST4=203.0.113.1; GW4=198.51.100.2
NET6=2001:db8:113::/64; DST6=2001:db8:113::1; GW6=2001:db8:10::2
RT4=192.0.20.1; RT6=2001:db8:20::1	# the router, as the client sees it
L3MDEV=
T=$(mktemp -d)
MAC1=$(cat "/sys/class/net/$P1/address"); MAC2=$(cat "/sys/class/net/$P2/address")
FWD4=$(sysctl -n net.ipv4.ip_forward); FWD6=$(sysctl -n net.ipv6.conf.all.forwarding)

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s %s\n" "$1" "$3"
	fi
}
no_rule() {	# <family flag>: remove its l3mdev rules
	while ip "$1" rule del pref 1000 l3mdev 2>/dev/null; do :; done
}
cleanup() {
	trap "" INT TERM
	ip -n l3v_gw link set "$P1" netns 1 2>/dev/null; ip -n l3v_cl link set "$P2" netns 1 2>/dev/null
	for ns in l3v_gw l3v_cl; do ip netns del $ns 2>/dev/null || true; done
	ip link set "$P1" address "$MAC1" 2>/dev/null || true; ip link set "$P2" address "$MAC2" 2>/dev/null || true
	ip route del $NET4 2>/dev/null || true; ip -6 route del $NET6 2>/dev/null || true
	ip route flush table $TABLE 2>/dev/null || true; ip -6 route flush table $TABLE 2>/dev/null || true
	ip link del $VRF 2>/dev/null || true
	ip link del $BR 2>/dev/null || true; ip link del $BR2 2>/dev/null || true
	for p in "$R1" "$R2"; do ip link set "$p" nomaster 2>/dev/null || true; done
	sysctl -qw net.ipv4.ip_forward="$FWD4" net.ipv6.conf.all.forwarding="$FWD6"
	for f in -4 -6; do no_rule $f; done	# the kernel leaves the rules of this test behind
	for f in $L3MDEV; do ip "$f" rule add pref 1000 l3mdev 2>/dev/null || true; done
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

# <destination>: the client pings through the switch. Sets rx (answers), req (requests that reached the gateway) and cpu
# (what the CPU sent towards the gateway)
pings() {
	local a td
	: >"$T/req.err"	# the last one says "listening" as well
	ip netns exec l3v_gw tcpdump -p -l -n -i "$P1" "dst host $1 and (icmp or icmp6)" >"$T/req" 2>"$T/req.err" & td=$!
	cap_wait "$T/req.err" || { echo "ABORT: no capture at the gateway: $(head -1 "$T/req.err")"; exit 1; }
	a=$(cat "/sys/class/net/$BR.10/statistics/tx_packets")
	rx=$(ip netns exec l3v_cl ping -c $N -i 0.1 -W 1 "$1" 2>&1 |
		awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2 + 0; f = 1} END{if (!f) print 0}')
	cpu=$(($(cat "/sys/class/net/$BR.10/statistics/tx_packets") - a))
	sleep 0.3; kill $td 2>/dev/null; wait $td 2>/dev/null
	req=$(grep -c "echo request" "$T/req")
}
flag() { ip "$1" route show "$2" | grep -o "rt_[a-z_]*" | tr "\n" " " | sed "s/ $//"; }
forwarded() {	# <number> <name>: both families forwarded, and by the switch
	local d f ok x=a
	offloaded
	for d in $DST4 $DST6; do
		case $d in *:*) f=$(flag -6 $NET6) ;; *) f=$(flag -4 $NET4) ;; esac
		pings "$d"
		[ "$rx" = $N ] && [ "$req" -ge $N ] && { [ -n "${NOHW:-}" ] || [ "$cpu" -le $MAXCPU ]; } && ok=1 || ok=0
		check "$1$x. $2" $ok "answers $rx/$N, requests at the gateway $req/$N, $([ "$cpu" -le $MAXCPU ] && echo "by the switch" || echo "by the CPU"), ${f:-no flag}"
		x=b
	done
}
blocked() {	# <number> <name>: no request reaches the gateway
	local d f ok x=a
	for d in $DST4 $DST6; do
		case $d in *:*) f=$(flag -6 $NET6) ;; *) f=$(flag -4 $NET4) ;; esac
		pings "$d"
		[ "$req" = 0 ] && ok=1 || ok=0
		check "$1$x. $2" $ok "requests at the gateway $req/$N, ${f:-no flag}"
		x=b
	done
}
client_side() {	# the client answers the router, and its route back is in use: what fails later is the routing
	for _ in $(seq 1 10); do
		ping ${1:-} -c 1 -W 1 192.0.20.2 >/dev/null && ping ${1:-} -c 1 -W 1 2001:db8:20::2 >/dev/null && return 0
		sleep 0.2
	done
	return 1
}
offloaded() {	# until both routes are in the switch, or for 3 s: a driver that leaves them to the CPU gets no more time than that
	[ -n "${NOHW:-}" ] && { sleep 0.3; return; }
	for _ in $(seq 1 15); do
		[ "$(flag -4 $NET4) $(flag -6 $NET6)" = "rt_offload rt_offload" ] && break
		sleep 0.2
	done
	sleep 0.3	# the flag may come before the entry is written
}

# A rule that a VRF left behind goes first, and comes back at the end
for f in -4 -6; do
	ip $f rule | grep -q l3mdev && { L3MDEV="$L3MDEV $f"; no_rule $f; }
done
ip link add $VRF type vrf table $TABLE 2>/dev/null || { echo "SKIP: no VRF (kmod-vrf)"; exit 0; }
ip link del $VRF; for f in -4 -6; do no_rule $f; done	# the first VRF since boot brings the rule
sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1

ip link add $BR address "$(cat "/sys/class/net/$R1/address")" type bridge vlan_filtering 1 vlan_default_pvid 0
ip link set "$R1" master $BR; ip link set "$R2" master $BR
# Addresses of their own for the hosts: with that of the switch they would share its IPv6 link-local address
ip link set "$P1" down; ip link set "$P1" address 02:00:00:00:10:04
ip link set "$P2" down; ip link set "$P2" address 02:00:00:00:20:04
for p in "$R1" "$R2" $BR; do ip link set "$p" up; done
bridge vlan add dev "$R1" vid 10 pvid untagged; bridge vlan add dev "$R2" vid 20 pvid untagged
for v in 10 20; do
	bridge vlan add dev $BR vid $v self
	ip link add link $BR name $BR.$v type vlan id $v; ip link set $BR.$v up
done
ip addr add 198.51.100.1/24 dev $BR.10; ip -6 addr add 2001:db8:10::1/64 dev $BR.10 nodad
ip addr add $RT4/24 dev $BR.20; ip -6 addr add $RT6/64 dev $BR.20 nodad
host() {	# <namespace> <port> <IPv4> <IPv4 router> <IPv6> <IPv6 router>
	ip netns add "$1"; ip link set "$2" netns "$1"
	ip -n "$1" link set lo up; ip -n "$1" link set "$2" up
	ip -n "$1" addr add "$3/24" dev "$2"; ip -n "$1" route add default via "$4"
	ip -n "$1" -6 addr add "$5/64" dev "$2" nodad; ip -n "$1" -6 route add default via "$6"
}
host l3v_gw "$P1" $GW4 198.51.100.1 $GW6 2001:db8:10::1
host l3v_cl "$P2" 192.0.20.2 $RT4 2001:db8:20::2 $RT6
ip -n l3v_gw addr add $DST4/32 dev lo; ip -n l3v_gw -6 addr add $DST6/128 dev lo nodad
need_link "$R1" "$R2" "l3v_gw:$P1" "l3v_cl:$P2"
for d in $GW4 $GW6; do
	for _ in 1 2 3 4 5; do ping -c 1 -W 1 $d >/dev/null && break; done
	ping -c 1 -W 1 $d >/dev/null || { echo "ABORT: the router cannot reach $d"; exit 1; }
done
client_side || { echo "ABORT: the router cannot reach the client"; exit 1; }

echo "# l3-vrf on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T'))"
ip route replace $NET4 via $GW4 dev $BR.10; ip -6 route replace $NET6 via $GW6 dev $BR.10; sleep 0.5
[ -n "${NOHW:-}" ] || ip route show $NET4 | grep -q "rt_offload\|rt_trap" ||
	{ echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0; }
forwarded 1 "control: no VRF"

ip link add $VRF type vrf table $TABLE
# Without a default route a lookup that finds nothing in the VRF goes on to the main table
ip route add table $TABLE unreachable default metric 4278198272
ip -6 route add table $TABLE unreachable default metric 4278198272
ip link set $VRF up; sleep 0.5
for f in -4 -6; do	# the kernel adds them with the first VRF since boot only
	ip $f rule | grep -q l3mdev || ip $f rule add pref 1000 l3mdev || { echo "ABORT: no l3mdev rule ($f)"; exit 1; }
done
sleep 0.5
forwarded 2 "a VRF without devices"

# The device loses its IPv6 addresses on the way into the VRF and out of it
ip link set $BR.20 master $VRF; ip -6 addr replace $RT6/64 dev $BR.20 nodad
client_side "-I $VRF" || { echo "ABORT: the router cannot reach the client in the VRF"; exit 1; }
blocked 3 "in through a VRF without the route"

ip link set $BR.20 nomaster; ip -6 addr replace $RT6/64 dev $BR.20 nodad
client_side || { echo "ABORT: the router cannot reach the client after the VRF"; exit 1; }
forwarded 4 "the device has left the VRF"

ip link del $VRF; sleep 0.5
ip rule | grep -q l3mdev || echo "NOTE: the l3mdev rule went with the VRF"
forwarded 5 "the VRF is gone, its rule stays"

# <number> <name> <join> <leave>: a stream that the switch forwards, 500 packets/s, while <join> runs. None may take the route of
# the main table once that is done
during() {
	local d x=a before td pi t0 t1 n late last ok
	for d in $DST4 $DST6; do
		offloaded; pings "$d"; before=$cpu
		: >"$T/join.err"
		ip netns exec l3v_gw tcpdump -p -l -n -tt -i "$P1" "dst host $d and (icmp or icmp6)" >"$T/join" 2>"$T/join.err" & td=$!
		cap_wait "$T/join.err"
		ip netns exec l3v_cl ping -q -i 0.002 -c 2000 "$d" >/dev/null 2>&1 & pi=$!
		sleep 1.2
		t0=$EPOCHREALTIME; $3; t1=$EPOCHREALTIME
		sleep 1; kill $pi $td 2>/dev/null; wait $pi $td 2>/dev/null
		read -r n late last < <(awk -v a="${t0/,/.}" -v b="${t1/,/.}" '/echo request/ {if ($1 < a) n++; else l = $1; if ($1 > b) late++}
			END {print n + 0, late + 0, l ? int((l - a) * 1000) : 0}' "$T/join")
		[ "$n" -ge 200 ] && [ "$late" = 0 ] && { [ -n "${NOHW:-}" ] || [ "$before" -le $MAXCPU ]; } && ok=1 || ok=0
		check "$1$x. $2" $ok "$n before, $late after the command, the last one $last ms after its start"
		$4
		client_side || { echo "ABORT: the router cannot reach the client after the VRF"; exit 1; }
		x=b
	done
}
dev_joins() { ip link set $BR.20 master $VRF; }
dev_leaves() { ip link set $BR.20 nomaster; ip -6 addr replace $RT6/64 dev $BR.20 nodad; }
ip link add $VRF type vrf table $TABLE; ip link set $VRF up
ip route replace table $TABLE unreachable default metric 4278198272
ip -6 route replace table $TABLE unreachable default metric 4278198272
during 6 "the device joins during a stream" dev_joins dev_leaves

# --- the client's port moves between $BR, where $BR.20 is its router, and a bridge with the same MAC and the same addresses ---
port_joins() { ip link set "$R2" nomaster; ip link set "$R2" master $BR2; }
port_leaves() {
	ip link set "$R2" nomaster; ip link set "$R2" master $BR; bridge vlan add dev "$R2" vid 20 pvid untagged
	ip link set $BR.20 up; ip -6 addr replace $RT6/64 dev $BR.20 nodad
}
own_addr() { ip addr replace $RT4/24 dev $BR2; ip -6 addr replace $RT6/64 dev $BR2 nodad; }
ip link add $BR2 address "$(cat "/sys/class/net/$BR/address")" type bridge vlan_filtering 1 vlan_default_pvid 30
ip link set $BR2 up
ip link set $BR.20 down; port_joins; own_addr
client_side || { echo "ABORT: the router cannot reach the client behind the second bridge"; exit 1; }
offloaded; x=a; OWN=1
for d in $DST4 $DST6; do
	pings "$d"
	[ "$rx" = $N ] && [ "$req" -ge $N ] && ok=1 || ok=0
	[ "$cpu" -le $MAXCPU ] || OWN=0
	check "7$x. control: a bridge of its own, no VRF" $ok "answers $rx/$N, $([ "$cpu" -le $MAXCPU ] && echo "by the switch" || echo "by the CPU")"
	x=b
done

ip addr flush dev $BR2; port_leaves
ip link set $BR2 master $VRF; own_addr
client_side || { echo "ABORT: the router cannot reach the client next to the second bridge"; exit 1; }
forwarded 8 "an empty bridge in the VRF"

port_joins; ip link set $BR.20 down
client_side "-I $VRF" || { echo "ABORT: the router cannot reach the client in the VRF, second bridge"; exit 1; }
blocked 9 "its first port joins"
[ $OWN = 1 ] || [ -n "${NOHW:-}" ] ||
	echo "NOTE: 9. the CPU routes from this bridge anyway (7), the routes are $(flag -4 $NET4) and $(flag -6 $NET6) now, wanted: rt_trap"

port_leaves
client_side || { echo "ABORT: the router cannot reach the client after the second bridge"; exit 1; }
forwarded 10 "its last port has left"
during 11 "its first port joins during a stream" port_joins port_leaves

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
