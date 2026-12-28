#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Family-neutral verification of hardware root ETS (SP + DWRR) and per-queue TBF
# qdisc offload on OpenWrt realtek (rtl_otto).
#
# Runs ON the switch with two cable loops: H1 <-> SWP1 and SWP2 <-> H2.
# None of the four ports may be in a bridge. Stop the firewall before running.
#
# Unlike net/forwarding/sch_ets.sh (which hangs ets under a 1Gbit root tbf so it
# never offloads and cannot saturate 1Gbit from the switch CPU), this script
# attaches ETS directly at root on SWP2, uses a 10Mbit/s physical link bottleneck
# on SWP2-H2 to test live SP and DWRR scheduling under contention, then restores
# Gigabit link speed to test simultaneous per-queue TBF shaping (4M + 2M) and
# root TBF recovery.
#
# Usage: bash qos-ets-qtbf.sh <h1> <swp1> <swp2> <h2>
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

H1=${1:-}; SWP1=${2:-}; SWP2=${3:-}; H2=${4:-}
if [ -z "$H1" ] || [ -z "$SWP1" ] || [ -z "$SWP2" ] || [ -z "$H2" ]; then
	echo "Usage: $0 <h1> <swp1> <swp2> <h2>"
	echo "  Cable loops required: h1-swp1 and swp2-h2 (all 4 outside any bridge)"
	exit 2
fi

for cmd in ip bridge tc ethtool mausezahn awk ping; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
# busybox ping takes no intervals below a second and no -b or -M
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils"; exit 1; }
for p in "$H1" "$SWP1" "$SWP2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

PASS=0
FAIL=0
check() {
	local name=$1 ok=$2 detail=${3:-}
	if [ "$ok" = 1 ]; then
		PASS=$((PASS + 1))
		printf "PASS: %-52s  %s\n" "$name" "$detail"
	else
		FAIL=$((FAIL + 1))
		printf "FAIL: %-52s  %s\n" "$name" "$detail"
	fi
}

ORIG_MAC1=$(cat "/sys/class/net/$H1/address")
ORIG_MAC2=$(cat "/sys/class/net/$H2/address")
H2_MAC="02:00:00:00:e7:02"

link_save "$H1" "$SWP1" "$SWP2" "$H2"

vrf_on() {
	ip -4 rule show | grep -q "32765:.*local" || ip -4 rule add pref 32765 table local
	ip -4 rule del pref 0 2>/dev/null || true
}
L3MDEV_BEFORE=$(ip rule show | grep -c l3mdev)

vrf_off() {
	ip -4 rule show | grep -q "^0:.*local" || ip -4 rule add pref 0 table local
	ip -4 rule del pref 32765 2>/dev/null || true
}

cleanup() {
	trap "" INT TERM
	for i in $(ip vrf pids v_ets1 2>/dev/null | awk '{print $1}'); do kill "$i" 2>/dev/null; done	# the senders, also after an abort
	tc qdisc del dev "$SWP2" root 2>/dev/null || true
	ip link del br_ets_hw 2>/dev/null || true
	for v in 10 11 12 13; do
		ip link del "$H1.$v" 2>/dev/null || true
		ip link del "$H2.$v" 2>/dev/null || true
	done
	for d in v_ets1 v_ets2; do ip link del "$d" 2>/dev/null || true; done
	for p in "$H1" "$SWP1" "$SWP2" "$H2"; do
		ip link set "$p" nomaster 2>/dev/null || true
	done
	link_restore "$H1" "$SWP1" "$SWP2" "$H2"
	ip link set "$H1" down 2>/dev/null || true
	ip link set "$H2" down 2>/dev/null || true
	ip link set "$H1" address "$ORIG_MAC1" 2>/dev/null || true
	ip link set "$H2" address "$ORIG_MAC2" 2>/dev/null || true
	vrf_off
	# Left behind, the rule turns route offload off for every test after this one
	if [ "$L3MDEV_BEFORE" = 0 ] && [ -z "$(ip -o link show type vrf 2>/dev/null)" ]; then
		for f in -4 -6; do while ip $f rule del pref 1000 l3mdev 2>/dev/null; do :; done; done
	fi
}
trap cleanup EXIT
trap "exit 130" INT TERM

