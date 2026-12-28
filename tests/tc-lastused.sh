#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does "tc -s filter show" say when an offloaded flower rule was last used, also for one that is older than five minutes?
#
# The driver reports that time, and the TC core keeps the largest value it has seen. On a CPU with 32 bits jiffies starts again
# at 0 five minutes after boot. A driver that reports jiffies as it is then stays below what the core took down when the rule
# was added, so a rule from the boot scripts would never look used again.
#
# Runs ON the switch with one cable loop: H <-> S, both outside any bridge. The rule on S drops one IPv4 destination.
#   1  not used yet: "used" is as old as the rule     2  it matches a frame
#   3  nothing matches: "used" gets older             4  it matches again after five minutes of uptime
# Case 4 needs a start in the first five minutes after boot and waits until they are over. Later it is skipped.
#
# Usage: bash tc-lastused.sh <h> <s>
#   NOHW=1: rule with skip_hw (reference run on a veth pair)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

H=${1:-}; S=${2:-}
if [ -z "$S" ]; then
	echo "Usage: $0 <h> <s>"
	echo "  Cable loop required: h-s (both outside any bridge)"
	exit 2
fi
for cmd in ip tc awk mausezahn; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$H" "$S"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

HIT=203.0.113.217
WRAP=300	# s after boot
SKIP=skip_sw; [ -n "${NOHW:-}" ] && SKIP=skip_hw
PASS=0
FAIL=0
T=$(mktemp -d)

cleanup() {
	trap "" INT TERM
	tc qdisc del dev "$S" clsact 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-52s  %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-52s  %s\n" "$1" "$3"
	fi
}
up() { cut -d. -f1 /proc/uptime; }
hit() { mausezahn "$H" -q -c 1 -a 02:00:00:00:10:01 -b 02:00:00:00:10:02 -A 192.0.2.1 -B $HIT -t udp "sp=2000,dp=2000" >/dev/null 2>&1; sleep 0.5; }
look() {	# sets OLD and USED (s since the rule was added and used), N (packets); tc leaves out "used 0 sec"
	read -r OLD USED N <<-EOF
		$(tc -s filter show dev "$S" ingress pref 1 2>/dev/null | awk '
			{for (i = 1; i < NF; i++) {if ($i == "installed" && a == "") a = $(i + 1); if ($i == "used" && u == "") u = $(i + 1)
				if ($(i + 1) ~ /^pkt/ && n == "") n = $i}}
			END {print a + 0, u + 0, n + 0}')
	EOF
}
show() { echo "added $OLD s ago, used $USED s ago, $N packets"; }

echo "# tc-lastused on $H-$S ($(uname -r), $(date '+%F %T'), up $(up) s)"
for p in "$H" "$S"; do ip link set "$p" up; done
for _ in $(seq 1 40); do
	[ "$(cat "/sys/class/net/$H/carrier" 2>/dev/null)$(cat "/sys/class/net/$S/carrier" 2>/dev/null)" = 11 ] && break
	sleep 0.25
done
[ "$(cat "/sys/class/net/$H/carrier" 2>/dev/null)$(cat "/sys/class/net/$S/carrier" 2>/dev/null)" = 11 ] ||
	{ echo "ABORT: no link on $H-$S"; exit 1; }
sleep 1

BORN=$(up)
tc qdisc add dev "$S" clsact 2>"$T/err" &&
	tc filter add dev "$S" ingress pref 1 protocol ip flower $SKIP dst_ip $HIT action drop 2>>"$T/err" ||
	{ echo "SKIP: the driver takes no flower rule: $(grep -v '^We have an error' "$T/err" | grep . | head -n1 | cut -c1-90)"; exit 0; }

sleep 4; look
[ "$OLD" -ge 3 ] && [ $((OLD - USED)) -le 1 ] && [ "$N" = 0 ] && ok=1 || ok=0
check "1. not used yet: as old as the rule" $ok "$(show)"

hit; look
[ "$OLD" -ge 3 ] && [ "$USED" -le 2 ] && [ "$N" = 1 ] && ok=1 || ok=0
check "2. it matches a frame" $ok "$(show)"

sleep 4; look
[ "$USED" -ge 3 ] && [ "$USED" -le 7 ] && [ "$N" = 1 ] && ok=1 || ok=0
check "3. nothing matches: it gets older" $ok "$(show)"

if [ "$BORN" -lt $((WRAP - 5)) ]; then
	while [ "$(up)" -le $((WRAP + 5)) ]; do sleep 1; done
	hit; look
	[ "$OLD" -ge 5 ] && [ "$USED" -le 2 ] && [ "$N" = 2 ] && ok=1 || ok=0
	check "4a. from before, used after five minutes of uptime" $ok "$(show)"
	sleep 4; look
	[ "$USED" -ge 3 ] && [ "$USED" -le 7 ] && ok=1 || ok=0
	check "4b. nothing matches: it gets older" $ok "$(show)"
else
	echo "SKIP: 4. needs a start in the first five minutes after boot"
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
