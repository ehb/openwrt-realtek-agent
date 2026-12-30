#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does hardware routing recover from a table write that fails? (RTL838x / RTL839x, routes as PIE rules)
#
# The driver keeps routes, and the gate that keeps VLANs apart, as PIE rules. When a write fails, frames have to go to
# the CPU instead of being lost or routed to an old gateway, and the driver has to write the rules again without
# waiting for a change that may never come.
#
# A healthy switch does not fail, so this needs a kernel with write-fault.diff (next to this file) applied, which makes the
# next n writes to the table of the PIE rules fail. Without it the test is skipped. Not for a kernel anybody uses.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (gateway) and R2 <-> P2 (client). R1 and R2 are access ports of a
# VLAN-aware bridge, in VLAN 10 and 20.
#
# Usage: bash l3-write-failure.sh <r1> <p1> <r2> <p2>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}
if [ -z "$R1" ] || [ -z "$P1" ] || [ -z "$R2" ] || [ -z "$P2" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2>"
	echo "  Cable loops required: r1-p1 and r2-p2 (all 4 outside any bridge)"
	exit 2
fi
PF=/sys/module/otto_table/parameters
DBG=/sys/kernel/debug/otto_tables
[ -w $PF/fault_nth ] || { echo "SKIP: the table driver has no fault_nth parameter (write-fault.diff)"; exit 0; }
[ -r $DBG/log ] || mount -t debugfs none /sys/kernel/debug 2>/dev/null
[ -r $DBG/log ] || { echo "ABORT: no $DBG/log (debugfs)"; exit 1; }

# A firewall (fw4) rejects input and forwarding on ports outside its zones: every case then fails
if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall forward hook is active (OpenWrt: /etc/init.d/firewall stop)"; exit 1
fi
for cmd in ip bridge ping awk dmesg; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$R1" "$P1" "$R2" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

N=20
PASS=0
FAIL=0
L3MDEV=
BR=br_wf
GW=198.51.100.2
P1MAC=$(cat "/sys/class/net/$P1/address"); P2MAC=$(cat "/sys/class/net/$P2/address")
FWD4=$(sysctl -n net.ipv4.ip_forward)

check() {	# <name> <ok> [<detail>]
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-66s  %s\n" "$1" "${3:-}"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-66s  %s\n" "$1" "${3:-}"
	fi
}

TBL=-1
fail() {	# <n> [<nth>]: the next n writes of a PIE rule fail, or n from the nth on, 0: no more
	echo 0 >$PF/fault_nth
	[ "$1" -gt 0 ] || return 0
	echo "$1" >$PF/fault_len; echo -1 >$PF/fault_idx; echo "$TBL" >$PF/fault_tbl
	echo 0 >$PF/fault_hits; echo 0 >$PF/fault_count; echo "${2:-1}" >$PF/fault_nth
}
hits() { cat $PF/fault_hits; }

cleanup() {
	trap "" INT TERM
	fail 0; echo 0 >$PF/fault_idx; echo -1 >$PF/fault_tbl; echo 1 >$PF/fault_len
	for r in 113 114 115 116; do ip route del 203.0.$r.0/24 2>/dev/null; done
	for ns in wf_gw wf_cl; do ip netns del $ns 2>/dev/null; done
	netns_wait "$P1" "$P2"
	ip link set "$P1" address "$P1MAC" 2>/dev/null
	ip link set "$P2" address "$P2MAC" 2>/dev/null
	for p in "$R1" "$R2"; do bridge link set dev "$p" isolated off 2>/dev/null; ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	sysctl -qw net.ipv4.ip_forward="$FWD4"
	for f in $L3MDEV; do ip "$f" rule add pref 1000 l3mdev 2>/dev/null; done
}
trap cleanup EXIT
trap "exit 130" INT TERM

# The kernel log since the last mark, and what failed in it
mark() { M="l3-write-failure $1 $$"; echo "$M" >/dev/kmsg; }
since() { dmesg | awk -v m="$M" 'p; index($0, m) {p = 1}'; }
failed() { since | grep -c "not written\|not trapped"; }
later() {	# failures more than 3 s after the mark: attempts to write again, not the changes themselves
	dmesg | awk -v m="$M" '{t = $0; sub(/^\[ */, "", t); sub(/\].*/, "", t)} index($0, m) {t0 = t; next}
		t0 && /not written|not trapped/ && t - t0 > 3 {n++} END {print n + 0}'
}

echos() { ip netns exec wf_gw awk '/^Icmp:/{if (!h) {split($0, k); h = 1} else {for (i in k) if (k[i] == "InEchos") print $i}}' /proc/net/snmp; }
GWDEV=$BR.10	# the device the gateway is behind
tx() { cat "/sys/class/net/$GWDEV/statistics/tx_packets"; }
send() {	# [<destination>]: N echo requests, sets GOT (at the gateway) and CPU (what the CPU sent there)
	local e0 c0
	e0=$(echos); c0=$(tx)
	ip netns exec wf_cl ping -S 200000 -c $N -i 0.05 -W 1 -q "${1:-203.0.113.1}" >/dev/null 2>&1
	sleep 0.5
	GOT=$(($(echos) - e0)); CPU=$(($(tx) - c0))
}
hw() { [ "$GOT" -ge $N ] && [ "$CPU" -le 5 ]; }	# routed by the switch; the CPU sends some ARP
wait_hw() {	# <seconds> [<destination>]: until the switch routes, sets T
	local t0; t0=$(date +%s)
	while :; do
		send "${2:-}"; T=$(($(date +%s) - t0))
		hw && return 0
		[ "$T" -ge "$1" ] && return 1
	done
}
# The gate holds what Linux routes, so it takes a VLAN device on the bridge to change it
add_vlan() {
	bridge vlan add dev $BR vid "$1" self
	ip link add link $BR name "$BR.$1" type vlan id "$1"; ip link set "$BR.$1" up
}

echo "# l3-write-failure on $R1-$P1 / $R2-$P2 ($(uname -r), $(date '+%F %T'))"
# with an l3mdev rule the driver offloads no routes
if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
	for f in -4 -6; do ip $f rule del pref 1000 l3mdev 2>/dev/null && L3MDEV="$L3MDEV $f"; done
fi
sysctl -qw net.ipv4.ip_forward=1
ip link add $BR address "$(cat "/sys/class/net/$R1/address")" type bridge vlan_filtering 1 vlan_default_pvid 0
for p in "$R1" "$R2"; do ip link set "$p" master $BR; ip link set "$p" up; done
ip link set $BR up
bridge vlan add dev "$R1" vid 10 pvid untagged; bridge vlan add dev "$R2" vid 20 pvid untagged
add_vlan 10; add_vlan 20
ip addr add 198.51.100.1/24 dev $BR.10; ip addr add 192.0.2.1/24 dev $BR.20
ip netns add wf_gw; ip netns add wf_cl
ip link set "$P1" netns wf_gw; ip link set "$P2" netns wf_cl
ip -n wf_gw link set "$P1" address 02:00:00:00:00:06 up; ip -n wf_cl link set "$P2" address 02:00:00:00:00:07 up
ip -n wf_gw link set lo up
ip -n wf_gw addr add $GW/24 dev "$P1"; ip -n wf_gw route add default via 198.51.100.1
for r in 113 114 115 116; do ip -n wf_gw addr add 203.0.$r.1/32 dev lo; done
ip -n wf_cl addr add 192.0.2.2/24 dev "$P2"; ip -n wf_cl route add default via 192.0.2.1
need_link "$R1" "$R2" "wf_gw:$P1" "wf_cl:$P2"
sleep 2
ping -c 3 -W 1 $GW >/dev/null || { echo "ABORT: the router does not reach the gateway"; exit 1; }
ip route add 203.0.113.0/24 via $GW dev $BR.10
sleep 2

if ! ip route show 203.0.113.0/24 | grep -q "rt_"; then
	echo "SKIP: the driver offloads no routes"; exit 0
fi
wait_hw 10 && ok=1 || ok=0
check "1. the switch routes" $ok "gw=$GOT/$N cpu=$CPU"
[ $ok = 1 ] || exit 1

echo 0 >$PF/fault_count; add_vlan 30; sleep 0.5
TBL=$(awk '$2 ~ /_IACL$/ {print $NF; exit}' $DBG/log)
[ -n "$TBL" ] || { echo "SKIP: another VLAN of the bridge takes no PIE rule"; exit 0; }

# 2: one write of the gate fails. Either the driver writes it again at once, or a trap in its place sends everything to the CPU
# until it does
mark 2; fail 1
add_vlan 31; sleep 0.2
[ "$(hits)" -gt 0 ] || { echo "ABORT: no write has failed (an old write-fault.diff?)"; exit 1; }
f=$(failed); send
[ "$GOT" -ge $N ] && ok=1 || ok=0
check "2a. nothing is lost after a failed write of the gate" $ok "gw=$GOT/$N cpu=$CPU failures=$f"
wait_hw 12 && ok=1 || ok=0
check "2b. the switch routes again without another change" $ok "after $T s gw=$GOT/$N cpu=$CPU"

# 3: the trap in its place fails as well. After the success nobody writes, so a failure set up then hits nothing
mark 3; fail 1000
add_vlan 32; sleep 17
l=$(later)
[ "$l" -ge 2 ] && ok=1 || ok=0
check "3a. the driver tries again while writes fail" $ok "$l attempts from 3 to 17 s"
fail 0; sleep 7
fail 1; sleep 7
p=$(hits); fail 0; send
hw && [ "$l" -ge 1 ] && [ "$p" = 0 ] && ok=1 || ok=0
check "3b. and stops once they succeed" $ok "$p writes afterwards gw=$GOT/$N cpu=$CPU"

# 4: several changes fail in a row, which must not put off the next attempt
mark 4; fail 1000
for v in 33 34 35; do add_vlan $v; done
sleep 12
f=$(failed); l=$(later)
[ "$l" -ge 1 ] && ok=1 || ok=0
check "4a. the next attempt comes soon after several failures" $ok "$f failures, $l of them after 3 s"
fail 0; add_vlan 36; sleep 0.5; fail 1; sleep 7
p=$(hits); fail 0; send
hw && [ "$p" = 0 ] && ok=1 || ok=0
check "4b. a change is written at once while an attempt waits" $ok "$p writes afterwards gw=$GOT/$N cpu=$CPU"

# 5: both ports are isolated, so the CPU routes. As one is no longer, the route is written again, and that fails
bridge link set dev "$R1" isolated on; bridge link set dev "$R2" isolated on; sleep 2
mark 5; fail 1
bridge link set dev "$R1" isolated off; sleep 0.2
f=$(failed)
wait_hw 12 && [ "$f" -ge 1 ] && ok=1 || ok=0
check "5. a route that was not written comes back" $ok "after $T s gw=$GOT/$N cpu=$CPU failures=$f"

# 6: the gateway goes, and the trap that should replace its route is not written, nor anything the driver writes instead for
# 0.2 s (the kernel reports a deleted neighbour twice, the driver may try once or twice). With both ports isolated a second rule traps
# what the first one leaves out, so the CPU gets the frames. The next change of isolation must not bring the old route
# back: the gateway has another MAC address by then, and frames to the old one are lost
state() { route_flag -4 "203.0.$1.0/24"; }
gateway_gone() {	# <last byte of its new MAC address>: sets f, how many attempts failed, and w, how many writes
	ip -n wf_gw link set "$P1" address "02:00:00:00:00:$1"
	fail 1000; ip neigh del $GW dev $BR.10; sleep 0.2
	w=$(hits); fail 0; f=$(since | grep -c "not trapped")
}
bridge link set dev "$R1" isolated on; sleep 2
mark 6; gateway_gone 66
bridge link set dev "$R2" isolated off; sleep 0.3
send
[ "$f" -ge 1 ] && [ "$GOT" -ge $N ] && ok=1 || ok=0
check "6a. a change does not bring the route to the old gateway back" $ok "gw=$GOT/$N cpu=$CPU failed traps=$f ($w writes)"
wait_hw 40 && ok=1 || ok=0
check "6b. the switch routes to the new address of the gateway" $ok "after $T s gw=$GOT/$N cpu=$CPU"
# the same without any change and without traffic: the driver gets rid of the old address by itself, with a trap or by
# placing its routes again. A route left with it loses all frames, and the CPU sees none that makes it look for the gateway
bridge link set dev "$R2" isolated on; ping -c 2 -W 1 $GW >/dev/null; sleep 3
mark 6c; gateway_gone 67; sleep 7
s=$(state 113); send
[ "$f" -ge 1 ] && [ "$GOT" -ge $N ] && ok=1 || ok=0
check "6c. the driver gets rid of the old address by itself" $ok "gw=$GOT/$N cpu=$CPU route=$s failed traps=$f"
# and with the old address turning up on another port before that, which has the driver place the routes of the first port
# again. This one must not come back with the old address. R2 joins VLAN 10 well before, as a change of the VLANs has the
# driver write the trap at once
bridge vlan add dev "$R2" vid 10
ping -c 2 -W 1 $GW >/dev/null; sleep 3
s=$(state 113)
mark 6d; gateway_gone 69
bridge fdb replace 02:00:00:00:00:67 dev "$R2" vlan 10 master static; sleep 7
s="$s, then $(state 113)"; send
[ "${s%%,*}" = rt_offload ] && [ "$f" -ge 1 ] && [ "$GOT" -ge $N ] && ok=1 || ok=0
check "6d. also when the old address moves to another port" $ok "gw=$GOT/$N cpu=$CPU route=$s failed traps=$f"
bridge fdb del 02:00:00:00:00:67 dev "$R2" vlan 10 master 2>/dev/null
bridge vlan del dev "$R2" vid 10; sleep 1

# 7: a route goes while only its second rule is in place. Its row has to be found, or the rows of the others no longer
# are where the driver counts them
ping -c 2 -W 1 $GW >/dev/null
ip route add 203.0.114.0/24 via $GW dev $BR.10; sleep 3
mark 7; gateway_gone 68
ip route del 203.0.113.0/24; sleep 1
m=$(since | grep -c "holds another route\|was not in hardware")
[ "$f" -ge 2 ] && [ "$m" -eq 0 ] && ok=1 || ok=0
check "7a. the row of a route that was not written is found" $ok "failed traps=$f rows not found=$m"
ip route add 203.0.115.0/24 via $GW dev $BR.10
bridge link set dev "$R2" isolated off; bridge link set dev "$R1" isolated off; sleep 7
wait_hw 40 203.0.114.1 && ok=1 || ok=0
check "7b. the other route still works" $ok "after $T s gw=$GOT/$N cpu=$CPU"
wait_hw 40 203.0.115.1 && ok=1 || ok=0
check "7c. and so does a new one" $ok "after $T s gw=$GOT/$N cpu=$CPU"

# 9: l3_route_offload is switched off and on, and one write of all that this takes fails, each in turn. Off only means that the
# CPU routes, and the driver can get there after any of them. On may fail, but then all frames still arrive and a second attempt does it
offload() { devlink dev param set "$DL" name l3_route_offload value "$1" cmode runtime 2>/dev/null; }
writes() {	# <0 or 1>: how many writes of a PIE rule it takes to switch
	echo 0 >$PF/fault_count; offload "$1"
	awk -v t="$TBL" '$NF == t {n++} END {print n + 0}' $DBG/log
}
DL=$(devlink dev param show 2>/dev/null | awk '/^[^ ]/ {d = $1; sub(/:$/, "", d)} $1 == "name" && $2 == "l3_route_offload" {print d; exit}')
if [ -n "$DL" ]; then
	off=$(writes 0); on=$(writes 1); wait_hw 10 203.0.114.1
	bad=; lost=
	for n in $(seq "$off"); do
		fail 1 "$n"; offload 0 || bad="$bad $n"
		h=$(hits); fail 0; [ "$h" = 1 ] || lost="$lost $n(no write failed)"
		send 203.0.114.1; [ "$GOT" -ge $N ] && [ "$CPU" -ge $N ] || lost="$lost $n(gw=$GOT cpu=$CPU)"
		offload 0; offload 1; wait_hw 10 203.0.114.1 || lost="$lost $n(not back)"
	done
	[ "$off" -gt 0 ] && [ -z "$bad$lost" ] && ok=1 || ok=0
	check "9a. l3_route_offload goes off whichever write fails" $ok "$off writes, refused after:${bad:- none} wrong after:${lost:- none}"
	bad=; lost=
	for n in $(seq "$on"); do
		offload 0; fail 1 "$n"; offload 1 || bad="$bad $n"
		fail 0; send 203.0.114.1; [ "$GOT" -ge $N ] || lost="$lost $n(gw=$GOT)"
		offload 1 && wait_hw 10 203.0.114.1 || lost="$lost $n(not back)"
	done
	[ "$on" -gt 0 ] && [ -z "$lost" ] && ok=1 || ok=0
	check "9b. and on again, if need be with a second attempt" $ok "$on writes, second attempt after:${bad:- none} wrong after:${lost:- none}"
else
	echo "SKIP: 9. no devlink parameter l3_route_offload"
fi

# 8: gateway and client are in a bridge without VLAN filtering, in two subnets. The bridge turns VLAN filtering on and its
# frames move to another VID, but the trap that should replace the route meanwhile is not written. The kernel confirms the
# gateway after that, which must not place the route in the old VID again. The gateway does not answer: its replies would
# leave through the same bridge and count as requests that the CPU routed
for r in 113 114 115; do ip route del "203.0.$r.0/24" 2>/dev/null; done
for p in "$R1" "$R2"; do ip link set "$p" nomaster; done
ip link del $BR; sleep 1
ip link add $BR address "$(cat "/sys/class/net/$R1/address")" type bridge vlan_filtering 0
for p in "$R1" "$R2"; do ip link set "$p" master $BR; done
ip link set $BR up; ip addr add 198.51.100.1/24 dev $BR; ip addr add 192.0.2.1/24 dev $BR
ip netns exec wf_gw sysctl -qw net.ipv4.icmp_echo_ignore_all=1
GWDEV=$BR
ip -n wf_gw neigh flush dev "$P1"; ip -n wf_cl neigh flush dev "$P2"; sleep 3
ping -c 2 -W 1 $GW >/dev/null
ip route add 203.0.116.0/24 via $GW dev $BR
if wait_hw 40 203.0.116.1; then
	mark 8; fail 1000
	ip link set $BR type bridge vlan_filtering 1; sleep 1
	fail 0; f=$(since | grep -c "not trapped"); sleep 7
	m=$(ip netns exec wf_gw cat "/sys/class/net/$P1/address")
	ip neigh replace $GW lladdr "$m" dev $BR nud stale; ping -c 2 -W 1 $GW >/dev/null; sleep 1
	send 203.0.116.1
	[ "$f" -ge 1 ] && [ "$GOT" -ge $N ] && ok=1 || ok=0
	check "8a. a route does not go back to the VID its bridge left" $ok "gw=$GOT/$N cpu=$CPU route=$(state 116) failed traps=$f"
	ip link set $BR type bridge vlan_filtering 0
	wait_hw 40 203.0.116.1 && ok=1 || ok=0
	check "8b. and is routed by the switch once the bridge is back" $ok "after $T s gw=$GOT/$N cpu=$CPU"
else
	echo "SKIP: 8. the switch does not route through a bridge without VLAN filtering (gw=$GOT/$N cpu=$CPU)"
fi

if dmesg | grep -q "no prefix route will be placed again"; then
	echo "NOTE: the driver no longer trusts its route rows: reboot before any other test of routing"
fi
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