now_ms() { awk '{split($1,a,"."); printf "%d\n", a[1]*1000 + a[2]*10}' /proc/uptime; }


measure_pair() {
	local vA=$1 ipA1=$2 ipA2=$3 vB=$4 ipB1=$5 ipB2=$6
	ip vrf exec v_ets1 mausezahn "$H1.$vA" -c 0 -p 1400 -a own -b "$H2_MAC" \
		-A "192.0.2.$ipA1" -B "192.0.2.$ipA2" -t udp sp=5000,dp=5000 -q &
	local pA=$!
	ip vrf exec v_ets1 mausezahn "$H1.$vB" -c 0 -p 1400 -a own -b "$H2_MAC" \
		-A "192.0.2.$ipB1" -B "192.0.2.$ipB2" -t udp sp=5001,dp=5001 -q &
	local pB=$!
	sleep 3
	local aA aB t0 bA bB t1
	aA=$(cat "/sys/class/net/$H2.$vA/statistics/rx_bytes")
	aB=$(cat "/sys/class/net/$H2.$vB/statistics/rx_bytes")
	t0=$(now_ms)
	sleep 5
	bA=$(cat "/sys/class/net/$H2.$vA/statistics/rx_bytes")
	bB=$(cat "/sys/class/net/$H2.$vB/statistics/rx_bytes")
	t1=$(now_ms)
	kill "$pA" "$pB" 2>/dev/null; wait "$pA" "$pB" 2>/dev/null || true
	awk -v dA="$((bA - aA))" -v dB="$((bB - aB))" -v dt="$((t1 - t0))" 'BEGIN{
		s = dt / 1000.0; tot = dA + dB;
		mA = (dA * 8 / s) / 1e6; mB = (dB * 8 / s) / 1e6;
		pA = tot > 0 ? 100 * dA / tot : 0; pB = tot > 0 ? 100 * dB / tot : 0;
		rat = dA > 0 ? dB / dA : 999;
		printf "%.3f %.1f %.3f %.1f %.2f\n", mA, pA, mB, pB, rat;
	}'
}

echo "# qos-ets-qtbf on $H1-$SWP1 / $SWP2-$H2 ($(uname -r), $(date '+%F %T'))"
vrf_on
ip link set "$H1" down; ip link set "$H2" down
ip link set "$H1" address "02:00:00:00:e7:01"
ip link set "$H2" address "$H2_MAC"
for p in "$H1" "$SWP1" "$SWP2" "$H2"; do
	ip link set "$p" up
	ethtool -A "$p" autoneg off rx off tx off 2>/dev/null || true
done
need_link "$H1" "$SWP1" "$SWP2" "$H2"

ip link add v_ets1 type vrf table 101; ip link set v_ets1 up
ip link add v_ets2 type vrf table 102; ip link set v_ets2 up
# The kernel adds this rule itself, but only with the first VRF since boot
ip -4 rule show | grep -q "l3mdev" || ip -4 rule add pref 1000 l3mdev
ip route add table 101 unreachable default metric 4278198272 2>/dev/null || true
ip route add table 102 unreachable default metric 4278198272 2>/dev/null || true
ip link set "$H1" master v_ets1
ip link set "$H2" master v_ets2

ip link add br_ets_hw type bridge vlan_filtering 1
ip link set "$SWP1" master br_ets_hw
ip link set "$SWP2" master br_ets_hw
ip link set br_ets_hw up

# VID 10 -> PCP 0 (Q0, band 8), VID 11 -> PCP 1 (Q1, band 7),
# VID 12 -> PCP 6 (Q6, band 2), VID 13 -> PCP 7 (Q7, band 1)
for spec in "10:0:1" "11:1:17" "12:6:33" "13:7:49"; do
	IFS=: read -r vid pcp ip1 <<EOF
