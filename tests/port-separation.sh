#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does nothing pass between ports that are not bridged together? (RTL838x / RTL839x / RTL93xx)
#
# The same question as the kernel selftest no_forwarding, answered in a fraction
# of the time: that one sends one kind of frame after the other and waits five
# seconds for every ping that must not be answered. Here both ends send all
# kinds at once and one capture per end is read afterwards. Two more things:
#   - The first and the last case are controls, in which every kind has to
#     arrive. Without them a test for "nothing arrives" is also green when the
#     sender, the cable or the capture is broken.
#   - In every case the hosts have to count the frames as sent, and both captures have to run.
#
# Runs ON the switch with two cable loops: S1 <-> H1 and S2 <-> H2. H1 and H2 are
# the hosts. Kinds: non-IP unicast, multicast and broadcast, IPv4 and IPv6 unicast
# and multicast, each untagged and tagged, also with VIDs at the top of the range,
# which drivers reserve for themselves.
#
#   1  control: one VLAN-unaware bridge           6  a standalone port, a VLAN-aware bridge
#   2  two standalone ports                       7  a standalone port, a VLAN-unaware bridge
#   3  two VLAN-unaware bridges                   8  one bridge, both ports isolated
#   4  two VLAN-aware bridges, the same VLANs     8b both isolated, one a bond before its member joins
#                                                 9  control: one VLAN-aware bridge
#   5  one VLAN-aware bridge, different PVIDs
#
# Usage: bash port-separation.sh <s1> <h1> <s2> <h2>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
VIDS="0 1 10 100 1000 2000 4000 4079 4080 4094"
MAC1=02:00:00:00:a1:01
MAC2=02:00:00:00:a2:02

if [ "${1:-}" = --send ]; then	# <port> <own MAC> <other MAC> <other end: 1 or 2>, run in the namespace of a host
	port=$2; own=$3; other=$4; n=$5; i=0
	for v in u $VIDS; do
		[ "$v" = u ] && d=$port || d=sep$v
		for dst in "$other" 01:02:03:04:05:06 ff:ff:ff:ff:ff:ff; do
			mausezahn "$d" -q -c 2 "$dst $own 88:b5 53:45:50:41:52:41:54:45" >/dev/null 2>&1
		done
		ping -c 2 -i 0.2 -W 1 -q -I "$d" "198.18.$i.$n" >/dev/null 2>&1 &
		ping -c 2 -i 0.2 -W 1 -q -I "$d" 224.0.0.1 >/dev/null 2>&1 &
		ping -6 -c 2 -i 0.2 -W 1 -q -I "$d" "2001:db8:$i::$n" >/dev/null 2>&1 &
		ping -6 -c 2 -i 0.2 -W 1 -q -I "$d" ff02::1 >/dev/null 2>&1 &
		i=$((i + 1))
	done
	wait
	exit 0
fi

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
SELF=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")
OLD1=$(cat "/sys/class/net/$H1/address"); OLD2=$(cat "/sys/class/net/$H2/address")
T=$(mktemp -d); TDS=

cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	for ns in sep_h1 sep_h2; do ip netns del "$ns" 2>/dev/null || true; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$H1" ] && [ -d "/sys/class/net/$H2" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	ip link set "$H1" address "$OLD1" 2>/dev/null || true
	ip link set "$H2" address "$OLD2" 2>/dev/null || true
	apart
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

apart() {	# both switch ports on their own again
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null || true; done
	for b in br_se1 br_se2 sep_bond; do ip link del $b 2>/dev/null || true; done
}
br() {	# <name> <port> [bridge options]: a bridge with this port
	local b=$1 p=$2
	shift 2
	[ -d /sys/class/net/$b ] || { ip link add $b type bridge mcast_snooping 0 "$@"; ip link set $b up; }
	ip link set "$p" master $b
}
all_vlans() {	# <port>: every VID tagged, untagged frames in 555; sets REFUSED
	local v
	bridge vlan add dev "$1" vid 555 pvid untagged
	REFUSED=
	for v in $VIDS; do
		[ "$v" = 0 ] || bridge vlan add dev "$1" vid "$v" 2>/dev/null || REFUSED="$REFUSED $v"
	done
}

# Kinds of frames in a capture, one per line: <VID or u>:<n, 4 or 6>-<uc, mc or bc>. Anything else of the sender is
# "other", so that a frame no one thought of counts as a leak too.
kinds() {
	awk '/^[0-9]/ {
		v = "u"; if (match($0, /vlan [0-9]+/)) v = substr($0, RSTART + 5, RLENGTH - 5)
		d = ""; for (i = 1; i < NF; i++) if ($i == ">") { d = tolower($(i + 1)); sub(/,$/, "", d); break }
		c = "uc"; if (d == "ff:ff:ff:ff:ff:ff") c = "bc"; else if (index("13579bdf", substr(d, 2, 1))) c = "mc"
		t = "other"
		if (/0x88b5/) t = "n-" c
		else if (/echo request/) t = (/0x86dd/ ? "6-" : "4-") c
		print v ":" t
	}' "$1" | sort -u
}
tx() { ip netns exec "$1" cat "/sys/class/net/$2/statistics/tx_packets"; }	# <namespace> <host port>

