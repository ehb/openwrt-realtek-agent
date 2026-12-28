#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does hardware L3 routing uphold the Linux routing contract? (RTL838x / RTL839x / RTL930x)
#
# Kernel net/forwarding router* selftests check end-to-end reachability, not
# whether packets were actually routed in hardware or whether hardware routing
# exceptions fall back to the CPU cleanly. This script verifies:
#   1. IPv4 HW forwarding (CPU egress tx=0, TTL of the request decremented, seen at the gateway).
#   2. IPv4 TTL=1 exception trapped to CPU (ICMP Time Exceeded).
#   3. IPv6 HW forwarding (CPU egress tx=0, Hop Limit of the request decremented, seen at the gateway).
#   4. IPv6 Hop Limit=1 exception trapped to CPU (ICMPv6 Time Exceeded).
#   5. GW_MAC_ERR: frame to a routed prefix whose DMAC is NOT the switch MAC
#      must be L2-bridged to its real L2 peer, not routed or dropped. Needs a
#      driver whose standalone ports take tagged frames (skipped otherwise).
#   6. A /28 that comes after the /24 wins, and once it is deleted the /24 is back in the hardware.
#   7. Router MAC change (NETDEV_CHANGEADDR): frames leave with the new source MAC,
#      by the switch or by the CPU; with the old one back the switch routes again.
#   8. Linux looks the local table up before main. While that has the destination, as an address of the box (a) or as a broadcast
#      address (b, c), nothing may reach the gateway any more, whether main has a /24 (a, b) or a /32 beside it (c), and all of it
#      has to reach Linux: a counter in the input hook tells a trap from a drop. Then it is deleted again.
#      (Idea: plappermaul, openwrt/openwrt#27773 and #28019)
#   9. Packets with IPv4 options (a) or a hop-by-hop header (b) are for the CPU: only Linux writes its address into a recorded route,
#      refuses a source route or looks at a router alert.
#  10. With rp_filter on the way in, a packet from a source that Linux would reach another way has to be dropped, also when the
#      switch routes by itself. Before and after, and from the right source, it passes.
#  11. A route with two next hops (a), or a group of them (b): flows go to both. A driver may leave such a route to the CPU, but
#      not take one of the two and forget the other.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (gateway) and R2 <-> P2 (client).
#
# Usage: bash l3-hw-contract.sh <r1> <p1> <r2> <p2>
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
for cmd in ip bridge ping awk tcpdump; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second and no -b or -M
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

N=20
MAXCPU=2; [ -n "${NOHW:-}" ] && MAXCPU=99999	# frames the CPU may forward where the switch should
PASS=0
FAIL=0
L3MDEV_V4=0
L3MDEV_V6=0
BR=br_l3c
RMAC=$(cat "/sys/class/net/$R1/address")
P1MAC=$(cat "/sys/class/net/$P1/address")
P2MAC=$(cat "/sys/class/net/$P2/address")

