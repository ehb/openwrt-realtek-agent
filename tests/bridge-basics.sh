#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the switch forward as the bridge is configured? (RTL838x / RTL839x / RTL93xx)
#
# Asks what the kernel selftests bridge_vlan_unaware, bridge_vlan_aware and
# bridge_locked_port ask, in one go. Every frame has an address of its own, the
# captures run all the time and are read at the end, and ageing goes on while
# other questions are asked. A case names what failed: "flood off" that is
# ignored does not look like broken learning. A frame that arrives twice (by the
# switch and by the CPU) is an error too.
#
# Runs ON the switch with two cable loops: S1 <-> H1 and S2 <-> H2; S1 and S2 are
# the ports of the bridge, H1 and H2 the hosts.
#   U1-U5  VLAN-unaware bridge: forwarding, learning, flooding, ageing, PVID and tags do not matter
#   A1-A4  the first four again with VLAN filtering
#   A5     VLAN membership, untagged on one side, one address in two VLANs
#   L1     locked port                             L2  MAB (locked entries for unknown hosts): entries, refusals
#   L3     MAB: moving and flushing entries        L4  MAB and a tc redirect
#   L5     MAB on a bond before its first member joins: DSA does not hand MAB down
#   A6     a tag with another TPID is no tag
#   A7     priority tags (VID 0) count as untagged
#   A8     without a PVID nothing untagged gets in, however the PVID went away
#
# Usage: bash bridge-basics.sh <s1> <h1> <s2> <h2>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

S1=${1:-}; H1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$S1" ] || [ -z "$H1" ] || [ -z "$S2" ] || [ -z "$H2" ]; then
	echo "Usage: $0 <s1> <h1> <s2> <h2>"
	echo "  Cable loops required: s1-h1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
for cmd in ip bridge ping awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second and no -b or -M
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$S1" "$H1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

PASS=0
FAIL=0
BR=br_bb
AGE=10	# seconds
OLD1=$(cat "/sys/class/net/$H1/address"); OLD2=$(cat "/sys/class/net/$H2/address")
T=$(mktemp -d); TDS=; IDS=0; CASE=
: >"$T/expect"; : >"$T/failed"

cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	for ns in bb_h1 bb_h2; do ip netns del "$ns" 2>/dev/null || true; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$H1" ] && [ -d "/sys/class/net/$H2" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	ip link set "$H1" address "$OLD1" 2>/dev/null || true
	ip link set "$H2" address "$OLD2" 2>/dev/null || true
	[ -n "${CLSACT:-}" ] && tc qdisc del dev "$S1" clsact 2>/dev/null
	# DSA keeps the shortest ageing time, and counts the old one of the port it changes: only the second time it takes
	for i in 1 2; do ip link set $BR type bridge ageing_time 30000 2>/dev/null || true; done
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null || true; done
	ip link del bb_bond 2>/dev/null || true
	ip link del $BR 2>/dev/null || true
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

pause() { read -rt "$1" <> <(:) || true; }	# busybox sleep knows no fractions
# Where this trick does not wait, whole seconds have to do: too fast would look like a driver that is too slow
up() { awk '{print int($1 * 100)}' /proc/uptime; }
t0=$(up); pause 0.5; [ $(($(up) - t0)) -ge 40 ] || pause() { sleep 1; }
new() { IDS=$((IDS + 1)); printf -v "$1" '02:0a:00:00:%02x:%02x' $((IDS / 256)) $((IDS % 256)); }	# <variable>: an unused address
BC=ff:ff:ff:ff:ff:ff

