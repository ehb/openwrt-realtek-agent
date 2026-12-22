#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Do jumbo frames get through, unharmed? (RTL838x / RTL839x / RTL93xx)
#
# The switch has its own limit for the length of a frame, the driver sets it from the MTU of the ports. To and from the
# CPU a jumbo frame is cut into pieces and put together again, so the sizes around the cuts matter as much as the
# largest one. ping compares what comes back byte by byte ("wrong data byte"): the driver tells the kernel that the
# checksums are fine, so nobody else would notice.
#
# Runs ON the switch with two cable loops: S1 <-> H1 and S2 <-> H2. S1 and S2 are in a bridge, the hosts in namespaces.
#   1  MTU 1500: the control              4  a storm of large frames to the CPU, then 1500 still works
#   2  jumbo frames from host to host     5  back to 1500: normal frames pass, jumbo frames do not
#   3  jumbo frames to and from the CPU
# Works with veth pairs as well: all cases pass there.
#
# Usage: bash bridge-jumbo.sh <s1> <h1> <s2> <h2>
#   MTU=<bytes>: the jumbo MTU, 9000 if the ports take it
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

S1=${1:-}; H1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$S1" ] || [ -z "$H1" ] || [ -z "$S2" ] || [ -z "$H2" ]; then
	echo "Usage: $0 <s1> <h1> <s2> <h2>"
	echo "  Cable loops required: s1-h1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
for cmd in ip ping awk; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second and no -b or -M
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$S1" "$H1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

MTU=${MTU:-9000}
N=10
PASS=0
FAIL=0
BR=br_jb
OLD=
for p in "$S1" "$H1" "$S2" "$H2"; do OLD="$OLD $p:$(cat "/sys/class/net/$p/address"):$(cat "/sys/class/net/$p/mtu")"; done