round() {	# everybody sends everything; sets per direction K12, K21 (files with the kinds) and SENT
	local a b r1 r2
	ip netns exec sep_h2 tcpdump -l -n -e -i "$H2" -Q in "ether src $MAC1" >"$T/at2" 2>/dev/null & TDS=$!
	ip netns exec sep_h1 tcpdump -l -n -e -i "$H1" -Q in "ether src $MAC2" >"$T/at1" 2>/dev/null & TDS="$TDS $!"
	for a in $(seq 1 10); do	# until both listen
		[ "$(cat /sys/class/net/"$S1"/carrier)$(cat /sys/class/net/"$S2"/carrier)" = 11 ] &&
			[ "$(ip -n sep_h1 -d link show "$H1" | grep -c "promiscuity [1-9]")$(ip -n sep_h2 -d link show "$H2" | grep -c "promiscuity [1-9]")" = 11 ] && a=0 && break
		sleep 1
	done
	[ "$a" = 0 ] || { echo "ABORT: no link, or a capture does not listen"; exit 1; }
	for a in $TDS; do kill -0 "$a" 2>/dev/null || { echo "ABORT: a capture did not start"; exit 1; }; done
	r1=$(tx sep_h1 "$H1"); r2=$(tx sep_h2 "$H2")
	ip netns exec sep_h1 bash "$SELF" --send "$H1" $MAC1 $MAC2 2 & a=$!
	ip netns exec sep_h2 bash "$SELF" --send "$H2" $MAC2 $MAC1 1 & b=$!
	wait $a $b
	sleep 1
	for a in $TDS; do kill "$a" 2>/dev/null; wait "$a" 2>/dev/null; done
	TDS=
	r1=$(($(tx sep_h1 "$H1") - r1)); r2=$(($(tx sep_h2 "$H2") - r2))
	[ "$r1" -ge $ALL ] && [ "$r2" -ge $ALL ] && SENT=1 || SENT=0
	SENTTXT="sent by $H1=$r1 $H2=$r2"
	kinds "$T/at2" >"$T/k12"; kinds "$T/at1" >"$T/k21"
}
result() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-52s %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-52s %s\n" "$1" "$3"
	fi
}
nothing() {	# <name>: no frame may have arrived, in either direction
	local n12 n21
	round
	n12=$(wc -l <"$T/k12"); n21=$(wc -l <"$T/k21")
	[ "$n12" -eq 0 ] && [ "$n21" -eq 0 ] && [ $SENT = 1 ] && ok=1 || ok=0
	result "$1" $ok "kinds $S1->$S2=$n12 $S2->$S1=$n21 (want 0), $SENTTXT"
	[ "$n12" -gt 0 ] && echo "      $S1->$S2: $(head -12 "$T/k12" | tr '\n' ' ')"
	[ "$n21" -gt 0 ] && echo "      $S2->$S1: $(head -12 "$T/k21" | tr '\n' ' ')"
}
everything() {	# <name> [VIDs that do not count]: every kind has to arrive, in both directions
	local v t want=0 miss=
	round
	for v in u $VIDS; do
		# A priority tag (VID 0) may go, the frame counts as untagged then
		case " 0 ${2:-} " in *" $v "*) continue ;; esac
		for t in n-uc n-mc n-bc 4-uc 4-mc 6-uc 6-mc; do
			want=$((want + 1))
			grep -q -x "$v:$t" "$T/k12" || miss="$miss $S1->$S2:$v:$t"
			grep -q -x "$v:$t" "$T/k21" || miss="$miss $S2->$S1:$v:$t"
		done
	done
	[ -z "$miss" ] && ok=1 || ok=0
	result "$1" $ok "$((2 * want - $(echo $miss | wc -w))) of $((2 * want)) kinds arrived, $SENTTXT"
	[ -n "$miss" ] && echo "      missing: $(echo $miss | tr ' ' '\n' | head -12 | tr '\n' ' ')"
}

