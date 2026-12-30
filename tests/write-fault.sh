#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# What is left when a table write fails? Every write of an action fails once, for a few actions of different modules.
#
# Each action (a route, a flower rule, a port that joins a bond, a VLAN device of a bridge that comes up) is done and undone once
# to count its table writes. Then it is
# repeated, and each time another write fails: once only that one, once all from there on until the driver has settled, so that
# its fallback fails as well. After each round:
#   - frames arrive, through the switch or the CPU, and by the way the kernel has chosen
#   - what the kernel says (rt_offload, the exit code of tc) is what happens
#   - once the action is undone, the tables are as they were before
#   - the same action without a failure works again
# 3f asks about two of them together: a flower rule that keeps its port out of the bond (RTL838x cannot tell the members apart
# with this one) does so until it is really gone, also if tc has deleted it.
# What is wrong at first but right within 12 s is a NOTE: when the switch takes no write, the driver can only try again. A round
# ends after three wrong answers.
#
# A healthy switch does not fail, so this needs a kernel with write-fault.diff (next to this file) applied. Without it the
# test is skipped. Not for a kernel anybody uses.
#
# A driver may answer an entry it cannot clear by taking the whole block out of service until the next boot (rtl_otto does). The rule
# no longer acts then, but 2d finds its entry in the table, and once no block is left tc takes no rule and 3f is skipped.
#
# Limits: rows that change by themselves (ageing, hit bits) are left out of the comparison, for the bond all of the L2 table, as the
# stations are learnt again with every link. Only writes through otto_table.c
# fail, no plain registers and no memory allocations.
#
# Usage: bash write-fault.sh <r1> <p1> <r2> <p2> [<r3> <p3>]     cable loops r1-p1, r2-p2, r3-p3; the bond needs all three
#   ACTIONS="route flower vlan lag"   only these     MAX=12   at most so many writes per round
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}; R3=${5:-}; P3=${6:-}
if [ -z "$R1" ] || [ -z "$P1" ] || [ -z "$R2" ] || [ -z "$P2" ]; then
	echo "Usage: $0 <r1> <p1> <r2> <p2> [<r3> <p3>]"; exit 2
fi
ACTIONS=${ACTIONS:-route flower vlan lag}; MAX=${MAX:-12}
PF=/sys/module/otto_table/parameters
DBG=/sys/kernel/debug/otto_tables
[ -w $PF/fault_nth ] || { echo "SKIP: the table driver has no fault_nth parameter (write-fault.diff)"; exit 0; }
[ -r $DBG/writes ] || mount -t debugfs none /sys/kernel/debug 2>/dev/null
[ -r $DBG/log ] && [ -w $PF/fault_tbl ] || { echo "ABORT: no $DBG/log or fault_tbl (debugfs, or an old write-fault.diff)"; exit 1; }
if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall forward hook is active (OpenWrt: /etc/init.d/firewall stop)"; exit 1
fi
for cmd in ip bridge ping awk dmesg; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
PORTS="$R1 $P1 $R2 $P2 $R3 $P3"
for p in $PORTS; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge or a bond"; exit 1; }
done

PASS=0; FAIL=0; N=5; K=0; L3MDEV=
BR=br_flt; BOND=bond_flt; GWNS=flt_gw; CLNS=flt_cl
T=$(mktemp -d)
declare -A MAC
for p in $PORTS; do MAC[$p]=$(cat "/sys/class/net/$p/address"); done
FWD4=$(sysctl -n net.ipv4.ip_forward)

