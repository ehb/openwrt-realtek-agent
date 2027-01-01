#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does a rule leave the switch when it is deleted after "ethtool -K <port> hw-tc-offload off"?
#
# Turning the feature off stops new rules from being offloaded. A rule that is in the switch already has to come out when
# tc deletes it. DSA turned down that command as well, so the switch went on dropping frames for a rule nobody could see.
# Other drivers refuse to turn the feature off while they hold rules, which is a fair answer too.
#
# Runs ON the switch with two cable loops: H1 <-> S1 and S2 <-> H2, the hosts in namespaces, S1 and S2 in one bridge. The rule
# on S1 drops one IPv4 destination that nothing else uses: a kernel that fails case 3 keeps it until the next reboot.
#   0  no rule (control)                      1  the rule drops and counts
#   2  a new rule while the feature is off    3  the old rule is deleted while it is off
#   4  the feature is on again, the same rule once more, then deleted (left out if 3 fails)
#
# Usage: bash tc-offload-off.sh <h1> <s1> <s2> <h2>
#   NOHW=1: rules with skip_hw (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

H1=${1:-}; S1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$H2" ]; then
	echo "Usage: $0 <h1> <s1> <s2> <h2>"
	echo "  Cable loops required: h1-s1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
for cmd in ip bridge tc awk ethtool tcpdump mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$H1" "$S1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_too
N=5
M1=02:00:00:00:0f:01; M2=02:00:00:00:0f:02	# the hosts
HIT=203.0.113.215; MISS=203.0.113.216
SKIP=skip_sw; [ -n "${NOHW:-}" ] && SKIP=skip_hw
PASS=0
FAIL=0
LEFT=0
TD=
WAS=$(ethtool -k "$S1" 2>/dev/null | awk '/^hw-tc-offload:/ {print $2}')
[ -n "${NOHW:-}" ] || [ "$WAS" = on ] || { echo "ABORT: hw-tc-offload of $S1 is ${WAS:-unknown}, not on"; exit 1; }
T=$(mktemp -d)

cleanup() {
	trap "" INT TERM
	[ -n "$TD" ] && kill "$TD" 2>/dev/null
	[ "$WAS" = on ] && ethtool -K "$S1" hw-tc-offload on 2>/dev/null
	tc qdisc del dev "$S1" clsact 2>/dev/null
	for n in 1 2; do ip netns del too_$n 2>/dev/null; done
	netns_wait "$H1" "$H2"
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s  %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s  %s\n" "$1" "$3"
	fi
}
reason() { grep -v '^We have an error' "$T/err" | grep . | head -1 | cut -c1-70; }

frame() {	# <last byte of the IPv4 destination>: IPv4 and UDP from host 1 to host 2 in hex
	local h s=0 i
	h=4500002e000100004011c0000201cb0071$(printf %02x "$1")
	for i in 0 4 8 12 16 20 24 28 32; do s=$((s + 0x${h:$i:4})); done
	while [ $s -gt 65535 ]; do s=$(((s & 65535) + (s >> 16))); done
	h=${h:0:20}$(printf %04x $((~s & 65535)))${h:20}
	colons "${M2//:/}${M1//:/}0800${h}03e807d0001a0000$(printf %036d 0)"
}
frame "${HIT##*.}"; F_HIT=$HEX
frame "${MISS##*.}"; F_MISS=$HEX
count() { grep -c "> $1\.2000:" "$T/cap"; }
judge() {	# <name> <1 if the rule drops>
	local a b ok=0 f
	a=$(count $HIT); b=$(count $MISS)
	for f in "$F_HIT" "$F_MISS"; do
		ip netns exec too_1 mausezahn "$H1" -q -c $N "$f" >/dev/null 2>&1 ||
			{ echo "ABORT: mausezahn failed"; exit 1; }
	done
	for _ in $(seq 1 20); do [ $(($(count $MISS) - b)) -ge $N ] && break; sleep 0.1; done
	sleep 0.15
	a=$(($(count $HIT) - a)); b=$(($(count $MISS) - b))
	[ $a = $(($2 ? 0 : N)) ] && [ $b = $N ] && ok=1
	check "$1" $ok "arrived of $N: $a, others $b"
}
gone() {	# <name>: the deleted rule must not drop any more
	local f=$FAIL
	judge "$1" 0
	[ "$FAIL" = "$f" ] || LEFT=1
}
rule() {	# <pref> <address>: 1 if it is refused
	tc filter add dev "$S1" ingress pref "$1" handle 1 protocol ip flower $SKIP dst_ip "$2" action drop 2>"$T/err"
}

echo "# tc-offload-off on $H1-$S1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
ip link add $BR type bridge mcast_snooping 0
for p in "$S1" "$S2"; do ip link set "$p" master $BR; ip link set "$p" up; done
ip link set $BR up
for x in "1 $H1" "2 $H2"; do
	n=${x%% *}; d=${x#* }
	ip netns add too_$n; ip link set "$d" netns too_$n
	ip netns exec too_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n too_$n link set "$d" up
done
need_link "$S1" "$S2" "too_1:$H1" "too_2:$H2"
bridge fdb replace $M2 dev "$S2" master static
tc qdisc add dev "$S1" clsact || { echo "ABORT: no clsact (kmod-sched)"; exit 1; }
ip netns exec too_2 tcpdump -l -nn -i "$H2" -Q in "ether src $M1 and udp" >"$T/cap" 2>"$T/caperr" & TD=$!
need_cap "$T/caperr"
sleep 0.2

judge "0. no rule" 0
[ "$FAIL" = 0 ] || { echo "ABORT: the frames do not get through, perhaps for a rule an earlier run left in the switch"; exit 1; }
rule 1 $HIT || { echo "SKIP: the driver takes no such rule: $(reason)"; exit 0; }
judge "1a. the rule drops" 1
n=$(tc -s filter show dev "$S1" ingress pref 1 | sed -n 's/.*Sent [0-9]* bytes \([0-9]*\) pkt.*/\1/p' | head -1)
[ "${n:-0}" = $N ] && ok=1 || ok=0
check "1b. it counts" $ok "${n:-no} of $N packets"

if [ -n "${NOHW:-}" ] || ethtool -K "$S1" hw-tc-offload off 2>"$T/err"; then
	if [ -z "${NOHW:-}" ]; then
		rule 2 $MISS && ok=0 || ok=1
		check "2. a new rule while the feature is off" $ok "$([ $ok = 1 ] && echo "refused: $(reason)" || echo "taken, although it has skip_sw")"
		tc filter del dev "$S1" ingress pref 2 2>/dev/null
	fi
	tc filter del dev "$S1" ingress pref 1
	gone "3. the old rule is deleted while it is off"
	[ -n "${NOHW:-}" ] || ethtool -K "$S1" hw-tc-offload on
else
	echo "NOTE: 2. the feature stays on while there is a rule, which is an answer: $(reason)"
	tc filter del dev "$S1" ingress pref 1
	gone "3. the old rule is deleted"
fi
if [ "$LEFT" = 1 ]; then	# what comes now depends on whether the kernel gives the new rule the address of the old one
	echo "NOTE: 4. left out, the rule of case 3 is still in the switch"
else
	rule 1 $HIT || echo "NOTE: 4. refused: $(reason)"
	judge "4a. on again: the same rule once more" 1
	tc filter del dev "$S1" ingress pref 1 2>/dev/null
	judge "4b. and deleted" 0
fi

cap_end "$TD" "$T/caperr"; TD=
echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
