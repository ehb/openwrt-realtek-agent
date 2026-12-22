#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does multicast go where the bridge wants it, and nowhere else? (RTL838x / RTL839x / RTL93xx)
#
# Asks what the forwarding parts of the kernel selftests bridge_mdb and
# bridge_vlan_mcast ask, with real joins and leaves by a host. Left out on
# purpose: what is bridge software only (default values of options, netlink
# errors, dumps on dummy devices), and source lists (most of bridge_mld): DSA
# hands a driver the address and the VLAN of a group, never its sources.
#
# Runs ON the switch with two cable loops: S1 <-> H1 (sender) and S2 <-> H2
# (listener), in VLAN 10 of a VLAN-aware bridge that snoops and is the querier.
# In M1 to M6 and M9 every group also has an entry on S1, the port of the sender. So the group is known, is not flooded, and what
# arrives at H2 got there by an entry of S2, also on a driver that ignores mcast_flood off (bridge-basics asks that).
#   M1  entries made by hand: IPv4, IPv6 and by MAC address, in one VLAN only
#   M2  two groups with one MAC address (32 IPv4 groups share each), and two sources of one group (IGMPv3): leaving one
#       must not silence the other. The switch knows only the MAC address. Up to 6.18 at least DSA does not count the
#       entries of a user port, so this fails on every driver that does not count them itself; seen on RTL8380.
#   M3  IGMPv2 join and leave (reports go to the group), and no report reaches the other host
#   M4  IGMPv3 join and leave (reports go to 224.0.0.22)         M5, M6  the same for MLDv1 and MLDv2
#   M7  a group the bridge itself is in: the CPU gets it, a listener on a port still gets it once
#   M8  224.0.0.x and ff02::1 reach everybody although nobody joined (mDNS, routing protocols)
#   M9  an entry survives the port going down and up
#   M10 general queries of the bridge leave every port once, with the tag of their VLAN
#   M11 UDP from source port 0, which is valid: RTL931x drops it, so all other cases send from port 2000
#
# Usage: bash bridge-multicast.sh <s1> <h1> <s2> <h2>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

S1=${1:-}; H1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$S1" ] || [ -z "$H1" ] || [ -z "$S2" ] || [ -z "$H2" ]; then
	echo "Usage: $0 <s1> <h1> <s2> <h2>"
	echo "  Cable loops required: s1-h1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
for cmd in ip bridge awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$S1" "$H1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

PASS=0
FAIL=0
BR=br_mc
OLD1=$(cat "/sys/class/net/$H1/address"); OLD2=$(cat "/sys/class/net/$H2/address")
T=$(mktemp -d); TDS=; IDS=0; CASE=
: >"$T/expect"; : >"$T/failed"

cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	for ns in mc_h1 mc_h2; do ip netns del "$ns" 2>/dev/null || true; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$H1" ] && [ -d "/sys/class/net/$H2" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	ip link set "$H1" address "$OLD1" 2>/dev/null || true
	ip link set "$H2" address "$OLD2" 2>/dev/null || true
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null || true; done
	ip link del $BR.10 2>/dev/null || true
	ip link del $BR 2>/dev/null || true
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

pause() { read -rt "$1" <> <(:) || true; }	# busybox sleep knows no fractions
# Where this trick does not wait, whole seconds have to do: too fast would look like a driver that is too slow
up() { awk '{print int($1 * 100)}' /proc/uptime; }
t0=$(up); pause 0.5; [ $(($(up) - t0)) -ge 40 ] || pause() { sleep 1; }
soon() { local i; for i in $(seq 1 20); do "$@" && return 0; pause 0.3; done; return 1; }
t() { "$@" >/dev/null 2>&1 && echo 1 || echo 0; }	# <command>: 1 if it succeeds

