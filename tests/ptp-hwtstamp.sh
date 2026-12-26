#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does the switch timestamp PTP frames (IEEE 1588), and does its clock do what ptp4l asks of it?
#
# A switch port knows to a few ns when a frame passes. Without that, PTP is only as good as the time the CPU takes to notice
# a frame, some 10 us and more. A driver can get this wrong quietly: a timestamp of the frame before, of the other
# direction, or of a clock nobody adjusts looks fine until somebody compares it. Checked: the clock (set, step, both
# directions of the frequency), then ptp4l over one cable with both ways to measure the delay, which covers all four event
# messages in both directions, and once behind a VLAN tag, where the switch has to look further into the frame. Both ends
# use the same clock, so the offset is known: 0, but for the PHYs. The delay is that of a short cable and two PHYs.
# Software timestamps miss both by far.
# On RTL838x first what the switch itself notes (needs devmem and mausezahn): ptp4l sets the two-step flag in Sync and
# Pdelay_Resp only, and stops at the first message without a timestamp, so it does not show which of them have one.
# With more loops, once more while none of their ports has a link: a port of RTL8380M notes messages only in full duplex, but
# ports 10 and 11 look at the duplex mode of each other, and without a link that is half. So an empty port next door ended PTP.
# Give all three loops: whether a port has such a neighbour is only known for ports that took part.
# With a second loop also: a port with timestamps is the end of a PTP link, so its bridge must not pass PTP frames on, not
# even in software, and has to do so again once the timestamps are off. What others send out of it stays as it is.
#
# A port of RTL838x notes one message of each type and ignores the next until the driver has fetched it, so now and then one
# may lose its timestamp. One in a hundred measurements is allowed. For ptp4l a lost transmit timestamp is a port fault,
# from which it recovers at once here (after 16 s by default). SECS=300 gives a rate.
#
# Runs ON the switch with one to three cable loops: A <-> B, C <-> D, E <-> F, all outside any bridge. They go into namespaces.
# Needs linuxptp (ptp4l, phc_ctl, hwstamp_ctl) and a kernel with PTP_1588_CLOCK. Only PTP over Ethernet, not UDP.
# The system clock is not touched. The PTP clock is set to the system time at the end.
#
# Usage: bash ptp-hwtstamp.sh <a> <b> [<c> <d> [<e> <f>]]
#   SECS=15        how long ptp4l runs each of the three or four times
#   MAXOFF=200     allowed offset in ns
#   MAXDELAY=5000  allowed path delay in ns
#   LONG=1         also leave the clock alone for 80 s: the conversion of its counter may overflow
#   KEEP=1         show what ptp4l printed
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

A=${1:-}; B=${2:-}; C=${3:-}; D=${4:-}; E=${5:-}; F=${6:-}
if [ -z "$B" ] || [ -n "$C" ] && [ -z "$D" ] || [ -n "$E" ] && [ -z "$F" ]; then
	echo "Usage: $0 <a> <b> [<c> <d> [<e> <f>]]"
	echo "  Cable loops required: a-b, c-d for the part with a bridge, and e-f for neighbours without a link (all outside any bridge)"
	exit 2
fi
for cmd in ip ethtool awk ${D:+bridge mausezahn tcpdump}; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$A" "$B" ${D:+"$C" "$D"} ${F:+"$E" "$F"}; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done
echo "# ptp-hwtstamp on $A-$B${D:+ / $C-$D}${F:+ / $E-$F} ($(uname -r), $(date '+%F %T'))"

# <port>: number of its PTP clock if it has hardware timestamps for both directions, else nothing
phc() {
	ethtool -T "$1" 2>/dev/null | awk '
		/hardware-transmit/ {t = 1} /hardware-receive/ {r = 1} /hardware-raw-clock/ {w = 1}
		/^PTP Hardware Clock:|^Hardware timestamp provider index:/ {n = $NF}
		END {if (t && r && w && n ~ /^[0-9]+$/) print n}'
}
PHC=$(phc "$A")
for p in "$A" "$B"; do
	[ -n "$(phc "$p")" ] || { echo "SKIP: $p has no hardware timestamps (ethtool -T $p)"; exit 0; }
