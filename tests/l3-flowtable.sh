#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the switch route connections itself once the firewall has let them through (nft flowtable, "flags offload")?
#
# Unlike a route in hardware, which nobody asks about single connections, a flowtable gets each connection only after the
# firewall accepted it. The switch then has to forward what belongs to it, exactly as Linux would, leave everything else to
# the CPU, and forget the connection when Linux does. Two hosts in two VLANs of one bridge, no NAT.
#
# Runs ON the switch with two cable loops: R1 <-> P1 (host A, VLAN 10) and R2 <-> P2 (host B, VLAN 20), R1 and R2 in the bridge.
#   0  no rule accepts anything: nothing arrives
#   1  UDP over IPv4 in both directions: arrives once, TTL one less, right MAC addresses, no tag, not through the CPU
#   2  the same over IPv6
#   3  another port of the same hosts stays blocked while that connection is offloaded
#   4  a packet of the connection whose TTL runs out: not forwarded, and the router says so
#   5  a connection that only the switch sees traffic of is not taken for idle
#   6  an idle one is taken out of the switch
#   7  (with a third loop) host B moves to another port: its connection follows
#   8  TCP (needs iperf3): the data gets through, and nothing is left in the switch once the connection is closed
#   9  the firewall loaded again without the rule: nothing arrives any more
#  10  a tc rule on the port of host A: one that drops the packets still does, and one that only counts does not get in the way
#  11  both ports isolated: that is only about bridging, so the packets go on, and through the switch once it is over
#  12  host A behind a port that sends its VLAN with a tag
#  13  fragments and IPv6 extension headers of the connection: the firewall sees them, and they get through
#  14  more connections than the switch has room for: all go on, the rest through the CPU, and there is room again afterwards
#  15  (with a third loop) another bridge had the same VLANs first, so the switch may keep those of this one under other VIDs
#
# Usage: bash l3-flowtable.sh <r1> <p1> <r2> <p2> [<r3> <p3>]
#   Needs nft with kmod-nft-offload, and on rtl_otto the devlink parameters l3_flow_offload and l3_route_offload.
#   NOHW=1: a flowtable without "flags offload", or none where the kernel has none (reference run on veth pairs)
#   NFT=<path>: another nft
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}; R2=${3:-}; P2=${4:-}; R3=${5:-}; P3=${6:-}
if [ -z "$R1" ] || [ -z "$P1" ] || [ -z "$R2" ] || [ -z "$P2" ] || { [ -n "$R3" ] && [ -z "$P3" ]; }; then
	echo "Usage: $0 <r1> <p1> <r2> <p2> [<r3> <p3>]"
	echo "  Cable loops required: r1-p1, r2-p2 (and r3-p3), all of them outside any bridge"
	exit 2
