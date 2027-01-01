#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Does "action sample" of a flower rule give psample what the port receives, one frame in n, and nobody else anything?
#
# sFlow agents read these samples. A switch makes them itself: it forwards the frame and sends the CPU a copy, which the
# driver has to tell from the frames that are meant for the CPU. A copy it takes for one of those arrives twice in the
# stack, a frame it takes for a copy is lost. Checked: the number of samples, port, rate, group, length and bytes of each,
# that the frames still arrive once and unchanged, that the stack sees no copy, two ports at once, frames that go to the
# CPU anyway (on RTL838x the copy then comes through the same queue as the frame), and that deleting a rule ends its
# samples and no others.
#
# Runs ON the switch with two cable loops: H1 <-> S1 and S2 <-> H2, the hosts in namespaces, S1 and S2 in one bridge.
# Needs socat: it reads the samples from the netlink group "packets" of psample.
#
# Usage: bash tc-sample.sh <h1> <s1> <s2> <h2>
#   NOHW=1: rules with skip_hw (reference run on veth pairs; Linux picks the frames at random)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

H1=${1:-}; S1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$H2" ]; then
	echo "Usage: $0 <h1> <s1> <s2> <h2>"
	echo "  Cable loops required: h1-s1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
for cmd in ip bridge tc awk tcpdump mausezahn socat hexdump; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$H1" "$S1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_tcs
M1=02:00:00:00:5a:01	# behind S1
M2=02:00:00:00:5a:02	# behind S2
ALL=ff:ff:ff:ff:ff:ff
SKIP=skip_sw; [ -n "${NOHW:-}" ] && SKIP=skip_hw
T=$(mktemp -d); PIDS=
ID=1000	# the UDP source port tells the frames apart
AGAIN=0
: >"$T/expect"

