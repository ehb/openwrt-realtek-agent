#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does a mirrored port (tc matchall, action mirred egress mirror) copy what it should, once and unchanged?
#
# Every frame has a number of its own and is looked for at all three hosts: the one it was meant for still gets it, and
# the mirror port gets one identical copy, or none. The rules carry skip_sw, so that only the switch can act on them.
#
# Runs ON the switch with three cable loops: H1 <-> S1, S2 <-> H2 and S3 <-> H3. S1 and S2 are in a VLAN-aware bridge,
# VLAN 1 untagged and 100 tagged; S3 is the mirror port, in no bridge. The hosts are in namespaces.
#
# The last case mirrors to a device that is no port of the switch, such as a tunnel to an analyser. The switch copies to the CPU, and
# tc passes the copies on. A veth stands for the device, and what comes out of it counts as seen at host 3.
#
# From case 16 on the copies get a VLAN tag in front, which takes them through other switches to an analyser.
#
# Usage: bash tc-mirror.sh <h1> <s1> <s2> <h2> <s3> <h3>
#   NOHW=1: rules without skip_sw (reference run on veth pairs)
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

BR=br_tcm
SW=skip_sw; [ -n "${NOHW:-}" ] && SW=
T=$(mktemp -d); TDS=
ID=0
AT3=		# a tag in hex that the copies at host 3 have in front
ZEROS=128	# hex digits behind the number of a frame, long enough that nobody pads it
: >"$T/expect"; : >"$T/cases"

cleanup() {
	trap "" INT TERM
	for i in $TDS; do kill "$i" 2>/dev/null; done
	for p in "$S1" "$S2"; do tc qdisc del dev "$p" clsact 2>/dev/null; done
	for n in 1 2 3; do ip netns del tcmi_$n 2>/dev/null; done
	netns_wait "$H1" "$H2" "$H3"
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	echo "$V6" >"/proc/sys/net/ipv6/conf/$S3/disable_ipv6" 2>/dev/null
	rm -rf "${T:?}"
}
V6=$(cat "/proc/sys/net/ipv6/conf/$S3/disable_ipv6" 2>/dev/null || echo 0)
trap cleanup EXIT
trap "exit 130" INT TERM

name() { CASE=$1; echo "$1" >>"$T/cases"; }
# <from: host 1, host 2 or cpu, which sends out of S1> <unicast|broadcast> <VLAN tag or -> <copies at 1> <at 2> <at 3>
# The destination is unknown on purpose: a driver may look it up again where the far ends of the loops come in.
frame() {
	local dst=0200000000dd src=0200000c0b0$1 tag=$3 hex at3 rc
	[ "$2" = broadcast ] && dst=ffffffffffff
	[ "$1" = cpu ] && src=0200000c0b09
	[ "$tag" = - ] && tag= || tag=8100$(printf %04x "$tag")
	ID=$((ID + 1))
	hex=${tag}88b5f10e5a5a$(printf %04x $ID)$(printf "%0${ZEROS}d" 0)
	at3=$dst$src$AT3$hex; hex=$dst$src$hex
	colons "$hex"; set -- "$@" "$HEX"
	case $1 in
	cpu) mausezahn "$S1" -q -c 1 "$7" >/dev/null 2>&1; rc=$? ;;
	1) ip netns exec tcmi_1 mausezahn "$H1" -q -c 1 "$7" >/dev/null 2>&1; rc=$? ;;
	2) ip netns exec tcmi_2 mausezahn "$H2" -q -c 1 "$7" >/dev/null 2>&1; rc=$? ;;
	esac
	[ $rc = 0 ] || { echo "ABORT: mausezahn failed"; exit 1; }
	echo "$(printf %04x $ID);$CASE;$2, tag $3, from $1;$4;$5;$6;$hex;$at3" >>"$T/expect"
}
mirror() {	# <port> <ingress|egress>: 1 if the driver refuses it
	# shellcheck disable=SC2086
	tc filter add dev "$1" "$2" pref 1 handle 1 protocol all matchall $SW action mirred egress mirror dev "$S3" 2>"$T/err" && return 0
	echo "SKIP: $CASE: not offloaded: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"
	return 1
}
unmirror() { sleep 0.4; tc filter del dev "$1" "$2" pref 1 2>/dev/null; }	# what was sent has to be through