# --- sending and expecting: what each frame should do is written down, and compared with the captures at the end ---
send() {	# <from host> <source> <destination> [tag bytes]
	local dev=$H1
	[ "$1" = 2 ] && dev=$H2
	ip netns exec "bb_h$1" mausezahn "$dev" -q -c 1 "$3 $2 ${4:-} 88:b5 42:52:49:44:47:45" >/dev/null 2>&1 ||
		echo "$CASE" >>"$T/failed"
	pause 0.1
}
fwd() {	# <what> <from host> <source> <destination> [tag bytes] [VID it arrives with: u, a number or any]
	send "$2" "$3" "$4" "${5:-}"; echo "$CASE;$1;$((3 - $2));$3;$4;${6:-u};1" >>"$T/expect"
}
blk() {	# the same, but it must not arrive
	send "$2" "$3" "$4" "${5:-}"; echo "$CASE;$1;$((3 - $2));$3;$4;any;0" >>"$T/expect"
}
is() { echo "$CASE;$1;;;;;$([ "$2" = 1 ] && echo ok || echo bad)" >>"$T/expect"; }	# <what> <1 if right>: known at once
skip() { echo "$CASE;$1;;;;;skip" >>"$T/expect"; }
na() { echo "$CASE;$1;;;;;na" >>"$T/expect"; }	# <what>: the driver refuses the setting, which is its right

entry() {	# <port> <address> [VID]: is there an entry, of the bridge or of the switch?
	bridge fdb show brport "$1" | grep -i "^$2 " | grep -v permanent | grep -q -E "${3:+vlan $3( |\$)}"
}
soon() { local i; for i in 1 2 3 4 5 6 7 8 9 10; do "$@" && return 0; pause 0.3; done; return 1; }
gone() { ! entry "$@"; }
flag() { bridge link set dev "$S2" "$1" "$2" 2>/dev/null; }	# <flag> <on or off>
t() { "$@" >/dev/null 2>&1 && echo 1 || echo 0; }	# <command>: 1 if it succeeds

# --- the questions that are the same with and without VLAN filtering ---
basics() {	# <U or A> <VID of an untagged frame in the FDB, or nothing>
	local k=$1 v=${2:-} a b c m
	CASE="${k}1. forwarding"
	is ping "$(t ip netns exec bb_h1 ping -c 3 -i 0.2 -W 1 -q 192.0.2.2)"
	is ping6 "$(t ip netns exec bb_h1 ping -6 -c 3 -i 0.2 -W 1 -q 2001:db8:1::2)"

	CASE="${k}2. learning"
	new a; new b; send 1 "$a" "$b"
	is learnt "$(t soon entry "$S1" "$a" $v)"
	new b; fwd "to a learnt address" 2 "$b" "$a"
	new b; send 2 "$a" "$b"
	is "moves to the other port" "$(t soon entry "$S2" "$a" $v)"
	is "leaves the old port" "$(t soon gone "$S1" "$a")"
	new a; bridge fdb add "$a" dev "$S1" master extern_learn ${v:+vlan $v} 2>/dev/null
	is "external entry present" "$(t entry "$S1" "$a" $v)"
	new b; send 2 "$a" "$b"
	is "external entry moves" "$(t soon entry "$S2" "$a" $v)"
	if bridge link set dev "$S1" learning off 2>/dev/null; then
		new a; new b; send 1 "$a" "$b"; pause 1
		is "learning off" "$(t gone "$S1" "$a")"
		bridge link set dev "$S1" learning on
	else na learning; fi

	CASE="${k}3. flooding"
	new KNOWN; new b; send 2 "$KNOWN" "$b"; soon entry "$S2" "$KNOWN"
	m=01:00:5e:01:02:03
	new a; new b; fwd "unknown unicast" 1 "$a" "$b"
	new a; fwd multicast 1 "$a" $m
	new a; fwd broadcast 1 "$a" $BC
	# One flag at a time: the kernel refuses the whole command if the driver does not know one of them
	if flag flood off; then
		new a; new b; blk "unknown unicast, flood off" 1 "$a" "$b"
		new a; fwd "known unicast, flood off" 1 "$a" "$KNOWN"
		flag flood on
		new a; new b; fwd "unknown unicast, flood on again" 1 "$a" "$b"
	else na flood; fi
	if flag mcast_flood off; then
		new a; blk "multicast, mcast_flood off" 1 "$a" $m
		flag mcast_flood on
		new a; fwd "multicast, mcast_flood on again" 1 "$a" $m
	else na mcast_flood; fi
	if flag bcast_flood off; then
		new a; blk "broadcast, bcast_flood off" 1 "$a" $BC
		flag bcast_flood on
		new a; fwd "broadcast, bcast_flood on again" 1 "$a" $BC
	else na bcast_flood; fi
}
# Ageing goes on while something else is asked: two entries on S1 that have to be left alone in between. DSA flushes a
# port when its learning is turned off, so nothing between these two may do that, and the look after 3 s has to find
# them: an entry that something else removed has not aged.
age_start() {	# <U or A> <VID>
	local a
	CASE="${1}4. ageing"
	new OLDDYN; new OLDEXT; new a
	send 1 "$OLDDYN" "$a"; T0=$SECONDS
	soon entry "$S1" "$OLDDYN"
	bridge fdb add "$OLDEXT" dev "$S1" master extern_learn ${2:+vlan $2} 2>/dev/null
	pause 3
	is "learnt entry there after 3 s" "$(t entry "$S1" "$OLDDYN" ${2:-})"
	is "external entry there after 3 s" "$(t entry "$S1" "$OLDEXT" ${2:-})"
}
ageing() {	# <U or A> <VID>: at least twice the ageing time after age_start()
	CASE="${1}4. ageing"
	while [ $((SECONDS - T0)) -lt $((2 * AGE)) ]; do sleep 1; done
	while ! gone "$S1" "$OLDDYN" && [ $((SECONDS - T0)) -lt $((3 * AGE)) ]; do sleep 1; done
	is "entry gone after $((3 * AGE)) s" "$(t gone "$S1" "$OLDDYN")"
	is "external entry stays" "$(t entry "$S1" "$OLDEXT" ${2:-})"
}
bridge_new() {	# <vlan_filtering>
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	ip link add $BR type bridge vlan_filtering "$1" ageing_time $((AGE * 100)) mcast_snooping 0
	for p in "$S1" "$S2"; do ip link set "$p" master $BR; done
	ip link set $BR up; sleep 1
}

