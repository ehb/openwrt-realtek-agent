#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Runs the tests of this directory one after the other on the switch and prints one table.
#
# Usage: bash run-all.sh [-p] [-o <dir>] [-b <dir>] [-l <seconds>] [-s] [-t "<test> ..."] [-r] [-f <free port>] <r1> <p1> [<r2> <p2> [<r3> <p3>]]
#   <r> <p>   the two ends of a cable loop; one to three loops. Tests that need more are skipped.
#   -p        prepare the switch until the next reboot: stop the firewall, take the ports out of their bridges
#   -f <port> one more switch port, for the cases that need another bridge port; no cable needed (default: <r3>)
#   -t        only these tests (names without .sh, or patterns: "l3-* tc-rate")
#   -o        where the logs go (default /tmp/realtek-tests)
#   -r        go on with the run whose logs are in -o, after a Ctrl-C, a reboot, or with changed tests: what was ok there is
#             not run again, unless the test, lib.sh or the ports have changed. After a reboot copy <dir>/results back first
#   -b <dir>  the logs of an earlier run, say without your patch: list every case and every single check that changed
#   -l        time limit for one test (default 900)
#   -s        a skipped test counts as a failure: for a platform where everything is known to run
#
# Copy the whole directory to the switch and start this right after a cold boot: the first test wants VLAN table
# entries that nothing has written yet. The firewall has to be stopped and the ports outside any bridge; -p does both
# without touching the configuration, so a reboot brings them back. A port that carries this ssh session is refused.
#
# Columns: PASS, FAIL, SKIP and NOTE are the lines a test printed. "kernel" counts warnings, oopses and the like in
# the kernel log while it ran ("?": the start is overwritten, the rest is clean). "left" is what it did not put back:
# port MAC addresses, masters, network devices, namespaces, policy rules, addresses, qdiscs, forwarding. Result: ok,
# FAIL (a case failed), ABORT (the test could not run or gave no verdict), TIME (limit), KERNEL, LEFT, or SKIP.
# Exit code: 0 if the table holds only ok and SKIP, and ok at least once; 1 if a test failed or aborted, or was skipped
# with -s; 3 if nothing failed because every test was skipped. <dir>/DONE holds it with the time once run-all has ended,
# also after an abort or Ctrl-C; no DONE and no run-all running means the switch went down while a test ran.
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

OUT=/tmp/realtek-tests; ONLY=; FREE=; BASE=; LIMIT=900; ALL=; PREP=; GOON=
while getopts "o:b:l:t:f:spr" o; do
	case $o in
	p) PREP=1 ;;
	r) GOON=1 ;;
	o) OUT=$OPTARG ;;
	b) BASE=$OPTARG ;;
	l) LIMIT=$OPTARG ;;
	t) ONLY=$OPTARG ;;
	f) FREE=$OPTARG ;;
	s) ALL=1 ;;
	*) sed -n '5,16s/^# \{0,1\}//p' "$0"; exit 2 ;;
	esac