done
for cmd in ptp4l phc_ctl hwstamp_ctl; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd (package linuxptp)"; exit 1; }
done
[ -c "/dev/ptp$PHC" ] || { echo "ABORT: no /dev/ptp$PHC"; exit 1; }

SECS=${SECS:-15} MAXOFF=${MAXOFF:-200} MAXDELAY=${MAXDELAY:-5000}
T=$(mktemp -d); PIDS=
PASS=0 FAIL=0
MACA=$(cat "/sys/class/net/$A/address"); MACB=$(cat "/sys/class/net/$B/address")
BR=br_ptp
ok() { echo "PASS: $*"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

cleanup() {
	trap "" INT TERM
	# shellcheck disable=SC2086
	[ -n "$PIDS" ] && kill $PIDS 2>/dev/null
	ip netns exec ptp_a hwstamp_ctl -i "$A" -t 0 -r 0 >/dev/null 2>&1
	ip netns exec ptp_b hwstamp_ctl -i "$B" -t 0 -r 0 >/dev/null 2>&1
	hwstamp_ctl -i "$B" -t 0 -r 0 >/dev/null 2>&1
	phc_ctl -q -- "/dev/ptp$PHC" freq 0 set >/dev/null 2>&1
	ip link del $BR 2>/dev/null
	for n in a b d; do ip netns del ptp_$n 2>/dev/null; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$A" ] && [ -d "/sys/class/net/$B" ] && [ -d "/sys/class/net/${D:-$A}" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	ip link set "$A" down; ip link set "$A" address "$MACA"; ip link set "$A" up
	ip link set "$B" down; ip link set "$B" address "$MACB"; ip link set "$B" up
	for p in ${D:+"$C" "$D"} ${F:+"$E" "$F"}; do ip link set "$p" up; done
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM
# All of them have a link until 6c takes it away
for p in ${D:+"$C" "$D"} ${F:+"$E" "$F"}; do ip link set "$p" up; done
[ -z "$D" ] || need_link "$C" "$D" ${F:+"$E" "$F"}

# ---------- the clock
# the "--" goes first: musl stops looking for options at the device, and would leave it to phc_ctl as a command
clk() { phc_ctl -q -- "/dev/ptp$PHC" "$@" 2>&1; }
# <text of phc_ctl>: the time of the last "get" in ms, or the last offset of "cmp" in ns
time_ms() { awk '{for (i = 1; i < NF; i++) if ($i == "is" && $(i - 1) == "time") v = $(i + 1)} END {if (v != "") printf "%.0f", v * 1000}'; }
offs() { awk '/offset from CLOCK_REALTIME is/ {v = $NF; sub(/ns$/, "", v)} END {print v}'; }

out=$(clk set 1000 wait 1.5 get); t=$(echo "$out" | time_ms)
if [ -z "$t" ]; then bad "1. set and read the clock: $(echo "$out" | tail -1)"
elif [ "$t" -ge 1001490 ] && [ "$t" -le 1001800 ]; then ok "1. set to 1000 s, 1.5 s later it shows $t ms"
else bad "1. set to 1000 s, 1.5 s later it shows $t ms"; fi

out=$(clk set 2000 adj 5.25 get adj -3.5 get); t=$(echo "$out" | time_ms)
if [ "${t:-0}" -ge 2001750 ] && [ "${t:-0}" -le 2002000 ]; then ok "2. steps of +5.25 s and -3.5 s from 2000 s: $t ms"
else bad "2. steps of +5.25 s and -3.5 s from 2000 s: ${t:-nothing} ms, not 2001750"; fi

# <ppb>: by how many ns the clock leaves the system clock in 2 s
drift() {
	local a b
	a=$(clk set freq "$1" cmp | offs); sleep 2; b=$(clk cmp | offs)
	[ -n "$a" ] && [ -n "$b" ] && echo $((b - a))
}
d0=$(drift 0); dp=$(drift 200000); dm=$(drift -200000)
if [ -z "$d0" ] || [ -z "$dp" ] || [ -z "$dm" ]; then
	bad "3. change the frequency: phc_ctl shows no offset"
else
	# 200 ppm are 400 us in 2 s. The time between the commands counts too, so allow a third more.
	u=$((dp - d0)); v=$((dm - d0)); u1=$((u < 0 ? -u : u)); v1=$((v < 0 ? -v : v))
	txt="3. frequency +200 ppm: $((u / 1000)) us in 2 s, -200 ppm: $((v / 1000)) us, untouched: $((d0 / 1000)) us"
	if [ $((u < 0)) != $((v < 0)) ] && [ $u1 -ge 380000 ] && [ $u1 -le 530000 ] && [ $v1 -ge 380000 ] && [ $v1 -le 530000 ]; then
		ok "$txt"
	else
		bad "$txt (400 expected, in opposite directions)"
	fi
fi
if [ -n "${LONG:-}" ]; then
	a=$(clk freq 0 set cmp | offs); sleep 80; b=$(clk cmp | offs)
	d=$((b - a)); d=$((d < 0 ? -d : d))
	if [ $d -lt 20000000 ]; then ok "4. 80 s without a reader: $((d / 1000)) us off"; else bad "4. 80 s without a reader: $((d / 1000)) us off"; fi
fi
clk freq 0 set >/dev/null

# ---------- what the switch notes, straight from its registers
ptp_regs() {	# <port>: where the registers of the port are, nothing if it has none
	local n
	n=$(hw_nr "$1")
	case $n in 8|9|1[0-5]) echo $((0xe420 + (n - 8) * 0x40)) ;; 24) echo $((0xe620)) ;; 26) echo $((0xe660)) ;; esac
}
ptp_ms() {	# <registers>: time in ms of the message whose sequence number was read last
	echo $(((($(hw_r $(($1 + 44))) & 0xffff) << 16 | $(hw_r $(($1 + 40))) & 0xffff) * 1000 +
		(($(hw_r $(($1 + 36))) & 0x7ff) << 16 | $(hw_r $(($1 + 32))) & 0xffff) / 125000))
}
# <type> <flags> <sequence number> [<8 bytes correction>]: a message with 44 bytes, 54 for the peer delay, from the Ethertype on
message() {
	local l=2c z=
	case $1 in 02|03) l=36 z=" 00 00 00 00 00 00 00 00 00 00" ;; esac
	printf '88 f7 %s 02 00 %s 00 00 %s %s 00 00 00 00 3e 37 63 ff fe cf 17 0e 00 01 %02x %02x 00 00 00 00 00 00 11 22 00 00 33 44%s' \
		"$1" $l "$2" "${4:-00 00 00 00 00 00 00 00}" $(($3 >> 8)) $(($3 & 255)) "$z"
}
KINDS="00:Sync 01:Delay_Req 02:Pdelay_Req 03:Pdelay_Resp"
noted() {
	local ra rb m t f fl n=$((0x4101)) ntx= nrx= still= sa sb ta tb la=-1 lb=-1
	ra=$(ptp_regs "$A") rb=$(ptp_regs "$B")
	ip link set "$A" up; ip link set "$B" up; need_link "$A" "$B"
	hwstamp_ctl -i "$A" -t 1 -r 0 >/dev/null 2>&1; hwstamp_ctl -i "$B" -t 1 -r 0 >/dev/null 2>&1
	for f in "02 00" "00 00"; do
		fl=; [ "$f" = "02 00" ] || fl=" without the two-step flag"
		for m in $KINDS; do
			t=$((0x${m%%:*}))
			hw_w $((ra + 48)) 0x1ff; hw_w $((rb + 48)) 0x1ff
			mausezahn "$A" -q -c 1 "01:1b:19:00:00:00 02:00:00:00:5e:01 $(message "${m%%:*}" "$f" $n)" >/dev/null 2>&1
			sa=$(($(hw_r $((ra + t * 4))) & 0xffff)); ta=$(ptp_ms "$ra")
			sb=$(($(hw_r $((rb + 16 + t * 4))) & 0xffff)); tb=$(ptp_ms "$rb")
			if [ $sa != $n ]; then ntx="$ntx, ${m#*:}$fl"
			elif [ "$ta" -le $la ] || [ $la -ge 0 ] && [ $((ta - la)) -gt 5000 ]; then still="$still, ${m#*:}$fl sent"; fi
			if [ $sb != $n ]; then nrx="$nrx, ${m#*:}$fl"
			elif [ "$tb" -le $lb ] || [ $lb -ge 0 ] && [ $((tb - lb)) -gt 5000 ]; then still="$still, ${m#*:}$fl received"; fi
			la=$ta lb=$tb n=$((n + 0x101))
		done
	done
	hwstamp_ctl -i "$A" -t 0 -r 0 >/dev/null 2>&1; hwstamp_ctl -i "$B" -t 0 -r 0 >/dev/null 2>&1
	if [ -z "$ntx$nrx$still" ]; then ok "5a. the switch notes each kind of message, sent and received, with and without the two-step flag"; return; fi
	bad "5a. what the switch notes:${ntx:+ nothing about sent ${ntx#, };}${nrx:+ nothing about received ${nrx#, };}${still:+ no new time for ${still#, };}"
}
if hw_soc && [ -n "$(ptp_regs "$A")" ] && [ -n "$(ptp_regs "$B")" ] && command -v devmem >/dev/null 2>&1 && command -v mausezahn >/dev/null 2>&1; then
	noted
