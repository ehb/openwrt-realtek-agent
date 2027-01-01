#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the CPU notice a packet whose checksum is wrong?
#
# An ethernet driver may tell the kernel that the hardware has checked the checksum of a packet (CHECKSUM_UNNECESSARY). Then nobody
# looks again. When the hardware only checked the frame (FCS) or the IPv4 header, damaged TCP, UDP and ICMP data reach the program.
#
# Runs ON the switch with one cable loop, R1 <-> P1. The CPU sends hand-made packets out of P1, they come back to it at R1: 20 with the
# right checksum and 20 with a wrong one, each frame intact. The counters of the kernel (/proc/net/snmp, snmp6) tell what became of them.
# R1 is in a namespace of its own: the counters there know nothing of what else reaches the switch.
#   1  UDP   2  TCP   3  ICMP   4  UDP over IPv6   5  ICMPv6: the right ones are taken, the wrong ones are counted as such and dropped
# Is it red, "ethtool -K eth0 rx off" lets the kernel check for itself.
#
# Usage: bash rx-checksum.sh <r1> <p1>     passes on a veth pair as well
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

R1=${1:-}; P1=${2:-}
if [ $# != 2 ]; then echo "Usage: $0 <r1> <p1>"; echo "  Cable loop required: r1-p1 (both outside any bridge)"; exit 2; fi
for cmd in ip mausezahn awk; do command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }; done
for p in "$@"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

N=20
SA=020000003f05
IP4=198.51.100.1/30 S4=c6336402 D4=c6336401
IP6=2001:db8:3f::1/64 S6=20010db8003f00000000000000000002 D6=20010db8003f00000000000000000001
DATA=$(printf '%064d' 0 | tr 0 B | sed 's/B/42/g')
PASS=0
FAIL=0
V6=$(for p in "$@"; do echo "$p:$(cat "/proc/sys/net/ipv6/conf/$p/disable_ipv6" 2>/dev/null)"; done)

cleanup() {
	trap "" INT TERM
	ip netns del rxc_1 2>/dev/null
	netns_wait "$R1"
	for v in $V6; do echo "${v#*:}" 2>/dev/null >"/proc/sys/net/ipv6/conf/${v%:*}/disable_ipv6"; done
}
trap cleanup EXIT
trap "exit 130" INT TERM

snmp() { ip netns exec rxc_1 awk -v p="$1:" -v f="$2" '$1 == p {if (h++) print $c; else for (i = 2; i <= NF; i++) if ($i == f) c = i}' /proc/net/snmp; }
snmp6() { ip netns exec rxc_1 awk -v f="$1" '$1 == f {print $2}' /proc/net/snmp6; }
sum() {	# <hex>: the internet checksum
	local s=0 i
	for ((i = 0; i < ${#1}; i += 4)); do s=$((s + 0x${1:i:4})); done
	while [ $((s >> 16)) != 0 ]; do s=$(((s & 0xffff) + (s >> 16))); done
	printf %04x $((~s & 0xffff))
}
packet() {	# <udp|tcp|icmp|udp6|icmp6> <0, or what to change in the checksum>: the frame for mausezahn
	local a b pre= p c l h f
	case $1 in	# a and b: what is before and after the checksum
	udp*) p=11; a=3039fff00048 b=$DATA ;;
	tcp) p=06; a=3039fff00000000100000000500220 b=0000$DATA; a=${a}00 ;;
	icmp) p=01; a=0800 b=3f3f0001$DATA ;;
	icmp6) p=3a; a=8000 b=3f3f0001$DATA ;;
	esac
	l=$(((${#a} + ${#b}) / 2 + 2))
	case $1 in
	*6) pre=$S6$D6$(printf %08x $l)000000$p ;;
	icmp) ;;
	*) pre=$S4${D4}00$p$(printf %04x $l) ;;
	esac
	c=$(sum "$pre${a}0000$b"); c=$(printf %04x $((0x$c ^ $2)))
	case $1 in
	*6) f=86dd60000000$(printf %04x $l)${p}40$S6$D6 ;;
	*) h=4500$(printf %04x $((l + 20)))0000400040$p; f=0800$h$(sum "${h}0000$S4$D4")$S4$D4 ;;
	esac
	f=$DA$SA$f$a$c$b
	colons "$f"
	echo "$HEX"
}
run() {	# <name> <packet> <counter of those taken> <counter of the wrong ones>
	local t w ok
	t=$($3); w=$($4)
	mausezahn "$P1" -q -c $N -d 1msec "$(packet "$2" 0)" >/dev/null 2>&1
	for _ in $(seq 1 20); do [ $(($($3) - t + $($4) - w)) -ge $N ] && break; sleep 0.05; done
	t=$(($($3) - t)); w=$(($($4) - w))
	[ $t = $N ] && [ $w = 0 ] || { FAIL=$((FAIL + 1)); printf "FAIL: %-18s  right checksum: %d of %d taken, %d called wrong\n" "$1" $t $N $w; return; }
	t=$($3); w=$($4)
	mausezahn "$P1" -q -c $N -d 1msec "$(packet "$2" 0x5555)" >/dev/null 2>&1
	for _ in $(seq 1 20); do [ $(($($3) - t + $($4) - w)) -ge $N ] && break; sleep 0.05; done
	t=$(($($3) - t)); w=$(($($4) - w))
	if [ $t = 0 ] && [ $w = $N ]; then PASS=$((PASS + 1)); ok=PASS; else FAIL=$((FAIL + 1)); ok=FAIL; fi
	printf "%s: %-18s  wrong checksum: %d of %d taken, %d noticed\n" $ok "$1" $t $N $w
}
udp_t() { snmp Udp NoPorts; }; udp_w() { snmp Udp InCsumErrors; }
tcp_t() { snmp Tcp OutRsts; }; tcp_w() { snmp Tcp InCsumErrors; }
icmp_t() { snmp Icmp InEchos; }; icmp_w() { snmp Icmp InCsumErrors; }
udp6_t() { snmp6 Udp6NoPorts; }; udp6_w() { snmp6 Udp6InCsumErrors; }
icmp6_t() { snmp6 Icmp6InEchos; }; icmp6_w() { snmp6 Icmp6InCsumErrors; }

echo "# rx-checksum on $R1-$P1 ($(uname -r), $(date '+%F %T'))"
DA=$(tr -d : <"/sys/class/net/$R1/address")
echo 1 2>/dev/null >"/proc/sys/net/ipv6/conf/$P1/disable_ipv6"
ip netns add rxc_1 && ip link set "$R1" netns rxc_1 || { echo "ABORT: $R1 does not move into a namespace"; exit 1; }
ip netns exec rxc_1 sysctl -qw net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.default.disable_ipv6=0 2>/dev/null
ip -n rxc_1 link set lo up; ip -n rxc_1 link set "$R1" up; ip link set "$P1" up
ip -n rxc_1 addr add $IP4 dev "$R1" && ip -n rxc_1 -6 addr add $IP6 dev "$R1" nodad || { echo "ABORT: no address on $R1"; exit 1; }
need_link "rxc_1:$R1" "$P1"; sleep 0.2
run "1. UDP" udp udp_t udp_w
run "2. TCP" tcp tcp_t tcp_w
run "3. ICMP" icmp icmp_t icmp_w
run "4. UDP over IPv6" udp6 udp6_t udp6_w
run "5. ICMPv6" icmp6 icmp6_t icmp6_w

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