echo "# bridge-basics on $S1-$H1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
ip link set "$S1" up; ip link set "$S2" up
host() {	# <number> <port>
	ip netns add "bb_h$1"; ip link set "$2" netns "bb_h$1"
	ip -n "bb_h$1" link set "$2" address "02:00:00:00:a$1:0$1"; ip -n "bb_h$1" link set "$2" up
	ip -n "bb_h$1" addr add "192.0.2.$1/24" dev "$2"; ip -n "bb_h$1" -6 addr add "2001:db8:1::$1/64" dev "$2" nodad
}
host 1 "$H1"; host 2 "$H2"
for i in $(seq 1 30); do
	[ "$(cat "/sys/class/net/$S1/carrier" 2>/dev/null)$(cat "/sys/class/net/$S2/carrier" 2>/dev/null)" = 11 ] && break
	sleep 1
done
[ "$(cat "/sys/class/net/$S1/carrier")$(cat "/sys/class/net/$S2/carrier")" = 11 ] || { echo "ABORT: no link on $S1 or $S2"; exit 1; }
for n in 1 2; do
	[ $n = 1 ] && d=$H1 || d=$H2
	# only the frames sent by send(): addresses 02:0a:..., or for that of the bridge their type
	ip netns exec bb_h$n tcpdump -l -n -e -i "$d" -Q in "ether[6:2] = 0x020a or ether proto 0x88b5" >"$T/h$n" 2>/dev/null & TDS="$TDS $!"
done
sleep 2

bridge_new 0
basics U
age_start U
CASE="U5. PVID and tags do not matter"
bridge vlan add vid 3 dev "$S1" pvid untagged 2>/dev/null
new a; new b; fwd "PVID changed" 1 "$a" "$b"; new a; fwd "PVID changed, back" 2 "$a" "$b"
bridge vlan del vid 3 dev "$S1" 2>/dev/null
new a; new b; fwd "PVID deleted" 1 "$a" "$b"; new a; fwd "PVID deleted, back" 2 "$a" "$b"
new a; new b; fwd "tag 100 kept" 1 "$a" "$b" "81:00 00:64" 100
ageing U

