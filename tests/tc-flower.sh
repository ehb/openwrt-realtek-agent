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
#   A7  a rule in a reused entry counts from 0  A8  port ranges: shared, used up, given back
#   A9  the order of the filters of one pref, with one of them not in hardware, and with port ranges
#
# Usage: bash tc-flower.sh <h1> <s1> <s2> <h2>
#   NOHW=1: rules without skip_sw (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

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
: >"$T/expect"; : >"$T/notes"; : >"$T/failed"; : >"$T/may"

cleanup() {
	trap "" INT TERM
	[ -n "$TD" ] && kill "$TD" 2>/dev/null
	tc qdisc del dev "$S1" clsact 2>/dev/null
	for n in tcf_1 tcf_2; do ip netns del $n 2>/dev/null; done
	netns_wait "$H1" "$H2"
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null; ip link del ${BR}ad 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

# --- frames: every one carries a number of its own at the end, by which the capture finds it again ---
# No subshells here: 400 frames of ten each take a slow switch half a minute
ip4hex() { local IFS=.; set -- $2 "$1"; printf -v "$5" "%02x%02x%02x%02x" "$1" "$2" "$3" "$4"; }	# <variable> <address>
csum() {	# <variable> <header in hex>: the IPv4 header checksum
	local h=$2 s=0
	while [ -n "$h" ]; do s=$((s + 0x${h:0:4})); h=${h:4}; done
	while [ $s -gt 65535 ]; do s=$(((s & 65535) + (s >> 16))); done
	printf -v "$1" "%04x" $((~s & 65535))
}
A6=20010db8000100000000000000000001; B6=20010db8000200000000000000000002	# IPv6 source and destination
frame() {	# [<key>=<value> ...]: a frame in HEX, IPv4 UDP unless told otherwise
	local dst=$M2 src=$M1 stag= stype=88a8 tag= type=0800 tos=0 proto=17 sip=192.0.2.1 dip=198.51.100.2 sport=1000 dport=2000
	local s6=$A6 d6=$B6 flags=2 icmp= frag= l4 mark hdr sum off=0000 next out "$@"	# icmp: type and code in hex
	ID=$((ID + 1)); printf -v mark "f10e5a5a%04x" $ID
	case $proto in
	17) printf -v l4 "%04x%04x00140000" "$sport" "$dport" ;;
	6) printf -v l4 "%04x%04x000000010000000050%02x040000000000" "$sport" "$dport" "$flags" ;;
	1) l4=${icmp:-0800}000000010001 ;;
	58) l4=${icmp:-8000}000000010001 ;;
	2) l4=1600000000000000 ;;
	esac
	printf -v next %02x "$proto"; ip4hex sip "$sip"; ip4hex dip "$dip"
	# A fragment: the first, one with an offset of 1480 and more to come, or the last. The later ones have data where the
	# header would be, here the same bytes: a switch that takes them for ports is found out.
	case $type$frag in
	0800first) off=2000 ;;
	0800middle) off=20b9 ;;
	0800last) off=00b9 ;;
	86ddfirst) l4=${next}00000100000001$l4; next=2c ;;
	86ddmiddle) l4=${next}0005c900000001$l4; next=2c ;;
	86ddlast) l4=${next}0005c800000001$l4; next=2c ;;
	esac
	case $type in
	0800)
		printf -v hdr "45%02x%04x0001%s40%s0000%s%s" "$tos" $((20 + ${#l4} / 2 + 12)) "$off" "$next" "$sip" "$dip"
		csum sum "$hdr"; out=${hdr:0:20}$sum${hdr:24}$l4 ;;
	86dd) printf -v out "6%02x00000%04x%s40%s%s%s" "$tos" $((${#l4} / 2 + 12)) "$next" "$s6" "$d6" "$l4" ;;
	0806) out=0001080006040001${src//:/}${sip}000000000000$dip ;;
	*) out=00010002000300040005 ;;
	esac
	out=${dst//:/}${src//:/}${stag:+$stype$stag}${tag:+8100$tag}$type$out${mark}000000000000
	# at least 60 bytes, or the padding comes before the number
	colons "$out"
}
send() {	# [<key>=<value> ...], see frame()
	frame "$@"
	ip netns exec tcf_1 mausezahn "$H1" -q -c 1 "$HEX" >/dev/null 2>&1 || echo "$CASE" >>"$T/failed"
}
expect() { echo "$ID;$CASE;$1;$2" >>"$T/expect"; }	# <what> <copies that arrive>
no() { send "$@"; expect "matching frame" 0; }
yes() { send "$@"; expect "other frame" 1; }
# A frame that should arrive, but that a switch may not be able to tell from a matching one
may() { send "$@"; echo "$ID;$CASE" >>"$T/may"; }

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

ports() {	# <name> <protocol> <match> -- <key of the port in a frame> <lowest> <highest> [<key>=<value> ...]
	local m=() prot=$2 k lo hi
	CASE="K. $1"; shift 2
	while [ "$1" != -- ]; do m+=("$1"); shift; done; shift
	k=$1 lo=$2 hi=$3; shift 3
	rule 1 "$prot" "${m[@]}" action drop || return
	no "$k=$lo" "$@"; no "$k=$(((lo + hi) / 2))" "$@"; no "$k=$hi" "$@"
	yes "$k=$((lo - 1))" "$@"
	[ "$hi" -eq 65535 ] || yes "$k=$((hi + 1))" "$@"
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
need_link "$S1" "$S2" "tcf_1:$H1" "tcf_2:$H2"
tc qdisc add dev "$S1" clsact || { echo "ABORT: no clsact (kmod-sched)"; exit 1; }
if ! tc filter add dev "$S1" ingress pref 1 protocol ip flower dst_ip 192.0.2.99 action drop 2>"$T/err"; then
	echo "ABORT: no flower rule possible: $(head -1 "$T/err")"; exit 1
fi
del 1
# The simplest rule there is. Without it only the controls would be left, and they pass on every driver
CASE="a drop rule for one address"
rule 1 ip dst_ip 192.0.2.99 action drop || { echo "SKIP: the driver takes no flower rule: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"; exit 0; }
del 1
ip netns exec tcf_2 tcpdump -i "$H2" -Q in -s 200 -w "$T/cap" 2>"$T/caperr" & TD=$!
need_cap "$T/caperr"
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
key "protocol ipv6, not tagged" ipv6 -- type=86dd -- tag=0064 type=86dd
key "protocol ip and address, not tagged" ip dst_ip 198.51.100.2 -- -- tag=0064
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
key "icmp type" ip ip_proto icmp type 8 -- proto=1 -- proto=1 icmp=0000
key "icmp type 0" ip ip_proto icmp type 0 -- proto=1 icmp=0000 -- proto=1
key "icmp type and code" ip ip_proto icmp type 3 code 4 -- proto=1 icmp=0304 -- proto=1 icmp=0301
key "icmp type, not udp" ip ip_proto icmp type 3 -- proto=1 icmp=0301 -- sport=$((0x0301))	# the same bytes
key "ip_proto igmp" ip ip_proto 2 -- proto=2 -- proto=17
key "udp dst_port" ip ip_proto udp dst_port 2000 -- -- dport=2001
key "udp src_port" ip ip_proto udp src_port 1000 -- -- sport=1001
key "tcp dst_port" ip ip_proto tcp dst_port 2000 -- proto=6 -- proto=6 dport=2001
key "tcp port, not udp" ip ip_proto tcp dst_port 2000 -- proto=6 -- proto=17
key "ip_tos" ip ip_tos 0xb8 -- tos=184 -- tos=40
key "ip_tos with a mask" ip ip_tos 0xb8/0xfc -- tos=185 -- tos=180
key "IPv6 dst_ip" ipv6 dst_ip 2001:db8:2::2 -- type=86dd -- type=86dd d6=20010db8000200000000000000000003
key "IPv6 src_ip with a prefix" ipv6 src_ip 2001:db8:1::/64 -- type=86dd -- type=86dd s6=20010db8000100010000000000000001
# Both addresses fill more than a template holds: a switch needs two entries that act as one
key "IPv6 src_ip and dst_ip, source off" ipv6 src_ip 2001:db8:1::1 dst_ip 2001:db8:2::2 -- type=86dd -- type=86dd s6=20010db8000100000000000000000002
key "IPv6 src_ip and dst_ip, destination off" ipv6 src_ip 2001:db8:1::1 dst_ip 2001:db8:2::2 -- type=86dd -- type=86dd d6=20010db8000200000000000000000003
key "IPv6 src_ip, dst_ip and dst_port" ipv6 src_ip 2001:db8:1::1 dst_ip 2001:db8:2::2 ip_proto udp dst_port 2000 -- type=86dd -- type=86dd dport=2001
key "IPv6 src_ip, dst_ip and icmpv6 type" ipv6 src_ip 2001:db8:1::1 dst_ip 2001:db8:2::2 ip_proto icmpv6 type 134 -- type=86dd proto=58 icmp=8600 -- type=86dd proto=58 icmp=8500
key "IPv6 ip_proto and dst_port" ipv6 ip_proto udp dst_port 2000 -- type=86dd -- type=86dd dport=2001
key "IPv6 ip_proto icmpv6" ipv6 ip_proto icmpv6 -- type=86dd proto=58 -- type=86dd
key "IPv6 icmpv6 type" ipv6 ip_proto icmpv6 type 134 -- type=86dd proto=58 icmp=8600 -- type=86dd proto=58 icmp=8500
key "IPv6 icmpv6 type and code" ipv6 ip_proto icmpv6 type 1 code 4 -- type=86dd proto=58 icmp=0104 -- type=86dd proto=58 icmp=0101
key "IPv6 icmpv6 type, not udp" ipv6 ip_proto icmpv6 type 134 -- type=86dd proto=58 icmp=8600 -- type=86dd sport=$((0x8600))
key "IPv6 ip_tos" ipv6 ip_tos 0xb8 -- type=86dd tos=184 -- type=86dd tos=40
key "vlan_id" 802.1Q vlan_id 100 -- tag=0064 -- tag=0065
key "vlan_ethtype" 802.1Q vlan_ethtype ip -- tag=0064 -- tag=0064 type=86dd
key "vlan_ethtype, not untagged" 802.1Q vlan_ethtype ip -- tag=0064 --
key "vlan_id and an address behind it" 802.1Q vlan_id 100 vlan_ethtype ip dst_ip 198.51.100.2 -- tag=0064 -- tag=0064 dip=198.51.100.3
key "vlan_id and a port behind it" 802.1Q vlan_id 100 vlan_ethtype ip ip_proto udp dst_port 2000 -- tag=0064 -- tag=0064 dport=2001
key "vlan_ethtype ipv6" 802.1Q vlan_id 100 vlan_ethtype ipv6 -- tag=0064 type=86dd -- tag=0064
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

CASE="K. none, TCP flags and ports (control)"; yes proto=6 flags=18; yes proto=6 flags=255; yes dport=65535; yes sport=1
for f in fin:1 syn:2 rst:4 psh:8 ack:16 urg:32 ece:64 cwr:128; do
	n=${f#*:} x=$(printf "0x%x" "${f#*:}")	# tc reads hex only
	key "tcp_flags ${f%:*}" ip ip_proto tcp tcp_flags "$x/$x" -- proto=6 flags=$n -- proto=6 flags=$((255 - n))
done
key "tcp_flags syn, no ack" ip ip_proto tcp tcp_flags 0x2/0x12 -- proto=6 flags=2 -- proto=6 flags=18
key "tcp_flags, none set" ip ip_proto tcp tcp_flags 0/0x3f -- proto=6 flags=192 -- proto=6 flags=1
key "tcp_flags, not udp" ip ip_proto tcp tcp_flags 0/0x3f -- proto=6 flags=0 -- proto=17
key "tcp_flags, an address and a port" ip dst_ip 198.51.100.2 ip_proto tcp dst_port 2000 tcp_flags 0x2/0x12 -- proto=6 -- proto=6 dport=2001
key "tcp_flags behind a tag" 802.1Q vlan_id 100 vlan_ethtype ip ip_proto tcp tcp_flags 0x2/0x12 -- tag=0064 proto=6 -- tag=0064 proto=6 flags=18
key "IPv6 tcp_flags" ipv6 ip_proto tcp tcp_flags 0x2/0x12 -- type=86dd proto=6 -- type=86dd proto=6 flags=18
key "IPv6 tcp_flags, dst_ip and dst_port" ipv6 dst_ip 2001:db8:2::2 ip_proto tcp dst_port 2000 tcp_flags 0x2/0x12 -- type=86dd proto=6 -- type=86dd proto=6 flags=18

ports "udp dst_port range" ip ip_proto udp dst_port 2000-2010 -- dport 2000 2010
ports "udp src_port range" ip ip_proto udp src_port 1000-1010 -- sport 1000 1010
ports "tcp dst_port range" ip ip_proto tcp dst_port 1-1023 -- dport 1 1023 proto=6
ports "dst_port range to the last port" ip ip_proto udp dst_port 1024-65535 -- dport 1024 65535
ports "dst_port range and addresses" ip src_ip 192.0.2.1 dst_ip 198.51.100.2 ip_proto udp dst_port 2000-2010 -- dport 2000 2010
ports "dst_port range and a MAC address" ip src_mac $M1 ip_proto udp dst_port 2000-2010 -- dport 2000 2010
ports "dst_port range behind a tag" 802.1Q vlan_id 100 vlan_ethtype ip ip_proto udp dst_port 2000-2010 -- dport 2000 2010 tag=0064
ports "IPv6 dst_port range" ipv6 ip_proto udp dst_port 2000-2010 -- dport 2000 2010 type=86dd
ports "IPv6 dst_port range and src_ip" ipv6 src_ip 2001:db8:1::1 ip_proto tcp dst_port 2000-2010 -- dport 2000 2010 type=86dd proto=6
key "dst_port range, not the source" ip ip_proto udp dst_port 2000-2010 -- sport=5 dport=2005 -- sport=2005 dport=5
key "udp dst_port range, not tcp" ip ip_proto udp dst_port 2000-2010 -- -- proto=6
key "src_port and dst_port range, source off" ip ip_proto udp src_port 1000-1010 dst_port 2000-2010 -- -- sport=1011
key "src_port and dst_port range, destination off" ip ip_proto udp src_port 1000-1010 dst_port 2000-2010 -- -- dport=2011
key "src_port beside a dst_port range" ip ip_proto udp src_port 1000 dst_port 2000-2010 -- -- sport=1001

# Software finds no ports, no TCP flags and no ICMP type in any fragment, but the IP header
CASE="K. none, fragments (control)"
for f in first middle last; do yes frag=$f; yes frag=$f proto=6; yes type=86dd frag=$f; done
for t in ip:0800 ipv6:86dd; do
	p=${t%:*} t=${t#*:}
	icmp=icmp echo=8 n=1; [ $p = ipv6 ] && icmp=icmpv6 echo=128 n=58
	for f in middle last; do
		key "$p dst_ip, $f fragment" $p dst_ip "$([ $p = ip ] && echo 198.51.100.2 || echo 2001:db8:2::2)" -- type=$t frag=$f --\
			type=$t frag=$f dip=198.51.100.3 d6=20010db8000200000000000000000003
		key "$p ip_proto udp, $f fragment" $p ip_proto udp -- type=$t frag=$f -- type=$t frag=$f proto=6
		key "$p ip_proto tcp, $f fragment" $p ip_proto tcp -- type=$t frag=$f proto=6 -- type=$t frag=$f
		key "$p dst_port, not the $f fragment" $p ip_proto udp dst_port 2000 -- type=$t -- type=$t frag=$f
		key "$p tcp_flags, not the $f fragment" $p ip_proto tcp tcp_flags 0x2/0x12 -- type=$t proto=6 -- type=$t frag=$f proto=6
		key "$p dst_port range, not the $f fragment" $p ip_proto udp dst_port 2000-2010 -- type=$t -- type=$t frag=$f
		key "$p $icmp type, not the $f fragment" $p ip_proto $icmp type $echo -- type=$t proto=$n -- type=$t proto=$n frag=$f
	done
	for m in "dst_port 2000" "dst_port 2000-2010"; do
		CASE="K. $p $m, first fragment"
		# shellcheck disable=SC2086
		rule 1 $p ip_proto udp $m action drop && { may type=$t frag=first; del 1; }
	done
	CASE="K. $p ip_flags frag/nofirstfrag"
	if rule 1 $p ip_flags frag/nofirstfrag action drop; then
		no type=$t frag=middle; no type=$t frag=last; no type=$t frag=last proto=6
		yes type=$t; yes type=$t frag=first
		del 1
	fi
	CASE="K. $p ip_flags frag/nofirstfrag and dst_ip"
	if rule 1 $p dst_ip "$([ $p = ip ] && echo 198.51.100.2 || echo 2001:db8:2::2)" ip_flags frag/nofirstfrag action drop; then
		no type=$t frag=last; yes type=$t
		yes type=$t frag=last dip=198.51.100.3 d6=20010db8000200000000000000000003
		del 1
	fi
	# ... which makes them 0, so a rule that takes 0 matches every fragment
	for m in "udp dst_port 0/0xfc00:dport=5:dport=2000" "tcp tcp_flags 0/0x2:proto=6 flags=16:proto=6 flags=18" \
		"$icmp type 0:proto=$n icmp=0000:proto=$n"; do
		CASE="K. $p ip_proto ${m%%:*}, and all fragments"
		o=${m#*:} l4=
		case $m in tcp*) l4=proto=6 ;; icmp*) l4=proto=$n ;; esac
		# shellcheck disable=SC2086
		if rule 1 $p ip_proto ${m%%:*} action drop; then
			no type=$t ${o%:*}; yes type=$t ${o#*:}
			for f in first middle last; do no type=$t frag=$f $l4; done
			del 1
		fi
	done
	key "$p ip_flags frag" $p ip_flags frag -- type=$t frag=first -- type=$t
	key "$p ip_flags nofrag" $p ip_flags nofrag -- type=$t -- type=$t frag=first
	key "$p ip_flags firstfrag" $p ip_flags firstfrag -- type=$t frag=first -- type=$t frag=last
	key "$p ip_flags nofirstfrag" $p ip_flags nofirstfrag -- type=$t frag=last -- type=$t frag=first
done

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
	a=$(swtx); yes
	for _ in $(seq 1 10); do b=$(swtx); [ "$a" = none ] || [ "$b" -gt "$a" ] && break; sleep 0.1; done
	if [ "$a" != none ]; then
		[ $((b - a)) -ge 1 ] && echo "$ID;$CASE;seen by the CPU;ok" >>"$T/expect" || echo "$ID;$CASE;seen by the CPU;bad" >>"$T/expect"
	else
		echo "A2. trap: \"ethtool -S $S2\" has no tx_packets, so it is not known who forwarded" >>"$T/notes"
	fi
	yes dip=198.51.100.3
	del 1
fi

CASE="A3. a copy to $S2"	# of a frame that stays on S1 otherwise: its destination is there
bridge fdb add 02:00:00:00:0c:33 dev "$S1" master static vlan 1
if rule 1 ip dst_ip 198.51.100.2 action mirred egress mirror dev "$S2"; then
	del 1; send dst=02:00:00:00:0c:33; expect "without the rule" 0
	rule 1 ip dst_ip 198.51.100.2 action mirred egress mirror dev "$S2"
	send dst=02:00:00:00:0c:33; expect "the copy" 1
	send dst=02:00:00:00:0c:33 dip=198.51.100.3; expect "no copy of others" 0
	del 1
fi

counted() { tc -s filter show dev "$S1" ingress pref 1 2>/dev/null | awk '/Sent/ {for (i = 1; i < NF; i++) if ($(i + 1) ~ /^pkt/) {print $i; exit}}'; }
# <expected>: what the rule of pref 1 has counted, 0.5 s after it got that far (waiting up to 2 s), so that one too many shows as well
pkts() {
	for _ in $(seq 1 20); do
		n=$(counted)
		[ "${n:-0}" -ge "$1" ] && break
		sleep 0.1
	done
	sleep 0.5
	counted
}
CASE="A4. counter"
if rule 1 ip dst_ip 198.51.100.2 action drop; then
	for _ in 1 2 3 4 5; do no; done; yes dip=198.51.100.3
	n=$(pkts 5)
	[ "${n:-0}" -eq 5 ] && r=ok || r="bad (${n:-none} of 5)"
	echo "$ID;$CASE;packets counted;$r" >>"$T/expect"
	CASE="A4b. when it was last used"; sleep 3; no
	n=$(tc -s filter show dev "$S1" ingress pref 1 2>/dev/null | awk '
		{for (i = 1; i < NF; i++) {if ($i == "installed" && a == "") a = $(i + 1); if ($i == "used" && u == "") u = $(i + 1)}}
		END {if (a != "") print a - u}')	# tc leaves out "used 0 sec"
	[ "${n:-0}" -ge 3 ] && r=ok || r="bad (tc says ${n:-nothing about it} s after it was added)"
	echo "$ID;$CASE;time;$r" >>"$T/expect"
	CASE="A5. deleted rule"; del 1; yes
fi

# tc asks for the rule with the lowest pref first, in whatever order the rules came. The frames go to an address on
# $S1, so only the redirect brings them to $S2.
CASE="A6. a later rule with a lower pref wins"
if rule 2 ip dst_ip 198.51.100.2 action mirred egress redirect dev "$S2"; then
	if rule 1 ip src_ip 192.0.2.1 action drop; then
		send dst=02:00:00:00:0c:33; expect "dropped by pref 1" 0
		send dst=02:00:00:00:0c:33 sip=192.0.2.2; expect "redirected by pref 2" 1
		del 1
	fi
	del 2
fi

# The same rule again takes the entry the first one had: tc counts from 0 for a new rule. Where the entry is the counter
# (RTL930x) the driver has to clear it; RTL838x takes a fresh counter from its allocator.
CASE="A7. counter of a rule in a reused entry"
if rule 1 ip dst_ip 198.51.100.2 action drop; then
	for _ in 1 2 3 4 5; do no; done; pkts 5 >/dev/null
	del 1
	if rule 1 ip dst_ip 198.51.100.2 action drop; then
		no; no
		n=$(pkts 2)
		[ "${n:-0}" -eq 2 ] && r=ok || r="bad (${n:-none} of 2)"
		echo "$ID;$CASE;packets counted;$r" >>"$T/expect"
		del 1
	fi
fi

# A switch has few range checks (RTL838x 16). Rules with the same range can share one. When all are in use it has to refuse
# a rule and not take the check of another one, and all have to be free again afterwards.
CASE="A8. port ranges, shared by two rules"
if rule 1 ip src_ip 192.0.2.1 ip_proto udp dst_port 2000-2010 action drop; then
	if rule 2 ip src_ip 192.0.2.2 ip_proto udp dst_port 2000-2010 action drop; then
		no; no sip=192.0.2.2; yes dport=2011; yes sip=192.0.2.3
		del 1
		yes; no sip=192.0.2.2; yes sip=192.0.2.2 dport=2011
		del 2
	fi
	del 1
	ranges() {	# fill up, and say how many the driver took
		local n=0
		while [ $n -lt 40 ]; do
			# shellcheck disable=SC2086
			tc filter add dev "$S1" ingress pref $((10 + n)) handle 1 protocol ip flower $SW ip_proto udp \
				dst_port $((3000 + n * 10))-$((3005 + n * 10)) action drop 2>/dev/null || break
			n=$((n + 1))
		done
		echo $n
	}
	CASE="A8. port ranges, all in use"
	n=$(ranges)
	for i in 0 1 $((n / 2)) $((n - 1)); do no dport=$((3000 + i * 10)); no dport=$((3005 + i * 10)); yes dport=$((3006 + i * 10)); done
	yes dport=$((3000 + n * 10))
	CASE="A8. port ranges, given back"
	for i in $(seq 0 $((n - 1))); do del $((10 + i)); done
	yes dport=3000
	m=$(ranges)
	[ "$n" -gt 0 ] && [ "$m" -eq "$n" ] && x=ok || x="bad ($m after $n)"
	echo "$ID;$CASE;as many as before;$x" >>"$T/expect"
	[ "$n" -lt 40 ] && echo "A8: the driver takes $n different port ranges" >>"$T/notes"
	for i in $(seq 0 39); do del $((10 + i)); done
fi

# Within one pref flower goes through its masks in the order it added them, and through those with port ranges in the order
# of its list, where a changed filter keeps its place. The first filter here is one that no switch takes: it carries no
# skip_sw, and the third one has its mask. The same with skip_hw: the driver does not even hear of that one.
add() {	# <handle> <flags> <match and action ...>: one of several filters with pref 1
	local h=$1 f=$2
	shift 2
	# shellcheck disable=SC2086
	tc filter "${CMD:-add}" dev "$S1" ingress pref 1 handle "$h" protocol ip flower $f "$@" 2>"$T/err" && return 0
	echo "$CASE: not offloaded: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)" >>"$T/notes"
	return 1
}
CASE="A9. order of masks, the first filter not offloaded"
add 1 "" ip_proto sctp action pass
if add 2 "$SW" dst_ip 198.51.100.2 action pass && add 3 "$SW" ip_proto tcp action drop; then
	no proto=6; no proto=6 dip=198.51.100.3; yes; yes dip=198.51.100.3
fi
del 1
CASE="A9. order of masks, the first filter with skip_hw"
add 1 "${SW:+skip_hw}" dst_ip 198.51.100.9 action pass
# trap: every driver takes it, and the CPU forwards the frame. In software trap means drop
if add 2 "$SW" dst_ip 198.51.100.0/24 action drop && add 3 "$SW" dst_ip 198.51.100.2 action "$([ -n "${NOHW:-}" ] && echo pass || echo trap)"; then
	yes; no dip=198.51.100.3
fi
del 1
CASE="A9. port ranges, the same for two addresses"
if add 1 "$SW" src_ip 192.0.2.1 ip_proto udp dst_port 2000-2010 action drop && add 2 "$SW" src_ip 192.0.2.2 ip_proto udp dst_port 2005-2020 action drop; then
	no; yes dport=2015; no sip=192.0.2.2 dport=2015; yes sip=192.0.2.2 dport=2001
fi
del 1
CASE="A9. port ranges that overlap, the first one changed"
if add 1 "$SW" ip_proto udp dst_port 1000-2100 action pass && add 2 "$SW" ip_proto udp dst_port 2000-2200 action drop &&
   CMD=change add 1 "$SW" ip_proto udp dst_port 1000-2050 action pass; then
	yes dport=2040; no dport=2060; yes dport=1500; yes dport=2201
fi
del 1

# With 802.1ad the bridge goes by the S-tag, and a switch looks at both tags. A rule for 802.1Q means the outer one. Last,
# as the ports go to a bridge of their own: a driver may not change the protocol of a bridge with ports, and VLAN 1 may
# be that of the management bridge, for 802.1Q.
for p in "$S1" "$S2"; do ip link set "$p" nomaster; done
if ip link add ${BR}ad type bridge vlan_filtering 1 vlan_protocol 802.1ad vlan_default_pvid 77 mcast_snooping 0 &&
   ip link set "$S1" master ${BR}ad 2>"$T/err" && ip link set "$S2" master ${BR}ad 2>>"$T/err"; then
	for p in "$S1" "$S2"; do ip link set "$p" up; bridge vlan add dev "$p" vid 100; done
	ip link set ${BR}ad up
	linked "$S1" "$S2" "tcf_1:$H1" "tcf_2:$H2"
	sleep 2
	CASE="K. none, 802.1ad (control)"; yes; yes tag=0005; yes stag=0064 tag=0005
	key "vlan_id, not behind the S-tag, 802.1ad" 802.1Q vlan_id 5 -- tag=0005 -- stag=0064 tag=0005
	key "protocol 802.1Q, not the S-tag, 802.1ad" 802.1Q -- tag=0005 -- stag=0064 tag=0005
	key "protocol 802.1Q, not an S-tag alone, 802.1ad" 802.1Q -- tag=0005 -- stag=0064
else
	echo "K. 802.1ad: the driver does not take such a bridge: $(head -1 "$T/err" | cut -c1-90)" >>"$T/notes"
fi

cap_end -w "$TD" "$T/caperr"; TD=
# the numbers of the frames that arrived, one line per copy
tcpdump -r "$T/cap" -n -xx 2>/dev/null | awk '
	function out() { if (match(h, /f10e5a5a..../)) print substr(h, RSTART + 8, 4) }
	/^[0-9]/ { out(); h = ""; next }
	{ sub(/^[ \t]*0x[0-9a-f]+:/, ""); gsub(/[ \t]/, ""); h = h $0 }
	END { out() }' | while read -r x; do echo $((0x$x)); done | sort -n | uniq -c | awk '{print $2, $1}' >"$T/seen"
awk -F';' 'FILENAME == ARGV[1] {split($0, x, " "); seen[x[1]] = x[2]; next}
	!seen[$1] {print $2 ": matches, unlike in software"}' "$T/seen" "$T/may" >>"$T/notes"
awk -F';' 'FILENAME == ARGV[1] {split($0, x, " "); seen[x[1]] = x[2]; next}
	!($2 in n) {order[++k] = $2}
	{n[$2]++; if ($4 ~ /^ok/) next
	 if ($4 ~ /^bad/) {bad[$2] = bad[$2] ", " $3 ": " $4; next}
	 g = seen[$1] + 0
	 if (g != $4) bad[$2] = bad[$2] ", " $3 ": " (g ? "arrived" (g > 1 ? " " g " times" : "") : "lost")}
	END {for (i = 1; i <= k; i++) {c = order[i]; if (c in bad) {f++; printf "FAIL: %-34s  %s\n", c, substr(bad[c], 3)} else {p++; printf "PASS: %s\n", c}}
	 printf "SUMMARY: PASS=%d FAIL=%d\n", p, f; exit f > 0}' "$T/seen" "$T/expect" >"$T/all"; rc=$?
grep -v "^SUMMARY" "$T/all"
sed 's/^/NOTE: /' "$T/notes"
[ -s "$T/failed" ] && { echo "ABORT: $(wc -l <"$T/failed") frames were not sent"; exit 1; }
grep "^SUMMARY" "$T/all"
exit $rc