# --- sending and expecting: what each frame should do is written down, and compared with the captures at the end.
# Every frame has a source address of its own. Receivers: 1 and 2 are the hosts, 0 is the bridge (the CPU).
group_mac() {	# <group>: IPv4, ff..::aabb:ccdd, ff..::1 or a MAC address
	local a b c d
	case $1 in
	*.*)	IFS=. read -r a b c d <<<"$1"; printf '01:00:5e:%02x:%02x:%02x' $((b & 127)) "$c" "$d" ;;
	*::1)	echo 33:33:00:00:00:01 ;;
	*::*)	a=${1#*::}; b=${a%:*}; c=${a#*:}; echo "33:33:${b:0:2}:${b:2:2}:${c:0:2}:${c:2:2}" ;;
	*)	echo "$1" ;;
	esac
}
send() {	# <group> [VLAN]: one frame from H1; sets SRC and DST
	local dev=mc_v${2:-10}
	IDS=$((IDS + 1)); printf -v SRC '02:0a:00:00:%02x:%02x' $((IDS / 256)) $((IDS % 256))
	DST=$(group_mac "$1")
	case $1 in
	*.*)	set -- -a "$SRC" -b "$DST" -A 192.0.10.1 -B "$1" -t udp "sp=${SP:-2000},dp=1024" ;;
	*::*)	set -- -6 -a "$SRC" -b "$DST" -A 2001:db8:10::1 -B "$1" -t udp "sp=${SP:-2000},dp=1024" ;;
	*)	set -- "$DST $SRC 88:b5 4d:43:41:53:54" ;;
	esac
	ip netns exec mc_h1 mausezahn "$dev" "$@" -c 1 -q >/dev/null 2>&1 || echo "$CASE" >>"$T/failed"
	pause 0.1
}
want() { echo "$CASE;$1;$2;$SRC;$DST;$3;$4" >>"$T/expect"; }	# <what> <receiver> <VID> <1 or 0>: about the frame just sent
fwd() { send "$2" "${3:-10}"; want "$1" 2 "${3:-10}" 1; }	# <what> <group> [VLAN]: has to reach H2
blk() { send "$2" "${3:-10}"; want "$1" 2 any 0; }	# the same, but it must not
is() { echo "$CASE;$1;;;;;$([ "$2" = 1 ] && echo ok || echo bad)" >>"$T/expect"; }	# <what> <1 if right>: known at once
skip() { echo "$CASE;$1;;;;;skip" >>"$T/expect"; }
na() { echo "$CASE;$1;;;;;na" >>"$T/expect"; }	# <what>: the driver refuses the setting, which is its right

entry() { bridge mdb show dev $BR | grep "port $1 " | grep -F " grp $2 " | grep -q "vid 10"; }	# <port> <group>
gone() { ! entry "$@"; }
hold() { bridge mdb "$1" dev $BR port "$S1" grp "$2" permanent vid "${3:-10}" 2>/dev/null; }	# <add or del> <group> [VLAN]: see above
mdb() {	# <add or del> <port> <group>; the bridge does not take a permanent IP group for itself
	local k=permanent
	[ "$2" = $BR ] && k=temp
	bridge mdb "$1" dev $BR port "$2" grp "$3" $k vid 10 2>/dev/null || return 1
	pause 0.2	# the bridge hands entries to the driver from a work of its own
}

echo "# bridge-multicast on $S1-$H1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
host() {	# <number> <port>
	local v
	ip netns add "mc_h$1"; ip link set "$2" netns "mc_h$1"
	ip -n "mc_h$1" link set "$2" address "02:00:00:00:a$1:0$1"; ip -n "mc_h$1" link set "$2" up
	for v in 10 20; do
		ip -n "mc_h$1" link add link "$2" name mc_v$v type vlan id $v; ip -n "mc_h$1" link set mc_v$v up
		ip -n "mc_h$1" addr add "192.0.$v.$1/24" dev mc_v$v
		ip -n "mc_h$1" -6 addr add "2001:db8:$v::$1/64" dev mc_v$v nodad
	done
}
# The bridge forwards by its entries one response interval after it became the querier: set that first, it counts
# the interval that holds at that moment (10 s by default)
ip link add $BR address 02:00:00:00:b0:01 type bridge vlan_filtering 1 mcast_snooping 1 \
	mcast_query_response_interval 100 mcast_last_member_interval 50 mcast_router 0
for p in "$S1" "$S2"; do
	ip link set "$p" master $BR; ip link set "$p" up
	for v in 10 20; do bridge vlan add vid $v dev "$p"; done