cleanup() {
	trap "" INT TERM
	# shellcheck disable=SC2086
	[ -n "$PIDS" ] && kill $PIDS 2>/dev/null
	for p in "$S1" "$S2"; do tc qdisc del dev "$p" clsact 2>/dev/null; done
	for n in 1 2; do ip netns del tcs_$n 2>/dev/null; done
	netns_wait "$H1" "$H2"
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null; ip link del ${BR}x 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

# <1|2> <rate> [<trunc>]: sample what S1 or S2 receives, for group 71 or 72
rule() {
	local dev=$S1
	[ "$1" = 2 ] && dev=$S2
	tc filter del dev "$dev" ingress pref 1 2>/dev/null
	# shellcheck disable=SC2086
	tc filter add dev "$dev" ingress pref 1 protocol all flower $SKIP action sample rate "$2" group "7$1" ${3:+trunc $3} 2>"$T/err"
}
need_rule() { rule "$@" || { echo "ABORT: rule refused: $(grep -v '^We have an error' "$T/err" | head -1)"; exit 1; }; }
unrule() { tc filter del dev "$1" ingress pref 1 || { echo "ABORT: cannot delete the rule on $1"; exit 1; }; }

# <name> <1|2> <frames> <destination> <samples at least> <at most> <rate> [<trunc>]: send out of H1 or H2.
# "tagged" as the destination: to the other host, in VLAN 100
try() {
	local first=$((ID + 1)) dst=$4 stack=0 far=1 i sum hex
	ID=$((ID + $3))
	# what the switch forwards does not pass the CPU, except for broadcasts, which the bridge wants too
	[ -n "${NOHW:-}" ] || [ "$dst" = $ALL ] && stack=1
	[ "$dst" = "$BMAC" ] && stack=1 far=0
	if [ "$dst" = tagged ]; then
		for i in $(seq $first $ID); do
			sum=$((0x4500 + 0xc8 + 0x4011 + 0xc000 + 0x0201 + 0xc000 + 0x0202))
			sum=$(((sum & 0xffff) + (sum >> 16)))
			hex=${M2//:/}02000000ff01810000640800450000c8000000004011$(printf %04x $((sum ^ 0xffff)))
			hex=${hex}c0000201c0000202$(printf %04x "$i")1e6100b40000$(printf "%0344d" 0)
			colons "$hex"
			ip netns exec tcs_1 mausezahn "$H1" -q -c 1 "$HEX" >/dev/null 2>&1 ||
				{ echo "ABORT: mausezahn failed"; exit 1; }
		done
	else
		local dev=$H1 pace=
		[ "$2" = 2 ] && dev=$H2
		[ "$stack" = 1 ] || [ "$7" = 1 ] && pace="-d 1msec"
		# shellcheck disable=SC2086
		ip netns exec "tcs_$2" mausezahn "$dev" -q -c 1 $pace -a "02:00:00:00:ff:0$2" -b "$dst" -A 192.0.2.1 -B 192.0.2.2 \
			-t udp "sp=$first-$ID,dp=7777" -p 200 >/dev/null 2>&1 || { echo "ABORT: mausezahn failed"; exit 1; }
	fi
	# Wait until captures stop growing for 0.2 s (up to 2 s) before the rule changes
	local was= cur quiet=0
	sleep 0.15
	for _ in $(seq 1 18); do
		cur=$(ls -ln "$T"/[hs][12] "$T/psample" 2>/dev/null)
		[ "$cur" = "$was" ] && quiet=$((quiet + 1)) || quiet=0
		[ "$quiet" -ge 2 ] && break
		was=$cur; sleep 0.1
	done
	echo "$1;$2;$first;$ID;$stack;$5;$6;$7;${8:-0};$far" >>"$T/expect"
}

echo "# tc-sample on $H1-$S1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
# asks for the module too, if there is one
A=x00000000000000000000	# any netlink address: padding, port ID, groups
hex() { printf '%s' "$1" | hexdump -ve '1/1 "%02x"'; }
host() {	# <2|4> <number>: hex digits in the byte order of this machine
	local h
	printf -v h "%0$(($1 * 2))x" "$2"
	if [ "$(printf '\1\0' | hexdump -ve '1/2 "%u"')" = 1 ]; then
		if [ "$1" = 2 ]; then h=${h:2:2}${h:0:2}; else h=${h:6:2}${h:4:2}${h:2:2}${h:0:2}; fi
	fi
	echo "$h"
}
# <family> <group>: the number of a generic netlink group. genl of iproute2 6.x prints pointers instead on MIPS
group() {
	local name m r id
	name=$(hex "$1")00
	while [ $((${#name} % 8)) != 0 ]; do name=${name}00; done
	m=$(host 2 16)$(host 2 1)$(host 4 1)$(host 4 0)03010000$(host 2 $((5 + ${#1})))$(host 2 2)$name	# CTRL_CMD_GETFAMILY
	m=$(host 4 $((${#m} / 2 + 4)))$m
	# shellcheck disable=SC2059
	r=$(printf "$(printf '%s' "$m" | sed 's/../\\x&/g')" | socat -t 1 -b 65536 - "SOCKET-DATAGRAM:16:3:16:$A,bind=$A" 2>/dev/null | hexdump -ve '1/1 "%02x"')
	m=$(host 2 $((5 + ${#2})))$(host 2 1)$(hex "$2")00	# the name follows the number
	id=${r%%"$m"*}
	[ "$id" != "$r" ] || return 1
	id=${id: -8}
	echo $((0x$(host 4 $((0x$id)))))
}
GRP=$(group psample packets) || { echo "SKIP: no psample (kmod-sched-act-sample)"; exit 0; }

for x in "1 $H1" "2 $H2"; do
	n=${x%% *}; d=${x#* }
	ip netns add tcs_$n; ip link set "$d" netns tcs_$n
	ip netns exec tcs_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n tcs_$n link set "$d" up
done
ip link add $BR type bridge mcast_snooping 0; ip link set $BR up
for p in "$S1" "$S2"; do
	ip link set "$p" master $BR; ip link set "$p" up
	tc qdisc add dev "$p" clsact || { echo "ABORT: no clsact (kmod-sched-core)"; exit 1; }
done
BMAC=$(cat /sys/class/net/$BR/address)
bridge fdb replace $M1 dev "$S1" master static
bridge fdb replace $M2 dev "$S2" master static
need_link "$S1" "$S2" "tcs_1:$H1" "tcs_2:$H2"
rule 1 1 || { echo "SKIP: the driver does not sample: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"; exit 0; }
unrule "$S1"

# AF_NETLINK, SOCK_RAW, NETLINK_GENERIC; SOL_NETLINK, NETLINK_ADD_MEMBERSHIP
socat -d -d -u -b 65536 "SOCKET-DATAGRAM:16:3:16:$A,bind=$A,setsockopt-int=270:1:$GRP" "CREATE:$T/psample" 2>"$T/socat" &
SOCAT=$!; TDS=
for x in "h1 $H1" "h2 $H2"; do
	ip netns exec "tcs_${x:1:1}" tcpdump -U -i "${x#* }" -Q in -s 400 -w "$T/${x%% *}" 2>"$T/${x%% *}.err" & TDS="$TDS $!"
done
for x in "s1 $S1" "s2 $S2"; do
	tcpdump -U -i "${x#* }" -Q in -s 400 -w "$T/${x%% *}" 2>"$T/${x%% *}.err" & TDS="$TDS $!"
done
PIDS="$SOCAT $TDS"
for _ in $(seq 1 150); do
	ready=$(cat "$T"/[hs][12].err | grep -c listening)
	grep -q "starting data transfer" "$T/socat" && [ "$ready" = 4 ] && break
	sleep 0.1
done
grep -q "starting data transfer" "$T/socat" || { echo "ABORT: socat does not read psample: $(tail -1 "$T/socat")"; exit 1; }
[ "$ready" = 4 ] || { echo "ABORT: no capture: $(cat "$T"/[hs][12].err | head -1)"; exit 1; }

try "0. no rule (control)" 1 100 $M2 0 0 0
need_rule 1 1
try "1. every frame" 1 300 $M2 300 300 1
try "2a. every frame, broadcast, for the CPU as well" 1 100 $ALL 100 100 1
try "2b. every frame, to the switch itself" 1 100 "$BMAC" 100 100 1
try "3. every frame, with a VLAN tag" 1 3 tagged 3 3 1
need_rule 1 1 64
try "4. every frame, the first 64 bytes" 1 100 $M2 100 100 1 64
# n frames at rate r: n/r samples, and Linux strays from that by its square root. Five times that is allowed.
need_rule 1 50
try "5. one frame in 50" 1 5000 $M2 50 150 50
need_rule 1 10
try "5b. one frame in 10, broadcast" 1 500 $ALL 17 83 10
need_rule 2 10
try "6a. two ports, one frame in 10, the first" 1 500 $M2 17 83 10
try "6b. two ports, one frame in 10, the second" 2 500 $M1 17 83 10
unrule "$S1"
try "7a. the first rule deleted" 1 500 $M2 0 0 0
try "7b. the second one goes on" 2 500 $M1 17 83 10
unrule "$S2"
try "8. both deleted" 2 100 $M1 0 0 0

# A mirror to a device that is not a port of the switch goes to the CPU as well, as the samples do
ip link add ${BR}x type bridge; ip link set ${BR}x up	# without ports: it swallows what it gets
need_rule 1 1
if tc filter add dev "$S2" ingress pref 2 protocol all matchall action mirred egress mirror dev ${BR}x 2>"$T/err"; then
	tc filter del dev "$S2" ingress pref 2
	try "9a. a mirror to the CPU added and deleted: no copy" 2 100 $M1 0 0 0
	try "9b. and the samples of the other port go on" 1 100 $M2 100 100 1
	tc filter add dev "$S2" ingress pref 2 protocol all matchall action mirred egress mirror dev ${BR}x 2>"$T/err" ||
		{ printf "FAIL: %-47s  %s\n" "9c. the mirror cannot be added again" "$(grep -v '^We have an error' "$T/err" | head -1)"; AGAIN=1; }
	tc filter del dev "$S2" ingress pref 2 2>/dev/null
else
	echo "NOTE: 9. no mirror to ${BR}x: $(grep -v '^We have an error' "$T/err" | head -1 | cut -c1-90)"
fi
unrule "$S1"

cap_end -w "$TDS" "$T/h1.err" "$T/h2.err" "$T/s1.err" "$T/s2.err"
kill "$SOCAT" 2>/dev/null; wait "$SOCAT" 2>/dev/null; PIDS=
for x in h1 h2 s1 s2; do
	tcpdump -nn -xx -r "$T/$x" 2>/dev/null | awk '
		/^[ \t]+0x/ { sub(/^[ \t]+0x[0-9a-f]+:/, ""); gsub(/[ \t]/, ""); h = h $0; next }
		{ if (h != "") print h; h = "" }
		END { if (h != "") print h }' >"$T/$x.hex"
	rm -f "$T/$x"	# /tmp is memory on the switch, and awk needs some below
done
hexdump -v -e '32/1 "%02x" "\n"' "$T/psample" | tr -d ' ' >"$T/psample.hex"; rm -f "$T/psample"

awk -F';' -v t="$T" -v fail="$AGAIN" -v if1="$(cat "/sys/class/net/$S1/ifindex")" -v if2="$(cat "/sys/class/net/$S2/ifindex")" '
	function hex(s,  i, v, n) {
		n = length(s); v = 0
		for (i = 1; i + 1 <= n; i += 2) v = v * 256 + hbyte[substr(s, i, 2)]
		if (i == n) v = v * 16 + hnib[substr(s, i, 1)]
		return v + 0
	}
	function host(s,  i, r) {	# a number in the byte order of the CPU
		if (!little) return hex(s)
		for (i = length(s) - 1; i > 0; i -= 2) r = r substr(s, i, 2)
		return hex(r)
	}
	# the number of a frame of this test, or 0; F is the frame without its VLAN tag
	function frame(h) {
		if (substr(h, 25, 4) == "8100") h = substr(h, 1, 24) substr(h, 33)
		F = h
		return substr(h, 25, 4) substr(h, 47, 2) substr(h, 73, 4) == "0800111e61" ? hex(substr(h, 69, 4)) : 0
	}
	function message(m,  p, len, type, v, a, id) {
		if (substr(m, 33, 2) != "00") return	# PSAMPLE_CMD_SAMPLE
		for (p = 41; p + 8 <= length(m); p += int((len + 3) / 4) * 8) {
			len = host(substr(m, p, 4)); type = host(substr(m, p + 4, 4))
			if (len < 4) break
			a[type] = substr(m, p + 8, len * 2 - 8)
		}
		id = frame(a[6]); if (!id) return
		samples[id]++; data[id] = a[6]
		iif[id] = host(a[0]); size[id] = host(a[2]); group[id] = host(a[3]); rate[id] = host(a[5])
	}
	function say(s) { if (!(s in said)) { said[s] = 1; bad = bad "; " s } }
	BEGIN {
		hc = "0123456789abcdef"
		for (i = 0; i < 16; i++) {
			c1 = substr(hc, i + 1, 1); hnib[c1] = i
			for (j = 0; j < 16; j++) hbyte[c1 substr(hc, j + 1, 1)] = i * 16 + j
		}
		while ((getline line < (t "/psample.hex")) > 0) {
			buf = buf line
			while (length(buf) >= 40) {
				little = substr(buf, 5, 4) == "0000"
				len = host(substr(buf, 1, 8)) * 2
				if (len < 40) { print "ABORT: no netlink message in what socat wrote"; ended = 1; exit 1 }
				if (length(buf) < len) break
				message(substr(buf, 1, len))
				buf = substr(buf, len + 1)
			}
		}
		n = split("h1 h2 s1 s2", caps, " ")
		for (i = 1; i <= n; i++)
			while ((getline line < (t "/" caps[i] ".hex")) > 0)
				if (id = frame(line)) {
					seen[caps[i], id]++
					if (id in samples) bytes[caps[i], id] = F
				}
	}
	{
		name = $1; far = "h" (3 - $2); near = "s" $2; bad = ""; total = lost = more = 0; split("", said)
		for (id = $3; id <= $4; id++) {
			g = seen[far, id] + 0
			if (!g && $10) lost++
			if (g > $10) more++
			if (seen[near, id] + 0 != $5) say("the stack saw a frame " (seen[near, id] + 0) " times, not " $5)
			if (!samples[id]) continue
			total += samples[id]
			if (samples[id] > 1) say("a frame sampled " samples[id] " times")
			if (iif[id] != ($2 == 1 ? if1 : if2)) say("interface " iif[id])
			if (group[id] != 70 + $2) say("group " group[id])
			if (rate[id] != $8) say("rate " rate[id])
			ref = $10 ? far : near
			if (!seen[ref, id]) continue
			whole = bytes[ref, id]; want = $9 && $9 * 2 < length(whole) ? substr(whole, 1, $9 * 2) : whole
			if (size[id] != length(whole) / 2) say("size " size[id] " of " (length(whole) / 2))
			if (length(data[id]) != length(want)) say((length(data[id]) / 2) " bytes instead of " (length(want) / 2))
			else if (data[id] != want) say("other bytes than the frame")
		}
		frames = $4 - $3 + 1
		if (lost) say(lost " frames lost")
		if (more) say(more " frames " ($10 ? "more than once" : "at the other host"))
		if (total < $6 || total > $7) say("expected " ($6 == $7 ? $6 : $6 " to " $7) " samples")
		if (bad == "") pass++; else fail++
		printf "%s: %-47s  %4d frames, %3d samples%s\n", bad == "" ? "PASS" : "FAIL", name, frames, total, bad
	}
	END {
		if (ended) exit 1
		printf "SUMMARY: PASS=%d FAIL=%d\n", pass, fail
		exit fail > 0
	}' "$T/expect"