ALL=$(($(echo u $VIDS | wc -w) * 7))
echo "# port-separation on $S1-$H1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
host() {	# <namespace> <port> <own number> <own MAC> <other number> <other MAC>
	local v d i=0
	ip netns add "$1"; ip link set "$2" netns "$1"
	# no duplicate address detection: an address still being checked sends nothing, and that looks like separation
	ip netns exec "$1" sh -c 'echo 0 > /proc/sys/net/ipv6/conf/default/dad_transmits; echo 0 > /proc/sys/net/ipv6/conf/all/dad_transmits; echo 0 > /proc/sys/net/ipv6/conf/'"$2"'/dad_transmits'
	ip -n "$1" link set "$2" address "$4"; ip -n "$1" link set "$2" up
	for v in u $VIDS; do
		d=$2
		if [ "$v" != u ]; then
			d=sep$v
			ip -n "$1" link add link "$2" name $d type vlan id "$v"; ip -n "$1" link set $d up
		fi
		ip -n "$1" addr add "198.18.$i.$3/24" dev "$d"; ip -n "$1" -6 addr add "2001:db8:$i::$3/64" dev "$d" nodad
		ip -n "$1" neigh replace "198.18.$i.$5" lladdr "$6" dev "$d" nud permanent
		ip -n "$1" -6 neigh replace "2001:db8:$i::$5" lladdr "$6" dev "$d" nud permanent
		i=$((i + 1))
	done
}
ip link set "$S1" up; ip link set "$S2" up
host sep_h1 "$H1" 1 $MAC1 2 $MAC2
host sep_h2 "$H2" 2 $MAC2 1 $MAC1
for i in $(seq 1 15); do
	[ "$(cat "/sys/class/net/$S1/carrier" 2>/dev/null)$(cat "/sys/class/net/$S2/carrier" 2>/dev/null)" = 11 ] && break
	sleep 1
done
[ "$(cat "/sys/class/net/$S1/carrier")$(cat "/sys/class/net/$S2/carrier")" = 11 ] || { echo "ABORT: no link on $S1 or $S2"; exit 1; }

br br_se1 "$S1" vlan_filtering 0; br br_se1 "$S2"; sleep 1
everything "1. control: one VLAN-unaware bridge"
apart; sleep 1
nothing "2. two standalone ports"
br br_se1 "$S1" vlan_filtering 0; br br_se2 "$S2" vlan_filtering 0; sleep 1
nothing "3. two VLAN-unaware bridges"
apart
br br_se1 "$S1" vlan_filtering 1 vlan_default_pvid 0; br br_se2 "$S2" vlan_filtering 1 vlan_default_pvid 0
all_vlans "$S1"; all_vlans "$S2"; sleep 1
nothing "4. two VLAN-aware bridges with the same VLANs"
apart
br br_se1 "$S1" vlan_filtering 1 vlan_default_pvid 0; br br_se1 "$S2"
bridge vlan add dev "$S1" vid 10 pvid untagged; bridge vlan add dev "$S2" vid 100 pvid untagged; sleep 1
nothing "5. one VLAN-aware bridge, different PVIDs"
apart
br br_se1 "$S2" vlan_filtering 1 vlan_default_pvid 0; all_vlans "$S2"; sleep 1
nothing "6. a standalone port and a VLAN-aware bridge"
apart
br br_se1 "$S2" vlan_filtering 0; sleep 1
nothing "7. a standalone port and a VLAN-unaware bridge"
apart
br br_se1 "$S1" vlan_filtering 0; br br_se1 "$S2"
bridge link set dev "$S1" isolated on; bridge link set dev "$S2" isolated on; sleep 1
nothing "8. one bridge, both ports isolated"
apart
# DSA hands down only learning, flooding and locked when a port joins a bridge port: the bond is isolated, its new
# member has to be as well
if ip link add sep_bond type bond mode balance-xor xmit_hash_policy layer2+3 2>/dev/null; then
	br br_se1 sep_bond vlan_filtering 0; ip link set sep_bond up; br br_se1 "$S2"
	bridge link set dev sep_bond isolated on; bridge link set dev "$S2" isolated on
	ip link set "$S1" down; ip link set "$S1" master sep_bond; ip link set "$S1" up
	for i in $(seq 1 15); do bridge link show dev sep_bond | grep -q "state forwarding" && break; sleep 1; done
	sleep 2
	nothing "8b. both isolated, one a bond before its member"
	apart
	# A bond takes its member down when it lets it go
	ip link set "$S1" up
	for i in $(seq 1 15); do [ "$(cat "/sys/class/net/$S1/carrier" 2>/dev/null)" = 1 ] && break; sleep 1; done
else
	echo "SKIP: 8b. no bonding (kmod-bonding)"
fi
br br_se1 "$S1" vlan_filtering 1 vlan_default_pvid 0; br br_se1 "$S2"
all_vlans "$S1"; all_vlans "$S2"; sleep 1
[ -n "$REFUSED" ] && echo "NOTE: 9. the driver does not take VID$REFUSED on a port; not counted"
everything "9. control: one VLAN-aware bridge" "$REFUSED"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
