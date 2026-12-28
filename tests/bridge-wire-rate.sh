#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the switch forward as much as the cables carry, without losing a frame?
#
# The CPU of a switch cannot send that much. On RTL838x the packet generator of the chip does (see lib.sh), elsewhere the CPU
# sends a few frames: then the test only says that they arrive.
#
# Runs ON the switch with two cable loops, or three: H1 <-> S1, S2 <-> H2 and S3 <-> H3. S1, S2 and S3 are in one bridge. H1 sends
# to an address behind S2. H2 is alone in a second bridge that knows the address on H2 itself: the switch drops the frames there,
# after it has counted them, and the CPU does not see them.
#
#   1  64 bytes, the most frames per second          2  512 bytes          3  1518 bytes
#      each as many as fit on the cable in two seconds: all arrive, in that time
#   4  H1 and H3 send at the same time, twice what S2 can pass on: it stays full
#   5  once that is over, nothing is lost again
#
# Usage: bash bridge-wire-rate.sh <s1> <h1> <s2> <h2> [<s3> <h3>]
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

S1=${1:-}; H1=${2:-}; S2=${3:-}; H2=${4:-}; S3=${5:-}; H3=${6:-}
if [ $# != 4 ] && [ $# != 6 ]; then
	echo "Usage: $0 <s1> <h1> <s2> <h2> [<s3> <h3>]"
	echo "  Cable loops required: s1-h1 and s2-h2, better s3-h3 as well (all outside any bridge)"
	exit 2
fi
for cmd in ip bridge ethtool; do command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }; done
for p in "$@"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_wr; SINK=br_wrs
A=02:00:00:00:3a:01; B=02:00:00:00:3a:02
PASS=0
FAIL=0
V6=$(for p in "$@"; do echo "$p:$(cat "/proc/sys/net/ipv6/conf/$p/disable_ipv6" 2>/dev/null)"; done)
link_save "$@"
# shellcheck disable=SC2124
ALL="$@"

cleanup() {
	trap "" INT TERM
	hw_end
	for b in $BR $SINK; do ip link del $b 2>/dev/null; done
	# shellcheck disable=SC2086
	link_restore $ALL
	for v in $V6; do echo "${v#*:}" 2>/dev/null >"/proc/sys/net/ipv6/conf/${v%:*}/disable_ipv6"; done
}
trap cleanup EXIT
trap "exit 130" INT TERM

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then PASS=$((PASS + 1)); printf "PASS: %-46s  %s\n" "$1" "$3"; else FAIL=$((FAIL + 1)); printf "FAIL: %-46s  %s\n" "$1" "$3"; fi
}

echo "# bridge-wire-rate on $S1-$H1 / $S2-$H2${S3:+ / $S3-$H3} ($(uname -r), $(date '+%F %T'))"
for p in "$@"; do
	echo 1 2>/dev/null >"/proc/sys/net/ipv6/conf/$p/disable_ipv6"
	ip link set "$p" up
	ethtool -A "$p" autoneg off rx off tx off 2>/dev/null	# a full port would pause its senders
done
ip link add $BR type bridge vlan_filtering 0 mcast_snooping 0
for p in $S1 $S2 $S3; do ip link set "$p" master $BR; done
ip link set $BR up
hw_sink $SINK "$H2" $B && bridge fdb replace $B dev "$S2" master static || { echo "ABORT: no static entries"; exit 1; }
need_link "$@"; sleep 2

if ! hw_ready "$H1" "$H2" "$S1" "$S2" ${H3:+"$H3"}; then
	command -v mausezahn >/dev/null 2>&1 || { echo "ABORT: missing mausezahn"; exit 1; }
	echo "NOTE: $HW_WHY: the CPU sends 2000 frames of each size, that is far below the rate of the cable"
	rx() { cat "/sys/class/net/$H2/statistics/rx_packets"; }
	n=0
	for l in 64 512 1518; do
		n=$((n + 1)); a=$(rx)
		mausezahn "$H1" -q -c 2000 "$B $A 88:b5 $(head -c $((l - 18)) /dev/zero | tr '\0' x | sed 's/x/42:/g; s/:$//')" >/dev/null 2>&1
		sleep 4	# some families read the counters only every 3 s
		a=$(($(rx) - a)); [ $a -ge 2000 ] && [ $a -le 2020 ] && ok=1 || ok=0
		check "$n. $l bytes" $ok "$a of 2000 frames"
	done
	echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
	[ "$FAIL" -eq 0 ]; exit
fi

lossless() {	# <name> <bytes>
	local w n a b c d t why=
	w=$(hw_wire "$H1" "$2"); n=$((w * 2))
	a=$(hw_tx "$H1"); b=$(hw_rx "$S1"); c=$(hw_tx "$S2"); d=$(hw_rx "$H2"); t=$(hw_now)
	if ! hw_send "$H1" $B $A "$2" $n || ! hw_wait 5; then check "$1" 0 "no result: $HW_WHY"; return; fi
	t=$(($(hw_now) - t)); sleep 0.5
	a=$((($(hw_tx "$H1") - a) & 0xffffffff)); b=$((($(hw_rx "$S1") - b) & 0xffffffff))
	c=$((($(hw_tx "$S2") - c) & 0xffffffff)); d=$((($(hw_rx "$H2") - d) & 0xffffffff))
	# None lost. A few more are frames of the kernel. The time is only a control that the generator did send that fast
	[ $d -ge $a ] && [ $d -le $((a + 20)) ] && [ $a -ge $n ] && [ $t -le 300 ] && ok=1 || ok=0
	[ $d -ge $a ] || why=" ($S1 got $b, $S2 sent $c)"
	check "$1" $ok "$d of $a frames in $((t / 100)).$(printf %02d $((t % 100))) s$why"
}
if ! hw_send "$H1" $B $A 64 200 || ! hw_wait 2; then
	case $HW_WHY in *CPU*) check "0. the CPU does not see the frames" 0 "$HW_WHY" ;; *) echo "ABORT: $HW_WHY" ;; esac
	exit 1
fi
lossless "1. 64 bytes" 64
lossless "2. 512 bytes" 512
lossless "3. 1518 bytes" 1518

if [ -n "$H3" ]; then
	w=$(hw_wire "$H1" 512)
	# Both send from the same address, which would move between S1 and S3 all the time
	for p in "$S1" "$S3"; do bridge link set dev "$p" learning off 2>/dev/null; done
	if ! hw_send "$H1 $H3" $B $A 512 $((w * 6)); then check "4. two senders for one port" 0 "$HW_WHY"
	else
		sleep 1
		a=$(hw_rx "$H2"); t=$(hw_now); b=$(hw_tx "$H3")
		if hw_hold 3; then
			b=$((($(hw_tx "$H3") - b) & 0xffffffff)); a=$((($(hw_rx "$H2") - a) & 0xffffffff)); t=$(($(hw_now) - t))
			hw_stop
			if [ $b -lt $((w / 2)) ]; then echo "NOTE: 4. the generator sends from one port at a time ($b frames from $H3)"
			else
				a=$((a * 100 / t)); [ $a -ge $((w * 98 / 100)) ] && ok=1 || ok=0
				check "4. two senders for one port" $ok "$a frames/s of the $w that fit"
				for p in "$S1" "$S3"; do bridge link set dev "$p" learning on 2>/dev/null; done
				sleep 1
				lossless "5. one sender again, 64 bytes" 64
			fi
		else check "4. two senders for one port" 0 "$HW_WHY"; fi
	fi
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