else
	echo "SKIP: 5a. needs RTL838x, devmem and mausezahn"
fi

# ---------- the timestamps
for x in "a $A 01" "b $B 02"; do
	# shellcheck disable=SC2086
	set -- $x
	ip netns add "ptp_$1"; ip link set "$2" down; ip link set "$2" address "02:00:00:00:5e:$3"
	# ptp4l takes its identity from the address and ignores what comes from its own, and all ports share the one of the switch
	ip link set "$2" netns "ptp_$1"
	ip netns exec "ptp_$1" sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n "ptp_$1" link set "$2" up
done
need_link "ptp_a:$A" "ptp_b:$B"

# <number> <E|P> <text> [<device suffix>]: ptp4l as server on A and client on B, eight messages of each kind per second
sync_test() {
	local mode=$2 dev=${4:-} lost who x opt
	opt="-2 -H -m -q -$mode --logSyncInterval=-3 --logMinDelayReqInterval=-3 --logMinPdelayReqInterval=-3 --logAnnounceInterval=-1"
	opt="$opt --summary_interval=-3"	# or it prints one line per second, without the sign of the offset
	opt="$opt --fault_reset_interval=-128"	# ASAP
	# shellcheck disable=SC2086
	ip netns exec ptp_a ptp4l $opt -i "$A$dev" --priority1=100 --uds_address="$T/a" --uds_ro_address="$T/ar" >"$T/server" 2>&1 & PIDS=$!
	# shellcheck disable=SC2086
	ip netns exec ptp_b ptp4l $opt -i "$B$dev" -s --uds_address="$T/b" --uds_ro_address="$T/br" >"$T/client" 2>&1 & PIDS="$PIDS $!"
	sleep "$SECS"
	for x in $PIDS; do kill -0 "$x" 2>/dev/null || { bad "$1. $3: ptp4l ended: $(cat "$T/server" "$T/client" | tail -1)"; return; }; done
	# shellcheck disable=SC2086
	kill $PIDS; wait 2>/dev/null; PIDS=
	[ -n "${KEEP:-}" ] && sed 's/^/  server: /' "$T/server" && sed 's/^/  client: /' "$T/client"
	lost=$(cat "$T/server" "$T/client" | grep -c 'polling for tx timestamp\|without timestamp')
	who=$(sed -n -e 's/.*: send \(.*\) failed$/sent \1/p' -e 's/.*missing timestamp on transmitted \(.*\)$/sent \1/p' \
		-e 's/.*: received \(.*\) without timestamp$/received \1/p' "$T/server" "$T/client" | sort | uniq -c |
		awk '{n = $1; sub(/^ *[0-9]+ /, ""); s = s (s == "" ? "" : ", ") n " x " $0} END {if (s != "") print " (" s ")"}')
	# the first values after each start are still those of an empty delay filter
	awk -v name="$1. $3" -v lost="$lost" -v who="$who" -v maxoff="$MAXOFF" -v maxdelay="$MAXDELAY" '
		BEGIN {skip = 5}
		/ to (LISTENING|UNCALIBRATED) / {skip = 5}
		/master offset/ {
			for (i = 1; i < NF; i++) { if ($i == "offset") o = $(i + 1); if ($i == "delay") d = $(i + 1) }
			if (skip) { skip--; next }
			if (++n == 1) { omin = omax = o; dmin = dmax = d }
			if (o < omin) omin = o; if (o > omax) omax = o
			if (d < dmin) dmin = d; if (d > dmax) dmax = d
		}
		END {
			if (n <= 10) {
				printf "FAIL: %s: only %d measurements, %d timestamps missing%s\n", name, n, lost, who
				exit 1
			}
			txt = sprintf("%s: %d measurements, offset %d to %d ns, delay %d to %d ns, %d timestamps missing%s",
				      name, n, omin, omax, dmin, dmax, lost, who)
			if (lost > 1 + n / 100) bad = bad "; more than one in a hundred"
			if (omin < -maxoff || omax > maxoff) bad = bad "; offset beyond " maxoff " ns"
			if (dmin <= 0 || dmax > maxdelay) bad = bad "; delay not within 1 to " maxdelay " ns"
			print (bad == "" ? "PASS: " : "FAIL: ") txt bad
			exit bad != ""
		}' "$T/client"
	if [ $? = 0 ]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); fi
}
sync_test 5 E "Sync and Delay_Req"
sync_test 6 P "Sync, Pdelay_Req and Pdelay_Resp"
if ip -n ptp_a link add link "$A" name "$A.10" type vlan id 10 2>/dev/null &&
	ip -n ptp_b link add link "$B" name "$B.10" type vlan id 10 2>/dev/null; then
	ip -n ptp_a link set "$A.10" up; ip -n ptp_b link set "$B.10" up; sleep 1
	sync_test 6b E "Sync and Delay_Req with a VLAN tag" .10