done
bridge vlan add vid 10 dev $BR self
ip link set $BR up
ip link add link $BR name $BR.10 type vlan id 10; ip link set $BR.10 up; ip addr add 192.0.10.254/24 dev $BR.10
host 1 "$H1"; host 2 "$H2"
for i in $(seq 1 15); do
	[ "$(cat "/sys/class/net/$S1/carrier" 2>/dev/null)$(cat "/sys/class/net/$S2/carrier" 2>/dev/null)" = 11 ] && break
	sleep 1
done
[ "$(cat "/sys/class/net/$S1/carrier")$(cat "/sys/class/net/$S2/carrier")" = 11 ] || { echo "ABORT: no link on $S1 or $S2"; exit 1; }
# The hosts' own addresses and the bridge's (02:00:...) for reports and queries, 02:0a:... for the frames of send()
F="ether[6:2] = 0x020a or ether[6:2] = 0x0200"
ip netns exec mc_h1 tcpdump -l -n -e -i "$H1" -Q in "$F" >"$T/h1" 2>/dev/null & TDS=$!
ip netns exec mc_h2 tcpdump -l -n -e -i "$H2" -Q in "$F" >"$T/h2" 2>/dev/null & TDS="$TDS $!"
# -p: only what the bridge passes up to the CPU's own network stack
tcpdump -p -l -n -e -i $BR -Q in "$F" >"$T/h0" 2>/dev/null & TDS="$TDS $!"
# nodad: without a valid link-local address the first MLD query fails, and the next one comes after 31 s
ip -6 addr add fe80::1/64 dev $BR nodad
ip link set $BR type bridge mcast_querier 1
sleep 3

CASE="M1. entries by hand"
for g in 239.1.1.1 ff0e::1111:1101 01:02:03:04:05:06; do
	case $g in *.*) k=IPv4 ;; *::*) k=IPv6 ;; *) k=MAC ;; esac
	hold add "$g"; hold add "$g" 20
	blk "$k before" "$g"
	if mdb add "$S2" "$g"; then
		fwd "$k" "$g"
		blk "$k, VLAN 20" "$g" 20
		mdb del "$S2" "$g"
		blk "$k deleted" "$g"
	else
		is "$k taken" 0
	fi
	hold del "$g"; hold del "$g" 20
done

CASE="M2. two groups, one MAC address"
hold add 239.1.1.3; hold add 239.129.1.3
mdb add "$S2" 239.1.1.3; mdb add "$S2" 239.129.1.3
fwd "first" 239.1.1.3; fwd "second" 239.129.1.3
mdb del "$S2" 239.129.1.3; fwd "first, second deleted" 239.1.1.3
mdb add "$S2" 239.129.1.3; mdb del "$S2" 239.1.1.3; fwd "second, first deleted" 239.129.1.3
mdb del "$S2" 239.129.1.3; blk "both deleted" 239.1.1.3
hold del 239.1.1.3; hold del 239.129.1.3
# Entries with a source count only while the bridge speaks IGMPv3
g=239.1.1.4
ip link set $BR type bridge mcast_igmp_version 3
src() { bridge mdb "$1" dev $BR port "$2" grp $g src "$3" permanent vid 10 2>/dev/null && pause 0.2; }	# <add or del> <port> <source>
if src add "$S1" 192.0.10.1 && src add "$S1" 192.0.10.9; then
	blk "source before" $g
	src add "$S2" 192.0.10.1; src add "$S2" 192.0.10.9; fwd "two sources" $g	# send() uses 192.0.10.1
	src del "$S2" 192.0.10.9; fwd "one source, the other deleted" $g
	src del "$S2" 192.0.10.1; blk "both sources deleted" $g
	src del "$S1" 192.0.10.1; src del "$S1" 192.0.10.9
else na "entries with a source"; fi
ip link set $BR type bridge mcast_igmp_version 2