check() {	# <name> <ok> [<detail>]
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "$1" "${3:-}"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "$1" "${3:-}"
	fi
}
down() {	# everything the test has built, between two set-ups and at the end
	echo 0 >$PF/fault_nth
	for p in $R2 $R3; do tc qdisc del dev "$p" clsact 2>/dev/null; done
	for r in 77 78 79; do ip route del 10.$r.0.0/16 2>/dev/null; done
	ip -n $GWNS link del bond_gw 2>/dev/null
	for ns in $GWNS $CLNS; do ip netns del $ns 2>/dev/null; done
	# shellcheck disable=SC2086
	netns_wait $P1 $P2 $P3
	for p in $R1 $R2 $R3; do ip link set "$p" nomaster 2>/dev/null; done
	for v in 10 20 30; do ip link del $BR.$v 2>/dev/null; done
	ip link del $BR 2>/dev/null; ip link del $BOND 2>/dev/null
	for p in $PORTS; do ip link set "$p" address "${MAC[$p]}" 2>/dev/null; ip link set "$p" up 2>/dev/null; done
}
cleanup() {
	trap "" INT TERM
	down
	echo 1 >$PF/fault_len
	sysctl -qw net.ipv4.ip_forward="$FWD4"
	for f in $L3MDEV; do ip "$f" rule add pref 1000 l3mdev 2>/dev/null; done
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

# --- The switch in the driver
arm() {	# <first write> <how many, 0: all> [<table> <row>: count only the writes to this row]
	echo 0 >$PF/fault_hits; echo "$2" >$PF/fault_len; echo "${3:--1}" >$PF/fault_tbl; echo "${4:-0}" >$PF/fault_idx
	echo 0 >$PF/fault_count; echo "$1" >$PF/fault_nth
}
settle() {	# until the driver has written nothing for 0.3 s, 3 s at most
	local a b=
	for _ in $(seq 1 11); do a=$(cat $PF/fault_count); [ "$a" = "$b" ] && return 0; b=$a; sleep 0.3; done
	return 1
}
# <log> <write>: its table as a number, its row, the how manieth write to that row it is, and the same for people. Not by its number
# in the log: with a bond the order depends on which link comes up first
where() { awk -v n="$2" '{c[$NF, $3]++} $1 == n {print $NF, $3, c[$NF, $3], $2 " " $3 ", " $4; exit}' "$1"; }

# --- The tables: only those somebody has written, without the counters
tables() { awk '$1 !~ /_LOG/ {print $1}' $DBG/writes; }
dump() { mkdir -p "$T/$1"; for t in $TABLES; do cat "$DBG/$t" >"$T/$1/$t"; done; }
changed() {	# <dump> <dump>: "<table> <row>" for each row that differs, but not those that change by themselves
	for t in $TABLES; do
		[ -e "$T/$1/$t" ] || continue
		awk -v t="$t" 'FILENAME == ARGV[1] {a[$1] = $0; next} {b[$1] = 1; if (a[$1] != $0) print t, $1}
			END {for (i in a) if (!(i in b)) print t, i}' "$T/$1/$t" "$T/$2/$t"
	done | tr -d : | sort -u >"$T/diff"
	if [ -s "$T/noise" ]; then grep -vxFf "$T/noise" "$T/diff"; else cat "$T/diff"; fi
}
short() { awk '{n[$1]++; if (n[$1] <= 3) r[$1] = r[$1] " " $2} END {for (t in n) printf("%s%s%s; ", t, r[t], (n[t] > 3 ? " and " (n[t] - 3) " more" : ""))}'; }

# --- Frames
echos() { ip netns exec $GWNS awk '/^Icmp:/{if (!h) {split($0, k); h = 1} else {for (i in k) if (k[i] == "InEchos") print $i}}' /proc/net/snmp; }
send() {	# <destination>: N echo requests of the client, sets GOT (arrived), CPU (sent by the CPU) and VIA2 (over the other gateway)
	local e c v
	e=$(echos); c=$(cat "/sys/class/net/$BR.10/statistics/tx_packets")
	v=$(ip netns exec $GWNS cat /sys/class/net/gw2/statistics/rx_packets)
	ip netns exec $CLNS ping -c $N -i 0.02 -W 0.5 -q "$1" >/dev/null 2>&1
	GOT=$(($(echos) - e)); CPU=$(($(cat "/sys/class/net/$BR.10/statistics/tx_packets") - c))
	VIA2=$(($(ip netns exec $GWNS cat /sys/class/net/gw2/statistics/rx_packets) - v))
}
flows() {	# 8 sources to the far end of the bond, sets GOT
	local e i pids=
	# The far end speaks first, as a station would: frames to an address the switch does not know are flooded, through one member
	ip netns exec $GWNS ping -c 1 -W 0.3 -q 192.0.2.101 >/dev/null 2>&1
	e=$(echos)
	for i in $(seq 1 8); do
		ip netns exec $CLNS ping -c 2 -i 0.05 -W 0.5 -q -I "192.0.2.$((100 + i))" 192.0.2.2 >/dev/null 2>&1 & pids="$pids $!"
	done
	# shellcheck disable=SC2086
	wait $pids
	GOT=$(($(echos) - e))
}

# --- The actions. <name>_do and <name>_undo, and <name>_done and <name>_undone, which print what is wrong after them. K is
# another number each time, so that what one round leaves behind is not in the way of the next one
route_do() { ip route add 10.77.$K.0/24 via 198.51.100.2 dev $BR.10; }
route_undo() { ip route del 10.77.$K.0/24; }
route_done() {
	local f
	send 10.77.$K.1; f=$(route_flag -4 10.77.$K.0/24)
	[ "$GOT" -eq $N ] || echo "$GOT of $N frames arrive"
	[ "$VIA2" -eq 0 ] || echo "$VIA2 of $N frames take the less specific route"
	[ "$f" = rt_offload ] && [ "$CPU" -ge $N ] && echo "the kernel says rt_offload, but the CPU forwards"
	[ "$f" != rt_offload ] && [ "$CPU" -eq 0 ] && echo "the kernel says ${f:-nothing}, but the switch forwards"
	[ -z "${1:-}" ] || [ "$f" = rt_offload ] || echo "not offloaded: ${f:-no flag}"
}
route_undone() {
	send 10.77.$K.1
	[ "$GOT" -eq $N ] || echo "$GOT of $N frames arrive"
	[ "$VIA2" -eq $N ] || echo "$((GOT - VIA2)) of $N frames still take the deleted route"
}
flower_do() { tc filter add dev "$R2" ingress pref 10 protocol ip flower skip_sw dst_ip 10.78.$K.9 action drop; }
flower_undo() { tc filter del dev "$R2" ingress pref 10; }
flower_done() {
	send 10.78.$K.9
	if [ "$RC" = 0 ]; then
		[ "$GOT" -eq 0 ] || echo "tc took the rule, but $GOT of $N frames pass"
	else
		[ "$GOT" -eq $N ] || echo "tc refused the rule, but only $GOT of $N frames pass"
		[ -z "${1:-}" ] || echo "tc refuses a rule without a failure"
	fi
	send 10.78.$K.1
	[ "$GOT" -eq $N ] || echo "another address: $GOT of $N frames pass"
}
flower_undone() { send 10.78.$K.9; [ "$GOT" -eq $N ] || echo "the rule is deleted, but only $GOT of $N frames pass"; }
# While it is down Linux takes no frame of VLAN 30, so the switch may not route one either
vlan_do() { ip link set $BR.30 up && ip neigh replace 203.0.113.2 lladdr 02:00:00:00:00:07 dev $BR.30 nud permanent; }
vlan_undo() { ip link set $BR.30 down; }
vlan_done() {
	send 10.79.0.1; [ "$GOT" -eq $N ] || echo "$GOT of $N frames arrive"
	send 10.78.0.1; [ "$GOT" -eq $N ] || echo "another VLAN: $GOT of $N frames arrive"
}
vlan_undone() {
	send 10.79.0.1; [ "$GOT" -eq 0 ] || echo "the device is down, but $GOT of $N frames are routed"
	send 10.78.0.1; [ "$GOT" -eq $N ] || echo "another VLAN: $GOT of $N frames arrive"
}
lag_do() { ip link set "$R3" down; ip link set "$R3" master $BOND || return; linked "$R1" "$R3" "$GWNS:$P3"; bond_ready $BOND $GWNS:bond_gw; return 0; }
lag_undo() { ip link set "$R3" nomaster; ip link set "$R3" down; bond_ready $BOND $GWNS:bond_gw; }
lag_done() {
	flows; [ "$GOT" -eq 16 ] || echo "$GOT of 16 frames arrive with two members"
	[ -z "${1:-}" ] || [ "$RC" = 0 ] || echo "the port does not join without a failure"
}
lag_undone() { flows; [ "$GOT" -eq 16 ] || echo "$GOT of 16 frames arrive with one member"; }

run() { "$1" >"$T/err" 2>&1; RC=$?; settle; }
again() {	# <seconds> <check> [strict]: repeats it until nothing is wrong; sets WHY, and LATE to the seconds if that took a while
	local t0 now
	t0=$(hw_now); LATE=
	while :; do
		WHY=$("$2" ${3:+"$3"}); WHY=${WHY//$'\n'/, }; now=$((($(hw_now) - t0) / 100))
		[ -z "$WHY" ] && { [ $now -lt 2 ] || LATE=$now; return 0; }
		[ $now -ge "$1" ] && return 1
		sleep 1
	done
}
healthy() {	# <action> [<seconds>]: does it work without a failure, 12 s at most? Sets WHY
	local w
	K=$((K + 1)); run "$1_do"
	again "${2:-12}" "$1_done" strict; w=$WHY
	[ "$RC" != 0 ] || run "$1_undo"
	WHY=$w; [ -z "$w" ]
}
blind() {	# <action> <check>: abort if the check likes the opposite of what it is for
	[ "$1" != lag ] || return 0	# frames arrive with one member as well as with two
	again 0 "$2"
	[ -n "$WHY" ] || { echo "ABORT: $2 finds nothing wrong where it has to"; exit 1; }
}
# <log>: the writes to try: all, or if they are too many the first, and of each table and caller the last one to its lowest and to
# its highest row: nothing writes that row again
positions() {
	if [ "$(wc -l <"$1")" -le "$MAX" ]; then awk '{print $1}' "$1"; return; fi
	awk '{k = $2 " " $4; r = $3 + 0; w[k, r] = $1; if (!(k in lo) || r < lo[k]) lo[k] = r; if (!(k in hi) || r > hi[k]) hi[k] = r}
		END {print 1; for (k in lo) {print w[k, lo[k]]; print w[k, hi[k]]}}' "$1" | sort -nu | head -n "$MAX"
}

learn() {	# <action>: note its writes anew. An entry that a failure has left in use is not taken again, so the rows can be others
	K=$((K + 1)); arm 0 1; run "$1_do"; cat $DBG/log >"$T/do"
	echo 0 >$PF/fault_count; run "$1_undo"; cat $DBG/log >"$T/undo"
}
round() {	# <no> <action> <do|undo> <1: one write fails, 0: all from there on> <log of its writes>
	local n first at tbl row nth try tried=0 bad=0 miss=0 late=0 left text t0 why took all
	all=$(wc -l <"$5")
	[ "$4" = 1 ] && text="one write fails" || text="all fail from one on"
	for n in $(positions "$5"); do
		[ $bad -lt 3 ] || { echo "  three are wrong, the rest of this round is left out"; break; }
		for try in 1 2; do
			K=$((K + 1))
			[ "$3" = do ] || { run "$2_do"; [ "$RC" = 0 ] || { echo "ABORT: $2 no longer works without a failure"; exit 1; }; }
			read -r tbl row nth at < <(where "$5" "$n")
			arm "$nth" "$4" "$tbl" "$row"; run "$2_$3"; first=$(cat $PF/fault_hits); echo 0 >$PF/fault_nth
			[ "$first" = 0 ] || break
			[ "$3" = undo ] || run "$2_undo"
			[ $try = 2 ] || learn "$2"
		done
		[ "$first" != 0 ] || { miss=$((miss + 1)); continue; }
		tried=$((tried + 1))
		again 12 "$2_${3}ne"; why=$WHY; took=$LATE
		if [ "$3" = do ] && [ "$RC" = 0 ]; then run "$2_undo"; fi
		dump now; left=$(changed base now)
		# the driver may clean up a little later
		if [ -n "$left" ]; then sleep 6; dump now; left=$(changed base now); fi
		if [ -n "$left" ]; then why="${why:+$why; }left in the tables: $(echo "$left" | short)"; rm -rf "$T/base"; mv "$T/now" "$T/base"; fi
		# the next one needs a driver that is back to normal. A port that joins takes seconds, so only if something was wrong
		t0=$(hw_now)
		if { [ "$2" != lag ] || [ -n "$why" ]; } && ! healthy "$2"; then
			why="${why:+$why; }without a failure after that: $WHY"
			if healthy "$2" 75; then why="$why (works after $((($(hw_now) - t0) / 100)) s)"; else STOP=1; fi
		fi
		if [ -n "$why" ]; then
			bad=$((bad + 1)); echo "  write $n of $all ($at): $why"
			[ -z "$STOP" ] || { echo "  and still not after 75 s more"; break; }
		elif [ -n "$took" ]; then
			late=$((late + 1)); echo "NOTE: $2 $3, write $n of $all ($at): right after $took s"
		fi
	done
	[ $tried -gt 0 ] || { echo "SKIP: $1 $2 $3: no write failed"; return; }
	[ $bad = 0 ] && ok=1 || ok=0
	check "$1 $2 $3, $text" $ok "$((tried - bad)) of $tried right, $late of them late, $miss not reached, $all writes"
}
action() {	# <no> <action>
	local t0 left
	t0=$(hw_now); STOP=
	healthy "$2" || { echo "SKIP: $1. $2 does not work here without a failure: $WHY"; return; }
	TABLES=$(tables)
	[ "$2" != lag ] || TABLES=$(echo "$TABLES" | grep -v "_L2_UC$")
	# twice: rows that differ afterwards change by themselves
	: >"$T/noise"; dump n1; healthy "$2"; dump n2; healthy "$2"; dump base
	{ changed n1 n2; changed n2 base; } | sort -u >"$T/noise.new"; mv "$T/noise.new" "$T/noise"
	# Count the writes, and see that the checks can fail: before the action, after it, and in the tables
	K=$((K + 1)); RC=0
	blind "$2" "$2_done"
	arm 0 1; run "$2_do"; cat $DBG/log >"$T/do"
	again 12 "$2_done"; blind "$2" "$2_undone"
	dump now; left=$(changed base now | short)
	[ -n "$left" ] || { echo "ABORT: no table shows $2, so the comparison proves nothing"; exit 1; }
	echo 0 >$PF/fault_count; run "$2_undo"; cat $DBG/log >"$T/undo"
	awk -v a="$2" '{k = $2 " from " $4; if (!n[k]++) o[++c] = k} END {for (i = 1; i <= c; i++) print "# " a ": " n[o[i]] " x " o[i]}' "$T/do" "$T/undo"
	round "$1a" "$2" do 1 "$T/do"
	[ -n "$STOP" ] || round "$1b" "$2" do 0 "$T/do"
	[ -n "$STOP" ] || round "$1c" "$2" undo 1 "$T/undo"
	[ -n "$STOP" ] || round "$1d" "$2" undo 0 "$T/undo"
	if [ -n "$STOP" ]; then check "$1e $2 works again without a failure" 0 "the rest of $2 was left out"
	else healthy "$2" && ok=1 || ok=0; check "$1e $2 works again without a failure" $ok "$WHY"; fi
	echo "# $2: $((($(hw_now) - t0) / 100)) s, $(wc -l <"$T/noise") rows not compared, tables: $(echo "$TABLES" | tr '\n' ' ')"
}

keeps_out() {	# R1 is in the bond, R3 is not and is down
	local t0 why=
	# The keys of case 10 in tc-flower-lag: with these two RTL838x has no room for a port mask
	if ! tc qdisc add dev "$R3" clsact 2>"$T/err" || ! tc filter add dev "$R3" ingress pref 10 protocol ip flower skip_sw \
		dst_mac 02:00:00:00:03:09 dst_ip 10.79.0.9 action drop 2>"$T/err"; then
		echo "SKIP: 3f. the switch does not take the rule: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"; return
	fi
	if ip link set "$R3" master $BOND 2>/dev/null; then
		ip link set "$R3" nomaster; ip link set "$R3" down
		echo "SKIP: 3f. a port with this rule may join the bond"; return
	fi
	arm 1 0; tc filter del dev "$R3" ingress pref 10
	[ "$(cat $PF/fault_hits)" -gt 0 ] || { echo 0 >$PF/fault_nth; echo "SKIP: 3f. no write failed"; return; }
	ip link set "$R3" master $BOND 2>/dev/null && why="it joins while the rule is still in the switch"
	echo 0 >$PF/fault_nth
	t0=$(hw_now)
	until [ -n "$why" ] || ip link set "$R3" master $BOND 2>/dev/null; do
		[ $((($(hw_now) - t0) / 100)) -lt 12 ] || why="it may still not join 12 s after that"
		sleep 0.3
	done
	if [ -z "$why" ]; then
		linked "$R1" "$R3" "$GWNS:$P3"; bond_ready $BOND $GWNS:bond_gw
		again 12 lag_done; why=$WHY
	fi
	[ -z "$why" ] && ok=1 || ok=0
	check "3f a rule that could not be deleted keeps its port out" $ok "$why"
}

wrong() { echo a; echo b; }
again 0 wrong; [ "$WHY" = "a, b" ] || { echo "ABORT: this shell loses what the checks say"; exit 1; }

want() { case " $ACTIONS " in *" $1 "*) return 0 ;; esac; return 1; }
MARK="write-fault $$"; echo "$MARK" >/dev/kmsg
echo "# write-fault on $R1-$P1 / $R2-$P2${R3:+ / $R3-$P3} ($(uname -r), $(date '+%F %T'))"
START=$(hw_now)

if want route || want flower || want vlan; then
	# with an l3mdev rule the driver may offload no routes
	if [ -z "$(ip -d link show type vrf 2>/dev/null)" ]; then
		for f in -4 -6; do ip $f rule del pref 1000 l3mdev 2>/dev/null && L3MDEV="$L3MDEV $f"; done
	fi
	sysctl -qw net.ipv4.ip_forward=1
	ip link add $BR address "${MAC[$R1]}" type bridge vlan_filtering 1 vlan_default_pvid 0 mcast_snooping 0
	for p in "$R1" "$R2"; do ip link set "$p" master $BR; ip link set "$p" up; done
	ip link set $BR up
	bridge vlan add dev "$R1" vid 10 pvid untagged; bridge vlan add dev "$R2" vid 20 pvid untagged
	for v in 10 20; do bridge vlan add dev $BR vid $v self; ip link add link $BR name $BR.$v type vlan id $v; ip link set $BR.$v up; done
	ip addr add 198.51.100.1/24 dev $BR.10; ip addr add 192.0.2.1/24 dev $BR.20
	ip netns add $GWNS; ip netns add $CLNS
	ip link set "$P1" netns $GWNS; ip link set "$P2" netns $CLNS
	ip -n $GWNS link set lo up; ip -n $GWNS link set "$P1" address 02:00:00:00:00:06 up
	ip -n $GWNS link add link "$P1" name gw2 address 02:00:00:00:00:16 type macvlan mode bridge ||
		{ echo "ABORT: no macvlan (kmod-macvlan)"; exit 1; }
	# reports of IPv6 would count as frames
	for ns in $GWNS $CLNS; do ip netns exec $ns sysctl -qw net.ipv6.conf.all.disable_ipv6=1 2>/dev/null; done
	ip netns exec $GWNS sysctl -qw net.ipv4.conf.all.arp_ignore=1 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.gw2.rp_filter=0
	ip -n $GWNS link set gw2 up; ip -n $GWNS addr add 198.51.100.2/24 dev "$P1"; ip -n $GWNS addr add 198.51.100.3/32 dev gw2
	ip -n $GWNS route add local 10.77.0.0/16 dev lo; ip -n $GWNS route add local 10.78.0.0/16 dev lo
	ip -n $GWNS route add local 10.79.0.0/16 dev lo
	ip -n $GWNS route add default via 198.51.100.1
	ip -n $CLNS link set "$P2" address 02:00:00:00:00:07 up
	ip -n $CLNS addr add 192.0.2.2/24 dev "$P2"; ip -n $CLNS route add default via 192.0.2.1
	need_link "$R1" "$R2" "$GWNS:$P1" "$CLNS:$P2"
	# nothing may move by itself: all neighbours and addresses are static
	bridge fdb replace 02:00:00:00:00:06 dev "$R1" vlan 10 master static; bridge fdb replace 02:00:00:00:00:16 dev "$R1" vlan 10 master static
	bridge fdb replace 02:00:00:00:00:07 dev "$R2" vlan 20 master static
	ip neigh replace 198.51.100.2 lladdr 02:00:00:00:00:06 dev $BR.10 nud permanent
	ip neigh replace 198.51.100.3 lladdr 02:00:00:00:00:16 dev $BR.10 nud permanent
	ip neigh replace 192.0.2.2 lladdr 02:00:00:00:00:07 dev $BR.20 nud permanent
	for r in 77 78 79; do ip route add 10.$r.0.0/16 via 198.51.100.3 dev $BR.10; done
	# VLAN 30: the client sends to 10.79.0.0/16 there, with a tag
	bridge vlan add dev "$R2" vid 30; bridge vlan add dev $BR vid 30 self
	ip link add link $BR name $BR.30 type vlan id 30; ip addr add 203.0.113.1/24 dev $BR.30
	bridge fdb replace 02:00:00:00:00:07 dev "$R2" vlan 30 master static
	ip -n $CLNS link add link "$P2" name v30 type vlan id 30; ip -n $CLNS link set v30 up; ip -n $CLNS addr add 203.0.113.2/24 dev v30
	ip -n $CLNS neigh replace 203.0.113.1 lladdr "${MAC[$R1]}" dev v30 nud permanent
	ip -n $CLNS route add 10.79.0.0/16 via 203.0.113.1
	cpu_calm $BR.10
	if [ -z "$(route_flag -4 10.77.0.0/16)" ] && ! route_wait -4 10.77.0.0/16; then
		echo "SKIP: 1. the driver offloads no routes"
	elif want route; then action 1 route; fi
	send 10.78.0.1
	[ "$GOT" -eq $N ] || { echo "ABORT: the client does not reach the far end any more ($GOT of $N)"; exit 1; }
	if want flower; then
		if tc qdisc add dev "$R2" clsact 2>/dev/null; then action 2 flower; else echo "SKIP: 2. no clsact qdisc (tc-full, kmod-sched-core)"; fi
	fi
	if want vlan; then action 5 vlan; fi
	down
fi

if want lag && [ -n "$P3" ]; then
	ip link set "$R1" down
	# Both ends are ports of this switch, and each writes its STP state to the same rows when its bond sees the link. The far
	# end is ready within 0.2 s, this one waits 0.4 s (updelay), so that the last write is always one for the bond that is tested
	if ip link add $BOND type bond mode balance-xor miimon 100 updelay 400 xmit_hash_policy layer2+3 2>/dev/null; then
		ip link set "$R1" master $BOND
		ip link add $BR address "${MAC[$R1]}" type bridge vlan_filtering 0 mcast_snooping 0
		ip link set $BOND master $BR; ip link set "$R2" master $BR
		for p in "$R1" "$R2" $BOND $BR; do ip link set "$p" up; done
		ip netns add $GWNS; ip netns add $CLNS
		ip link set "$P2" netns $CLNS
		for p in "$P1" "$P3"; do ip link set "$p" down; ip link set "$p" netns $GWNS; done
		ip -n $GWNS link add bond_gw type bond mode balance-xor miimon 20 xmit_hash_policy layer2+3
		for p in "$P1" "$P3"; do ip -n $GWNS link set "$p" master bond_gw; done
		ip -n $GWNS link set bond_gw address 02:00:00:00:12:02
		for p in lo "$P1" "$P3" bond_gw; do ip -n $GWNS link set "$p" up; done
		ip -n $GWNS addr add 192.0.2.2/24 dev bond_gw
		ip -n $CLNS link set "$P2" address 02:00:00:00:03:03 up
		ip -n $CLNS neigh replace 192.0.2.2 lladdr 02:00:00:00:12:02 dev "$P2" nud permanent
		for i in $(seq 1 8); do
			ip -n $CLNS addr add 192.0.2.$((100 + i))/24 dev "$P2"
			ip -n $GWNS neigh replace 192.0.2.$((100 + i)) lladdr 02:00:00:00:03:03 dev bond_gw nud permanent
		done
		ip link set "$R3" down
		need_link "$R1" "$R2" "$GWNS:$P1" "$CLNS:$P2"
		action 3 lag
		keeps_out
		down
	else
		echo "SKIP: 3. no bond (kmod-bonding)"
	fi
fi

n=$(dmesg | awk -v m="$MARK" 'p; index($0, m) {p = 1}' | grep -cE "WARNING:|BUG:|Oops|refcount_t|unregister_netdevice: waiting")
[ "$n" = 0 ] && ok=1 || ok=0
check "4. no kernel warning, and all devices could be removed" $ok "$n lines in the kernel log"
echo "# $((($(hw_now) - START) / 100)) s in all"
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