$spec
EOF
	ip2=$((ip1 + 1))
	bridge vlan add dev "$SWP1" vid "$vid"
	bridge vlan add dev "$SWP2" vid "$vid"
	ip link add link "$H1" name "$H1.$vid" type vlan id "$vid" egress-qos-map "0:$pcp"
	ip link add link "$H2" name "$H2.$vid" type vlan id "$vid"
	ip link set "$H1.$vid" master v_ets1 up; ip addr add "192.0.2.$ip1/28" dev "$H1.$vid"
	ip link set "$H2.$vid" master v_ets2 up; ip addr add "192.0.2.$ip2/28" dev "$H2.$vid"
done

# A port that joins a VRF goes down and up again, and some PHYs need seconds for a link
need_link "$H1" "$SWP1" "$SWP2" "$H2"
for ip2 in 2 18 34 50; do
	ip vrf exec v_ets1 ping -c 2 -W 2 "192.0.2.$ip2" >/dev/null 2>&1 || {
		echo "ABORT: baseline ping 192.0.2.$ip2 failed, with a link on all ports"; exit 1
	}
done

# --- T2: Root ETS offload ---
tc qdisc replace dev "$SWP2" root handle 10: ets bands 8 strict 2 \
	quanta 1000 1000 1000 1000 4000 2000 priomap 7 6 5 4 3 2 1 0
if ! tc qdisc show dev "$SWP2" | grep -q "offloaded"; then
	echo "SKIP: the driver does not offload ETS: $(tc qdisc show dev "$SWP2" | head -n1 | cut -c1-60)"
	echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
	[ "$FAIL" -eq 0 ]; exit
fi
tc qdisc show dev "$SWP2" | grep -q "qdisc ets 10: root .*offloaded" && ok=1 || ok=0
check "T2 root ETS reports offloaded" "$ok" "$(tc qdisc show dev "$SWP2" | head -n1)"

# --- T1: Rejection / fallback (after T2: "stays in software" says something only where the right set-up does not) ---
tc qdisc replace dev "$SWP2" root handle 10: ets bands 4 strict 4 priomap 3 2 1 0
tc qdisc show dev "$SWP2" | grep -q "qdisc ets 10: root .*bands 4 " && ! tc qdisc show dev "$SWP2" | grep -q "offloaded" && ok=1 || ok=0
check "T1a bands=4 stays in software" "$ok"

tc qdisc replace dev "$SWP2" root handle 10: ets bands 8 strict 8 priomap 0 1 2 3 4 5 6 7
tc qdisc show dev "$SWP2" | grep -q "qdisc ets 10: root .*strict 8 " && ! tc qdisc show dev "$SWP2" | grep -q "offloaded" && ok=1 || ok=0
check "T1b reversed priomap stays in software" "$ok"
tc qdisc del dev "$SWP2" root
tc qdisc replace dev "$SWP2" root handle 10: ets bands 8 strict 2 \
	quanta 1000 1000 1000 1000 4000 2000 priomap 7 6 5 4 3 2 1 0

# --- T3: Live ETS contention over 10Mbit/s physical bottleneck on SWP2-H2 ---
ethtool -s "$SWP2" speed 10 duplex full autoneg off 2>/dev/null || true
ethtool -s "$H2" speed 10 duplex full autoneg off 2>/dev/null || true
need_link "$H1" "$SWP1" "$SWP2" "$H2"

if [ "$(cat "/sys/class/net/$SWP2/speed" 2>/dev/null)" != 10 ]; then
	echo "SKIP: T3a to T3c: $SWP2 does not run at 10 Mbit/s, so nothing is contended"
else
read -r m0 p0 m1 p1 rat <<EOF
$(measure_pair 10 1 2 11 17 18)
EOF
awk -v r="$rat" 'BEGIN{exit !(r >= 1.75 && r <= 2.25)}' && ok=1 || ok=0
check "T3a ETS DWRR Q1:Q0 = 2:1 under 10M contention" "$ok" "Q0=${m0}M(${p0}%) Q1=${m1}M(${p1}%) ratio=$rat"