done
shift $((OPTIND - 1))
mkdir -p "$OUT" || exit 1
rm -f "$OUT/DONE"
trap 'echo "rc=$? $(date "+%F %T") up $(cut -d" " -f1 /proc/uptime) s" >"$OUT/DONE"' EXIT
if [ $# -lt 2 ] || [ $(($# % 2)) -ne 0 ] || [ $# -gt 6 ]; then sed -n '5,16s/^# \{0,1\}//p' "$0"; exit 2; fi
LOOPS=$(($# / 2))
R1=$1; P1=$2; R2=${3:-}; P2=${4:-}; R3=${5:-}; P3=${6:-}
FREE=${FREE:-$R3}
DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/lib.sh" || exit 1
PORTS="$*"
for p in $PORTS $FREE; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
done

# The devices this ssh session runs over, down to the switch port: route, VLAN device, bridge and the port the bridge
# has learnt the client on, DSA conduit. None of them may become a test port.
ctl_devs() {
	local ip=${SSH_CLIENT:-} dev mac low
	ip=${ip%% *}
	[ -n "$ip" ] || return 0
	dev=$(ip route get "$ip" 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1)
	while [ -n "$dev" ]; do
		echo "$dev"
		if [ -d "/sys/class/net/$dev/bridge" ]; then
			mac=$(ip neigh show "$ip" 2>/dev/null | sed -n 's/.* lladdr \([^ ]*\).*/\1/p' | head -1)
			dev=$([ -n "$mac" ] && bridge fdb show br "$dev" 2>/dev/null |
				awk -v m="$mac" '$1 == m && $2 == "dev" {print $3; exit}')
		else
			low=$(ls -d "/sys/class/net/$dev"/lower_* 2>/dev/null | head -1)
			dev=${low:+${low##*/lower_}}
		fi
	done
}
CTL=" $(ctl_devs | tr '\n' ' ')"
for p in $PORTS $FREE; do
	case "$CTL" in *" $p "*) echo "ABORT: this ssh session runs over $p:$CTL- take other ports"; exit 1 ;; esac
done
last=$(echo $CTL | awk '{print $NF}')
if [ -n "${SSH_CLIENT:-}" ] && { [ -z "$last" ] || [ -d "/sys/class/net/$last/bridge" ]; }; then
	echo "NOTE: could not tell which port carries this ssh session${last:+ (bridge $last)}: make sure it is none of the test ports"
fi

# netifd puts a port of its bridge back about a second after the port gets a link, so "nomaster" alone does not last. Take
# the ports out of the bridge as netifd sees it: a change that is never committed lives in /tmp/.uci, netifd reads it on
# reload, and a reboot forgets it. The bridge and its other ports stay up. Prints what it does, 1 if it must not.
MARK=/tmp/.realtek-tests.uci
netifd_release() {
	local opt vals w p keep hit todo=
	command -v uci >/dev/null 2>&1 && ubus list network >/dev/null 2>&1 || return 0
	set -f	# lan1:u* is a value, not a pattern
	while read -r opt vals; do
		vals=$(echo "$vals" | tr -d "'")	# 'lan1' 'lan2:u*' of a list, or 'lan1 lan2' of an option
		keep=; hit=
		for w in $vals; do
			for p in $PORTS $FREE; do [ "${w%%:*}" = "$p" ] && { hit=1; continue 2; }; done
			keep="$keep $w"
		done
		[ -n "$hit" ] && todo="$todo
$opt$keep"
	done <<-EOF
	$(uci -q show network | sed -n 's/^\(network\.[^=]*\.ports\)=/\1 /p')
	EOF
	if [ -n "$todo" ] && [ -n "$(uci -q changes network)" ] && [ "$(uci -q changes network)" != "$(cat $MARK 2>/dev/null)" ]; then
		set +f
		echo "ABORT: the network configuration has changes that are not committed, and -p would make them live: uci changes network"
		return 1
	fi
	while read -r opt keep; do
		[ -n "$opt" ] || continue
		uci -q delete "$opt"
		for w in $keep; do uci -q add_list "$opt=$w"; done
	done <<-EOF
	$todo
	EOF
	set +f
	[ -n "$todo" ] || return 0
	uci -q changes network >$MARK
	ubus call network reload
	echo "# -p: test ports taken out of the bridge of netifd until the next reboot, not committed (undo: uci revert network)"
	sleep 3
}

# -p: what the tests need from the switch, until the next reboot; /etc/config is not touched
if [ -n "$PREP" ]; then
	netifd_release || exit 1
	if nft list ruleset 2>/dev/null | grep -q "hook forward" && [ -x /etc/init.d/firewall ]; then
		/etc/init.d/firewall stop >/dev/null 2>&1 && echo "# -p: firewall stopped"
	fi
	for p in $PORTS $FREE; do
		# netifd disables IPv6 on bridge ports; a port on its own without it keeps IPv6 routing in software
		echo 0 2>/dev/null >"/proc/sys/net/ipv6/conf/$p/disable_ipv6"
		[ -e "/sys/class/net/$p/master" ] || continue
		echo "# -p: $p out of $(basename "$(readlink "/sys/class/net/$p/master")")"
		ip link set "$p" nomaster
	done
fi
for p in $PORTS $FREE; do
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge (-p takes it out until the next reboot)"; exit 1; }
done
if nft list ruleset 2>/dev/null | grep -q "hook forward"; then
	echo "ABORT: a firewall forward hook is active (-p stops the firewall until the next reboot)"; exit 1
fi

# What all tests need; what only some need is listed further down
command -v diff >/dev/null 2>&1 || { echo "ABORT: missing diff (package diffutils)"; exit 1; }
command -v bridge >/dev/null 2>&1 || { echo "ABORT: missing bridge (package ip-bridge)"; exit 1; }
ip netns list >/dev/null 2>&1 || { echo "ABORT: ip knows no namespaces (package ip-full)"; exit 1; }
ping -V 2>&1 | grep -q iputils || { echo "ABORT: needs ping from iputils (package iputils-ping)"; exit 1; }
mkdir -p "$OUT" || exit 1
[ -z "$BASE" ] || [ "$(cd "$BASE" 2>/dev/null && pwd)" != "$(cd "$OUT" && pwd)" ] || { echo "ABORT: -b and -o are the same directory"; exit 1; }
[ -z "$BASE" ] || [ -d "$BASE" ] || { echo "ABORT: no directory $BASE"; exit 1; }

# The cables: a missing one otherwise shows up as a different failure in every test. Again before each test, which
# may have left a port down (a bond takes its members down when it lets them go).
links() {
	local p i
	for p in $PORTS; do ip link set "$p" up 2>/dev/null; done
	for i in $(seq 1 15); do
		nolink=
		for p in $PORTS; do [ "$(cat "/sys/class/net/$p/carrier" 2>/dev/null)" = 1 ] || nolink="$nolink $p"; done
		[ -z "$nolink" ] && { [ "$i" = 1 ] || sleep 3; return 0; }	# a link that just came up may bounce once
		sleep 1
	done
	return 1
}
links || {	# now that -p has taken the ports out of their bridge the loops can be plugged in
	[ -n "$PREP" ] && echo "# no link on$nolink: plug in the loops now, I wait for two minutes"
	for _ in ${PREP:+1 2 3 4 5 6 7 8}; do links && break; done
	[ -z "$nolink" ] || { echo "ABORT: no link on$nolink"; exit 1; }
}
sleep 2	# see netifd_release
for p in $PORTS; do
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p went back into a bridge once it had a link"; exit 1; }
done

have_mod() { [ -d "/sys/module/$1" ] || find "/lib/modules/$(uname -r)" -name "$1.ko" 2>/dev/null | grep -q .; }
miss=
lack() { miss="$miss
#   $1, for $2"; }
command -v tcpdump >/dev/null 2>&1 || lack tcpdump "most tests"
command -v mausezahn >/dev/null 2>&1 || lack mausezahn "most tests"
command -v tc >/dev/null 2>&1 || lack "tc-full or tc-tiny" "tc-flower, tc-flower-many, tc-flower-lag, tc-lastused, tc-stats, tc-mirror, tc-redirect, tc-offload-off, tc-rate, tc-vs-l3, qos-ets-qtbf, qos-prio, port-congestion, qos-red, bridge-basics, l3-mtu"
command -v ethtool >/dev/null 2>&1 || lack ethtool-full "eth-tx-reclaim, cpu-forward-rate, port-pause, port-speeds, tc-flower, tc-offload-off, qos-ets-qtbf, qos-prio, port-congestion, qos-red"
have_mod bonding || lack kmod-bonding "lag-hw, lag-multicast, bridge-basics, port-separation, lag-static-fdb, tc-flower-lag, fdb-dump, bridge-hairpin (5), bridge-mst (9), l3-lag"
command -v ptp4l >/dev/null 2>&1 || lack linuxptp "ptp-hwtstamp"
have_mod macvlan || lack kmod-macvlan "host-delivery, fdb-cross-db-vlan, bridge-vrrp, bridge-port-vlan-upper, l2-bucket, tc-rate, qos-prio, tc-actions (8a, 8b)"
have_mod dummy || lack kmod-dummy "bridge-foreign-port, l3-bridge-vid, l3-ipv6-host-route, l3-ipv4-via-ipv6"
have_mod cls_flower || lack kmod-sched-flower "bridge-vrrp (6), bridge-port-vlan-upper (3c, 3d), tc-flower, tc-flower-many, tc-flower-lag, tc-lastused, tc-stats, tc-redirect, tc-offload-off, tc-rate, tc-vs-l3, tc-mirror (12 to 14, 16 to 22), tc-vlan-modify, bridge-basics"
command -v socat >/dev/null 2>&1 || lack socat "tc-sample l3-vlan-many"
have_mod act_sample || lack kmod-sched-act-sample "tc-sample"
have_mod act_vlan || lack kmod-sched-act-vlan "tc-mirror (16 to 22), tc-vlan-modify"
command -v devlink >/dev/null 2>&1 || lack devlink "l3-flowtable"
command -v iperf3 >/dev/null 2>&1 || lack iperf3 "l3-flowtable (8)"
command -v nft >/dev/null 2>&1 || lack nftables "l3-flowtable, nft-order"
have_mod em_cmp || lack kmod-sched "l3-mtu"
have_mod nft_flow_offload || lack kmod-nft-offload "l3-flowtable"
have_mod nft_fwd_netdev || lack kmod-nft-netdev "nft-order"
have_mod sch_tbf || lack kmod-sched-core "tc-rate, port-congestion, qos-ets-qtbf"
have_mod sch_prio || lack kmod-sched-prio "port-congestion, qos-red"
have_mod act_police || lack kmod-sched-act-police "tc-rate, tc-actions (15), bridge-vrrp (6)"
have_mod sch_ets || lack kmod-sched-ets "qos-ets-qtbf, qos-prio, qos-red (6)"
command -v dcb >/dev/null 2>&1 || lack "dcb (and CONFIG_DCB)" "qos-prio"
have_mod sch_red || lack kmod-sched-red "qos-red"
have_mod vrf || lack kmod-vrf "qos-ets-qtbf, l3-vrf"

# <test> <loops needed> <arguments>; l3-standalone-vlan-routing first, see above
list() {
	echo "l3-standalone-vlan-routing 1 $R1 $P1 $R2"
	echo "bridge-leave-vlan-crash 1 $R1"
	echo "l3-ipv6-src-route 0"
	echo "eth-tx-reclaim 1 $R1 $P1"
	echo "conduit-frames 2 $P1 $R1 $R2 $P2"
	echo "conduit-stats 1 $R1 $P1"
	echo "rx-checksum 1 $R1 $P1"
	echo "cpu-forward-rate 2 $R1 $P1 $R2 $P2"
	echo "fdb-cross-db-vlan 1 $R1 $P1"
	echo "bridge-ageing-range 2 $R1 $P1 $R2 $P2"	# before a test sets a short ageing time
	echo "bridge-basics 2 $R1 $P1 $R2 $P2"
	echo "bridge-wire-rate 2 $R1 $P1 $R2 $P2 $R3 $P3"
	echo "bridge-vlan-leave 2 $R1 $P1 $R2 $P2 $R3 $P3"
	echo "port-pause 2 $R1 $P1 $R2 $P2"
	echo "port-speeds 2 $P1 $R1 $R2 $P2"
	echo "ptp-hwtstamp 2 $R1 $P1 $R2 $P2 $R3 $P3"
	echo "bridge-hairpin 2 $R1 $P1 $R2 $P2"
	echo "bridge-fdb-flush 2 $R1 $P1 $R2 $P2"
	echo "bridge-port-vlan-upper 2 $P1 $R1 $P2 $R2"
	echo "port-vlan-bridge 3 $R1 $P1 $R2 $P2 $R3 $P3"
	echo "bridge-ageing 2 $R1 $P1 $R2 $P2 $FREE"
	echo "bridge-bad-source 2 $P1 $R1 $R2 $P2"
	echo "bridge-foreign-port 2 $R1 $P1 $R2 $P2"
	echo "bridge-multicast 2 $R1 $P1 $R2 $P2"
	echo "port-separation 2 $R1 $P1 $R2 $P2"
	echo "l2-bucket 2 $R1 $P1 $R2 $P2"
	echo "host-delivery 1 $R1 $P1"
	echo "bridge-vrrp 2 $R1 $P1 $R2 $P2"
	echo "bridge-jumbo 2 $R1 $P1 $R2 $P2"
	echo "bridge-unaware-isolation 2 $R1 $P1 $R2 $P2"
	echo "bridge-qinq 2 $R1 $P1 $R2 $P2"
	echo "l3-hw-contract 2 $R1 $P1 $R2 $P2"
	echo "l3-ipv6-host-route 2 $R1 $P1 $R2 $P2"
	echo "l3-ipv4-host-route 2 $R1 $P1 $R2 $P2"
	echo "l3-mtu 2 $R1 $P1 $R2 $P2"
	echo "l3-lag 3 $R1 $P1 $R2 $P2 $R3 $P3"
	echo "l3-forwarding-off 2 $R1 $P1 $R2 $P2"
	echo "l3-vrf 2 $R1 $P1 $R2 $P2"
	echo "l3-vlan-separation 2 $R1 $P1 $R2 $P2"
	echo "l3-vlan-many 2 $R1 $P1 $R2 $P2"
	echo "l3-switch-macs 2 $R1 $P1 $R2 $P2"
	echo "l3-bridge-vid 2 $R1 $P1 $R2 $P2 $FREE"
	echo "l3-bridge-port-vlan 2 $P1 $R1 $R2 $P2"
	echo "nexthop-conflicts 2 $R1 $P1 $R2 $P2 $FREE"
	echo "l3-isolation 2 $R1 $P1 $R2 $P2"
	echo "tc-vs-l3 2 $R1 $P1 $R2 $P2"
	echo "tc-flower 2 $P1 $R1 $R2 $P2"
	echo "tc-flower-many 2 $P1 $R1 $R2 $P2"
	echo "nft-order 2 $P1 $R1 $R2 $P2"
	echo "tc-mirror 3 $P1 $R1 $R2 $P2 $R3 $P3"
	echo "tc-redirect 2 $P1 $R1 $R2 $P2"
	echo "tc-lastused 1 $P1 $R1"
	echo "tc-stats 2 $P1 $R1 $R2 $P2"
	echo "tc-sample 2 $P1 $R1 $R2 $P2"
	echo "tc-actions 2 $P1 $R1 $R2 $P2"
	echo "tc-vlan-modify 3 $P1 $R1 $R2 $P2 $R3 $P3"
	echo "tc-shared-block 2 $R1 $P1 $R2 $P2"
	echo "tc-rate 2 $P1 $R1 $R2 $P2"
	echo "l3-write-failure 2 $R1 $P1 $R2 $P2"
	echo "qos-ets-qtbf 2 $P1 $R1 $R2 $P2"
	echo "qos-prio 2 $P1 $R1 $R2 $P2"
	echo "port-congestion 3 $R1 $P1 $R2 $P2 $R3 $P3"
	echo "qos-red 3 $R1 $P1 $R2 $P2 $R3 $P3"
	echo "two-bridges 3 $R1 $P1 $R2 $P2 $R3 $P3"
	echo "bridge-mst 3 $R1 $P1 $R2 $P2 $R3 $P3"
	echo "l3-flowtable 2 $R1 $P1 $R2 $P2 $R3 $P3"
	echo "l3-gateway-gone 2 $R1 $P1 $R2 $P2"
	echo "l3-gateway-idle 2 $R1 $P1 $R2 $P2"
	echo "l3-gateway-late 1 $R1 $P1"
	echo "l3-gateway-move 3 $R1 $P1 $R2 $P2 $R3 $P3"
	echo "lag-hw 3 $R1 $P1 $R2 $P2 $R3 $P3"
	echo "fdb-dump 3 $R1 $P1 $R2 $P2 $R3 $P3"
	echo "lag-static-fdb 3 $R1 $P1 $R2 $P2 $R3 $P3"
	echo "tc-flower-lag 3 $R1 $P1 $R2 $P2 $R3 $P3"
	echo "lag-multicast 3 $R1 $P1 $R2 $P2 $R3 $P3"
	echo "l3-prefix-order 2 $R1 $P1 $R2 $P2"
	# A driver with the bugs some of these look for keeps a rule or a route, which spoils every test after them
	echo "l3-zero-prefix 0"
	echo "l3-table-full 0"
	echo "l3-ipv4-via-ipv6 2 $R1 $P1 $R2 $P2"
	echo "tc-offload-off 2 $P1 $R1 $R2 $P2"
	# Skipped without its test kernel. With it the last one: afterwards the driver may keep all prefix routes in software
	echo "write-fault 2 $R1 $P1 $R2 $P2 $R3 $P3"
}

# What a test has to leave as it was. Not the link state: tests bring ports up and may leave them so.
state() {
	local d
	for d in /sys/class/net/*; do
		[ -e "$d/address" ] || continue	# bonding_masters is a file
		echo "dev ${d##*/} mac=$(cat "$d/address") master=$(basename "$(readlink "$d/master" 2>/dev/null)" 2>/dev/null)"
	done
	ip netns list 2>/dev/null | awk '{print "netns " $1}'
	for d in -4 -6; do ip $d rule 2>/dev/null | sed "s/^/rule $d /"; done
	tc qdisc show 2>/dev/null | awk '/ root |clsact|ingress/ && $2 !~ /^(noqueue|noop|mq|fq_codel|pfifo_fast)$/ {print "qdisc " $2 " " $5}'
	ip -o addr show 2>/dev/null | awk '!/ fe80:/ {print "addr " $2 " " $4}'
	for d in ipv4/ip_forward ipv6/conf/all/forwarding ipv4/conf/all/rp_filter; do
		echo "sysctl $d=$(cat /proc/sys/net/$d 2>/dev/null)"
	done
}
# Which tests these are: the commit, if whoever copied them here left it in VERSION (see README.md), and a checksum
VER=$(cat "$DIR/VERSION" 2>/dev/null || git -C "$DIR" log -1 --format=%h -- . 2>/dev/null)
VER="${VER:-of unknown version} (sum $(LC_ALL=C; cat "$DIR"/*.sh | md5sum | cut -c1-8))"
KBAD='WARNING:|BUG:|Oops|Call Trace|refcount|use-after-free|possible (circular|recursive)|inconsistent lock state|blocked for more than|rcu.*stall|unregister_netdevice: waiting'

echo "# run-all, tests $VER, on $* ${FREE:+free $FREE }($(uname -r), $(sed -n 's/^DISTRIB_REVISION=//p' /etc/openwrt_release 2>/dev/null | tr -d "'\""), $(date '+%F %T'), up $(cut -d. -f1 /proc/uptime) s)"
grep -m1 -E "^(system type|machine)" /proc/cpuinfo 2>/dev/null | sed 's/^/# /'
# The same for scripts that read the logs
printf "%s='%s'\n" TESTS "$VER" PORTS "$PORTS" FREE "$FREE" ONLY "$ONLY" KERNEL "$(uname -r)" START "$(date -u '+%FT%TZ')" \
	BOARD "$(cat /tmp/sysinfo/board_name 2>/dev/null)" MODEL "$(cat /tmp/sysinfo/model 2>/dev/null)" \
	SOC "$(sed -nE 's/^(system type|machine)[^:]*: *//p' /proc/cpuinfo | head -1)" >"$OUT/info"
grep -E '^DISTRIB_(REVISION|TARGET)=' /etc/openwrt_release >>"$OUT/info" 2>/dev/null
[ -z "$miss" ] || echo "# not found (the tests that need it skip or abort):$miss"
printf "%-28s %5s %5s %5s %5s %7s %5s %5s  %s\n" test PASS FAIL SKIP NOTE kernel left sec result
# Lockdep checks nothing more after its first report. 1: it is active, 0: it has switched itself off, empty: not built in
lockdep() { awk '/debug_locks:/ {print $2}' /proc/lockdep_stats 2>/dev/null; }
ld=$(lockdep); [ "$ld" = 0 ] && echo "NOTE: lockdep is off since an earlier report: reboot if you want it to check locking"
bad=0; good=0; aborted=0; skipped=; kept=0
list >"$OUT/list"
# In a shell of its own without file names: the patterns are for the names of tests
wanted() { [ -z "$ONLY" ] || ( set -f; for o in $ONLY; do case $1 in $o) exit 0 ;; esac; done; exit 1 ); }
( set -f; for o in $ONLY; do
	while read -r t _; do case $t in $o) continue 2 ;; esac; done <"$OUT/list"
	echo "ABORT: no test $o"; exit 1
done ) || exit 2
# For somebody who watches from elsewhere: how many there are to run
while read -r t need _; do wanted "$t" && [ "$need" -le "$LOOPS" ] && echo; done <"$OUT/list" | wc -l >"$OUT/total"
# One line per finished test: <name> <checksum of the test, lib.sh and its ports> <kernel> <the row of the table>
KID=$(md5sum </sys/kernel/notes 2>/dev/null | cut -c1-8); KID=${KID:-unknown}
[ -n "$GOON" ] || rm -f "$OUT/results"
touch "$OUT/results"
if [ -n "$GOON" ]; then
	[ -s "$OUT/results" ] || echo "NOTE: $OUT/results is missing or empty, so all tests run"
	awk -v k="$KID" '$3 != k {n++} END {if (n) print "NOTE: " n " result(s) there are of another kernel. What was ok with it is not run again"}' "$OUT/results"
fi
# Ctrl-C: the test runs in the background, which makes it deaf to the key; it cleans up when told to end
pid=; wpid=
# Each test is a process group of its own, and ends as one: its pings and captures outlive its shell otherwise
command -v setsid >/dev/null 2>&1 && SETSID=setsid || SETSID=
end() { if [ -n "$SETSID" ]; then kill -TERM -- "-$1"; else kill -TERM "$1"; fi 2>/dev/null; }
trap '[ -n "$wpid" ] && kill "$wpid" 2>/dev/null; [ -n "$pid" ] && { end "$pid"; wait "$pid"; } 2>/dev/null; echo; echo "interrupted"; exit 130' INT TERM
recheck_links=0
while read -r t need args <&3; do
	wanted "$t" || continue
	if [ "$need" -gt "$LOOPS" ] || [ ! -f "$DIR/$t.sh" ]; then
		[ -f "$DIR/$t.sh" ] && why="needs $need loops" || why="no $t.sh here"
		printf "%-28s %5s %5s %5s %5s %7s %5s %5s  %s\n" "$t" - - - - - - - "SKIP ($why)"
		skipped="$skipped $t"
		continue
	fi
	sum=$({ cat "$DIR/$t.sh" "$DIR/lib.sh"; echo "$args"; } | md5sum | cut -c1-8)
	if row=$(awk -v t="$t" -v m="$sum" '$1 == t && $2 == m && $NF == "ok" {sub(/^[^ ]+ [^ ]+ [^ ]+ /, ""); print; f = 1} END {exit !f}' "$OUT/results"); then
		echo "$row, from before"
		good=$((good + 1)); kept=$((kept + 1))
		continue
	fi
	awk -v t="$t" '$1 != t' "$OUT/results" >"$OUT/results.new"; mv "$OUT/results.new" "$OUT/results"
	if [ "$recheck_links" = 1 ]; then
		if ! links; then
			row=$(printf "%-28s %5s %5s %5s %5s %7s %5s %5s  %s" "$t" - - - - - - - "ABORT (no link on$nolink)")
			echo "$row"; echo "$t $sum $KID $row" >>"$OUT/results"
			aborted=$((aborted + 1))
			continue
		fi
		recheck_links=0
	fi
	log=$OUT/$t.txt
	state | sort >"$OUT/before"
	mark="run-all: $t $$ $(date +%s)"
	echo "$mark" >/dev/kmsg 2>/dev/null
	s=$(date +%s)
	rm -f "$OUT/late"
	# shellcheck disable=SC2086
	$SETSID bash "$DIR/$t.sh" $args >"$log" 2>&1 </dev/null & pid=$!
	( trap 'kill "$spid" 2>/dev/null; exit 0' TERM; command sleep "$LIMIT" & spid=$!; wait "$spid" || exit 0; : >"$OUT/late"; end "$pid" ) </dev/null >/dev/null 2>&1 & wpid=$!
	wait "$pid"; rc=$?
	kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null; wpid=
	end "$pid"; pid=	# what it left running in the background
	late=; [ -f "$OUT/late" ] && late=1
	s=$(($(date +%s) - s))
	sleep 0.2
	# without the mark, all that is left in the log is newer than it
	dmesg >"$OUT/log"; first=$(grep -n -F "$mark" "$OUT/log" | tail -1 | cut -d: -f1)
	tail -n +$((${first:-0} + 1)) "$OUT/log" >"$OUT/$t.dmesg"; rm -f "$OUT/log"
	k=$(grep -c -E "$KBAD" "$OUT/$t.dmesg"); [ -n "$first" ] || [ "$k" != 0 ] || k="?"
	state | sort >"$OUT/after"
	diff "$OUT/before" "$OUT/after" | grep '^[<>]' >"$OUT/$t.left"; l=$(wc -l <"$OUT/$t.left")
	pass=$(grep -c '^PASS' "$log"); fail=$(grep -c '^FAIL' "$log")
	skip=$(grep -c '^SKIP' "$log"); note=$(grep -c '^NOTE' "$log")
	res=ok
	[ "$pass" -eq 0 ] && [ "$skip" -gt 0 ] && res="SKIP ($(grep -m1 '^SKIP' "$log" | cut -c7-70))"
	[ "$l" -gt 0 ] && res=LEFT
	# neither an error code without a FAIL line nor a script that ended early or said nothing is a pass
	{ [ "$rc" -ne 0 ] || [ $((pass + fail + skip)) -eq 0 ]; } && res=ABORT
	[ "$fail" -gt 0 ] && res=FAIL
	grep -q '^ABORT' "$log" && res="ABORT ($(grep -m1 '^ABORT' "$log" | cut -c8-70))"
	[ -n "$late" ] && res="TIME, $res"
	[ "$k" != 0 ] && [ "$k" != "?" ] && res="KERNEL, $res"
	case $res in ok) good=$((good + 1)) ;; SKIP*) skipped="$skipped $t" ;; *FAIL*|KERNEL*|TIME*) bad=$((bad + 1)) ;;
		*ABORT*) aborted=$((aborted + 1)) ;; *) bad=$((bad + 1)) ;; esac
	case $res in ABORT*|TIME*|*LEFT*) recheck_links=1 ;; esac
	[ "$ld" = 1 ] && [ "$(lockdep)" = 0 ] && { ld=0; res="$res, lockdep off from here on"; }
	row=$(printf "%-28s %5s %5s %5s %5s %7s %5s %5s  %s" "$t" "$pass" "$fail" "$skip" "$note" "$k" "$l" "$s" "$res")
	echo "$row"; echo "$t $sum $KID $row" >>"$OUT/results"