check() {
	local name=$1 ok=$2 detail=$3
	if [ "$ok" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "$name" "$detail"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "$name" "$detail"
	fi
}

tx_pkts() { cat "/sys/class/net/$1/statistics/tx_packets"; }

# The TTL or hop limit the requests arrive with at the gateway. The one of the replies says nothing about the
# hardware: the way back to the client is an on-link route, which the CPU routes.
CAP=$(mktemp); TD=
cap_start() {
	: >"$CAP.err"	# the last one says "listening" as well
	ip netns exec l3c_gw tcpdump -l -n -v -Q in -i "${2:-$P1}" "$1" >"$CAP" 2>"$CAP.err" & TD=$!
	need_cap "$CAP.err" "at the gateway"
}
cap_ttl() {
	sleep 0.2; cap_end "$TD" "$CAP.err"; TD=
	sed -n "s/.*$1 \([0-9]*\).*/\1/p" "$CAP" | sort -u | tr "\n" " " | sed "s/ $//"
}

cleanup() {
	trap "" INT TERM
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	[ -n "${FWD6:-}" ] && sysctl -qw net.ipv6.conf.all.forwarding="$FWD6"
	[ -n "${RPF:-}" ] && sysctl -qw net.ipv4.conf.all.rp_filter="$RPF"
	[ -n "${HASH:-}" ] && sysctl -qw net.ipv4.fib_multipath_hash_policy="$HASH"
	ip nexthop del id 4243 group 4241/4242 2>/dev/null; ip nexthop del id 4241 2>/dev/null; ip nexthop del id 4242 2>/dev/null
	ip -4 route del 203.0.113.128/25 2>/dev/null || true
	[ -n "$TD" ] && kill "$TD" 2>/dev/null
	rm -f "$CAP" "$CAP.err"
	[ -n "${NFT:-}" ] && nft delete table inet l3c 2>/dev/null
	ip -4 route del 203.0.113.0/24 2>/dev/null || true
	ip -4 route del 203.0.113.0/28 2>/dev/null || true
	ip -6 route del 2001:db8:113::/64 2>/dev/null || true
	for ns in l3c_gw l3c_cl; do ip netns del "$ns" 2>/dev/null || true; done
	netns_wait "$P1" "$P2"
	ip link set "$P1" address "$P1MAC" 2>/dev/null || true
	ip link set "$P2" address "$P2MAC" 2>/dev/null || true
	ip link del $BR 2>/dev/null || true
	for p in "$R1" "$R2"; do ip link set "$p" nomaster 2>/dev/null || true; done
	[ "$L3MDEV_V4" = 1 ] && ip -4 rule add pref 1000 l3mdev 2>/dev/null || true
	[ "$L3MDEV_V6" = 1 ] && ip -6 rule add pref 1000 l3mdev 2>/dev/null || true
}
trap cleanup EXIT
trap "exit 130" INT TERM

echo "# l3-hw-contract on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T'))"
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	ip -4 rule | grep -q l3mdev && { L3MDEV_V4=1; while ip -4 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
	ip -6 rule | grep -q l3mdev && { L3MDEV_V6=1; while ip -6 rule del pref 1000 l3mdev 2>/dev/null; do :; done; }
fi
if [ "$(ip -4 rule | grep -c -v -E 'lookup (local|main|default)')" != 0 ]; then
	echo "ABORT: non-default IPv4 policy rules active (disables L3 offload)"; exit 1
fi
FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1
FWD6=$(sysctl -n net.ipv6.conf.all.forwarding); sysctl -qw net.ipv6.conf.all.forwarding=1

# VLAN-aware bridge: VID 10 towards gateway (R1), VID 20 towards client (R2)
ip link add $BR address "$RMAC" type bridge vlan_filtering 1 vlan_default_pvid 0
ip link set "$R1" master $BR; ip link set "$R2" master $BR
# The far ends get an address of their own before anything comes up. With the switch's they would share the IPv6
# link-local address with the router: whoever loses it is chance, and a router without it finds no client.
for p in "$P1 02:00:00:00:10:02" "$P2 02:00:00:00:20:02"; do
	ip link set "${p% *}" down; ip link set "${p% *}" address "${p#* }"
done
for p in "$R1" "$P1" "$R2" "$P2" $BR; do ip link set "$p" up; done
bridge vlan add dev "$R1" vid 10 pvid untagged
bridge vlan add dev "$R2" vid 20 pvid untagged
bridge vlan add dev $BR vid 10 self; bridge vlan add dev $BR vid 20 self
for v in 10 20; do
	ip link add link $BR name $BR.$v type vlan id $v
	ip link set $BR.$v up
done
ip addr add 198.51.100.1/24 dev $BR.10; ip -6 addr add 2001:db8:10::1/64 dev $BR.10 nodad
ip addr add 192.0.20.1/24 dev $BR.20;   ip -6 addr add 2001:db8:20::1/64 dev $BR.20 nodad

# Gateway namespace (P1)
ip netns add l3c_gw; ip link set "$P1" netns l3c_gw
ip -n l3c_gw link set lo up
ip -n l3c_gw addr add 203.0.113.1/32 dev lo
ip -n l3c_gw addr add 203.0.113.20/32 dev lo
ip -n l3c_gw -6 addr add 2001:db8:113::1/128 dev lo nodad
ip -n l3c_gw link set "$P1" address 02:00:00:00:10:02
ip -n l3c_gw link set "$P1" up
ip -n l3c_gw addr add 198.51.100.2/24 dev "$P1"
ip -n l3c_gw -6 addr add 2001:db8:10::2/64 dev "$P1" nodad
ip -n l3c_gw route add default via 198.51.100.1
ip -n l3c_gw -6 route add default via 2001:db8:10::1

# Client namespace (P2)
ip netns add l3c_cl; ip link set "$P2" netns l3c_cl
ip -n l3c_cl link set lo up
ip -n l3c_cl link set "$P2" address 02:00:00:00:20:02
ip -n l3c_cl link set "$P2" up
ip -n l3c_cl addr add 192.0.20.2/24 dev "$P2"
ip -n l3c_cl -6 addr add 2001:db8:20::2/64 dev "$P2" nodad
ip -n l3c_cl route add default via 192.0.20.1
ip -n l3c_cl -6 route add default via 2001:db8:20::1

need_link "$R1" "$R2" "l3c_gw:$P1" "l3c_cl:$P2"

for d in $BR.10 $BR.20; do	# until DAD is done with the link-local addresses
	for _ in $(seq 1 30); do
		ip -6 addr show dev $d scope link | grep inet6 | grep -qv "tentative\|dadfailed" && break
		sleep 0.1
	done
done
for d in $BR.10 $BR.20; do
	ip -6 addr show dev $d dadfailed 2>/dev/null | grep -q inet6 && { echo "ABORT: $d lost its IPv6 link-local address to a duplicate"; exit 1; }
done
ping -c 1 -W 1 198.51.100.2 >/dev/null ||
	ping -c 2 -W 1 198.51.100.2 >/dev/null ||
	{ echo "ABORT: router cannot reach IPv4 gw"; exit 1; }
ping -6 -c 1 -W 1 2001:db8:10::2 >/dev/null ||
	ping -6 -c 2 -W 1 2001:db8:10::2 >/dev/null ||
	{ echo "ABORT: router cannot reach IPv6 gw"; exit 1; }
ip netns exec l3c_cl ping -c 1 -W 1 192.0.20.1 >/dev/null ||
	ip netns exec l3c_cl ping -c 2 -W 1 192.0.20.1 >/dev/null ||
	{ echo "ABORT: client cannot reach IPv4 router"; exit 1; }
ip netns exec l3c_cl ping -6 -c 1 -W 1 2001:db8:20::1 >/dev/null ||
	ip netns exec l3c_cl ping -6 -c 2 -W 1 2001:db8:20::1 >/dev/null || { echo "ABORT: client cannot reach IPv6 router"; exit 1; }

ip route add 203.0.113.0/24 via 198.51.100.2 dev $BR.10
ip -6 route add 2001:db8:113::/64 via 2001:db8:10::2 dev $BR.10
offloaded() { route_wait -4 203.0.113.0/24; route_wait -6 2001:db8:113::/64; }
offloaded

[ -n "${NOHW:-}" ] || ip route show 203.0.113.0/24 | grep -q "rt_offload\|rt_trap" ||
	{ echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0; }

# 1. IPv4 HW forwarding (CPU egress tx=0, TTL decremented from 64 to 63)
cap_start "icmp[icmptype] = icmp-echo and dst 203.0.113.1"
t0=$(tx_pkts $BR.10)
out=$(ip netns exec l3c_cl ping -c "$N" -i 0.05 -W 1 -t 64 203.0.113.1 2>/dev/null)
t1=$(tx_pkts $BR.10)
rx=$(echo "$out" | awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2}'); rx=${rx:-0}
ttl=$(cap_ttl "ttl"); dt=$((t1 - t0))
[ "$rx" -ge "$N" ] && [ "$dt" -le "$MAXCPU" ] && [ "$ttl" = 63 ] && ok=1 || ok=0
check "1. IPv4 HW offload, request arrives with ttl 63" "$ok" "rx=$rx/$N cpu_tx=$dt ttl=${ttl:-none seen}"

# 2. IPv4 TTL=1 trapped to CPU -> Time Exceeded
out=$(ip netns exec l3c_cl ping -c 5 -i 0.1 -W 1 -t 1 203.0.113.1 2>&1 || true)
te=$(echo "$out" | grep -ci "Time to live exceeded" || true)
[ "$te" -ge 3 ] && ok=1 || ok=0
check "2. IPv4 TTL=1 exception trapped to CPU" "$ok" "time_exceeded=$te/5"

# 3. IPv6 HW forwarding (CPU egress tx=0, Hop Limit decremented)
cap_start "icmp6 and ip6[40] = 128 and dst 2001:db8:113::1"
t0=$(tx_pkts $BR.10)
out=$(ip netns exec l3c_cl ping -6 -c "$N" -i 0.05 -W 1 -t 64 2001:db8:113::1 2>/dev/null)
t1=$(tx_pkts $BR.10)
rx=$(echo "$out" | awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2}'); rx=${rx:-0}
hl=$(cap_ttl "hlim"); dt=$((t1 - t0))
[ "$rx" -ge "$N" ] && [ "$dt" -le "$MAXCPU" ] && [ "$hl" = 63 ] && ok=1 || ok=0
check "3. IPv6 HW offload, request arrives with hop limit 63" "$ok" "rx=$rx/$N cpu_tx=$dt hlim=${hl:-none seen}"

# 4. IPv6 Hop Limit=1 trapped to CPU -> Time Exceeded
out=$(ip netns exec l3c_cl ping -6 -c 5 -i 0.1 -W 1 -t 1 2001:db8:113::1 2>&1 || true)
te=$(echo "$out" | grep -ci "Time exceeded" || true)
[ "$te" -ge 3 ] && ok=1 || ok=0
check "4. IPv6 Hop Limit=1 exception trapped to CPU" "$ok" "time_exceeded=$te/5"

# 5. GW_MAC_ERR: frame to routed prefix 203.0.113.20 with non-switch DMAC must be L2-bridged
bridge vlan add dev "$R1" vid 20
ip -n l3c_gw link add link "$P1" name "$P1.20" type vlan id 20
ip -n l3c_gw link set "$P1.20" address 02:00:00:00:20:99
ip -n l3c_gw link set "$P1.20" up
ip -n l3c_gw addr add 203.0.113.20/24 dev "$P1.20"
ip -n l3c_cl route add 203.0.113.20/32 dev "$P2"
ip -n l3c_cl neigh replace 203.0.113.20 lladdr 02:00:00:00:20:99 dev "$P2" nud permanent
ip -n l3c_gw route add 192.0.20.2/32 dev "$P1.20"
ip -n l3c_gw neigh replace 192.0.20.2 lladdr 02:00:00:00:20:02 dev "$P1.20" nud permanent
# The leg itself first, with an address no route covers
ip -n l3c_gw addr add 192.0.21.3/24 dev "$P1.20"; ip -n l3c_cl addr add 192.0.21.2/24 dev "$P2"
sleep 0.5
leg=1; ip netns exec l3c_cl ping -c 1 -W 1 192.0.21.3 >/dev/null 2>&1 ||
	ip netns exec l3c_cl ping -c 3 -W 1 192.0.21.3 >/dev/null 2>&1 || leg=0
ip -n l3c_cl addr del 192.0.21.2/24 dev "$P2"
# Bridged means that the requests arrive in VLAN 20, with the TTL they were sent with. The replies say nothing about
# it: the gateway sends them with a TTL of its own.
cap_start "icmp[icmptype] = icmp-echo and dst 203.0.113.20" "$P1.20"
out=$(ip netns exec l3c_cl ping -c 10 -i 0.05 -W 1 -t 64 203.0.113.20 2>/dev/null)
rx=$(echo "$out" | awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2}'); rx=${rx:-0}
ttl=$(cap_ttl "ttl")
if [ "$leg" = 1 ]; then
	[ "$rx" -ge 10 ] && [ "$ttl" = 64 ] && ok=1 || ok=0
	check "5. GW_MAC_ERR: non-switch DMAC on routed prefix bridged" "$ok" "rx=$rx/10 ttl at the gateway=${ttl:-none seen} (want 64)"
else
	echo "SKIP: 5. GW_MAC_ERR: the tagged leg to $P1.20 does not work (standalone ports that filter by VLAN drop it)"
fi
ip -n l3c_cl route del 203.0.113.20/32 2>/dev/null || true
ip -n l3c_gw link del "$P1.20" 2>/dev/null || true
bridge vlan del dev "$R1" vid 20 2>/dev/null || true

# 6. LPM order: more specific /28 blackhole overrides /24, then deleting /28 restores /24
ip route add blackhole 203.0.113.0/28
route_wait -4 203.0.113.0/28 "rt_.*"	# until the driver has said something about it
s0=$(ip netns exec l3c_cl cat "/sys/class/net/$P2/statistics/tx_packets")
rx_bh=$(ip netns exec l3c_cl ping -c 5 -i 0.05 -W 1 203.0.113.1 2>/dev/null | awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2}')
rx_bh=${rx_bh:-0}; a=$s0
for _ in $(seq 1 20); do	# RTL931x reads its counters every 3 s
	s0=$(($(ip netns exec l3c_cl cat "/sys/class/net/$P2/statistics/tx_packets") - a)); [ "$s0" -ge 5 ] && break; sleep 0.25
done
ip route del blackhole 203.0.113.0/28
sleep 0.5
offloaded
t0=$(tx_pkts $BR.10)
rx_ok=$(ip netns exec l3c_cl ping -c "$N" -i 0.05 -W 1 203.0.113.1 2>/dev/null | awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2}')
t1=$(tx_pkts $BR.10)
rx_ok=${rx_ok:-0}; dt=$((t1 - t0))
[ "$rx_bh" -eq 0 ] && [ "$s0" -ge 5 ] && [ "$rx_ok" -ge "$N" ] && [ "$dt" -le "$MAXCPU" ] && ok=1 || ok=0
check "6. LPM: /28 blackhole beats /24, delete restores HW /24" "$ok" "bh=$rx_bh/5 sent=$s0 restored=$rx_ok/$N cpu_tx=$dt"

# 7. MAC change on egress VLAN upper: traffic still works and follows MAC change cleanly
ip link set $BR.10 address 02:00:00:00:99:10
sleep 0.5
cap_start "ether src 02:00:00:00:99:10 and icmp[icmptype] = icmp-echo and dst 203.0.113.1"
rx_chg=$(ip netns exec l3c_cl ping -c 10 -i 0.05 -W 1 203.0.113.1 2>/dev/null | awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2}')
rx_chg=${rx_chg:-0}; cap_ttl "ttl" >/dev/null; new=$(grep -c "ttl 63" "$CAP")
ip link set $BR.10 address "$RMAC"
sleep 1.2	# a retry of the driver after 1 s
offloaded
t0=$(tx_pkts $BR.10)
rx_back=$(ip netns exec l3c_cl ping -c "$N" -i 0.05 -W 1 203.0.113.1 2>/dev/null | awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2}')
t1=$(tx_pkts $BR.10)
rx_back=${rx_back:-0}; dt=$((t1 - t0))
[ "$rx_chg" -ge 10 ] && [ "$new" -ge 10 ] && [ "$rx_back" -ge "$N" ] && [ "$dt" -le "$MAXCPU" ] && ok=1 || ok=0
check "7. Egress MAC change fallback + restore to HW offload" "$ok" "chg=$rx_chg/10 with_new_mac=$new/10 back=$rx_back/$N cpu_tx=$dt"

# 8. The local table comes before main
NFT=; nft add table inet l3c 2>/dev/null && NFT=1 &&
	nft add chain inet l3c in '{ type filter hook input priority -300; }' && nft add rule inet l3c in ip daddr 203.0.113.1 udp dport 4242 counter ||
	echo "NOTE: no nft: the cases 8 do not see whether the packets reach Linux, so a switch that drops them passes"
to_linux() { [ -z "$NFT" ] || nft list chain inet l3c in | sed -n 's/.*counter packets \([0-9]*\).*/\1/p'; }
send_udp() {	# sets GOT and IN: how many of 10 packets reach the gateway, and how many the input hook of the router
	IN=$(to_linux)
	cap_start "udp dst port 4242 and dst 203.0.113.1"
	ip netns exec l3c_cl bash -c 'for _ in {1..10}; do echo x >/dev/udp/203.0.113.1/4242; read -rt 0.02 <> <(:); done' 2>/dev/null
	cap_ttl "ttl" >/dev/null; GOT=$(grep -c "203\.0\.113\.1\.4242: " "$CAP")
	[ -z "$NFT" ] || IN=$(($(to_linux) - IN))
}
local_first() {	# <name> <type> <main route>
	local before during in
	route_wait -4 "$3"; send_udp; before=$GOT
	ip route add "$2" 203.0.113.1/32 dev $BR.10 table local || { echo "ABORT: no $2 route in the local table"; exit 1; }
	sleep 0.5; send_udp; during=$GOT in=${IN:-10}
	ip route del "$2" 203.0.113.1/32 dev $BR.10 table local
	sleep 0.5; route_wait -4 "$3"; send_udp
	[ "$before" -eq 10 ] && [ "$during" -eq 0 ] && [ "$in" -eq 10 ] && [ "$GOT" -eq 10 ] && ok=1 || ok=0
	check "$1" "$ok" "at the gateway: before=$before/10 during=$during (want 0) after=$GOT/10${NFT:+, to Linux: during=$in/10}"
}
local_first "8a. an address of the box inside the /24" local 203.0.113.0/24
local_first "8b. a broadcast address inside the /24" broadcast 203.0.113.0/24
ip route add 203.0.113.1/32 via 198.51.100.2 dev $BR.10
local_first "8c. a broadcast address that is a /32 in main" broadcast 203.0.113.1/32
ip route del 203.0.113.1/32 via 198.51.100.2 dev $BR.10

# 9. Options
route_wait -4 203.0.113.0/24
cap_start "icmp[icmptype] = icmp-echo and dst 203.0.113.1"
ip netns exec l3c_cl ping -R -c 10 -i 0.05 -W 1 203.0.113.1 >/dev/null 2>&1
cap_ttl "ttl" >/dev/null; n=$(grep -c "echo request" "$CAP"); rr=$(grep -c "RR.*[ ,]198\.51\.100\.1[^0-9]" "$CAP")
[ "$n" -eq 10 ] && [ "$rr" -eq 10 ] && ok=1 || ok=0
check "9a. IPv4 with a record route option" "$ok" "$n of 10 at the gateway, the router has recorded its address in $rr"

if command -v mausezahn >/dev/null 2>&1; then
	hex() { echo "${1//:/ }"; }
	cap_start "ip6 dst 2001:db8:113::1 and ip6[6] = 0"
	t0=$(tx_pkts $BR.10)
	# IPv6, 16 bytes behind the header, next header 0; there 4 bytes of padding, then UDP from port 9 to port 9
	ip netns exec l3c_cl mausezahn "$P2" -q -c 10 -d 20m "$(hex "$RMAC") 02 00 00 00 20 02 86 dd 60 00 00 00 00 10 00 40 \
20 01 0d b8 00 20 00 00 00 00 00 00 00 00 00 02 20 01 0d b8 01 13 00 00 00 00 00 00 00 00 00 01 \
11 00 01 04 00 00 00 00 00 09 00 09 00 08 00 00" >/dev/null 2>&1
	hl=$(cap_ttl "hlim"); n=$(grep -c "hlim" "$CAP"); dt=$(($(tx_pkts $BR.10) - t0))
	[ "$n" -eq 10 ] && [ "$hl" = 63 ] && [ "$dt" -ge 10 ] && ok=1 || ok=0
	check "9b. IPv6 with a hop-by-hop header" "$ok" "$n of 10 at the gateway, hlim=${hl:-none seen}, the CPU sent $dt"
else
	echo "SKIP: 9b. IPv6 with a hop-by-hop header: no mausezahn"
fi

# 10. rp_filter: 198.51.100.0/24 is behind the gateway, a packet from there that comes from the client is a fake
RPF=$(sysctl -n net.ipv4.conf.all.rp_filter); sysctl -qw net.ipv4.conf.all.rp_filter=0 "net.ipv4.conf.$BR/20.rp_filter=0"
ip -n l3c_cl addr add 198.51.100.99/32 dev lo
from() {	# <source>: how many of 10 requests reach the gateway
	cap_start "icmp[icmptype] = icmp-echo and src $1 and dst 203.0.113.1"
	ip netns exec l3c_cl ping -I "$1" -c 10 -i 0.05 -W 1 203.0.113.1 >/dev/null 2>&1
	cap_ttl "ttl" >/dev/null; grep -c "echo request" "$CAP"
}
route_wait -4 203.0.113.0/24
before=$(from 198.51.100.99)
sysctl -qw "net.ipv4.conf.$BR/20.rp_filter=1"; sleep 0.5
during=$(from 198.51.100.99); right=$(from 192.0.20.2)
sysctl -qw "net.ipv4.conf.$BR/20.rp_filter=0"; sleep 0.5
route_wait -4 203.0.113.0/24
after=$(from 198.51.100.99)
[ "$before" -eq 10 ] && [ "$during" -eq 0 ] && [ "$right" -eq 10 ] && [ "$after" -eq 10 ] && ok=1 || ok=0
check "10. rp_filter drops a wrong source" "$ok" "at the gateway: before=$before/10 with rp_filter=$during (want 0), right source $right/10, after=$after/10"

# 11. Two next hops on two MAC addresses of the gateway
if ip -n l3c_gw link add l3c_mv link "$P1" address 02:00:00:00:10:03 type macvlan mode bridge 2>/dev/null; then
	ip netns exec l3c_gw sysctl -qw net.ipv4.conf.all.arp_ignore=1 net.ipv4.conf.all.arp_announce=2 net.ipv4.conf.all.rp_filter=0
	ip -n l3c_gw addr add 198.51.100.3/32 dev l3c_mv; ip -n l3c_gw link set l3c_mv up
	ip -n l3c_gw addr add 203.0.113.129/32 dev lo
	HASH=$(sysctl -n net.ipv4.fib_multipath_hash_policy); sysctl -qw net.ipv4.fib_multipath_hash_policy=1	# ports count, too
	for _ in 1 2 3; do ping -c 1 -W 1 198.51.100.3 >/dev/null && break; done
	both() {	# <name>: 40 flows, each to one of the two
		local a b n
		route_wait -4 203.0.113.128/25 "rt_.*" 2
		ip netns exec l3c_gw tcpdump -l -n -e -Q in -i "$P1" "udp dst port 4243 and dst 203.0.113.129" >"$CAP" 2>"$CAP.err" & TD=$!
		need_cap "$CAP.err" "at the gateway"
		ip netns exec l3c_cl bash -c 'for _ in {1..40}; do echo x >/dev/udp/203.0.113.129/4243; read -rt 0.02 <> <(:); done' 2>/dev/null
		sleep 0.2; cap_end "$TD" "$CAP.err"; TD=
		a=$(grep -c "> 02:00:00:00:10:02" "$CAP"); b=$(grep -c "> 02:00:00:00:10:03" "$CAP"); n=$((a + b))
		[ "$n" -eq 40 ] && [ "$a" -ge 5 ] && [ "$b" -ge 5 ] && ok=1 || ok=0
		check "$1" "$ok" "$n of 40 flows arrive, $a over the first and $b over the second (want 5 or more over each)"
	}
	ip route add 203.0.113.128/25 nexthop via 198.51.100.2 dev $BR.10 nexthop via 198.51.100.3 dev $BR.10
	both "11a. a route with two next hops"
	ip route del 203.0.113.128/25
	if ip nexthop add id 4241 via 198.51.100.2 dev $BR.10 2>/dev/null && ip nexthop add id 4242 via 198.51.100.3 dev $BR.10 &&
		ip nexthop add id 4243 group 4241/4242 && ip route add 203.0.113.128/25 nhid 4243; then
		both "11b. a route with a group of next hops"
	else
		echo "SKIP: 11b. a route with a group of next hops: ip or the kernel does not know it"
	fi
else
	echo "SKIP: 11. two next hops: no macvlan"
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