fi
NFT=${NFT:-nft}
for cmd in ip bridge "$NFT" awk ping tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
if "$NFT" list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall forward hook is active (OpenWrt: /etc/init.d/firewall stop)"; exit 1
fi
for p in "$R1" "$P1" "$R2" "$P2" $R3 $P3; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_ft
N=50
MAXCPU=2	# frames the CPU may see of a connection that is in the switch
FLOWS=/sys/kernel/debug/realtek_otto_flow/flows
A4=192.0.10.2; B4=192.0.20.2; A6=2001:db8:10::2; B6=2001:db8:20::2
AMAC=02:00:00:00:10:02; BMAC=02:00:00:00:20:02
PASS=0
FAIL=0
T=$(mktemp -d); TDS=; DL=; OLD_FLOW=; OLD_ROUTE=
MAC1=$(cat "/sys/class/net/$P1/address"); MAC2=$(cat "/sys/class/net/$P2/address")
[ -z "$P3" ] || MAC3=$(cat "/sys/class/net/$P3/address")
RMAC=$(cat "/sys/class/net/$R1/address")

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "$1" "$3"
	fi
}
param() { devlink dev param set "$DL" name "$1" value "$2" cmode runtime 2>"$T/err"; }
param_get() { devlink dev param show "$1" name "$2" 2>/dev/null | awk '/value/ {for (i = 1; i < NF; i++) if ($i == "value") print $(i + 1)}'; }
cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	"$NFT" delete table inet l3ft 2>/dev/null
	[ -n "$OLD_FLOW" ] && param l3_flow_offload "$OLD_FLOW"
	[ -n "$OLD_ROUTE" ] && param l3_route_offload "$OLD_ROUTE"
	for n in a b; do ip netns del ft_$n 2>/dev/null; done
	netns_wait "$P1" "$P2" ${P3:+"$P3"}
	ip link set "$P1" address "$MAC1" 2>/dev/null; ip link set "$P2" address "$MAC2" 2>/dev/null
	[ -z "$P3" ] || ip link set "$P3" address "$MAC3" 2>/dev/null
	for p in "$R1" "$R2" $R3; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null; ip link del ${BR}2 2>/dev/null
	[ -n "${FWD4:-}" ] && sysctl -qw net.ipv4.ip_forward="$FWD4"
	[ -n "${FWD6:-}" ] && sysctl -qw net.ipv6.conf.all.forwarding="$FWD6"
	[ -n "${UDPTO:-}" ] && sysctl -qw net.netfilter.nf_flowtable_udp_timeout="$UDPTO"
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

# The rules, loaded as a whole. <UDP port that is accepted, or nothing>
firewall() {
	local off="flags offload;" rules= ft= add="ct state established meta l4proto { tcp, udp } flow add @f"
	[ -n "${NOHW:-}" ] && off=
	[ -n "$NOFT" ] && add= || ft="flowtable f { hook ingress priority 0; devices = { \"$R1\", \"$R2\"${R3:+, \"$R3\"} }; $off }"
	[ -n "$1" ] && rules="$add
		ct state established,related accept
		udp dport $1 accept
		tcp dport 5201 accept"
	"$NFT" delete table inet l3ft 2>/dev/null
	"$NFT" -f - 2>"$T/err" <<EOF
table inet l3ft {
	$ft
	chain routed {
		type filter hook forward priority 0; policy drop;
		counter
		$rules
	}
}
EOF
}

seen() {	# packets that got as far as the firewall, which are those that no flowtable took
	"$NFT" list chain inet l3ft routed 2>/dev/null | awk '$1 == "counter" {print $3; f = 1; exit} END {if (!f) print 0}'
}