echo "# tc-mirror on $H1-$S1 / $S2-$H2 / $S3-$H3 ($(uname -r), $(date '+%F %T'))"
echo 1 >"/proc/sys/net/ipv6/conf/$S3/disable_ipv6" 2>/dev/null
ip link set "$S3" up
ip link add $BR type bridge vlan_filtering 1 mcast_snooping 0
for p in "$S1" "$S2"; do ip link set "$p" master $BR; ip link set "$p" up; bridge vlan add dev "$p" vid 100; done
ip link set $BR up
for x in "1 $H1" "2 $H2" "3 $H3"; do
	n=${x%% *}; d=${x#* }
	ip netns add tcmi_$n; ip link set "$d" netns tcmi_$n
	ip netns exec tcmi_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n tcmi_$n link set "$d" up
done
need_link "$S1" "$S2" "$S3" "tcmi_1:$H1" "tcmi_2:$H2" "tcmi_3:$H3"
for p in "$S1" "$S2"; do tc qdisc add dev "$p" clsact || { echo "ABORT: no clsact (kmod-sched)"; exit 1; }; done
for x in "1 $H1" "2 $H2" "3 $H3"; do
	n=${x%% *}
	: >"$T/err$n"	# the last one says "listening" as well
	ip netns exec tcmi_$n tcpdump -i "${x#* }" -Q in -s 1600 -w "$T/cap$n" 2>"$T/err$n" & TDS="$TDS $!"
done
ip link add tcm_v0 type veth peer name tcm_v1 netns tcmi_3 || { echo "SKIP: no veth device (kmod-veth)"; exit 0; }
echo 1 >/proc/sys/net/ipv6/conf/tcm_v0/disable_ipv6 2>/dev/null
ip link set tcm_v0 up; ip -n tcmi_3 link set tcm_v1 up
: >"$T/err4"
ip netns exec tcmi_3 tcpdump -i tcm_v1 -Q in -s 200 -w "$T/cap4" 2>"$T/err4" & TDS="$TDS $!"
for n in 1 2 3 4; do
	need_cap "$T/err$n" "at host $n"
done

name "1. no mirror (control)"
frame 1 unicast - 0 1 0; frame 2 unicast - 1 0 0; frame 1 unicast 100 0 1 0; frame 2 unicast 100 1 0 0
frame 1 unicast 101 0 0 0; frame cpu broadcast - 1 0 0

name "2. what $S1 receives"
if mirror "$S1" ingress; then
	frame 1 unicast - 0 1 1; frame 1 broadcast - 0 1 1; frame 1 unicast 100 0 1 1; frame 1 broadcast 100 0 1 1
	frame 2 unicast - 1 0 0; frame 2 broadcast 100 1 0 0
	name "3. also what the bridge then drops"
	frame 1 unicast 101 0 0 1; frame 1 broadcast 101 0 0 1
	unmirror "$S1" ingress
	name "4. no more once the rule is deleted"
	frame 1 unicast - 0 1 0; frame 1 broadcast 100 0 1 0
fi

name "5. what $S1 sends"
if mirror "$S1" egress; then
	frame 2 unicast - 1 0 1; frame 2 broadcast - 1 0 1; frame 2 unicast 100 1 0 1; frame 2 broadcast 100 1 0 1
	frame 1 unicast - 0 1 0; frame 1 broadcast 100 0 1 0
	name "6. also what the CPU sends out of it"
	frame cpu unicast - 1 0 1; frame cpu broadcast - 1 0 1
	name "7. both directions"
	if mirror "$S1" ingress; then
		frame 1 unicast - 0 1 1; frame 2 unicast - 1 0 1; frame 1 broadcast 100 0 1 1; frame 2 broadcast 100 1 0 1
		unmirror "$S1" egress
		name "8. one direction deleted, the other stays"
		frame 1 unicast - 0 1 1; frame 2 unicast - 1 0 0
		unmirror "$S1" ingress
	else
		unmirror "$S1" egress
	fi
fi

name "9. two ports to one mirror port"
if mirror "$S1" ingress; then
	if mirror "$S2" ingress; then
		frame 1 unicast - 0 1 1; frame 2 unicast - 1 0 1; frame 1 broadcast 100 0 1 1; frame 2 broadcast 100 1 0 1
		unmirror "$S1" ingress
		name "10. one of the two deleted, the other stays"
		frame 1 unicast - 0 1 0; frame 2 unicast - 1 0 1
		unmirror "$S2" ingress
	else
		unmirror "$S1" ingress
	fi
fi
name "11. all rules deleted"
frame 1 unicast - 0 1 0; frame 2 unicast - 1 0 0; frame 2 broadcast 100 1 0 0

# Linux stops at the first rule that matches. A switch may do both, and then has to refuse the second rule: the frames go
# the same way as if it were behind the first one.
flower() {	# <pref> <action>: for all frames of this test
	# shellcheck disable=SC2086
	tc filter add dev "$S1" ingress pref "$1" handle 1 protocol all flower $SW dst_mac 02:00:00:00:00:dd action "$2" 2>"$T/err" && return 0
	echo "NOTE: $CASE: refused: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"
	return 1
}
name "12. a drop rule behind the mirror does not act"
if mirror "$S1" ingress; then
	flower 2 drop
	frame 1 unicast - 0 1 1; frame 1 unicast 100 0 1 1
	unmirror "$S1" ingress
	tc filter del dev "$S1" ingress pref 2 2>/dev/null
fi
for x in "13:pass:1" "14:drop:0"; do
	a=${x#*:}; a=${a%:*}
	name "${x%%:*}. a $a rule before the mirror: no copy"
	flower 1 "$a" || continue	# nothing before the mirror then
	# shellcheck disable=SC2086
	tc filter add dev "$S1" ingress pref 2 handle 1 protocol all matchall $SW action mirred egress mirror dev "$S3" 2>"$T/err" ||
		echo "NOTE: $CASE: refused: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"
	frame 1 unicast - 0 "${x##*:}" 0; frame 1 unicast 100 0 "${x##*:}" 0
	unmirror "$S1" ingress
	tc filter del dev "$S1" ingress pref 2 2>/dev/null
done

name "15. to a device that is no port of the switch"
if tc filter add dev "$S1" ingress pref 1 handle 1 protocol all matchall action mirred egress mirror dev tcm_v0 2>"$T/err" &&
	{ [ -n "${NOHW:-}" ] || tc filter show dev "$S1" ingress | grep -qw in_hw; }; then
	frame 1 unicast - 0 1 1; frame 1 unicast - 0 1 1; frame 2 unicast - 1 0 0
else
	echo "SKIP: $CASE: not offloaded: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"
fi
unmirror "$S1" ingress

# tc pushes the tag before the copy leaves. Behind a mirror the frame goes on and needs a pop to be as it was
tagged() {	# <VLAN protocol> <vid> <priority> <mirror|redirect> [pop]: for all frames of this test
	# shellcheck disable=SC2086
	tc filter add dev "$S1" ingress pref 1 handle 1 protocol all flower $SW dst_mac 02:00:00:00:00:dd \
		action vlan push id "$2" protocol "$1" priority "$3" pipe action mirred egress "$4" dev "$S3" ${5:+pipe action vlan pop} 2>"$T/err" && {
		AT3=$([ "$1" = 802.1ad ] && echo 88a8 || echo 8100)$(printf %04x $(($3 << 13 | $2)))
		return 0
	}
	echo "${6:-SKIP}: $CASE: not offloaded: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"
	return 1
}
untagged() { unmirror "$S1" ingress; AT3=; }

name "16. a mirror with a VLAN tag in front"
if tagged 802.1Q 200 5 mirror pop; then
	frame 1 unicast - 0 1 1; frame 1 unicast 100 0 1 1; frame 1 unicast 101 0 0 1
	name "17. frames of full size"
	ZEROS=2984; frame 1 unicast - 0 1 1; frame 1 unicast 100 0 1 1; ZEROS=128
	name "18. frames that have this tag already"
	frame 1 unicast 200 0 0 1
	name "19. another port mirrors to the same port without a tag"
	if mirror "$S2" ingress; then
		frame 1 unicast - 0 1 1; AT3=; frame 2 unicast - 1 0 1; frame 2 broadcast 100 1 0 1
		untagged
		name "20. the one with the tag deleted, the other stays"
		frame 1 unicast - 0 1 0; frame 2 unicast - 1 0 1; frame 2 broadcast 100 1 0 1
		unmirror "$S2" ingress
	fi
	untagged
fi
name "21. a redirect with a VLAN tag in front, here 802.1ad"
if tagged 802.1ad 300 0 redirect; then
	frame 1 unicast - 0 0 1; frame 1 unicast 100 0 0 1; frame 2 unicast - 1 0 0
	untagged
fi
name "22. without the pop the frame itself has the tag as well"
if tagged 802.1Q 200 0 mirror "" NOTE; then	# the bridge has no VLAN 200 there and drops the frame
	frame 1 unicast - 0 0 1; frame 1 unicast 100 0 0 1
	untagged
fi

cap_end -w "$TDS" "$T/err1" "$T/err2" "$T/err3" "$T/err4"; TDS=
# One line per frame, "<host> <the whole frame in hex>"
for n in 1 2 3 4; do
	tcpdump -nn -xx -r "$T/cap$n" 2>/dev/null | awk -v n=$((n > 3 ? 3 : n)) '
		/^[ \t]+0x/ { sub(/^[ \t]+0x[0-9a-f]+:/, ""); gsub(/[ \t]/, ""); h = h $0; next }
		{ if (h != "") print n, h; h = "" }
		END { if (h != "") print n, h }'
done >"$T/seen"
awk -F';' -v seen="$T/seen" -v cases="$T/cases" '
	BEGIN {
		while ((getline line < seen) > 0) {
			split(line, a, " ")
			if (!match(a[2], /88b5f10e5a5a..../)) continue
			id = substr(a[2], RSTART + 12, 4)
			got[a[1], id]++; bytes[a[1], id] = a[2]
		}
	}
	{
		n[$2]++
		for (h = 1; h <= 3; h++) {
			g = got[h, $1] + 0; want = $(3 + h)
			if (g != want) bad[$2] = bad[$2] sprintf("      - %s: %d at host %d, want %d\n", $3, g, h, want)
			# with a tag it did not come with, without the one it had, or cut off
			else if (g && bytes[h, $1] != (h == 3 ? $8 : $7)) bad[$2] = bad[$2] sprintf("      - %s: changed at host %d: %s\n", $3, h, substr(bytes[h, $1], 1, 48))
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