else
	echo "SKIP: 6b. no VLAN devices"
fi
ip -n ptp_a link del "$A.10" 2>/dev/null; ip -n ptp_b link del "$B.10" 2>/dev/null
if [ -n "$D" ]; then
	for p in "$C" "$D" ${F:+"$E" "$F"}; do ip link set "$p" down; done
	sleep 2
	sync_test 6c E "Sync and Delay_Req while $C $D${F:+ $E $F} have no link"
	for p in "$C" "$D" ${F:+"$E" "$F"}; do ip link set "$p" up; done
else
	echo "SKIP: 6c. needs a second loop, better a third as well"
fi

# ---------- and off again
out=
for x in "a $A" "b $B"; do
	# shellcheck disable=SC2086
	set -- $x
	r=$(ip netns exec "ptp_$1" hwstamp_ctl -i "$2" -t 0 -r 0 2>&1) || out="$out $2: $(echo "$r" | tail -1)"
	echo "$r" | tail -2 | grep -q 'rx_filter 0' || out="$out $2: still on"
done
if [ -z "$out" ]; then ok "7. timestamps turned off again"; else bad "7. timestamps turned off again:$out"; fi

# ---------- a port of a bridge: A <-> B, C <-> D, B and C in the bridge
HEAD="01:1b:19:00:00:00 02:00:00:00:5e:01 88:f7"
BODY="02 00 2c 00 00 02 00 00 00 00 00 00 00 00 00 00 00 00 00 3e 37 63 ff fe cf 17 0e 00 01 00 01 00 00 00 00 00 00 00 00 00 00 00 00"
# <text> <frames B has to get, or -> <frames D has to get>: 20 Sync, which are event messages, and 20 Follow_Up, which are not
bridged() {
	local n d b
	tcpdump -i "$B" -Q in -w "$T/capb" "ether proto 0x88f7" 2>"$T/errb" & PIDS=$!
	ip netns exec ptp_d tcpdump -i "$D" -Q in -w "$T/capd" "ether proto 0x88f7" 2>"$T/errd" & PIDS="$PIDS $!"
	for _ in $(seq 1 10); do [ "$(cat "$T/errb" "$T/errd" | grep -c listening)" = 2 ] && break; sleep 1; done
	for n in 00 08; do ip netns exec ptp_a mausezahn "$A" -q -c 20 -d 2msec "$HEAD $n $BODY" >/dev/null 2>&1; done
	sleep 1
	# shellcheck disable=SC2086
	kill $PIDS; wait 2>/dev/null; PIDS=
	b=$(tcpdump -nn -r "$T/capb" 2>/dev/null | wc -l); d=$(tcpdump -nn -r "$T/capd" 2>/dev/null | wc -l)
	: >"$T/errb"; : >"$T/errd"
	if { [ "$2" = - ] || [ "$b" = "$2" ]; } && [ "$d" = "$3" ]; then ok "$1: 40 sent, the CPU got $b, the far side of the bridge $d"
	else bad "$1: 40 sent, the CPU got $b (expected: $2), the far side of the bridge $d (expected: $3)"; fi
}
# Messages of another clock that go D -> C -> bridge -> B -> A. A switch may take one without the two-step flag for its own and
# write a time into it.
foreign() {
	local n=$((0x5101)) f m x all= got= bad= count=0
	ip netns exec ptp_a tcpdump -i "$A" -Q in -w "$T/capa" "ether proto 0x88f7" 2>"$T/erra" & PIDS=$!
	for _ in $(seq 1 10); do grep -q listening "$T/erra" && break; sleep 1; done
	for f in "02 00" "00 00"; do for m in $KINDS; do
		x=$(message "${m%%:*}" "$f" $n "00 00 00 00 12 34 00 00")
		ip netns exec ptp_d mausezahn "$D" -q -c 1 "01:1b:19:00:00:00 02:00:00:00:5e:04 $x" >/dev/null 2>&1
		x=${m#*:}:${x// /}; [ "$f" = "02 00" ] || x="${x%%:*} without the two-step flag:${x#*:}"
		all="$all$x|" n=$((n + 0x101))
	done; done
	sleep 1.5; kill "$PIDS"; wait 2>/dev/null; PIDS=
	got=$(tcpdump -nn -xx -r "$T/capa" 2>/dev/null | awk '/^[[:space:]]*0x/ {sub(/^[^:]*:/, ""); gsub(/ /, ""); z = z $0; next}
		{if (z != "") print substr(z, 25); z = ""} END {if (z != "") print substr(z, 25)}')
	while IFS=: read -r -d '|' m x; do
		if echo "$got" | grep -q "^$x"; then count=$((count + 1)); else bad="$bad, $m"; fi
	done <<<"$all"
	x=$(echo "$got" | grep -c .)
	if [ $count = 8 ] && [ "$x" = 8 ]; then ok "$1: 8 sent, 8 arrive unchanged"
	else bad "$1: 8 sent, $x arrive, $count of them unchanged${bad:+, not: ${bad#, }}"; fi
}
if [ -n "$D" ]; then
	ip -n ptp_b link set "$B" netns $$; ip netns add ptp_d; ip link set "$D" netns ptp_d
	ip netns exec ptp_d sysctl -qw net.ipv6.conf.all.disable_ipv6=1 2>/dev/null
	ip link add $BR type bridge mcast_snooping 0; ip link set $BR up
	for p in "$B" "$C"; do ip link set "$p" master $BR; ip link set "$p" up; done
	ip -n ptp_d link set "$D" up
	need_link "ptp_a:$A" "$B" "$C" "ptp_d:$D"
	bridged "8a. bridge port without timestamps (control)" - 40
	hwstamp_ctl -i "$B" -t 1 -r 9 >/dev/null 2>&1 || bad "8b. cannot turn on the timestamps of $B in a bridge"
	bridged "8b. bridge port with timestamps" 40 0
	foreign "8c. messages of another clock out of the bridge port with timestamps"
	hwstamp_ctl -i "$B" -t 0 -r 0 >/dev/null 2>&1
	bridged "8d. bridge port, timestamps off again" - 40
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ $FAIL = 0 ]
