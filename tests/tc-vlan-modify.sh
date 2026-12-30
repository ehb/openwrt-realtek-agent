#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does a flower rule with "action vlan modify id" on a bridge port move frames to another VLAN as Linux does?
#
# For Linux the frame comes in with the new tag: the bridge filters, learns, floods, forwards and routes in the new VLAN only, and the
# host gets it there as well. What comes back is not changed. Every frame has a number of its own and is looked for at all hosts and at
# the VLAN devices of the bridge. The rules are in the switch and in Linux: a frame the switch leaves to the CPU may come with its old
# tag, and Linux changes it then. A rule the driver refuses is a NOTE.
#
# Runs ON the switch with three cable loops: H1 <-> S1, S2 <-> H2 and S3 <-> H3. S1, S2 and S3 are in a VLAN-aware bridge, VLAN 1
# untagged, 10 and 20 tagged; the hosts are in namespaces. The rules are on S1.
#
# Usage: bash tc-vlan-modify.sh <h1> <s1> <s2> <h2> <s3> <h3>
#   NOHW=1: takes rules that no switch has (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

H1=${1:-}; S1=${2:-}; S2=${3:-}; H2=${4:-}; S3=${5:-}; H3=${6:-}
if [ -z "$H3" ]; then
	echo "Usage: $0 <h1> <s1> <s2> <h2> <s3> <h3>"
	echo "  Cable loops required: h1-s1, s2-h2 and s3-h3 (all 6 outside any bridge)"
	exit 2
fi
for cmd in ip bridge tc awk tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$H1" "$S1" "$S2" "$H2" "$S3" "$H3"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall forward hook is active (OpenWrt: /etc/init.d/firewall stop)"; exit 1
fi

BR=br_tvm; BR2=br_tvm2
SW=
T=$(mktemp -d); TDS=
FWD4=$(sysctl -n net.ipv4.ip_forward)
ID=0; NR=0
: >"$T/expect"; : >"$T/cases"

cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	for p in "$S1" "$S3"; do tc qdisc del dev "$p" clsact 2>/dev/null; done
	for n in 1 2 3; do ip netns del tvm_$n 2>/dev/null; done
	netns_wait "$H1" "$H2" "$H3"
	for p in "$S1" "$S2" "$S3"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null; ip link del $BR2 2>/dev/null
	sysctl -qw net.ipv4.ip_forward="$FWD4"
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

