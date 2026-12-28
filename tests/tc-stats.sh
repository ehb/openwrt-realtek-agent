#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does an offloaded tc flower rule count every packet it acts on, and no other?
#
# Runs ON the switch with two cable loops: H1 <-> S1 and S2 <-> H2, S1 and S2 in one bridge. H1 sends to addresses behind S2,
# and rules on S1 drop them. All rules have skip_sw, so only the switch can count.
#
#   1  a rule counts what is sent: 60 and 1500 bytes
#   2  two rules, each counts its own
#   3  one is deleted and added again: it starts at 0, the other one keeps its count
#   4  a rule is added while the port receives as many frames as the cable carries, eight times: each frame either arrives behind
#      S2 or is counted. A driver that clears the counter when the rule is in place already loses some. Needs the packet
#      generator of RTL838x (see lib.sh)
#
# Usage: bash tc-stats.sh <h1> <s1> <s2> <h2>
#   NOHW=1: rules without skip_sw (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

H1=${1:-}; S1=${2:-}; S2=${3:-}; H2=${4:-}
if [ $# != 4 ]; then
	echo "Usage: $0 <h1> <s1> <s2> <h2>"
	echo "  Cable loops required: h1-s1 and s2-h2 (all outside any bridge)"
	exit 2
fi
for cmd in ip bridge tc awk ethtool mausezahn; do command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }; done
for p in "$@"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_tcst; SINK=br_tcsts
A=02:00:00:00:41:01; B=02:00:00:00:41:02; C=02:00:00:00:41:03
SW=skip_sw; [ -n "${NOHW:-}" ] && SW=
PASS=0
FAIL=0
T=$(mktemp -d)
V6=$(for p in "$@"; do echo "$p:$(cat "/proc/sys/net/ipv6/conf/$p/disable_ipv6" 2>/dev/null)"; done)
link_save "$@"
# shellcheck disable=SC2124
ALL="$@"

cleanup() {
	trap "" INT TERM
	hw_end
	tc qdisc del dev "$S1" clsact 2>/dev/null
	for b in $BR $SINK; do ip link del $b 2>/dev/null; done
	# shellcheck disable=SC2086
	link_restore $ALL
	for v in $V6; do echo "${v#*:}" 2>/dev/null >"/proc/sys/net/ipv6/conf/${v%:*}/disable_ipv6"; done
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then PASS=$((PASS + 1)); printf "PASS: %-46s  %s\n" "$1" "$3"; else FAIL=$((FAIL + 1)); printf "FAIL: %-46s  %s\n" "$1" "$3"; fi
}
rule() {	# <handle> <destination>
	tc filter add dev "$S1" ingress pref 1 handle "$1" protocol all flower $SW dst_mac "$2" action drop 2>"$T/err"
}
unrule() { tc filter del dev "$S1" ingress pref 1 handle "$1" protocol all flower; }
pkts() {	# <handle>
	tc -s filter show dev "$S1" ingress |
		awk -v h="0x$1" '/^filter .* handle / { on = $NF == h } on && match($0, /Sent [0-9]+ bytes [0-9]+ pkt/) { print $4; exit }'
}
send() {	# <destination> <bytes without FCS> <frames>
	mausezahn "$H1" -q -c "$3" "$1 $A 88:b5 $(head -c $(($2 - 14)) /dev/zero | tr '\0' x | sed 's/x/42:/g; s/:$//')" >/dev/null 2>&1 ||
		{ echo "ABORT: mausezahn failed on $H1"; exit 1; }
}
counted() {	# <handle> <packets>: wait up to 2 s for them, and look again for more
	local n i
	for i in $(seq 1 20); do n=$(pkts "$1"); [ "${n:-0}" -ge "$2" ] && break; sleep 0.1; done
	sleep 0.2
	N=$(pkts "$1"); N=${N:-none}
	[ "$N" = "$2" ]
}

echo "# tc-stats on $H1-$S1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
for p in "$@"; do
	echo 1 2>/dev/null >"/proc/sys/net/ipv6/conf/$p/disable_ipv6"
	ip link set "$p" up
	ethtool -A "$p" autoneg off rx off tx off 2>/dev/null	# a full port would pause its sender
done
ip link add $BR type bridge vlan_filtering 0 mcast_snooping 0
for p in "$S1" "$S2"; do ip link set "$p" master $BR; done
ip link set $BR up
hw_sink $SINK "$H2" $B && for m in $B $C; do bridge fdb replace $m dev "$S2" master static || break; done || { echo "ABORT: no static entries"; exit 1; }
need_link "$@"
tc qdisc add dev "$S1" clsact || { echo "ABORT: no clsact (kmod-sched)"; exit 1; }
rule 1 $B || { echo "SKIP: the driver takes no flower rule: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"; exit 0; }

send $B 60 500; counted 1 500 && ok=1 || ok=0
check "1. 500 frames of 60 bytes" $ok "counted $N"
send $B 1500 500; counted 1 1000 && ok=1 || ok=0
check "1. and 500 of 1500 bytes" $ok "counted $N"

rule 2 $C || { echo "ABORT: no second rule: $(head -1 "$T/err" | cut -c1-90)"; exit 1; }
send $C 60 300; send $B 60 200
counted 2 300 && ok=1 || ok=0; n=$N
counted 1 1200 || ok=0
check "2. 300 frames for the second rule, 200 more" $ok "counted $n and $N"

unrule 1; rule 1 $B || { echo "ABORT: not added again: $(head -1 "$T/err" | cut -c1-90)"; exit 1; }
counted 1 0 && ok=1 || ok=0; n=$N
counted 2 300 || ok=0
check "3. the first rule deleted and added again" $ok "counts $n, the second one $N"
unrule 1; unrule 2

if ! hw_ready "$H1" "$S1" "$S2" "$H2"; then
	echo "SKIP: 4. $HW_WHY"
else
	w=$(hw_wire "$H1" 64); ok=1; all=
	for _ in 1 2 3 4 5 6 7 8; do
		a=$(hw_tx "$H1"); b=$(hw_rx "$H2")
		hw_send "$H1" $B $A 64 "$w" || { ok=0; all="no result: $HW_WHY"; break; }
		sleep 0.2
		rule 1 $B || { ok=0; all="no rule: $(head -1 "$T/err" | cut -c1-90)"; break; }
		hw_wait 5 || { ok=0; all="no result: $HW_WHY"; break; }
		sleep 0.2
		a=$((($(hw_tx "$H1") - a) & 0xffffffff)); b=$((($(hw_rx "$H2") - b) & 0xffffffff)); c=$(pkts 1)
		# The rule has to come while they are sent, or the case shows nothing
		[ "$b" -gt 1000 ] && [ "${c:-0}" -gt 1000 ] || { ok=0; all="no result: $b arrived, ${c:-none} counted"; break; }
		# A frame or two of the kernel's own may arrive as well
		n=$((a - b - c)); all="$all $n"
		[ $n -le 5 ] && [ $n -ge -5 ] || ok=0
		unrule 1
	done
	check "4. added at $w frames/s, eight times" $ok "neither arrived nor counted:$all"
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