# Not 100 %: the two senders take turns on the CPU, and where one pauses longer than its queue lasts, the other gets a share.
# Losses in the strict queue show as 70 to 80 %.
read -r m6 p6 m7 p7 rat <<EOF
$(measure_pair 12 33 34 13 49 50)
EOF
awk -v p="$p7" 'BEGIN{exit !(p >= 90.0)}' && ok=1 || ok=0
check "T3b ETS strict Q7 > Q6 under 10M contention" "$ok" "Q6=${m6}M(${p6}%) Q7=${m7}M(${p7}%)"

sent() { tc -s qdisc show dev "$SWP2" root | awk '/Sent/ {print $2; exit}'; }
sleep 3; s=$(sent); r=$(cat "/sys/class/net/$H2/statistics/rx_bytes")	# some drivers read their counters every few seconds
read -r m0 p0 m7 p7 rat <<EOF
$(measure_pair 10 1 2 13 49 50)
EOF
sleep 3; s=$(($(sent) - s)); r=$(($(cat "/sys/class/net/$H2/statistics/rx_bytes") - r))
awk -v p="$p7" 'BEGIN{exit !(p >= 90.0)}' && ok=1 || ok=0
check "T3c ETS strict Q7 > DWRR Q0 under 10M contention" "$ok" "Q0=${m0}M(${p0}%) Q7=${m7}M(${p7}%)"
[ $((s * 10)) -ge $((r * 9)) ] && [ $((s * 10)) -le $((r * 11)) ] && ok=1 || ok=0
check "T3d tc -s shows what the switch has sent" "$ok" "$((s / 1000)) kB, $((r / 1000)) kB received"
fi

# Restore full link speed for per-queue TBF shaping
ethtool -s "$SWP2" autoneg on 2>/dev/null || true
ethtool -s "$H2" autoneg on 2>/dev/null || true
need_link "$H1" "$SWP1" "$SWP2" "$H2"

# --- T4: Per-queue TBF under root ETS ---
# The CPU sends less than 9 Mbit/s for each of the two streams: a limit of 8 would measure the sender
tc qdisc add dev "$SWP2" parent 10:7 handle 21: tbf rate 2Mbit burst 16k limit 1M
tc qdisc show dev "$SWP2" | grep -q "qdisc tbf 21: parent 10:7 .*offloaded" && ok=1 || ok=0
check "T4a queue TBF parent 10:7 (Q1) offloaded" "$ok"

tc qdisc add dev "$SWP2" parent 10:8 handle 20: tbf rate 4Mbit burst 16k limit 1M
tc qdisc show dev "$SWP2" | grep -q "qdisc tbf 20: parent 10:8 .*offloaded" && ok=1 || ok=0
check "T4b queue TBF parent 10:8 (Q0) offloaded" "$ok"

read -r m0 p0 m1 p1 rat <<EOF
$(measure_pair 10 1 2 11 17 18)
EOF
awk -v a="$m0" -v b="$m1" 'BEGIN{exit !(a >= 3.70 && a <= 4.30 && b >= 1.85 && b <= 2.15)}' && ok=1 || ok=0
check "T4c simultaneous per-queue TBF 4M + 2M" "$ok" "Q0=${m0}M Q1=${m1}M"

# Invalid child (<16kbit) must de-offload cleanly; deleting it restores offload
tc qdisc add dev "$SWP2" parent 10:1 handle 27: tbf rate 8kbit burst 16k limit 1M
tc qdisc show dev "$SWP2" | grep -q "qdisc ets 10: root .*offloaded" && ok=0 || ok=1
check "T4d unsupported child de-offloads ETS" "$ok"

tc qdisc del dev "$SWP2" parent 10:1
tc qdisc show dev "$SWP2" | grep -q "qdisc ets 10: root .*offloaded" && ok=1 || ok=0
check "T4e deleting unsupported child restores ETS offload" "$ok"

# --- T5: Destroy ETS and verify root TBF recovery ---
tc qdisc del dev "$SWP2" root
tc qdisc replace dev "$SWP2" root handle 1: tbf rate 10Mbit burst 16k limit 1M
tc qdisc show dev "$SWP2" | grep -q "qdisc tbf 1: root .*offloaded" && ok=1 || ok=0
check "T5 root TBF offloads after ETS destroy" "$ok"
tc qdisc del dev "$SWP2" root

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
