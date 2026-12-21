#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Reboots a test switch that nobody can reach any more. For test devices only, never for one that is in use.
#
# A test can cut the switch off: a flood, a trap rule that takes all frames, a driver that hangs. Without a serial
# console only a reboot brings it back, and a reboot also undoes what run-all.sh -p changed for the run.
#
# Every 10 s it pings the targets; when none answers (or, for a host that ignores pings, has no neighbour entry that
# is alive) for 6 rounds in a row, it logs and reboots. At most 3 reboots, counted again after 10 min of a healthy
# network; 120 s of grace after it starts. A test that cuts the network on purpose touches /tmp/netwatch.pause; a
# pause file older than 10 min is ignored.
#
# Usage: setsid sh netwatch.sh [<target> ...] </dev/null >/dev/null 2>&1 &
#   <target>  addresses that answer while all is well (default: the client of this ssh session)
#   The log and the count stay in /root (flash), so that they outlive the reboot. Stop: kill "$(cat /tmp/netwatch.pid)"
#   Start at boot: a line in /etc/rc.local. run-all.sh keeps its logs in /tmp: give it -o /root/... to keep them too.
TARGETS=${*:-${SSH_CLIENT%% *}}
LOG=/root/netwatch.log
CNT=/root/netwatch.count
MAXBOOT=3
[ -n "$TARGETS" ] || { echo "Usage: $0 <target> ... (no ssh session to take one from)"; exit 2; }
echo $$ > /tmp/netwatch.pid
echo "$(date '+%F %T') started, targets $TARGETS" >> $LOG
sleep 120
fail=0
ok=0
while true; do
	if [ -f /tmp/netwatch.pause ]; then
		if [ -n "$(find /tmp/netwatch.pause -mmin +10 2>/dev/null)" ]; then
			rm -f /tmp/netwatch.pause
		else
			fail=0
			sleep 10
			continue
		fi
	fi
	alive=0
	for t in $TARGETS; do
		if ping -c 1 -W 2 "$t" > /dev/null 2>&1; then alive=1; break; fi
		# a host that ignores pings still answers ARP and neighbour solicitations
		case "$(ip neigh show "$t" 2>/dev/null)" in *REACHABLE*|*DELAY*|*PROBE*) alive=1; break ;; esac
	done
	if [ $alive = 1 ]; then
		fail=0
		ok=$((ok + 1))
		if [ $ok -ge 60 ] && [ -s $CNT ]; then
			echo "$(date '+%F %T') 10 min healthy, count reset (was $(cat $CNT))" >> $LOG
			rm -f $CNT
		fi
	else
		ok=0
		fail=$((fail + 1))
		if [ $fail -ge 6 ]; then
			n=$(cat $CNT 2>/dev/null || echo 0)
			if [ "$n" -ge $MAXBOOT ]; then
				echo "$(date '+%F %T') no network, but $n reboots already: no more" >> $LOG
				fail=0
				sleep 600
				continue
			fi
			echo $((n + 1)) > $CNT
			echo "$(date '+%F %T') no network for ~60 s: reboot $((n + 1)) (up $(cut -d' ' -f1 /proc/uptime) s)" >> $LOG
			sync
			reboot
			exit 0
		fi
	fi
	sleep 10
done
