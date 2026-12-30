#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Runs a test of this directory, or all of them, on veth pairs instead of cable loops, on any Linux machine.
#
# That is the first step for a new test case: it has to pass here, where Linux does all the work, then fail on plain
# OpenWrt main and pass with the fix. What is red here is the test or Linux, not the switch. NOHW=1 is set, which leaves
# out the checks that the switch and not the CPU forwards. Everything happens in network, mount and PID namespaces of
# its own; the network of the machine is not touched, and nothing is left when it ends.
#
# Usage: sudo bash veth.sh <loops> <test> [<arguments>]
#   <loops>   1 to 3 veth pairs, named r1/p1, r2/p2, r3/p3 like the two ends of a cable loop
#   <test>    a test name such as bridge-basics, or run-all
#   Without arguments a test gets "r1 p1 r2 p2 ..."; run-all always gets them, after its options
#   (veth.sh 3 run-all -t lag-hw).
# Needs: bash, iproute2 (ip with netns, bridge), iputils ping, tcpdump, mausezahn (Debian/Ubuntu: netsniff-ng), gawk,
# diffutils, unshare (util-linux). An iproute2 whose bridge does not know "mab" fails the MAB cases of bridge-basics;
# qos-ets-qtbf needs VRF support.
set -u
if [ "${1:-}" = __inner ]; then
	# in the new namespaces: PID 1 is this shell, so "netns 1" in a test means this network namespace
	shift
	mkdir -p /run/netns && mount -t tmpfs none /run/netns
	mount -t sysfs sysfs /sys
	ip link set lo up
	# both ends with the same address, as on a switch, where the far ends of the loops are its own ports
	for i in $(seq 1 "$N"); do
		ip link add name "r$i" address 02:aa:00:00:00:01 type veth peer name "p$i" address 02:aa:00:00:00:01
	done
	unset SSH_CLIENT SSH_CONNECTION
	bash "$W/tests/$T.sh" "$@"
	exit $?
fi

[ "$(id -u)" = 0 ] || { echo "ABORT: needs root"; exit 1; }
N=${1:-}; T=${2:-}
case "$N" in [1-3]) ;; *) sed -n '10,14s/^# \{0,1\}//p' "$0"; exit 2 ;; esac
shift 2
DIR=$(cd "$(dirname "$0")" && pwd)
T=$(basename "$T" .sh)
[ -f "$DIR/$T.sh" ] || { echo "ABORT: no $T.sh in $DIR"; exit 1; }
for c in ip bridge unshare tcpdump mausezahn; do
	command -v "$c" >/dev/null 2>&1 || { echo "ABORT: missing $c"; exit 1; }
done
W=$(mktemp -d) || exit 1
trap 'rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/tests"
# The tests set PATH themselves: the wrappers below and the directories of tcpdump and mausezahn go in front of it
TOOLS=$(dirname "$(command -v tcpdump)"):$(dirname "$(command -v mausezahn)")
for f in "$DIR"/*.sh; do
	sed "s,^export PATH=,export PATH=$W/bin:$TOOLS:," "$f" >"$W/tests/$(basename "$f")"
done
cp "$DIR"/*.diff "$W/tests/" 2>/dev/null
git -C "$DIR" log -1 --format=%h -- . >"$W/tests/VERSION" 2>/dev/null || rm -f "$W/tests/VERSION"
REAL_IP=$(command -v ip); REAL_TCPDUMP=$(command -v tcpdump)
# A namespace that is deleted takes its veth devices with it, where a switch port would come back: move them out first.
# A new one forwards IPv4, as on OpenWrt
printf '%s\n' '#!/bin/bash' \
	'if [ "${1:-} ${2:-}" = "netns add" ]; then' \
	'	"$REAL_IP" "$@" && exec "$REAL_IP" netns exec "$3" sh -c "echo 1 >/proc/sys/net/ipv4/ip_forward"' \
	'	exit 1' \
	'fi' \
	'case "${1:-} ${2:-}" in "netns del"|"netns delete")' \
	'	for d in $("$REAL_IP" -n "$3" -o link 2>/dev/null | sed -n "s/^[0-9]*: \([rp][0-9]\)@.*/\1/p"); do' \
	'		"$REAL_IP" -n "$3" link set "$d" netns 1' \
	'	done ;;' \
	'esac' \
	'exec "$REAL_IP" "$@"' >"$W/bin/ip"
# tcpdump drops its rights before it opens a -w file, which then fails in a directory of root
printf '%s\n' '#!/bin/sh' 'exec "$REAL_TCPDUMP" -Z root "$@"' >"$W/bin/tcpdump"
chmod +x "$W/bin/ip" "$W/bin/tcpdump"
# run-all takes its options first and the ports last; a single test takes its own arguments or the ports
ARGS=("$@")
if [ "$T" = run-all ] || [ ${#ARGS[@]} -eq 0 ]; then for i in $(seq 1 "$N"); do ARGS+=("r$i" "p$i"); done; fi
export N T W REAL_IP REAL_TCPDUMP NOHW=${NOHW-1}
unshare -nmp --fork --mount-proc bash "$DIR/veth.sh" __inner "${ARGS[@]}"
