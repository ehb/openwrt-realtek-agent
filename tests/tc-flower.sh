#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does an offloaded tc flower rule match what it says, and nothing else?
#
# For every key a drop rule is put on the ingress port with skip_sw, so that only the switch can act on it. Then two
# frames are sent: one that matches and must not arrive, and one that differs in this key alone and must. A key the driver
# refuses is no failure: the rule works in software then (listed as a NOTE). The actions and the counter follow.
#
# Runs ON the switch with two cable loops: H1 <-> S1 and S2 <-> H2. S1 and S2 are in a VLAN-aware bridge, VLAN 1 untagged
# and 100, 101 tagged; the hosts are in namespaces.
#
#   K*  one key each     A1 pass before drop     A2 trap     A3 a copy to another port     A4 the counter
#   A5  a deleted rule no longer matches        A6 a rule added later with a lower pref wins
#   A7  a rule in a reused entry counts from 0
#
# Usage: bash tc-flower.sh <h1> <s1> <s2> <h2>
#   NOHW=1: rules without skip_sw (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

H1=${1:-}; S1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$H1" ] || [ -z "$S1" ] || [ -z "$S2" ] || [ -z "$H2" ]; then
	echo "Usage: $0 <h1> <s1> <s2> <h2>"
	echo "  Cable loops required: h1-s1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
for cmd in ip bridge tc awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$H1" "$S1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_tcf
SW=skip_sw; [ -n "${NOHW:-}" ] && SW=
T=$(mktemp -d); TD=
ID=0
M1=02:00:00:00:0c:01; M2=02:00:00:00:0c:02
: >"$T/expect"; : >"$T/notes"; : >"$T/failed"