joins() {	# <case> <family: 4 or 6> <version to force> <group>: a host joins and leaves, as a program does it
	local v=$3 g=$4 len=32 r0 ok=1
	CASE=$1
	if [ "$2" = 4 ]; then
		ip netns exec mc_h2 sh -c "echo $v > /proc/sys/net/ipv4/conf/mc_v10/force_igmp_version"
	else
		len=128; ip netns exec mc_h2 sh -c "echo $v > /proc/sys/net/ipv6/conf/mc_v10/force_mld_version"
	fi
	hold add "$g"
	blk "before" "$g"
	r0=$(grep -c "igmp v2 report" "$T/h1")
	ip -n mc_h2 addr add "$g/$len" dev mc_v10 autojoin 2>/dev/null || { is "the host can join" 0; return; }
	is "entry after the join" "$(t soon entry "$S2" "$g")"
	pause 0.3; fwd "joined" "$g"
	[ "$2$v" = 42 ] && is "report not passed on" "$([ "$(grep -c "igmp v2 report" "$T/h1")" = "$r0" ] && echo 1 || echo 0)"
	ip -n mc_h2 addr del "$g/$len" dev mc_v10
	is "no entry after the leave" "$(t soon gone "$S2" "$g")"
	pause 0.3; blk "left" "$g"
	hold del "$g"
}
joins "M3. IGMPv2 join and leave" 4 2 239.1.2.2
joins "M4. IGMPv3 join and leave" 4 3 239.1.2.3
joins "M5. MLDv1 join and leave" 6 1 ff0e::1111:2201
joins "M6. MLDv2 join and leave" 6 2 ff0e::1111:2202

CASE="M7. the bridge itself"
g=239.1.3.1
send $g; want "not for the CPU before" 0 any 0
if mdb add $BR $g; then
	pause 0.3; send $g; want "the CPU gets it" 0 10 1; want "and no one else" 2 any 0
	mdb add "$S2" $g
	pause 0.3; send $g; want "the CPU, with a listener on $S2" 0 10 1; want "the listener, once" 2 10 1
	mdb del $BR $g
	pause 0.3; send $g; want "the CPU no more" 0 any 0; want "still the listener" 2 10 1
	mdb del "$S2" $g
else
	skip "the bridge takes no entry of its own"
fi

CASE="M8. groups no one has to join"
fwd "224.0.0.251" 224.0.0.251; fwd "224.0.0.5" 224.0.0.5; fwd "ff02::1" ff02::1

CASE="M9. port down and up"
g=239.1.4.1
hold add $g; mdb add "$S2" $g; fwd "before" $g
ip link set "$S2" down; sleep 1; ip link set "$S2" up
for i in $(seq 1 15); do [ "$(cat "/sys/class/net/$S2/carrier" 2>/dev/null)" = 1 ] && break; sleep 1; done
sleep 2
if entry "$S2" $g; then fwd "afterwards" $g; else is "entry still there" 0; fi
mdb del "$S2" $g; blk "deleted" $g; hold del $g

CASE="M11. UDP source port 0"
for g in 239.1.5.1 ff0e::1111:5101; do
	mdb add "$S2" $g; fwd "port 2000 to $g" $g; SP=0 fwd "port 0 to $g" $g; mdb del "$S2" $g
done

CASE="M10. queries"
queries() { grep -c -E "vlan 10,.*$2" "$T/h$1"; }	# <host> <pattern>
if ip link set $BR type bridge mcast_vlan_snooping 1 2>/dev/null &&
		bridge vlan global set vid 10 dev $BR mcast_snooping 1 mcast_query_response_interval 100 2>/dev/null; then
	sleep 1
	for i in 1 2; do eval "i$i=$(queries $i "igmp query")"; eval "m$i=$(queries $i "multicast listener query")"; done
	bridge vlan global set vid 10 dev $BR mcast_querier 1	# the first one goes out at once, the next after 31 s
	sleep 3
	i1=$(($(queries 1 "igmp query") - i1)); i2=$(($(queries 2 "igmp query") - i2))
	m1=$(($(queries 1 "multicast listener query") - m1)); m2=$(($(queries 2 "multicast listener query") - m2))
	is "IGMP, once per port (got $i1 and $i2)" "$([ $i1 = 1 ] && [ $i2 = 1 ] && echo 1 || echo 0)"
	is "MLD, once per port (got $m1 and $m2)" "$([ $m1 = 1 ] && [ $m2 = 1 ] && echo 1 || echo 0)"
else
	skip "no snooping per VLAN"
fi

# --- the end: what arrived, compared with what should have ---
sleep 1
for i in $TDS; do kill "$i" 2>/dev/null; wait "$i" 2>/dev/null; done
TDS=
for n in 0 1 2; do
	awk -v n=$n '/^[0-9]/ && /02:0a:00:00/ {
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
' "$T/seen" "$T/expect" >"$T/result"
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