bridge_new 1
basics A 1
age_start A 1
CASE="A5. VLANs"
new a; new b; blk "not a member" 1 "$a" "$b" "81:00 00:64"
bridge vlan add vid 100 dev "$S1"; new a; new b; blk "only one side a member" 1 "$a" "$b" "81:00 00:64"
bridge vlan add vid 100 dev "$S2"; new a; new b; fwd tagged 1 "$a" "$b" "81:00 00:64" 100
bridge vlan add vid 100 dev "$S2" untagged; new a; new b; fwd "leaves untagged" 1 "$a" "$b" "81:00 00:64" u
bridge vlan add vid 100 dev "$S2"
new a; new b; send 1 "$a" "$b"; send 2 "$a" "$b" "81:00 00:64"
is "one address in two VLANs" "$([ "$(t soon entry "$S1" "$a" 1)$(t soon entry "$S2" "$a" 100)" = 11 ] && echo 1 || echo 0)"
bridge vlan add vid 10 dev "$S1"; bridge vlan del vid 10 dev "$S1"
new a; new b; fwd "another VLAN came and went" 1 "$a" "$b"

ageing A 1

# --- locked ports ---
CASE="L1. locked port"
if ! bridge link set dev "$S1" locked on 2>/dev/null; then
	skip "not supported"
else
	new ok1; new ok100
	new b; blk "no entry" 1 "$ok1" "$b"; new b; blk "no entry, VLAN 100" 1 "$ok100" "$b" "81:00 00:64"
	bridge fdb add "$ok1" dev "$S1" master static vlan 1; bridge fdb add "$ok100" dev "$S1" master static vlan 100
	new b; fwd "with an entry" 1 "$ok1" "$b"; new b; fwd "with an entry, VLAN 100" 1 "$ok100" "$b" "81:00 00:64" 100
	new b; blk "entry of another VLAN" 1 "$ok1" "$b" "81:00 00:64"
	new a; new b; blk "another address" 1 "$a" "$b"
	new a; fwd "towards the locked port" 2 "$a" "$ok1"
	# The switch knows these addresses, so it could forward the frames without asking the bridge
	new a; new c; send 2 "$a" "$ok1"; send 2 "$c" "$ok1"; soon entry "$S2" "$a" 1; soon entry "$S2" "$c" 1
	blk "an address of the other port" 1 "$a" "$c"
	is "which stays there" "$(t entry "$S2" "$a" 1)"
	blk "the address of the bridge" 1 "$(cat "/sys/class/net/$BR/address")" "$c"
	bridge link set dev "$S1" locked off
	new a; new b; fwd "unlocked" 1 "$a" "$b"
fi

mab() { ERR=$(bridge link set dev "$1" learning on locked on mab on 2>&1); }
nomab() { bridge link set dev "$1" learning on locked off mab off; }
locked() { bridge fdb get "$1" br $BR vlan 1 2>/dev/null | grep "dev $2 " | grep -q "locked"; }	# <address> <port>
known() { bridge fdb get "$1" br $BR vlan 1 >/dev/null 2>&1; }
CASE="L2. MAB: entries"
if ! mab "$S1"; then
	why=$(echo "$ERR" | head -1 | tr -d ';')
	skip "$why"
	CASE="L3. MAB: moving and flushing"; skip "$why"
	CASE="L4. MAB and a tc redirect"; skip "$why"