done 3<"$OUT/list"

echo
for f in "$OUT"/*.txt; do
	[ "$f" -nt "$OUT/list" ] || continue	# of an earlier run
	t=$(basename "$f" .txt)
	# the single checks of a red case stand below it, with a dash
	awk '/^(FAIL|ABORT|NOTE|SKIP)/ {p = 1; print; next} /^      - / {if (p) print; next} {p = 0}' "$f" | sed "s/^/$t: /"
	grep -E "$KBAD" "$OUT/$t.dmesg" 2>/dev/null | head -5 | sed "s/^/$t: kernel: /"
	sed "s/^</$t: was /; s/^>/$t: now /" "$OUT/$t.left" 2>/dev/null
done
if [ -n "$BASE" ]; then
	# The name of a case ends before two spaces; measured values follow after. Below a red case stand its failed checks,
	# one per line. They are compared too: a case that was red before can break more.
	cases() {
		awk '/^(PASS|FAIL): / {n = substr($0, 7); sub(/  .*/, "", n); print n "|" substr($0, 1, 4); next}
			/^      - / {t = substr($0, 9); sub(/arrived [0-9]+ times/, "arrived several times", t); print n " > " t "|FAIL"}' "$1"
	}
	echo "changed against $BASE:"
	for f in "$OUT"/*.txt; do
		t=$(basename "$f" .txt)
		[ "$f" -nt "$OUT/list" ] && [ -f "$BASE/$t.txt" ] || continue
		{ cases "$BASE/$t.txt" | sed 's/^/a|/'; cases "$f" | sed 's/^/b|/'; } |
			awk -F"|" -v t="$t" '$1 == "a" {a[$2] = $3} $1 == "b" {b[$2] = $3} {if (!($2 in s)) {s[$2]; o[++n] = $2}}
				END {for (i = 1; i <= n; i++) {c = o[i]; e = (c ~ / > /) ? "ok" : "-"; x = (c in a) ? a[c] : e; y = (c in b) ? b[c] : e; if (x != y) print "  " t ": " c ": " x " -> " y}}'
	done >"$OUT/changed"
	[ -s "$OUT/changed" ] && cat "$OUT/changed" || echo "  nothing"
fi
rm -f "${OUT:?}/list" "${OUT:?}/before" "${OUT:?}/after"
echo "logs: $OUT"
[ "$kept" = 0 ] || echo "$kept of the tests that are ok were not run again, their logs are the old ones"
echo "$good test(s) ok, $bad not ok, $aborted aborted (set-up, not the driver), $(echo $skipped | wc -w) skipped${skipped:+:$skipped}"
[ "$bad" -eq 0 ] || [ -n "${NOHW:-}" ] || cat <<-EOF

	Red here may be fixed for RTL838x already. Look for the test in
	https://github.com/ehb/openwrt/blob/realtek-838x-wip-stack/STACK.md
	The families share much of the driver: read that series before you write a fix, or have your agent do it (SKILL.md, section 1).
EOF
[ "$bad" -eq 0 ] && [ "$aborted" -eq 0 ] || exit 1
[ "$good" -gt 0 ] || { echo "nothing was tested"; exit 3; }
[ -z "$ALL" ] || [ -z "$skipped" ]