csum() {	# <hex, whole 16-bit words>
	local h=$1 s=0 i
	for ((i = 0; i < ${#h}; i += 4)); do s=$((s + 0x${h:i:4})); done
	while ((s >> 16)); do s=$(((s & 0xffff) + (s >> 16))); done
	printf '%04x' $((~s & 0xffff))
}
hex6() {	# an address of this test, 2001:db8:<net>::<host>
	local a=$1; a=${a#2001:db8:}; printf '20010db8%04x%016x%04x' "0x${a%%::*}" 0 "0x${a##*::}"
}
TAGA=	# the VLAN tag of what host A sends and gets
udp() {	# <4|6> <from a|b> <source port> <destination port> <TTL>: a frame to the router in hex
	local s=$A4 d=$B4 s6=$A6 d6=$B6 m=$AMAC tag=$TAGA ports pay h
	[ "$2" = b ] && { s=$B4; d=$A4; s6=$B6; d6=$A6; m=$BMAC; tag=; }
	ports=$(printf '%04x%04x' "$3" "$4"); pay=$(printf '46%.0s' $(seq 1 40))
	if [ "$1" = 4 ]; then
		# shellcheck disable=SC2086
		h=$(printf '4500004400004000%02x110000%02x%02x%02x%02x%02x%02x%02x%02x' "$5" ${s//./ } ${d//./ })
		h=${h:0:20}$(csum "$h")${h:24}
		echo "${RMAC//:/}${m//:/}${tag}0800$h${ports}00300000$pay"
	else
		s6=$(hex6 "$s6"); d6=$(hex6 "$d6")
		h=$(csum "$s6${d6}0000003000000011${ports}00300000$pay")
		echo "${RMAC//:/}${m//:/}${tag}86dd60000000003011$(printf %02x "$5")$s6$d6${ports}0030$h$pay"
	fi
}
send() {	# <a|b> <frame in hex> <count>
	local d=$P1
	[ "$1" = b ] && d=$HOSTB
	ip netns exec "ft_$1" mausezahn "$d" -q -c "$3" -d 4msec "$(echo "$2" | sed 's/../&:/g; s/:$//')" >/dev/null 2>"$T/err" ||
		{ echo "ABORT: not sent: $(head -1 "$T/err")"; exit 1; }
}
HOSTB=$P2; ROUTB=$R2
cap() {	# <file> <port> <filter> [<namespace>]: frames that come in, raw. The port does not become promiscuous
	: >"$T/$1.err"	# the last one says "listening" as well
	${4:+ip netns exec "$4"} tcpdump -p -i "$2" -Q in -s 200 -w "$T/$1" "$3" 2>"$T/$1.err" & TDS="$TDS $!"
	need_cap "$T/$1.err"
}
stop() {
	sleep 1.5	# a capture into a file holds the frames of the last second back
	# shellcheck disable=SC2086
	kill $TDS; wait $TDS 2>/dev/null; TDS=
}
frames() {	# <file>: one line of hex each
	tcpdump -nn -xx -r "$T/$1" 2>/dev/null | awk '
		/^[ \t]+0x/ { sub(/^[ \t]+0x[0-9a-f]+:/, ""); gsub(/[ \t]/, ""); h = h $0; next }
		{ if (h != "") print h; h = "" }
		END { if (h != "") print h }'
}
# <4|6> <from> <source port> <destination port> <count> [<TTL>]: sets GOT (arrived), OK (arrived as a router sends it), CPU
# and FW (got as far as the firewall)
pass() {
	local to=b in=$R1 out=$HOSTB dst=$BMAC want frame f="udp dst port $4" tin=$TAGA tout=
	[ "$2" = b ] && { to=a; in=$ROUTB; out=$P1; dst=$AMAC; tin=; tout=$TAGA; }
	# tcpdump finds no ports behind IPv6 by "udp port" on every libpcap, so for both by the ethertype and the port here
	[ "$1" = 6 ] && f="ip6 and ip6[6] == 17 and ip6[42:2] == $4"
	cap got "$out" "$f" ft_$to; cap cpu "$in" "$f"
	frame=$(udp "$1" "$2" "$3" "$4" "${6:-64}")
	FW=$(seen)
	send "$2" "$frame" "$5"
	stop
	FW=$(($(seen) - FW))
	GOT=$(frames got | wc -l); CPU=$(frames cpu | wc -l)
	# what a router changes: both MAC addresses, the TTL and for IPv4 the checksum of the header
	want=${dst//:/}${RMAC//:/}${frame:$((24 + ${#tin}))}
	OK=$(frames got | awk -v want="$want" -v v="$1" -v tag="$tout" -v ttl="$(printf %02x $((${6:-64} - 1)))" '
		tag != "" { if (substr($0, 25, 8) != tag) next; $0 = substr($0, 1, 24) substr($0, 33) }
		{ w = v == 4 ? substr(want, 1, 44) ttl substr(want, 47, 2) "...." substr(want, 53) : substr(want, 1, 42) ttl substr(want, 45)
		  if ($0 ~ "^" w) n++ }
		END { print n + 0 }')
}
connect() {	# <4|6> <A port> <B port>: packets in both directions, then time to offload
	for _ in 1 2 3; do
		send a "$(udp "$1" a "$2" "$3" 64)" 2; send b "$(udp "$1" b "$3" "$2" 64)" 2
	done
	sleep 3
}
by() { [ -n "${NOHW:-}" ] && return; echo ", $CPU seen by the CPU"; }
in_switch() { [ -n "${NOHW:-}" ] || [ "$CPU" -le $MAXCPU ]; }
why() {	# <port>: after a FAIL, what the kernel and the switch know of its connections
	[ "$ok" = 1 ] && return
	grep "port=$1 " /proc/net/nf_conntrack 2>/dev/null | head -4 | sed 's/^/  # conntrack: /'
	awk -v p="[]0-9]:$1 " '$0 ~ p' $FLOWS 2>/dev/null | head -4 | sed 's/^/  # switch: /'
	[ ! -e "$T/cpu" ] || frames cpu | head -1 | cut -c1-60 | sed 's/^/  # first frame at the CPU: /'
}
in_hw() { awk 'NR > 1' $FLOWS 2>/dev/null | grep -c "[]0-9]:$1 "; }	# <port>: rules of its flows in the switch

echo "# l3-flowtable on $R1-$P1 / $R2-$P2${R3:+ / $R3-$P3} ($(uname -r), $(date '+%F %T'))"
if [ -z "${NOHW:-}" ]; then
	command -v devlink >/dev/null 2>&1 || { echo "SKIP: no devlink, which switches the offload on"; exit 0; }
	for d in $(devlink dev show 2>/dev/null | sed 's/:$//; s/: .*//'); do
		OLD_FLOW=$(param_get "$d" l3_flow_offload); [ -n "$OLD_FLOW" ] && { DL=$d; break; }
	done
	[ -n "$DL" ] || { echo "SKIP: no devlink parameter l3_flow_offload"; exit 0; }
	OLD_ROUTE=$(param_get "$DL" l3_route_offload)
	# Otherwise a route in the switch forwards what the firewall never sees
	param l3_route_offload 0 || { echo "ABORT: l3_route_offload: $(head -1 "$T/err")"; exit 1; }
	param l3_flow_offload 1 || { echo "ABORT: l3_flow_offload: $(head -1 "$T/err")"; exit 1; }
fi
FWD4=$(sysctl -n net.ipv4.ip_forward); sysctl -qw net.ipv4.ip_forward=1
FWD6=$(sysctl -n net.ipv6.conf.all.forwarding); sysctl -qw net.ipv6.conf.all.forwarding=1

# The hosts first, with addresses of their own: a far end that is still up in here has the link-local address $BR.10 wants, which
# then fails DAD, and without it the kernel cannot ask for IPv6 neighbours
host() {	# <namespace> <port> <MAC> <net>
	ip link set "$2" down; ip link set "$2" address "$3"; ip link set "$2" netns "$1"
	ip -n "$1" link set "$2" up
	ip -n "$1" addr add "192.0.$4.2/24" dev "$2"; ip -n "$1" route add default via "192.0.$4.1"
	ip -n "$1" -6 addr add "2001:db8:$4::2/64" dev "$2" nodad; ip -n "$1" -6 route add default via "2001:db8:$4::1"
}
for n in a b; do ip netns add ft_$n; ip -n ft_$n link set lo up; done
[ -z "$P3" ] || ip link set "$P3" down	# until 7: the same address on the third loop
host ft_a "$P1" $AMAC 10; host ft_b "$P2" $BMAC 20
ip link add $BR address "$RMAC" type bridge vlan_filtering 1 vlan_default_pvid 0 mcast_snooping 0
for x in "$R1 10" "$R2 20" ${R3:+"$R3 20"}; do
	ip link set "${x% *}" master $BR; ip link set "${x% *}" up
	bridge vlan add dev "${x% *}" vid "${x#* }" pvid untagged
done
ip link set $BR up
for v in 10 20; do
	bridge vlan add dev $BR vid $v self
	ip link add link $BR name $BR.$v type vlan id $v; ip link set $BR.$v up
	ip addr add 192.0.$v.1/24 dev $BR.$v; ip -6 addr add 2001:db8:$v::1/64 dev $BR.$v nodad
done
need_link "$R1" "$R2" "ft_a:$P1" "ft_b:$P2"
sleep 2
for v in 10 20; do
	for _ in 1 2 3 4 5; do ip -6 addr show dev $BR.$v scope link | grep inet6 | grep -qv "tentative\|dadfailed" && continue 2; sleep 1; done
	echo "ABORT: $BR.$v has no link-local address to ask for neighbours with"; exit 1
done
# The router knows the hosts, and its bridge where they are
meet() {
	for x in "ft_a 192.0.10.1" "ft_a 2001:db8:10::1" "ft_b 192.0.20.1" "ft_b 2001:db8:20::1"; do
		ip netns exec "${x% *}" ping -c 2 -W 1 "${x#* }" >/dev/null 2>&1 || { echo "ABORT: ${x% *} does not reach ${x#* }"; exit 1; }
	done
}
meet

NOFT=
if ! firewall ""; then
	[ -n "${NOHW:-}" ] || { echo "SKIP: no flowtable (kmod-nft-offload): $(head -1 "$T/err" | cut -c1-110)"; exit 0; }
	NOFT=1; echo "NOTE: no flowtable in this kernel, only the firewall"
	firewall "" || { echo "ABORT: $(head -1 "$T/err")"; exit 1; }
fi
pass 4 a 4000 5000 10; g4=$GOT; pass 6 a 4000 5000 10
[ $((g4 + GOT)) = 0 ] && ok=1 || ok=0
check "0. no rule accepts it" $ok "$g4 of 10 over IPv4, $GOT of 10 over IPv6 arrive"

firewall 5000 || { echo "ABORT: $(head -1 "$T/err")"; exit 1; }
for v in 4 6; do
	i=1; [ $v = 6 ] && i=2
	connect $v 4000 5000
	x=a
	for from in a b; do
		if [ $from = a ]; then pass $v a 4000 5000 $N; else pass $v b 5000 4000 $N; fi
		[ "$GOT" = $N ] && [ "$OK" = $N ] && in_switch && ok=1 || ok=0
		check "$i$x. IPv$v from $from" $ok "$GOT of $N arrive, $OK as a router sends them$(by)"
		x=b
	done
done

pass 4 a 4000 5001 10; g4=$GOT; pass 6 a 4001 5001 10
[ $((g4 + GOT)) = 0 ] && ok=1 || ok=0
check "3. another port is still blocked" $ok "$g4 of 10 over IPv4, $GOT of 10 over IPv6 arrive"

connect 4 4000 5000
cap exc "$P1" "icmp[0] == 11" ft_a
pass 4 a 4000 5000 5 1 2>/dev/null
n=$(frames exc | wc -l)
[ "$GOT" = 0 ] && [ "$n" -gt 0 ] && ok=1 || ok=0
check "4. the TTL runs out" $ok "$GOT of 5 arrive, the router answered $n times"

if UDPTO=$(sysctl -n net.netfilter.nf_flowtable_udp_timeout 2>/dev/null) && [ -n "$UDPTO" ]; then
	sysctl -qw net.netfilter.nf_flowtable_udp_timeout=5
	connect 4 4100 5000
	f=$(udp 4 a 4100 5000 64)
	for _ in $(seq 1 12); do send a "$f" 5; sleep 1; done	# more than twice the timeout
	pass 4 a 4100 5000 $N
	[ "$GOT" = $N ] && in_switch && ok=1 || ok=0
	check "5. used for longer than the timeout" $ok "$GOT of $N arrive$(by)"
	if [ -r $FLOWS ]; then
		h=$(in_hw 4100); sleep 20; l=$(in_hw 4100)
		[ "$h" -gt 0 ] && [ "$l" = 0 ] && ok=1 || ok=0
		check "6. idle: taken out of the switch" $ok "rules before $h, after $l"
	else
		[ -n "${NOHW:-}" ] || echo "NOTE: 6. no $FLOWS"
	fi
	sysctl -qw net.netfilter.nf_flowtable_udp_timeout=60
else
	UDPTO=; echo "NOTE: 5. and 6. no nf_flowtable_udp_timeout"
fi

if [ -n "$R3" ]; then
	connect 4 4200 5000
	ip -n ft_b link set "$P2" netns 1; HOSTB=$P3; ROUTB=$R3
	host ft_b "$P3" $BMAC 20
	linked "$R3" "ft_b:$P3"; sleep 2
	meet; connect 4 4200 5000
	pass 4 a 4200 5000 $N
	[ "$GOT" = $N ] && [ "$OK" = $N ] && in_switch && ok=1 || ok=0
	check "7. host B behind another port" $ok "$GOT of $N arrive$(by)"
else
	echo "SKIP: 7. host B behind another port: needs a third loop"
fi

if command -v iperf3 >/dev/null 2>&1; then
	ip netns exec ft_b iperf3 -s -1 >/dev/null 2>&1 & S=$!
	sleep 1
	cap cpu "$R1" "tcp dst port 5201"
	end="tcp port 5201 and tcp[tcpflags] & (tcp-fin|tcp-rst) != 0"
	cap end_a "$P1" "$end" ft_a; cap end_b "$HOSTB" "$end" ft_b; cap end_ra "$R1" "$end"; cap end_rb "$ROUTB" "$end"
	r=$(ip netns exec ft_a iperf3 -c $B4 -t 5 -f m 2>&1 | awk '/receiver/ {print $7}')
	stop; kill $S 2>/dev/null; wait $S 2>/dev/null
	CPU=$(frames cpu | wc -l)
	# A connection that opens over the CPU and then stands still has a result as well
	awk -v r="${r:-0}" 'BEGIN {exit !(r >= 1)}' && ok=1 || ok=0
	check "8a. TCP" $ok "${r:-no} Mbit/s, the hosts are the CPU of the switch as well$(by)"
	if [ -r $FLOWS ]; then
		# An idle connection stays for 30 s
		for s in $(seq 1 15); do sleep 1; l=$(in_hw 5201); [ "$l" = 0 ] && break; done
		[ "$l" = 0 ] && ok=1 || ok=0
		n=$(($(frames end_a | wc -l) + $(frames end_b | wc -l))); c=$(($(frames end_ra | wc -l) + $(frames end_rb | wc -l)))
		check "8b. closed: nothing of it left in the switch" $ok "rules $l after $s s, $n FIN or RST arrived, $c seen by the CPU"
		why 5201
	fi
else
	echo "NOTE: 8. no iperf3"
fi

connect 4 4000 5000
firewall ""
pass 4 a 4000 5000 10
[ "$GOT" = 0 ] && ok=1 || ok=0
check "9. the firewall loaded again without the rule" $ok "$GOT of 10 arrive"
firewall 5000 || { echo "ABORT: $(head -1 "$T/err")"; exit 1; }

tc_rule() {	# <action>: 0 if it is where the connection is, in the switch
	tc filter add dev "$R1" ingress pref 1 protocol ip flower ip_proto udp dst_port 5000 action "$1" 2>"$T/err" || return 1
	[ -n "${NOHW:-}" ] || tc filter show dev "$R1" ingress | grep -qw in_hw
}
tc_none() { tc filter del dev "$R1" ingress 2>/dev/null; }
if tc qdisc add dev "$R1" clsact 2>"$T/err"; then
	connect 4 4300 5000
	if tc_rule drop; then
		pass 4 a 4300 5000 $N; d=$GOT; tc_none; pass 4 a 4300 5000 $N
		[ "$d" = 0 ] && [ "$GOT" = $N ] && in_switch && ok=1 || ok=0
		check "10a. a tc rule that drops it" $ok "$d of $N arrive, without the rule $GOT$(by)"
	else
		tc_none; echo "NOTE: 10a. the switch does not take the rule: $(head -1 "$T/err")"
	fi
	if tc_rule ok; then
		pass 4 a 4300 5000 $N
		[ "$GOT" = $N ] && [ "$OK" = $N ] && in_switch && ok=1 || ok=0
		check "10b. a tc rule that only counts it" $ok "$GOT of $N arrive$(by)"
	else
		echo "NOTE: 10b. the switch does not take the rule: $(head -1 "$T/err")"
	fi
	tc qdisc del dev "$R1" clsact
else
	echo "NOTE: 10. no tc: $(head -1 "$T/err")"
fi

connect 4 4400 5000
bridge link set dev "$R1" isolated on; bridge link set dev "$ROUTB" isolated on; sleep 1
pass 4 a 4400 5000 $N
[ "$GOT" = $N ] && [ "$OK" = $N ] && ok=1 || ok=0
check "11a. both ports isolated" $ok "$GOT of $N arrive$(by), $FW by the firewall"
bridge link set dev "$R1" isolated off; bridge link set dev "$ROUTB" isolated off; sleep 1
connect 4 4400 5000; pass 4 a 4400 5000 $N
[ "$GOT" = $N ] && [ "$OK" = $N ] && in_switch && ok=1 || ok=0
check "11b. not isolated any more" $ok "$GOT of $N arrive$(by), $FW by the firewall"
why 5000

# IPv4: a datagram in two fragments. IPv6: one with a header of destination options. <4|6> <A port>: frames to host B
odd() {
	local h f u
	if [ "$1" = 4 ]; then
		for f in "0044 2000" "0024 0006"; do
			# shellcheck disable=SC2086
			h=$(printf '4500%s1234%s40110000%02x%02x%02x%02x%02x%02x%02x%02x' $f ${A4//./ } ${B4//./ })
			h=${h:0:20}$(csum "$h")${h:24}
			u=$(printf '46%.0s' {1..16}); [ "${f% *}" = 0044 ] && u=$(printf '%04x138800400000' "$2")$(printf '46%.0s' {1..40})
			echo "${RMAC//:/}${AMAC//:/}${TAGA}0800$h$u"
		done
	else
		f=$(udp 6 a "$2" 5000 64); h=$((24 + ${#TAGA} + 4))	# where the IPv6 header starts
		echo "${f:0:h}6000000000383c${f:h+14:66}1100010400000000${f:h+80}"
	fi
}
for v in 4 6; do
	i=a; k=2; name="IPv4 fragments"; flt="ip[6:2] & 0x3fff != 0"
	[ $v = 6 ] && { i=b; k=1; name="an IPv6 extension header"; flt="ip6 and ip6[6] == 60"; }
	connect $v 4500 5000
	cap got "$HOSTB" "$flt" ft_b; cap cpu "$R1" "$flt"
	for _ in 1 2 3 4 5; do for f in $(odd $v 4500); do send a "$f" 1; done; done
	stop
	GOT=$(frames got | wc -l); CPU=$(frames cpu | wc -l)
	[ "$GOT" = $((5 * k)) ] && [ "$CPU" = $((5 * k)) ] && ok=1 || ok=0
	check "13$i. $name" $ok "$GOT of $((5 * k)) frames arrive, $CPU seen by the CPU"
done

ip -n ft_a addr flush dev "$P1"; ip -n ft_a -6 addr flush dev "$P1" scope global
ip -n ft_a link add link "$P1" name ft_tag type vlan id 10; ip -n ft_a link set ft_tag up
ip -n ft_a addr add $A4/24 dev ft_tag; ip -n ft_a route add default via 192.0.10.1
ip -n ft_a -6 addr add $A6/64 dev ft_tag nodad; ip -n ft_a -6 route add default via 2001:db8:10::1
bridge vlan add dev "$R1" vid 10
TAGA=8100000a; meet
for v in 4 6; do
	i=a; [ $v = 6 ] && i=c
	connect $v 4600 5000
	for from in a b; do
		if [ $from = a ]; then pass $v a 4600 5000 $N; else pass $v b 5000 4600 $N; i=$(echo $i | tr ac bd); fi
		[ "$GOT" = $N ] && [ "$OK" = $N ] && in_switch && ok=1 || ok=0
		check "12$i. IPv$v from $from, host A behind a tag" $ok "$GOT of $N arrive, $OK as a router sends them$(by)"
	done
done
bridge vlan add dev "$R1" vid 10 pvid untagged; TAGA=
ip -n ft_a link del ft_tag; ip -n ft_a addr add $A4/24 dev "$P1"; ip -n ft_a route add default via 192.0.10.1
ip -n ft_a -6 addr add $A6/64 dev "$P1" nodad; ip -n ft_a -6 route add default via 2001:db8:10::1
meet

M=450	# connections, each one takes two rules
many() {	# <from a|b>
	local d=$P1 a="-a $AMAC -b $RMAC -A $A4 -B $B4" p="sp=6000-$((5999 + M)),dp=5000"
	[ "$1" = b ] && { d=$HOSTB; a="-a $BMAC -b $RMAC -A $B4 -B $A4"; p="sp=5000,dp=6000-$((5999 + M))"; }
	# shellcheck disable=SC2086
	ip netns exec "ft_$1" mausezahn "$d" -q -c 1 -d 4msec $a -t udp "$p" >/dev/null 2>"$T/err" ||
		{ echo "ABORT: not sent: $(head -1 "$T/err")"; exit 1; }
}
many a; many b; many a; sleep 3
f="udp src portrange 6000-$((5999 + M))"
cap got "$HOSTB" "$f" ft_b; cap cpu "$R1" "$f"
many a; stop
GOT=$(frames got | wc -l); CPU=$(frames cpu | wc -l)
h=$(awk 'NR > 1 && $6 ~ /:6[0-9][0-9][0-9]$/ && $7 ~ /:5000$/' $FLOWS 2>/dev/null | wc -l)
if [ -n "${NOHW:-}" ] || [ ! -r $FLOWS ]; then
	[ "$GOT" = $M ] && ok=1 || ok=0
else
	d=$((h + CPU - M))
	[ "$GOT" = $M ] && [ "$h" -gt 0 ] && [ ${d#-} -le $MAXCPU ] && ok=1 || ok=0
	[ "$h" -lt $M ] || echo "NOTE: 14a. the switch has room for all of them"
fi
check "14a. $M connections" $ok "$GOT arrive, $h of them are in the switch$(by)"
firewall 5000; connect 4 4700 5000; pass 4 a 4700 5000 $N
[ "$GOT" = $N ] && [ "$OK" = $N ] && in_switch && ok=1 || ok=0
check "14b. a new one after they are gone" $ok "$GOT of $N arrive$(by)"

if [ -n "$R3" ]; then	# since 7 host B is behind the third loop
	ip link set "$R2" nomaster; ip link add ${BR}2 type bridge vlan_filtering 1 vlan_default_pvid 0 mcast_snooping 0
	bridge vlan del dev "$R1" vid 10; bridge vlan del dev "$R3" vid 20
	ip link set "$R2" master ${BR}2; ip link set ${BR}2 up
	for v in 10 20; do bridge vlan add dev "$R2" vid $v untagged; done
	bridge vlan add dev "$R1" vid 10 pvid untagged; bridge vlan add dev "$R3" vid 20 pvid untagged
	sleep 1; meet
	for v in 4 6; do
		i=a; [ $v = 6 ] && i=c
		connect $v 4800 5000
		for from in a b; do
			if [ $from = a ]; then pass $v a 4800 5000 $N; else pass $v b 5000 4800 $N; i=$(echo $i | tr ac bd); fi
			[ "$GOT" = $N ] && [ "$OK" = $N ] && in_switch && ok=1 || ok=0
			check "15$i. IPv$v from $from, another bridge has the VLANs too" $ok "$GOT of $N arrive, $OK as a router sends them$(by)"
			why 5000
		done
	done
else
	echo "SKIP: 15. another bridge has the VLANs too: needs a third loop"
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