# Each case has MAC addresses of its own, so that nothing learnt before counts
name() { CASE=$1; NR=$((NR + 1)); echo "$1" >>"$T/cases"; }
mac() { printf '0200000c%02x0%s' $NR "$1"; }
tagof() {	# <VID>[:<priority>] or - for none, as TAG in hex
	TAG=
	[ "$1" = - ] || TAG=8100$(printf %04x $((${1%%:*} | $([[ $1 == *:* ]] && echo $((${1#*:} << 13)) || echo 0))))
}
send() {	# <host> <frame in hex>
	colons "$2"
	ip netns exec "tvm_$1" mausezahn "$(eval echo "\$H$1")" -q -c 1 "$HEX" >/dev/null 2>&1 || { echo "ABORT: mausezahn failed"; exit 1; }
}
# <from host> <to: host 1 to 3, sw for the bridge, x for unknown, bc> <tag> <at 1> <at 2> <at 3> <at VLAN 10 of the bridge> <at VLAN 20>
# [<at VLAN 20 of the second bridge>]
# What is expected: 0 for nothing, - without a tag, else the tag. The VLAN devices of the bridge show frames without it: 1 or 0.
# CPU=0: the CPU must not see the frame at S1
frame() {
	local dst src body e out=
	case $2 in
	bc) dst=ffffffffffff ;;
	x) dst=$(mac f) ;;
	sw) dst=$BRMAC ;;
	*) dst=$(mac "$2") ;;
	esac
	src=$(mac "$1"); ID=$((ID + 1))
	body=88b5f10e5a5b$(printf %04x $ID)$(printf "%0128d" 0)
	for e in "$4" "$5" "$6"; do
		[ "$e" = 0 ] || { tagof "$e"; e=$dst$src$TAG$body; }
		out="$out;$e"
	done
	for e in "$7" "$8" "${9:-0}"; do [ "$e" = 0 ] || e=$dst$src$body; out="$out;$e"; done
	tagof "$3"
	send "$1" "$dst$src$TAG$body"
	echo "$(printf %04x $ID);$CASE;tag $3 from $1 to $2$out;$(cpu)" >>"$T/expect"
}
cpu() { [ -z "${NOHW:-}" ] && [ -n "${CPU:-}" ] && echo 0 || echo any; }
sum() {	# <header in hex>: its checksum
	local s=0 i
	for ((i = 0; i < ${#1}; i += 4)); do s=$((s + 0x${1:i:4})); done
	s=$(((s & 0xffff) + (s >> 16))); s=$(((s & 0xffff) + (s >> 16)))
	printf %04x $((~s & 0xffff))
}
# <tag> <1 if it is routed>: a UDP packet from host 1 to the network behind host 3, which gets it without a tag from VLAN 30
packet() {
	local ip=c0000a02c0001f05 body out=0 src
	src=$(mac 1); ID=$((ID + 1))
	body=${ip}00090009004c000088b5f10e5a5b$(printf %04x $ID)$(printf "%0120d" 0)
	[ "$2" = 0 ] || out=$(mac 3)${BRMAC}080045000060000040003f11$(sum "45000060000040003f110000$ip")$body
	tagof "$1"
	send 1 "$BRMAC$src${TAG}080045000060000040004011$(sum "450000600000400040110000$ip")$body"
	echo "$(printf %04x $ID);$CASE;packet with tag $1;0;0;$out;any;any;0;$(cpu)" >>"$T/expect"
}
rule() {	# <SKIP|NOTE> <match and action ...>: 1 if the switch does not take it
	local w=$1; shift
	# shellcheck disable=SC2086
	if tc filter add dev "$RP" ingress pref 1 handle 1 protocol "$PROTO" flower $SW "$@" 2>"$T/err"; then
		[ -n "${NOHW:-}" ] && return 0
		tc filter show dev "$RP" ingress | grep -qw in_hw && return 0
		tc filter del dev "$RP" ingress pref 1
		# Only a rule for the switch alone comes with the reason
		# shellcheck disable=SC2086
		tc filter add dev "$RP" ingress pref 1 handle 1 protocol "$PROTO" flower skip_sw "$@" 2>"$T/err" && norule
	fi
	echo "$w: $CASE: not offloaded: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"
	return 1
}
norule() { sleep 0.4; tc filter del dev "$RP" ingress pref 1 2>/dev/null; }	# what was sent has to be through
RP=$S1

echo "# tc-vlan-modify on $H1-$S1 / $S2-$H2 / $S3-$H3 ($(uname -r), $(date '+%F %T'))"
ip link add $BR type bridge vlan_filtering 1 mcast_snooping 0
echo 1 >/proc/sys/net/ipv6/conf/$BR/disable_ipv6 2>/dev/null
for p in "$S1" "$S2" "$S3"; do
	ip link set "$p" master $BR; ip link set "$p" up
	for v in 10 20; do bridge vlan add dev "$p" vid $v; done
done
ip link set $BR up
BRMAC=$(tr -d : </sys/class/net/$BR/address)
ip link add $BR2 type bridge vlan_filtering 1 mcast_snooping 0
echo 1 >/proc/sys/net/ipv6/conf/$BR2/disable_ipv6 2>/dev/null
bridge vlan add dev $BR2 vid 20 self
ip link add link $BR2 name $BR2.20 type vlan id 20
echo 1 >/proc/sys/net/ipv6/conf/$BR2.20/disable_ipv6 2>/dev/null
ip link set $BR2 up; ip link set $BR2.20 up
for v in 10 20 30; do
	bridge vlan add dev $BR vid $v self
	ip link add link $BR name $BR.$v type vlan id $v
	echo 1 >/proc/sys/net/ipv6/conf/$BR.$v/disable_ipv6 2>/dev/null
	ip link set $BR.$v up
done
for x in "1 $H1" "2 $H2" "3 $H3"; do
	n=${x%% *}; d=${x#* }
	ip netns add tvm_$n; ip link set "$d" netns tvm_$n
	ip netns exec tvm_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n tvm_$n link set "$d" up
done
need_link "$S1" "$S2" "$S3" "tvm_1:$H1" "tvm_2:$H2" "tvm_3:$H3"
tc qdisc add dev "$S1" clsact || { echo "ABORT: no clsact (kmod-sched)"; exit 1; }
ERRS=
for x in "1 $H1" "2 $H2" "3 $H3" "4 $BR.10" "5 $BR.20" "6 $BR2.20" "7 $S1"; do
	n=${x%% *}; ERRS="$ERRS $T/err$n"
	: >"$T/err$n"
	if [ "$n" -le 3 ]; then
		ip netns exec tvm_$n tcpdump -i "${x#* }" -Q in -s 200 -w "$T/cap$n" 2>"$T/err$n" &
	else
		tcpdump -p -i "${x#* }" -Q in -s 200 -w "$T/cap$n" 2>"$T/err$n" &
	fi
	TDS="$TDS $!"
	need_cap "$T/err$n" "on ${x#* }"
done

PROTO=802.1Q
name "1. no rule (control)"
frame 1 x 10 0 10 10 0 0; frame 1 x 20 0 20 20 0 0; frame 1 bc 10 0 10 10 1 0; frame 1 sw 20 0 0 0 0 1; frame 1 x - 0 - - 0 0

name "2. VLAN 10 becomes 20"
if ! rule SKIP vlan_id 10 action vlan modify id 20; then
	cap_end -w "$TDS" $ERRS; TDS=
	exit 0
fi
frame 1 x 10 0 20 20 0 0; frame 1 bc 10 0 20 20 0 1; sleep 0.3
name "3. what the rule does not match stays"
frame 1 x 20 0 20 20 0 0; frame 1 x - 0 - - 0 0; frame 1 bc - 0 - - 0 0
name "4. what comes in through another port stays"
frame 2 x 10 10 0 10 0 0; frame 2 x 20 20 0 20 0 0; frame 2 bc 10 10 0 10 1 0
name "5. the priority stays"
frame 1 x 10:5 0 20:5 20:5 0 0; frame 1 bc 10:1 0 20:1 20:1 0 1
name "6. the sender is learnt in the new VLAN, not in the old one"
frame 1 x 10 0 20 20 0 0; sleep 0.3; frame 2 1 20 20 0 0 0 0; frame 2 1 10 10 0 10 0 0
name "7. the destination is looked up in the new VLAN"
frame 2 x 10 10 0 10 0 0; sleep 0.3; frame 1 2 10 0 20 20 0 0; frame 2 x 20 20 0 20 0 0; sleep 0.3; CPU=0 frame 1 2 10 0 20 0 0 0
name "8. the host gets it in the new VLAN"
frame 1 sw 10 0 0 0 0 1; frame 1 sw 20 0 0 0 0 1

sleep 0.4; bridge vlan del dev "$S1" vid 10
name "9. the port need not be in the old VLAN"
frame 1 x 10 0 20 20 0 0; frame 1 bc 10 0 20 20 0 1
sleep 0.4; bridge vlan add dev "$S1" vid 10; bridge vlan del dev "$S1" vid 20
name "10. but it has to be in the new one"
frame 1 x 10 0 0 0 0 0; frame 1 bc 10 0 0 0 0 0; frame 1 sw 10 0 0 0 0 0
sleep 0.4; bridge vlan add dev "$S1" vid 20; bridge vlan add dev "$S2" vid 20 untagged
name "11. a port that sends the new VLAN without a tag"
frame 1 x 10 0 - 20 0 0; frame 1 bc 10 0 - 20 0 1
sleep 0.4; bridge vlan add dev "$S2" vid 20
norule
name "12. the rule deleted"
frame 1 x 10 0 10 10 0 0; frame 1 bc 10 0 10 10 1 0

name "13. a new priority as well"
if rule NOTE vlan_id 10 action vlan modify id 20 priority 3; then
	frame 1 x 10 0 20:3 20:3 0 0; frame 1 x 10:5 0 20:3 20:3 0 0
	norule
fi
name "14. two rules, two VLANs swapped"
if rule NOTE vlan_id 10 action vlan modify id 20; then
	# shellcheck disable=SC2086
	if tc filter add dev "$RP" ingress pref 1 handle 2 protocol 802.1Q flower $SW vlan_id 20 action vlan modify id 10 2>"$T/err"; then
		frame 1 x 10 0 20 20 0 0; frame 1 x 20 0 10 10 0 0; frame 1 bc 20 0 10 10 1 0
	else
		echo "NOTE: $CASE: refused: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"
	fi
	norule
fi
PROTO=all
name "15. a rule for all frames leaves those without a tag alone"
if rule NOTE action vlan modify id 20; then
	frame 1 x 10 0 20 20 0 0; frame 1 x - 0 - - 0 0
	norule
fi
PROTO=802.1Q
name "16. only the switch may act (skip_sw)"
SW=skip_sw
if rule NOTE vlan_id 10 action vlan modify id 20; then
	frame 1 x 10 0 20 20 0 0; frame 1 bc 10 0 20 20 0 1; frame 1 sw 10 0 0 0 0 1
	norule
fi
SW=
name "17. two changes in one rule, the last one counts"
if rule NOTE vlan_id 10 action vlan modify id 30 pipe action vlan modify id 20; then
	frame 1 x 10 0 20 20 0 0; frame 1 bc 10 0 20 20 0 1
	norule
fi
name "18. a mirror before it copies the frame as it came in"
if rule NOTE vlan_id 10 action mirred egress mirror dev "$S3" pipe action vlan modify id 20; then
	frame 2 x 20 20 0 20 0 0; sleep 0.3; frame 1 2 10 0 20 10 0 0
	norule
fi
name "19. a redirect behind it sends the new tag"
if rule NOTE vlan_id 10 action vlan modify id 20 pipe action mirred egress redirect dev "$S3"; then
	frame 1 x 10 0 0 20 0 0; frame 1 bc 10 0 0 20 0 0
	norule
fi

# Without filtering the bridge does not look at tags, but the rule still changes them
name "20. a bridge that stops filtering VLANs"
if rule NOTE vlan_id 10 action vlan modify id 20; then
	sleep 0.4; ip link set $BR type bridge vlan_filtering 0; sleep 0.3
	frame 1 x 10 0 20 20 0 0; frame 1 bc 10 0 20 20 0 1; frame 1 sw 10 0 0 0 0 1; frame 1 x 20 0 20 20 0 0; frame 1 x - 0 - - 0 0
	# A broadcast, which the CPU gets as well: an address that only the switch has learnt is unknown to Linux, which floods then
	frame 2 bc 10 10 0 10 1 0; sleep 0.3; frame 1 2 10 0 20 0 0 0
	sleep 0.4; ip link set $BR type bridge vlan_filtering 1; sleep 0.3
	name "21. and filters them again"
	frame 1 x 10 0 20 20 0 0; frame 1 bc 10 0 20 20 0 1; frame 1 x - 0 - - 0 0
	frame 2 x 20 20 0 20 0 0; sleep 0.3; CPU=0 frame 1 2 10 0 20 0 0 0
	norule
	name "22. a rule set while it does not filter"
	ip link set $BR type bridge vlan_filtering 0; sleep 0.3
	rule NOTE vlan_id 10 action vlan modify id 20
	frame 1 x 10 0 20 20 0 0; frame 1 bc 10 0 20 20 0 1
	sleep 0.4; ip link set $BR type bridge vlan_filtering 1; sleep 0.3
	frame 1 x 10 0 20 20 0 0; frame 1 bc 10 0 20 20 0 1
	norule
fi

# The packet is routed if the router is in the new VLAN, whatever the old one is
sysctl -qw net.ipv4.ip_forward=1
for v in 10 20 30; do
	echo 0 >"/proc/sys/net/ipv4/conf/$BR.$v/rp_filter"
	ip addr add 192.0.$v.1/24 dev $BR.$v
done
OLDRP=$(cat /proc/sys/net/ipv4/conf/all/rp_filter); echo 0 >/proc/sys/net/ipv4/conf/all/rp_filter
bridge vlan add dev "$S3" vid 30 untagged
name "23. the router routes from the old VLAN (control)"
hop() {	# host 3 as the next hop, with the address this case has for it
	colons "$(mac 3)"
	bridge fdb replace "$HEX" dev "$S3" vlan 30 master static
	ip neigh replace 192.0.30.2 lladdr "$HEX" dev $BR.30 nud permanent
	ip route replace 192.0.31.0/24 via 192.0.30.2
	route_wait -4 192.0.31.0/24
}
if hop; then CPU=0 packet 10 1; else echo "NOTE: 23 to 27: this driver leaves the route to the CPU"; packet 10 1; fi
sleep 0.4
if rule NOTE vlan_id 10 action vlan modify id 20; then
	name "24. the router is in the new VLAN, not in the old one"
	bridge vlan del dev $BR vid 10 self; hop
	packet 10 1
	sleep 0.4; bridge vlan add dev $BR vid 10 self; bridge vlan del dev $BR vid 20 self
	name "25. the router is in the old VLAN, not in the new one"
	hop
	packet 10 0; packet 20 0
	sleep 0.4; bridge vlan add dev $BR vid 20 self; bridge vlan del dev "$S1" vid 20
	name "26. the port is not in the new VLAN"
	hop
	packet 10 0
	sleep 0.4; bridge vlan add dev "$S1" vid 20
	norule
	name "27. routed as before without the rule"
	if hop; then sleep 1; CPU=0 packet 10 1; else packet 10 1; fi
	sleep 0.4
fi
echo "$OLDRP" >/proc/sys/net/ipv4/conf/all/rp_filter
ip route del 192.0.31.0/24 2>/dev/null
bridge vlan del dev "$S3" vid 30

# Two bridges with the same VLANs, host 1 at the first one, 2 and 3 at the second one
to_bridge() {	# <port> <bridge>
	ip link set "$1" nomaster; ip link set "$1" master "$2" 2>"$T/err" || return 1
	for v in 10 20; do bridge vlan add dev "$1" vid $v; done
}
name "28. another bridge gets the same VLANs"
if rule NOTE vlan_id 10 action vlan modify id 20; then
	sleep 0.4
	if to_bridge "$S2" $BR2 && to_bridge "$S3" $BR2; then
		sleep 0.3
		frame 1 x 10 0 0 0 0 0; frame 1 bc 10 0 0 0 0 1; frame 2 x 20 0 0 20 0 0; frame 2 x 10 0 0 10 0 0; frame 2 bc 20 0 0 20 0 0 1
		sleep 0.4; norule
		RP=$S3
		tc qdisc add dev "$S3" clsact
		name "29. a rule in the other bridge"
		if rule NOTE vlan_id 10 action vlan modify id 20; then
			frame 3 x 10 0 20 0 0 0; frame 3 bc 10 0 20 0 0 0 1; frame 1 bc 10 0 0 0 1 0; frame 2 x 10 0 0 10 0 0
			sleep 0.4; bridge vlan del dev "$S2" vid 10
			name "30. to a port that is in the new VLAN only"
			frame 3 x 10 0 20 0 0 0; frame 3 bc 10 0 20 0 0 0 1
			sleep 0.4; bridge vlan add dev "$S2" vid 10; bridge vlan del dev "$S2" vid 20
			name "31. not to a port that is in the old VLAN only"
			frame 3 x 10 0 0 0 0 0; frame 3 bc 10 0 0 0 0 0 1
			sleep 0.4; to_bridge "$S3" $BR; sleep 0.3
			name "32. the port moves to the first bridge"
			frame 3 x 10 20 0 0 0 0; frame 3 bc 10 20 0 0 0 1; frame 3 x 20 20 0 0 0 0
			norule
		fi
	else
		echo "NOTE: $CASE: refused: $(head -1 "$T/err" | cut -c1-90)"
		norule
	fi
fi

cap_end -w "$TDS" $ERRS; TDS=
# One line per frame, "<place> <the whole frame in hex>"
for n in 1 2 3 4 5 6 7; do
	tcpdump -nn -xx -r "$T/cap$n" 2>/dev/null | awk -v n=$n '
		/^[ \t]+0x/ { sub(/^[ \t]+0x[0-9a-f]+:/, ""); gsub(/[ \t]/, ""); h = h $0; next }
		{ if (h != "") print n, h; h = "" }
		END { if (h != "") print n, h }'
done >"$T/seen"
awk -F';' -v seen="$T/seen" -v cases="$T/cases" '
	function what(f,   t) {		# the tag of a frame, for people
		if (f == "") return "nothing"
		if (substr(f, 25, 4) != "8100") return "no tag"
		t = strtonum("0x" substr(f, 29, 4))
		return "tag " (t % 4096) (t >= 4096 ? ":" int(t / 8192) : "")
	}
	BEGIN {
		split("at host 1;at host 2;at host 3;in VLAN 10 of the bridge;in VLAN 20 of the bridge;in VLAN 20 of the second bridge;at the CPU", at, ";")
		while ((getline line < seen) > 0) {
			split(line, a, " ")
			if (!match(a[2], /88b5f10e5a5b..../)) continue	# also in a packet, see packet()
			id = substr(a[2], RSTART + 12, 4)
			got[a[1], id]++; bytes[a[1], id] = a[2]
		}
	}
	{
		n[$2]++
		for (h = 1; h <= 7; h++) {
			if ($(3 + h) == "any") continue
			g = got[h, $1] + 0; want = $(3 + h) == "0" ? "" : $(3 + h)
			if (g > 1) bad[$2] = bad[$2] sprintf("      - %s: %d times %s\n", $3, g, at[h])
			else if (bytes[h, $1] != want)
				bad[$2] = bad[$2] sprintf("      - %s: %s %s, want %s\n", $3, h < 4 ? what(bytes[h, $1]) : g ? "arrives" : "nothing", at[h], h < 4 ? what(want) : want ? "it" : "nothing")
		}
	}
	END {
		while ((getline c < cases) > 0) {
			if (!(c in n)) continue
			if (c in bad) { f++; k = gsub(/\n/, "\n", bad[c]); printf "FAIL: %-58s  %d wrong\n%s", c, k, bad[c] }
			else { p++; printf "PASS: %-58s  %d frames\n", c, n[c] }
		}
		printf "SUMMARY: PASS=%d FAIL=%d\n", p, f
		exit f > 0
	}' "$T/expect"