cleanup() {
	trap "" INT TERM
	[ -n "$TD" ] && kill "$TD" 2>/dev/null
	tc qdisc del dev "$S1" clsact 2>/dev/null
	for n in tcf_1 tcf_2; do ip netns del $n 2>/dev/null; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$H1" ] && [ -d "/sys/class/net/$H2" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null; ip link del ${BR}ad 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

# --- frames: every one carries a number of its own at the end, by which the capture finds it again ---
hex() { printf "%0$(($1 * 2))x" "$2"; }			# <bytes> <value>
ip4hex() { local IFS=.; set -- $1; printf "%02x%02x%02x%02x" "$1" "$2" "$3" "$4"; }
csum() {	# <header in hex>: the IPv4 header checksum
	local h=$1 s=0
	while [ -n "$h" ]; do s=$((s + 0x${h:0:4})); h=${h:4}; done
	while [ $s -gt 65535 ]; do s=$(((s & 65535) + (s >> 16))); done
	printf "%04x" $((~s & 65535))
}
A6=20010db8000100000000000000000001; B6=20010db8000200000000000000000002	# IPv6 source and destination
frame() {	# [<key>=<value> ...]: a frame in hex, IPv4 UDP unless told otherwise
	local dst=$M2 src=$M1 stag= stype=88a8 tag= type=0800 tos=0 proto=17 sip=192.0.2.1 dip=198.51.100.2 sport=1000 dport=2000
	local s6=$A6 d6=$B6 l4 mark hdr out "$@"
	ID=$((ID + 1)); mark=f10e5a5a$(hex 2 $ID)
	case $proto in
	17) l4=$(hex 2 "$sport")$(hex 2 "$dport")$(hex 2 20)0000 ;;
	6) l4=$(hex 2 "$sport")$(hex 2 "$dport")00000001000000005002040000000000 ;;
	1) l4=0800000000010001 ;;
	58) l4=8000000000010001 ;;
	2) l4=1600000000000000 ;;
	esac
	case $type in
	0800)
		hdr=45$(hex 1 "$tos")$(hex 2 $((20 + ${#l4} / 2 + 12)))0000000040$(hex 1 "$proto")0000$(ip4hex "$sip")$(ip4hex "$dip")
		out=${hdr:0:20}$(csum "$hdr")${hdr:24}$l4 ;;
	86dd) out=6$(hex 1 "$tos")00000$(hex 2 $((${#l4} / 2 + 12)))$(hex 1 "$proto")40$s6$d6$l4 ;;
	0806) out=0001080006040001${src//:/}$(ip4hex "$sip")000000000000$(ip4hex "$dip") ;;
	*) out=00010002000300040005 ;;
	esac
	out=${dst//:/}${src//:/}${stag:+$stype$stag}${tag:+8100$tag}$type$out${mark}000000000000
	# at least 60 bytes, or the padding comes before the number
	echo "$out" | sed 's/../&:/g; s/:$//'
}
send() {	# <frame in hex>
	ip netns exec tcf_1 mausezahn "$H1" -q -c 1 "$1" >/dev/null 2>&1 || echo "$CASE" >>"$T/failed"
}
expect() { echo "$ID;$CASE;$1;$2" >>"$T/expect"; }	# <what> <copies that arrive>
no() { send "$(frame "$@")"; ID=$((ID + 1)); expect "matching frame" 0; }
yes() { send "$(frame "$@")"; ID=$((ID + 1)); expect "other frame" 1; }

rule() {	# <pref> <protocol> <match and action ...>: 1 if the driver refuses it
	local pref=$1 prot=$2
	shift 2
	# shellcheck disable=SC2086
	tc filter add dev "$S1" ingress pref "$pref" handle 1 protocol "$prot" flower $SW "$@" 2>"$T/err" && return 0
	echo "$CASE: not offloaded: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)" >>"$T/notes"
	return 1
}
del() { tc filter del dev "$S1" ingress pref "$1" 2>/dev/null; }
key() {	# <name> <protocol> <match> -- <matching frame> -- <other frame>
	local m=() a=() b=() prot=$2
	CASE="K. $1"; shift 2
	while [ "$1" != -- ]; do m+=("$1"); shift; done; shift
	while [ "$1" != -- ]; do a+=("$1"); shift; done; shift
	b=("$@")
	rule 1 "$prot" "${m[@]}" action drop || return
	no "${a[@]}"; yes "${b[@]}"
	del 1
}

echo "# tc-flower on $H1-$S1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
ip link add $BR type bridge vlan_filtering 1 mcast_snooping 0
for p in "$S1" "$S2"; do ip link set "$p" master $BR; ip link set "$p" up; for v in 100 101; do bridge vlan add dev "$p" vid $v; done; done
ip link set $BR up
for n in 1 2; do
	d=$H1; [ $n = 2 ] && d=$H2
	ip netns add tcf_$n; ip link set "$d" netns tcf_$n
	ip netns exec tcf_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n tcf_$n link set "$d" up
done
# All four ends: a switch port still shows its old link for a second after the move of the other end took it down
links() {
	{ cat "/sys/class/net/$S1/carrier" "/sys/class/net/$S2/carrier"
	ip netns exec tcf_1 cat "/sys/class/net/$H1/carrier"; ip netns exec tcf_2 cat "/sys/class/net/$H2/carrier"; } 2>/dev/null | tr -d '\n'
}
for _ in $(seq 1 20); do [ "$(links)" = 1111 ] && break; sleep 1; done
[ "$(links)" = 1111 ] || { echo "ABORT: no link on $H1, $S1, $S2 or $H2"; exit 1; }
tc qdisc add dev "$S1" clsact || { echo "ABORT: no clsact (kmod-sched)"; exit 1; }
if ! tc filter add dev "$S1" ingress pref 1 protocol ip flower dst_ip 192.0.2.99 action drop 2>"$T/err"; then
	echo "ABORT: no flower rule possible: $(head -1 "$T/err")"; exit 1
fi
del 1
ip netns exec tcf_2 tcpdump -i "$H2" -Q in -s 200 -w "$T/cap" 2>/dev/null & TD=$!
sleep 3
for n in 100 101; do bridge fdb add $M2 dev "$S2" master static vlan $n; done; bridge fdb add $M2 dev "$S2" master static vlan 1

CASE="K. none (control)"; yes; yes type=86dd; yes type=0806; yes type=88b5; yes proto=6; yes proto=1
CASE="K. none, tagged (control)"; yes tag=0064; yes tag=0001; yes tag=a000
CASE="K. none, two tags (control)"; yes stag=0005 tag=0064

key "protocol ip" ip -- -- type=86dd
key "protocol ipv6" ipv6 -- type=86dd -- type=0800
key "protocol arp" arp -- type=0806 -- type=0800
key "protocol 0x88b5" 0x88b5 -- type=88b5 -- type=88b6
# The protocol of a tagged frame is that of its tag
key "protocol ip, not tagged" ip -- -- tag=0064
key "protocol 802.1Q" 802.1Q -- tag=0064 --
key "protocol 802.1Q, a priority tag" 802.1Q -- tag=a000 --
key "dst_mac" all dst_mac $M2 -- -- dst=ff:ff:ff:ff:ff:ff
key "src_mac" all src_mac $M1 -- -- src=02:00:00:00:0c:11
key "src_mac with a mask" all src_mac 02:00:00:00:0c:00/ff:ff:ff:ff:ff:00 -- src=02:00:00:00:0c:77 -- src=02:00:00:00:0d:01
key "dst_ip" ip dst_ip 198.51.100.2 -- -- dip=198.51.100.3
key "src_ip" ip src_ip 192.0.2.1 -- -- sip=192.0.2.2
key "dst_ip with a prefix" ip dst_ip 198.51.100.0/25 -- dip=198.51.100.127 -- dip=198.51.100.128
key "ip_proto udp" ip ip_proto udp -- -- proto=6
key "ip_proto tcp" ip ip_proto tcp -- proto=6 -- proto=17
key "ip_proto icmp" ip ip_proto icmp -- proto=1 -- proto=17
key "ip_proto igmp" ip ip_proto 2 -- proto=2 -- proto=17
key "udp dst_port" ip ip_proto udp dst_port 2000 -- -- dport=2001
key "udp src_port" ip ip_proto udp src_port 1000 -- -- sport=1001
key "tcp dst_port" ip ip_proto tcp dst_port 2000 -- proto=6 -- proto=6 dport=2001
key "tcp port, not udp" ip ip_proto tcp dst_port 2000 -- proto=6 -- proto=17
key "ip_tos" ip ip_tos 0xb8 -- tos=184 -- tos=40
key "ip_tos with a mask" ip ip_tos 0xb8/0xfc -- tos=185 -- tos=180
key "IPv6 dst_ip" ipv6 dst_ip 2001:db8:2::2 -- type=86dd -- type=86dd d6=20010db8000200000000000000000003
key "IPv6 src_ip with a prefix" ipv6 src_ip 2001:db8:1::/64 -- type=86dd -- type=86dd s6=20010db8000100010000000000000001
key "IPv6 ip_proto and dst_port" ipv6 ip_proto udp dst_port 2000 -- type=86dd -- type=86dd dport=2001
key "IPv6 ip_proto icmpv6" ipv6 ip_proto icmpv6 -- type=86dd proto=58 -- type=86dd
key "IPv6 ip_tos" ipv6 ip_tos 0xb8 -- type=86dd tos=184 -- type=86dd tos=40
key "vlan_id" 802.1Q vlan_id 100 -- tag=0064 -- tag=0065
key "vlan_prio" 802.1Q vlan_prio 5 -- tag=a064 -- tag=6064
key "vlan_id and prio" 802.1Q vlan_id 100 vlan_prio 5 -- tag=a064 -- tag=a065
key "vlan_id, not untagged" 802.1Q vlan_id 1 -- tag=0001 --
key "vlan_id, not a priority tag" 802.1Q vlan_id 1 -- tag=0001 -- tag=a000
key "vlan_id, not inside an S-tag" 802.1Q vlan_id 100 -- tag=0064 -- stag=0005 tag=0064
key "vlan_id, the first of two tags" 802.1Q vlan_id 100 -- stype=8100 stag=0064 tag=0065 -- stype=8100 stag=0065 tag=0064
key "vlan_id 0, a priority tag" 802.1Q vlan_id 0 -- tag=a000 -- tag=0001
key "vlan_prio of a priority tag" 802.1Q vlan_prio 5 -- tag=a000 -- tag=6000
# Without VLAN filtering a switch may put all frames into a VID of its own. The rule still means the tag in the frame.
ip link set $BR type bridge vlan_filtering 0; sleep 1
CASE="K. none, VLAN-unaware (control)"; yes; yes tag=0064
key "vlan_id, VLAN-unaware" 802.1Q vlan_id 100 -- tag=0064 -- tag=0065
key "vlan_id, not untagged, VLAN-unaware" 802.1Q vlan_id 1 -- tag=0001 --
key "vlan_id 0, VLAN-unaware" 802.1Q vlan_id 0 -- tag=a000 -- tag=0001
ip link set $BR type bridge vlan_filtering 1; sleep 1
key "five keys, one off" ip src_mac $M1 dst_mac $M2 src_ip 192.0.2.1 ip_proto udp dst_port 2000 -- -- dport=2001
key "indev" all indev "$S1" src_mac $M1 -- -- src=02:00:00:00:0c:11
# A key that only some templates hold, beside keys that more of them hold: the driver must not pick one without it
key "dst_mac and ip_tos" ip dst_mac $M2 ip_tos 0xb8 -- tos=184 -- tos=40

CASE="A1. pass before drop"
if rule 1 ip src_ip 192.0.2.1 action pass; then
	if rule 2 ip ip_proto udp action drop; then
		yes; no sip=192.0.2.2
		del 2
	fi
	del 1
fi

swtx() { local n; n=$(ethtool -S "$S2" 2>/dev/null | awk '$1 == "tx_packets:" {print $2; exit}'); echo "${n:-none}"; }
CASE="A2. trap: the CPU forwards"	# only with a switch: in software trap means drop
if [ -z "${NOHW:-}" ] && rule 1 ip dst_ip 198.51.100.2 action trap; then
	a=$(swtx); yes; sleep 1; b=$(swtx)
	if [ "$a" != none ]; then
		[ $((b - a)) -ge 1 ] && echo "$ID;$CASE;seen by the CPU;ok" >>"$T/expect" || echo "$ID;$CASE;seen by the CPU;bad" >>"$T/expect"
	fi
	yes dip=198.51.100.3
	del 1
fi

CASE="A3. a copy to $S2"	# of a frame that stays on S1 otherwise: its destination is there
bridge fdb add 02:00:00:00:0c:33 dev "$S1" master static vlan 1
send "$(frame dst=02:00:00:00:0c:33)"; ID=$((ID + 1)); expect "without the rule" 0
if rule 1 ip dst_ip 198.51.100.2 action mirred egress mirror dev "$S2"; then
	send "$(frame dst=02:00:00:00:0c:33)"; ID=$((ID + 1)); expect "the copy" 1
	send "$(frame dst=02:00:00:00:0c:33 dip=198.51.100.3)"; ID=$((ID + 1)); expect "no copy of others" 0
	del 1
fi

CASE="A4. counter"
if rule 1 ip dst_ip 198.51.100.2 action drop; then
	for _ in 1 2 3 4 5; do no; done; yes dip=198.51.100.3; sleep 2
	n=$(tc -s filter show dev "$S1" ingress pref 1 2>/dev/null | awk '/Sent/ {for (i = 1; i < NF; i++) if ($(i + 1) ~ /^pkt/) {print $i; exit}}')
	[ "${n:-0}" -eq 5 ] && r=ok || r="bad (${n:-none} of 5)"
	echo "$ID;$CASE;packets counted;$r" >>"$T/expect"
	CASE="A5. deleted rule"; del 1; yes
fi

# tc asks for the rule with the lowest pref first, in whatever order the rules came. The frames go to an address on
# $S1, so only the redirect brings them to $S2.
CASE="A6. a later rule with a lower pref wins"
if rule 2 ip dst_ip 198.51.100.2 action mirred egress redirect dev "$S2"; then
	if rule 1 ip src_ip 192.0.2.1 action drop; then
		send "$(frame dst=02:00:00:00:0c:33)"; ID=$((ID + 1)); expect "dropped by pref 1" 0
		send "$(frame dst=02:00:00:00:0c:33 sip=192.0.2.2)"; ID=$((ID + 1)); expect "redirected by pref 2" 1
		del 1
	fi
	del 2
fi

# The same rule again takes the entry the first one had: tc counts from 0 for a new rule. Where the entry is the counter
# (RTL930x) the driver has to clear it; RTL838x takes a fresh counter from its allocator.
CASE="A7. counter of a rule in a reused entry"
if rule 1 ip dst_ip 198.51.100.2 action drop; then
	for _ in 1 2 3 4 5; do no; done; sleep 1
	del 1
	if rule 1 ip dst_ip 198.51.100.2 action drop; then
		no; no; sleep 2
		n=$(tc -s filter show dev "$S1" ingress pref 1 2>/dev/null | awk '/Sent/ {for (i = 1; i < NF; i++) if ($(i + 1) ~ /^pkt/) {print $i; exit}}')
		[ "${n:-0}" -eq 2 ] && r=ok || r="bad (${n:-none} of 2)"
		echo "$ID;$CASE;packets counted;$r" >>"$T/expect"
		del 1
	fi
fi

# With 802.1ad the bridge goes by the S-tag, and a switch looks at both tags. A rule for 802.1Q means the outer one. Last,
# as the ports go to a bridge of their own: a driver may not change the protocol of a bridge with ports, and VLAN 1 may
# be that of the management bridge, for 802.1Q.
for p in "$S1" "$S2"; do ip link set "$p" nomaster; done
if ip link add ${BR}ad type bridge vlan_filtering 1 vlan_protocol 802.1ad vlan_default_pvid 77 mcast_snooping 0 &&
   ip link set "$S1" master ${BR}ad 2>"$T/err" && ip link set "$S2" master ${BR}ad 2>>"$T/err"; then
	for p in "$S1" "$S2"; do ip link set "$p" up; bridge vlan add dev "$p" vid 100; done
	ip link set ${BR}ad up
	for _ in $(seq 1 15); do
		[ "$(cat "/sys/class/net/$S1/carrier")$(cat "/sys/class/net/$S2/carrier")" = 11 ] && break
		sleep 1
	done
	sleep 2
	CASE="K. none, 802.1ad (control)"; yes; yes tag=0005; yes stag=0064 tag=0005
	key "vlan_id, not behind the S-tag, 802.1ad" 802.1Q vlan_id 5 -- tag=0005 -- stag=0064 tag=0005
	key "protocol 802.1Q, not the S-tag, 802.1ad" 802.1Q -- tag=0005 -- stag=0064 tag=0005
	key "protocol 802.1Q, not an S-tag alone, 802.1ad" 802.1Q -- tag=0005 -- stag=0064
else
	echo "K. 802.1ad: the driver does not take such a bridge: $(head -1 "$T/err" | cut -c1-90)" >>"$T/notes"
fi

sleep 2
kill "$TD" 2>/dev/null; wait "$TD" 2>/dev/null; TD=
# the numbers of the frames that arrived, one line per copy
tcpdump -r "$T/cap" -n -xx 2>/dev/null | awk '
	function out() { if (match(h, /f10e5a5a..../)) print substr(h, RSTART + 8, 4) }
	/^[0-9]/ { out(); h = ""; next }
	{ sub(/^[ \t]*0x[0-9a-f]+:/, ""); gsub(/[ \t]/, ""); h = h $0 }
	END { out() }' | while read -r x; do echo $((0x$x)); done | sort -n | uniq -c | awk '{print $2, $1}' >"$T/seen"
awk -F';' 'FILENAME == ARGV[1] {split($0, x, " "); seen[x[1]] = x[2]; next}
	!($2 in n) {order[++k] = $2}
	{n[$2]++; if ($4 ~ /^ok/) next
	 if ($4 ~ /^bad/) {bad[$2] = bad[$2] ", " $3 ": " $4; next}
	 g = seen[$1] + 0
	 if (g != $4) bad[$2] = bad[$2] ", " $3 ": " (g ? "arrived" (g > 1 ? " " g " times" : "") : "lost")}
	END {for (i = 1; i <= k; i++) {c = order[i]; if (c in bad) {f++; printf "FAIL: %-34s %s\n", c, substr(bad[c], 3)} else {p++; printf "PASS: %s\n", c}}
	 printf "SUMMARY: PASS=%d FAIL=%d\n", p, f; exit f > 0}' "$T/seen" "$T/expect" >"$T/all"; rc=$?
grep -v "^SUMMARY" "$T/all"
sed 's/^/NOTE: /' "$T/notes"
[ -s "$T/failed" ] && { echo "ABORT: $(wc -l <"$T/failed") frames were not sent"; exit 1; }
grep "^SUMMARY" "$T/all"
exit $rc