else
	new a; new b; blk "no entry" 1 "$a" "$b"
	is "locked entry created" "$(t soon locked "$a" "$S1")"
	new b; blk "locked entry" 1 "$a" "$b"
	bridge fdb replace "$a" dev "$S1" master static vlan 1
	new b; fwd "entry replaced" 1 "$a" "$b"
	is "no longer locked" "$(locked "$a" "$S1" && echo 0 || echo 1)"
	nomab "$S1"
	is "refused on an unlocked port" "$(bridge link set dev "$S1" learning on locked off mab on 2>/dev/null && echo 0 || echo 1)"
	nomab "$S1"
	is "refused without learning" "$(bridge link set dev "$S1" learning off locked on mab on 2>/dev/null && echo 0 || echo 1)"
	nomab "$S1"

	CASE="L3. MAB: moving and flushing"
	mab "$S1"
	new a; new b; send 1 "$a" "$b"
	is "locked entry created" "$(t soon locked "$a" "$S1")"
	new b; send 2 "$a" "$b"
	on2() { bridge fdb get "$a" br $BR vlan 1 2>/dev/null | grep -q "dev $S2 "; }
	is "moves to an unlocked port" "$(t soon on2)"
	if on2; then
		is "unlocked there" "$(locked "$a" "$S2" && echo 0 || echo 1)"
		new b; send 1 "$a" "$b"; pause 1
		is "does not move back" "$(t on2)"
	fi
	mab "$S2"
	new l1; new l2; new s1; new s2; new b
	bridge fdb add "$s1" dev "$S1" master static vlan 1; bridge fdb add "$s2" dev "$S2" master static vlan 1
	send 1 "$l1" "$b"; send 2 "$l2" "$b"
	is "locked entries on both ports" "$([ "$(t soon locked "$l1" "$S1")$(t soon locked "$l2" "$S2")" = 11 ] && echo 1 || echo 0)"
	bridge link set dev "$S1" mab off; pause 0.5
	is "MAB off flushes its locked entry" "$(known "$l1" && echo 0 || echo 1)"
	is "and no other" "$([ "$(t known "$l2")$(t known "$s1")$(t known "$s2")" = 111 ] && echo 1 || echo 0)"
	nomab "$S1"; nomab "$S2"

	CASE="L4. MAB and a tc redirect"
	if tc qdisc add dev "$S1" clsact 2>/dev/null && CLSACT=1 && tc filter add dev "$S1" ingress protocol all pref 1 handle 101 \
			flower action mirred egress redirect dev "$S2" 2>/dev/null; then
		mab "$S1"
		new a; new b; fwd redirected 1 "$a" "$b"; pause 1
		is "no locked entry" "$(locked "$a" "$S1" && echo 0 || echo 1)"
		tc filter del dev "$S1" ingress protocol all pref 1 handle 101 flower
		new b; blk "filter deleted" 1 "$a" "$b"
		is "locked entry then" "$(t soon locked "$a" "$S1")"
		nomab "$S1"
	else
		skip "no mirred redirect (kmod-sched-flower, kmod-sched-core)"
	fi
	[ -n "${CLSACT:-}" ] && tc qdisc del dev "$S1" clsact 2>/dev/null; CLSACT=
fi

CASE="A6. other TPID"
new a; new b; fwd "counts as untagged" 1 "$a" "$b" "88:a8 00:03 81:00 00:05" 3
is "learnt in the PVID" "$(t soon entry "$S1" "$a" 1)"
bridge vlan del vid 1 dev "$S1"; new a; new b; blk "no PVID" 1 "$a" "$b" "88:a8 00:03 81:00 00:05"
bridge vlan add vid 1 dev "$S1" pvid untagged

CASE="A7. priority tag"
new a; new b; fwd "PVID 1" 1 "$a" "$b" "81:00 60:00" any
ip link set $BR type bridge vlan_default_pvid 10
new a; new b; fwd "default PVID changed to 10" 1 "$a" "$b" "81:00 60:00" any
ip link set $BR type bridge vlan_default_pvid 1

CASE="A8. no PVID"
nothing() { new a; new b; blk "untagged, $1" 1 "$a" "$b"; new a; new b; blk "priority tag, $1" 1 "$a" "$b" "81:00 60:00"; }
bridge vlan add vid 1 dev "$S1" untagged; nothing "VLAN 1 no longer the PVID"
bridge vlan del vid 1 dev "$S1"; nothing "VLAN 1 deleted"
bridge vlan add vid 1 dev "$S1" pvid untagged
new a; new b; fwd "PVID back" 1 "$a" "$b"
ip link set $BR type bridge vlan_default_pvid 0
ip link set "$S1" down; ip link set "$S1" up
for i in $(seq 1 15); do [ "$(cat "/sys/class/net/$S1/carrier" 2>/dev/null)" = 1 ] && break; sleep 1; done
sleep 1; nothing "port down and up"
ip link set "$S1" nomaster; ip link set "$S1" master $BR; pause 0.5; nothing "port joined again"
# The proof that these two found nothing because of the PVID: the same frame with a PVID
for p in "$S1" "$S2"; do bridge vlan add vid 1 dev "$p" pvid untagged; done
new a; new b; fwd "PVID back, port joined again" 1 "$a" "$b"

