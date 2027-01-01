# SPDX-License-Identifier: GPL-2.0-only
# shellcheck shell=bash
# Shared by the tests, not a test itself: . "$(dirname "$0")/lib.sh"

# busybox may be built with a sleep that takes whole seconds only: wait on a pipe nobody writes to
if ! sleep 0.01 2>/dev/null; then
	exec {NAP}<> <(:)
	sleep() { case $1 in *.*) read -rt "$1" -u "$NAP" || : ;; *) command sleep "$@" ;; esac; }
fi

# linked [<namespace>:]<port> ...: 0 once all of them have had a link steady, 1 if that takes too long.
# Name both ends of each cable. The kernel looks at a PHY once per second: until then a switch port still shows the link it
# had before its far end went down or into a namespace, and a test that believes it loses its first frames.
linked() {
	local e l u up= hold=150 end=
	while :; do
		l=1
		for e in "$@"; do	# those of this namespace first, they cost no process
			case $e in *:*) continue ;; esac
			l=0; { read -r l <"/sys/class/net/$e/carrier"; } 2>/dev/null
			[ "$l" = 1 ] || break
		done
		[ "$l" = 1 ] && for e in "$@"; do
			case $e in *:*) ;; *) continue ;; esac
			l=$(ip netns exec "${e%%:*}" cat "/sys/class/net/${e#*:}/carrier" 2>/dev/null)
			[ "$l" = 1 ] || break
		done
		read -r u _ </proc/uptime; u=$((10#${u/./}))	# in 1/100 s: how long a round takes depends on the CPU
		end=${end:-$((u + 4500))}
		if [ "$l" = 1 ]; then
			up=${up:-$u}
			[ $((u - up)) -ge $hold ] && return 0
		else
			up=; hold=50
		fi
		[ $u -ge $end ] && return 1
		sleep 0.25
	done
}
# The same, or the test ends here
need_link() { linked "$@" || { echo "ABORT: no link on one of: $*"; exit 1; }; }

# cap_wait <errfile> [pattern]: 0 once tcpdump prints "listening" (or pattern), 1 after 15 s
cap_wait() {
	local pat=${2:-listening} l
	pat=${pat//\\|/|}
	for _ in {1..300}; do
		l=(); { mapfile -t l <"$1"; } 2>/dev/null
		[[ ${l[*]} =~ $pat ]] && return 0
		sleep 0.05
	done
	return 1
}
# The same, or the test ends here: need_cap <errfile> [<where>]
need_cap() { cap_wait "$1" || { echo "ABORT: no capture${2:+ $2}: $(head -1 "$1")"; exit 1; }; }

# cap_end [-w] "<pid> ..." <errfile> ...: ends captures, whose error files come in the same order. The test ends here if one of them had
# stopped before, as its port was gone or tcpdump dead: "nothing arrived" would prove nothing. What the kernel dropped is a NOTE. As text
# (-l) tcpdump writes what it has within 0.1 s, into a file (-w) only after 1 s, and it loses what it still holds
cap_end() {
	local hold=0.3 pids p n why l
	[ "$1" = -w ] && { hold=1.5; shift; }
	pids=$1; shift; sleep $hold
	for p in $pids; do
		why=
		kill "$p" 2>/dev/null || why="it is gone"
		wait "$p" 2>/dev/null
		for _ in {1..20}; do	# in a subshell it is no child of ours, and wait returns before its last words
			l=(); mapfile -t l <"$1"
			[[ ${l[*]} =~ captured|pcap_loop|"not up" ]] && break
			sleep 0.05
		done
		shift
		[[ ${l[*]} != *"not up"* ]] || continue	# it never was a capture, and the test knows
		[[ ${l[*]} == *captured* ]] || why=${why:-it is gone}
		for n in "${l[@]}"; do [[ $n != *pcap_loop* ]] || { why=$n; break; }; done
		[ -z "$why" ] || { echo "ABORT: a capture did not last until its end: $why"; exit 1; }
		for n in "${l[@]}"; do
			[[ ! $n =~ ^([1-9][0-9]*)\ packets?\ dropped\ by\ kernel ]] || echo "NOTE: a capture has missed ${BASH_REMATCH[1]} frames, the CPU was too slow"
		done
	done
}

# colons <hex digits>: HEX is the same with a colon between the bytes, as mausezahn wants them. sed takes a slow switch 40 ms, so that is
# for long frames only. Since bash 5.2 "&" is what was matched, an older one leaves it as it is
colons() {
	HEX="&"
	[ ${#1} -gt 1024 ] || HEX=${1//??/&:}
	[[ $HEX != *"&"* ]] || HEX=$(sed 's/../&:/g' <<<"$1")
	HEX=${HEX%:}
}

# netns_wait <port> ...: wait until ports return to this namespace after deleting theirs
netns_wait() {
	local p ok
	for _ in $(seq 1 100); do
		ok=1
		for p in "$@"; do [ -d "/sys/class/net/$p" ] || { ok=0; break; }; done
		[ "$ok" = 1 ] && { sleep 0.2; return 0; }
		sleep 0.1
	done
	return 1
}

# bond_ready [<ns>:]<bond> ...: 0 once every bond shows at least one member up and none down or going (miimon 100)
bond_ready() {
	local b ns d ok
	for _ in $(seq 1 30); do
		ok=1
		for b in "$@"; do
			case $b in
			*:*) ns=${b%%:*}; d="/proc/net/bonding/${b#*:}"
				! ip netns exec "$ns" grep -qE "MII Status: (down|going)" "$d" 2>/dev/null &&
					ip netns exec "$ns" grep -q "MII Status: up" "$d" 2>/dev/null || { ok=0; break; } ;;
			*) d="/proc/net/bonding/$b"
				! grep -qE "MII Status: (down|going)" "$d" 2>/dev/null &&
					grep -q "MII Status: up" "$d" 2>/dev/null || { ok=0; break; } ;;
			esac
		done
		[ "$ok" = 1 ] && { sleep 0.2; return 0; }
		sleep 0.1
	done
	return 1
}

# route_flag <-4|-6> <prefix>: what the driver says about the route: rt_offload, rt_offload_failed, rt_trap or nothing. route_flags:
# all lines, for a prefix with more than one route
route_flags() { ip "$1" route show "$2" 2>/dev/null | grep -oE "rt_(offload_failed|offload|trap)"; }
route_flag() { route_flags "$1" "$2" | head -1; }

# route_wait <-4|-6> <prefix> [<pattern>] [<seconds>]: 0 once the flag is the pattern (default rt_offload), 1 after 3 s, 0 under NOHW.
# A driver may flag a route rt_trap first and rt_offload once it knows the gateway: wait for either only where the CPU may keep it
route_wait() {
	[ -n "${NOHW:-}" ] && return 0
	for _ in $(seq 1 $((${4:-3} * 5))); do
		route_flags "$1" "$2" | grep -qxE "${3:-rt_offload}" && { sleep 0.3; return 0; }	# the entry may be written after the flag
		sleep 0.2
	done
	return 1
}
# The same for a test that is about routes in the switch: it ends here if the driver leaves this one to the CPU
need_offload() {	# <-4|-6> <prefix> [<seconds>]
	route_wait "$1" "$2" rt_offload "${3:-10}" && return
	[ -n "$(route_flag "$1" "$2")" ] || { echo "SKIP: the driver offloads no routes (NOHW=1 tests the forwarding by the CPU)"; exit 0; }
	printf "FAIL: %s  %s\n" "0. the route is not offloaded" "$(route_flag "$1" "$2")"
	exit 1
}

# cpu_calm <device> ...: until the CPU has sent nothing through them for 1 s, 10 s at most. A device that has just come up reports its
# groups, and a test that counts what the CPU sends would take that for routed frames
cpu_calm() {
	local now was= d
	for _ in $(seq 1 10); do
		now=
		for d in "$@"; do now="$now $(cat "/sys/class/net/$d/statistics/tx_packets")"; done
		[ "$now" = "$was" ] && return 0
		was=$now; sleep 1
	done
	return 1
}

# link_save <port> ...: remember autonegotiation and flow control, for link_restore <port> ... in the cleanup.
# A test that leaves flow control off changes what the next one measures. Until somebody sets it, a port offers flow control
# while "ethtool -a" shows rx and tx off, and writing those back ends the offer: with autoneg take them from what it offers.
declare -A ANEG PAUSE
link_save() {
	local p
	for p in "$@"; do
		ANEG[$p]=$(ethtool "$p" 2>/dev/null | awk '/Auto-negotiation:/ {print $2}')
		PAUSE[$p]=$({ ethtool "$p"; ethtool -a "$p"; } 2>/dev/null | awk '
			/Advertised pause frame use:/ {o = $0; sub(/.*: */, "", o)}
			/^Autonegotiate:/ {a = $2} /^RX:/ {r = $2} /^TX:/ {t = $2}
			END {
				if (a == "on" && o != "") {
					r = o ~ /^Symmetric/ ? "on" : "off"
					t = o == "Symmetric" || o == "Transmit-only" ? "on" : "off"
				}
				if (a r t != "") print "autoneg", a, "rx", r, "tx", t
			}')
	done
}
link_restore() {
	local p
	for p in "$@"; do
		[ "${ANEG[$p]:-}" = on ] && ethtool -s "$p" autoneg on 2>/dev/null
		# shellcheck disable=SC2086
		[ -n "${PAUSE[$p]:-}" ] && ethtool -A "$p" ${PAUSE[$p]} 2>/dev/null
	done
	return 0
}

# --- The packet generator of RTL838x: one stream at wire rate, where the CPU manages about 1250 frames/s.
# It has addresses, a VLAN tag, a length and a fill (0xce6c bits 10:9: 0 random, 1 the byte in bits 8:1, 2 counting up), but no
# IP header, and all its ports send the same. It counts the frames itself, so it ends even if nobody is left to stop it. The
# other families have one too, with other registers: not done yet.
#   hw_ready <port> ...            0 if it is there and unused, else HW_WHY says why not. These are the only ports it will use
#   hw_sink <bridge> <port> <mac>  a bridge for a far end in which the switch drops the frames for <mac>, or the CPU gets them all
#   hw_send ...                    see there; it starts, and the shell goes on
#   hw_route ...                   the same with IPv6 packets for the CPU to route
#   hw_wait / hw_hold / hw_stop    until all are out / some seconds while it sends / now
#   hw_rx, hw_tx <port>            unicast frames so far, read from the port: sysfs may be 3 s behind
#   hw_heal                        after a stream, before a case that needs every port to send: the buffer has to be empty
#   hw_end                         belongs into the cleanup of the test, before the ports go
HW_MAX=20000000	# frames for one start, 13 s of the smallest
HW_PORTS=; HW_OLD=; HW_TRIED=; HW_WHY=; HW_FROM=; HW_N=0; HW_X=0; HW_CPU=
declare -A HW_NR
hw_r() { devmem $((0x1b000000 + $1)) 32; }
hw_w() { devmem $((0x1b000000 + $1)) 32 "$2"; }
hw_now() { local u; read -r u _ </proc/uptime; echo $((10#${u/./})); }	# in 1/100 s
hw_nr() { sed -n 's/^p\([0-9]*\)$/\1/p' "/sys/class/net/$1/phys_port_name" 2>/dev/null; }
hw_soc() { grep -q 'RTL83[38][0-2]' /proc/cpuinfo; }
hw_rx() { echo $(($(hw_r $((0x1214 + (HW_NR[$1] << 8)))))); }
hw_tx() { echo $(($(hw_r $((0x1220 + (HW_NR[$1] << 8)))))); }
hw_cpu() { cat "$HW_CPU" 2>/dev/null || echo 0; }
hw_wire() {	# <port> <bytes>: frames per second that fit on its cable
	echo $(($(cat "/sys/class/net/$1/speed") * 125000 / ($2 + 20)))
}
hw_ready() {
	local p n i
	HW_PORTS=; HW_WHY=
	hw_soc || { HW_WHY="only RTL838x has a packet generator we know"; return 1; }
	command -v devmem >/dev/null 2>&1 || { HW_WHY="no devmem"; return 1; }
	[ $(($(hw_r 0xce60) | $(hw_r 0xce64))) = 0 ] || { HW_WHY="the packet generator is in use"; return 1; }
	for p in "$@"; do
		n=$(hw_nr "$p"); [ -n "$n" ] && [ "$n" -lt 28 ] || { HW_WHY="$p is no port of the switch"; return 1; }
		HW_NR[$p]=$n
	done
	i=$(cat "/sys/class/net/$1/iflink")
	for p in /sys/class/net/*/ifindex; do [ "$(cat "$p")" = "$i" ] && HW_CPU=${p%/ifindex}/statistics/rx_packets; done
	[ -r "$HW_CPU" ] || { HW_WHY="no conduit found"; return 1; }
	[ -n "$HW_OLD" ] || for n in 0xce6c 0xce70 0xce74 0xce78 0xce7c 0xce80 0xce84 0xce88; do HW_OLD="$HW_OLD $n=$(hw_r $n)"; done
	HW_PORTS=$*
}
hw_sink() {
	ip link add "$1" type bridge vlan_filtering 0 mcast_snooping 0 && ip link set "$2" master "$1" && ip link set "$1" up &&
		bridge fdb replace "$3" dev "$2" master static
}
# The ports may only change while there is no command, or the new one goes on with the old. Never use the stop command (9): after it
# the next start ignores its count and goes on for ever. Taking the start back and the ports out stops it as well
hw_stop() { hw_w 0xce60 1; hw_w 0xce64 0; hw_w 0xce60 0; }
# Now and then a port takes frames and sends none after the generator ran. Resetting the queues of the switch helps
hw_heal() { hw_w 0x3c 4; sleep 0.1; }
hw_end() {
	local r
	[ -n "$HW_OLD" ] || return 0
	hw_stop
	for r in $HW_OLD; do hw_w "${r%=*}" "${r#*=}"; done
	[ "$HW_N" = 0 ] || { sleep 0.2; hw_heal; HW_N=0; }
	HW_PORTS=; HW_OLD=
}
hw_go() {	# <ports as bits> <frames>
	hw_w 0xce60 1; hw_w 0xce64 0; hw_w 0xce70 "$2"
	[ $(($(hw_r 0xce70))) = "$2" ] || { HW_WHY="the chip does not take the count"; return 1; }	# 0 would never end
	HW_N=$2; HW_X=$(hw_tx "$HW_FROM")
	hw_w 0xce64 "$1"; hw_w 0xce60 5
}
# hw_send "<port> ..." <destination> <source> <bytes with FCS> <frames> [<vid> <pcp>]: each of the ports sends that many.
# 1 if it does not, with HW_WHY. The first time 200 frames go ahead: if they reach the CPU, so would the rest, and it would stand still
hw_send() {
	local d=${2//:/} s=${3//:/} m=0 p c k="$1 $2 ${6:-}"
	[ -n "$HW_PORTS" ] || { HW_WHY="hw_ready was not called"; return 1; }
	for p in $1; do
		case " $HW_PORTS " in *" $p "*) m=$((m | 1 << HW_NR[$p])) ;; *) HW_WHY="$p was not given to hw_ready"; return 1 ;; esac
	done
	[ $m != 0 ] && [ "$5" -ge 1 ] && [ "$5" -le $HW_MAX ] && [ "$4" -ge 64 ] && [ "$4" -le 1518 ] && [ $((0x${d:0:2} & 1)) = 0 ] ||
		{ HW_WHY="hw_send $*: not possible"; return 1; }
	hw_stop; HW_FROM=${1%% *}
	hw_w 0xce6c $(((${6:-0} != 0) << 11 | 0xa5 << 1)); hw_w 0xce84 $((0x8100 << 16 | ${7:-0} << 13 | ${6:-0}))
	hw_w 0xce74 "0x${d:0:8}"; hw_w 0xce78 "0x${d:8:4}${s:0:4}"; hw_w 0xce7c "0x${s:4:8}"; hw_w 0xce88 $(($4 << 14 | $4))
	case "$HW_TRIED" in *"[$k]"*) ;; *)
		c=$(hw_cpu); hw_go $m 200 && hw_wait 2 || return 1
		sleep 0.5
		[ $(($(hw_cpu) - c)) -lt 100 ] || { HW_WHY="these frames reach the CPU"; return 1; }
		HW_TRIED="$HW_TRIED[$k]" ;;
	esac
	hw_go $m "$5"
}
# hw_route <port> <MAC address of the router> <packets>: IPv6 packets from and to $HW_IP6, hop limit 2. What the generator takes for a
# VLAN tag is the EtherType and the first two bytes of the header, and the fill byte 2 makes the rest, the length too (0x0202).
# IPv6 has no checksum there. They all go to the CPU, so hw_wait is not for them; hw_stop ends it early
HW_IP6=202:202:202:202:202:202:202:202
HW_IP6_LEN=572	# bytes with FCS
hw_route() {
	local d=${2//:/}
	case " $HW_PORTS " in *" $1 "*) ;; *) HW_WHY="$1 was not given to hw_ready"; return 1 ;; esac
	[ "$3" -ge 1 ] && [ "$3" -le $HW_MAX ] || { HW_WHY="hw_route $*: not possible"; return 1; }
	hw_stop; HW_FROM=$1
	hw_w 0xce6c $((1 << 11 | 1 << 9 | 2 << 1)); hw_w 0xce84 0x86dd6000
	hw_w 0xce74 "0x${d:0:8}"; hw_w 0xce78 "0x${d:8:4}0200"; hw_w 0xce7c 0x0000cf01; hw_w 0xce88 $((HW_IP6_LEN << 14 | HW_IP6_LEN))
	hw_go $((1 << HW_NR[$1])) "$3"
}
hw_wait() {	# [<seconds>]: 0 once the first port has sent them all, 1 when that takes longer or the CPU gets them. It has stopped then
	local c e r=1
	c=$(hw_cpu); e=$(($(hw_now) + ${1:-15} * 100))
	while :; do
		[ $((($(hw_tx "$HW_FROM") - HW_X) & 0xffffffff)) -lt "$HW_N" ] || { r=0; break; }
		[ $(($(hw_cpu) - c)) -lt 5000 ] || { HW_WHY="the frames reach the CPU"; break; }
		[ "$(hw_now)" -lt $e ] || { HW_WHY="it did not send them all"; break; }
	done
	hw_stop
	return $r
}
hw_hold() {	# <seconds>: 1, and it has stopped, if the frames reach the CPU
	local c
	c=$(hw_cpu)
	for _ in $(seq 1 $(($1 * 2))); do
		sleep 0.5
		[ $(($(hw_cpu) - c)) -lt 5000 ] || { hw_stop; HW_WHY="the frames reach the CPU"; return 1; }
	done
}