check() {	# <name> <ok> <detail>
	if [ "$2" = 1 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-58s %s\n" "$1" "$3"
	else
		FAIL=$((FAIL + 1)); printf "FAIL: %-58s %s\n" "$1" "$3"
	fi
}
cleanup() {
	trap "" INT TERM
	ip -n jb_1 link set "$H1" netns 1 2>/dev/null; ip -n jb_2 link set "$H2" netns 1 2>/dev/null
	for ns in jb_1 jb_2; do ip netns del $ns 2>/dev/null || true; done
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null || true; done
	ip link del $BR 2>/dev/null || true
	for o in $OLD; do
		ip link set "${o%%:*}" mtu "${o##*:}" 2>/dev/null || true
		o=${o%:*}; ip link set "${o%%:*}" address "${o#*:}" 2>/dev/null || true
	done
}
trap cleanup EXIT
trap "exit 130" INT TERM

mtu() {	# <bytes>: everywhere, 1 if a port does not take it. Ports first, the bridge follows its smallest one
	local p
	for p in "$S1" "$S2"; do ip link set "$p" mtu "$1" 2>/dev/null || return 1; done
	ip link set $BR mtu "$1" 2>/dev/null || return 1
	ip -n jb_1 link set "$H1" mtu "$1" 2>/dev/null && ip -n jb_2 link set "$H2" mtu "$1" 2>/dev/null || return 1
	# A port may lose its link over this
	for _ in $(seq 1 15); do
		[ "$(cat "/sys/class/net/$S1/carrier" 2>/dev/null)$(cat "/sys/class/net/$S2/carrier" 2>/dev/null)" = 11 ] && break
		sleep 1
	done
	sleep 2
}
# <namespace or -> <destination> <packet sizes>: ping with DF, every size N times. Sets bad: what went wrong, by size
pings() {
	local ns=$1 to=$2 s out rx
	shift 2; bad=
	for s in "$@"; do
		if [ "$ns" = - ]; then out=$(ping -c $N -i 0.05 -W 1 -M do -s $((s - 28)) "$to" 2>&1)
		else out=$(ip netns exec "$ns" ping -c $N -i 0.05 -W 1 -M do -s $((s - 28)) "$to" 2>&1); fi
		rx=$(echo "$out" | awk -F', ' '/received/{gsub(/[^0-9]/,"",$2); print $2 + 0; f = 1} END{if (!f) print 0}')
		echo "$out" | grep -q "wrong data byte" && { bad="$bad $s:damaged"; echo "      - $s: $(echo "$out" | grep "wrong data byte" | head -1)"; }
		[ "$rx" = $N ] || bad="$bad $s:$rx/$N"
	done
}
verdict() { [ -z "$bad" ] && check "$1" 1 "$2" || check "$1" 0 "$2, wrong:$bad"; }

echo "# bridge-jumbo on $S1-$H1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
ip link add $BR address 02:00:00:00:1b:01 type bridge
for p in "$S1" "$S2"; do ip link set "$p" master $BR; ip link set "$p" up; done
ip link set $BR up; ip addr add 192.0.2.254/24 dev $BR
for n in 1 2; do
	h=$H1; [ $n = 2 ] && h=$H2
	ip netns add jb_$n; ip link set "$h" down; ip link set "$h" address 02:00:00:00:1b:1$n; ip link set "$h" netns jb_$n
	ip -n jb_$n link set "$h" up; ip -n jb_$n addr add 192.0.2.$n/24 dev "$h"
done
mtu 1500 || { echo "ABORT: no MTU of 1500"; exit 1; }
ping -c 2 -W 2 192.0.2.1 >/dev/null; ping -c 2 -W 2 192.0.2.2 >/dev/null || { echo "ABORT: no host on $S2"; exit 1; }

# Around the cuts (1600 in rteth, 2048 and 4096 in general), and the largest
SIZES="1501 1518 1536 1586 1600 1601 2000 2048 3000 3200 4096 4800 6400 8192 $((MTU - 1)) $MTU"

pings jb_1 192.0.2.2 64 1400 1500; a=$bad; pings - 192.0.2.1 64 1400 1500; bad="$a$bad"
verdict "1. MTU 1500" "host to host and CPU to host, up to 1500"

if ! mtu "$MTU"; then
	echo "SKIP: the ports do not take an MTU of $MTU: $(ip link set "$S1" mtu "$MTU" 2>&1 | head -1)"
	echo "SUMMARY: PASS=$PASS FAIL=$FAIL"; [ "$FAIL" -eq 0 ]; exit
fi
# shellcheck disable=SC2086
{ pings jb_1 192.0.2.2 $SIZES; verdict "2. MTU $MTU: host to host" "1501 to $MTU"
pings - 192.0.2.1 $SIZES; verdict "3a. MTU $MTU: the CPU asks, the host answers" "1501 to $MTU"
pings jb_2 192.0.2.254 $SIZES; verdict "3b. MTU $MTU: the host asks, the CPU answers" "1501 to $MTU"; }

# More than the CPU can take at once, from both hosts. Losses are fine, damage and a stuck ring are not.
for n in 1 2; do ip netns exec jb_$n ping -q -f -w 5 -s $((MTU - 28)) 192.0.2.254 >"/tmp/jb_$$_$n" 2>&1 & done; wait
grep -q "wrong data byte" /tmp/jb_$$_? && a=" flood:damaged" || a=
rm -f /tmp/jb_$$_1 /tmp/jb_$$_2; sleep 1
pings - 192.0.2.2 64 1500 "$MTU"; bad="$a$bad"
verdict "4. after 5 s of large frames from both hosts" "64, 1500 and $MTU"

mtu 1500 || echo "NOTE: 5. the MTU does not go back to 1500"
pings jb_1 192.0.2.2 64 1500; a=$bad; pings - 192.0.2.1 64 1500
bad="$a$bad"; verdict "5. back at MTU 1500" "up to 1500"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