CASE="L5. MAB on a bond before its first member"
if ip link add bb_bond type bond mode balance-xor xmit_hash_policy layer2+3 2>/dev/null; then
	ip link set "$S1" nomaster
	ip link set bb_bond master $BR; ip link set bb_bond up; bridge vlan add vid 1 dev bb_bond pvid untagged
	if mab bb_bond; then
		ip link set "$S1" down; ip link set "$S1" master bb_bond; ip link set "$S1" up
		# The member is ready on the switch a moment after its link: wait for the state, and send again if need be
		for i in $(seq 1 15); do bridge link show dev bb_bond | grep -q "state forwarding" && break; sleep 1; done
		sleep 2
		new a; for i in 1 2 3; do new b; send 1 "$a" "$b"; soon locked "$a" bb_bond && break; done
		is "locked entry created" "$(t locked "$a" bb_bond)"
		new b; send 2 "$a" "$b"
		on2() { bridge fdb get "$a" br $BR vlan 1 2>/dev/null | grep -q "dev $S2 "; }
		is "moves to an unlocked port" "$(t soon on2)"
		nomab bb_bond
	else
		skip "$(echo "$ERR" | head -1 | tr -d ';')"
	fi
	ip link set "$S1" nomaster; ip link del bb_bond
else
	skip "no bonding (kmod-bonding)"
fi

# --- the end: what arrived, compared with what should have ---
sleep 1
for i in $TDS; do kill "$i" 2>/dev/null; wait "$i" 2>/dev/null; done
TDS=
for n in 1 2; do
	awk -v n=$n '/^[0-9]/ {
		v = "u"; if (match($0, /vlan [0-9]+/)) v = substr($0, RSTART + 5, RLENGTH - 5)
		for (i = 2; i < NF; i++) if ($i == ">") {s = tolower($(i - 1)); d = tolower($(i + 1)); sub(/,$/, "", d); print n ";" s ";" d ";" v; break}
	}' "$T/h$n"
done >"$T/seen"
awk -F';' -v OFS=';' '
	FILENAME == ARGV[1] {k = $1 ";" $2 ";" $3; c[k]++; v[k] = $4; next}
	!($1 in n) {o[++m] = $1}
	{n[$1]++; w = ""}
	$7 == "skip" {s[$1] = $2; next}
	$7 == "na" {n[$1]--; a[$1] = a[$1] (a[$1] == "" ? "" : ", ") $2; next}
	$7 == "bad" {w = $2 ": no"}
	$7 == "1" || $7 == "0" {
		k = $3 ";" $4 ";" $5; x = c[k] + 0
		if ($7 == "0" && x) w = $2 " (came through)"
		else if ($7 == "1" && !x) w = $2 " (lost)"
		else if ($7 == "1" && x > 1) w = $2 " (arrived " x " times)"
		else if ($7 == "1" && $6 != "any" && v[k] != $6) w = $2 " (arrived with tag " v[k] ", want " $6 ")"
	}
	w != "" {f[$1]++; b[$1] = b[$1] "-;" $1 ";" w "\n"}
	END {for (i = 1; i <= m; i++) {
		q = o[i]; d = (q in s) ? s[q] : f[q] ? f[q] " of " n[q] " checks failed" : n[q] " checks"
		if (!(q in s) && a[q] != "") d = d "; refused by the driver: " a[q]
		print (q in s ? "SKIP" : f[q] ? "FAIL" : "PASS"), q, d
		printf "%s", b[q]
	}}
' "$T/seen" "$T/expect" >"$T/all"
for k in U A L; do grep "^[A-Z-]*;$k" "$T/all"; done >"$T/result"	# L ran between A5 and A6
while IFS=';' read -r r name d; do
	case $r in
	PASS) PASS=$((PASS + 1)) ;;
	FAIL) FAIL=$((FAIL + 1)) ;;
	-) echo "      - $d"; continue ;;
	esac
	printf "%s: %-50s %s\n" "$r" "$name" "$d"
done <"$T/result"
[ -s "$T/failed" ] && { echo "ABORT: not everything was sent, the result above does not count:"; sort "$T/failed" | uniq -c; FAIL=$((FAIL + 1)); }
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
