# Testing on the switch

## Kernel selftests

The DSA set lives in `tools/testing/selftests/drivers/net/dsa/` and links to scripts in `net/forwarding/`:
`bridge_vlan_aware`, `bridge_vlan_unaware`, `bridge_vlan_mcast`, `bridge_mdb`, `bridge_mld`, `bridge_locked_port`,
`no_forwarding`, `local_termination`, `tc_actions` (plus `test_bridge_fdb_stress.sh`). Further useful ones in
`net/forwarding/`: `tc_flower`, `tc_police`, `sch_tbf_root`, `sch_ets`, `mirror_vlan`, `bridge_port_isolation`,
`min_max_mtu`, `router_*`. `tc_taprio` does not fit these chips (no TSN).

Setup: two pairs of switch ports connected by cable (e.g. lan4-lan5 and lan6-lan8). In each pair one port plays the
host (put into a VRF by the test), the other is the switch port. Tests with `NUM_NETIFS=6` (`tc_police`) take a third
pair as the last two ports. None of them may be in a bridge when the test starts. Run from a copy of the selftests
tree on the device:

    export PING6="ping -6"
    cd <selftests>/drivers/net/dsa
    ./bridge_vlan_aware.sh lan4 lan5 lan6 lan8

Stop the firewall for the tests and start it again afterwards; a stopped firewall also means no NAT.
`local_termination` last: on 6.18 main it can bring the switch down (DSA, leaving a bridge with VLANs).
The full DSA set takes about 50 minutes on an RTL8380 (`no_forwarding` alone ~25 min); give the runner a generous limit.
Start each test in its own process group (`setsid`) and kill the whole group when the limit is hit: `timeout` only
kills the shell. A timed out `bridge_mdb` left 66 test bridges and background processes behind, the following tests
ran out of memory and the switch hung until the hardware watchdog reset it. Remove leftovers (`br-test*`) after a
timeout and log the free memory after each test.

### Packages the image needs

busybox is not enough. As of Dec 2026 on 6.18:

    bash bc dc jq mausezahn tcpdump ip-full ip-bridge tc-tiny ethtool-full iputils-ping net-mtools ncat
    coreutils-timeout coreutils-sleep coreutils-date coreutils-readlink coreutils-mktemp coreutils-cut
    coreutils-seq coreutils-stat diffutils grep sed gawk iperf3
    kmod-vrf kmod-veth kmod-dummy kmod-macvlan kmod-sched kmod-sched-core kmod-sched-prio kmod-sched-red
    kmod-sched-ets kmod-sched-act-vlan kmod-sched-act-pedit kmod-sched-act-sample kmod-sched-flower
    kmod-sched-act-police kmod-ifb kmod-gre kmod-gre6 smcroute procps-ng procps-ng-pkill coreutils-realpath

`procps-ng-pkill` needs `procps-ng` itself in the list, or the build leaves it out. `dc` computes the IGMPv3/MLDv2
checksums of `bridge_mdb` (`payload_template_calc_checksum` in lib.sh), `kmod-gre`/`kmod-gre6` give the erspan devices
of `tc_flower`, `smcroute` and `pkill` are for `router` and `router_multicast`.

Kernel: `CONFIG_NET_L3_MASTER_DEV=y` (VRF). For measurements also `KERNEL_PERF_EVENTS`, `KALLSYMS`, `DEBUG_FS`.

### A red test is not a red driver

Check these before looking into the driver:
- busybox `ping` does not know `-i 0.1`; the test drops the error and never sends a packet. Use iputils.
- `readlink -e` missing: every script ends with rc=0 and not a single `TEST:` line. Count TEST lines, not rc.
- `local_termination` (6.18) looks for `msg type :`, tcpdump 4.99 prints `msg type:`: 27 PTP cases red.
- Sender and receiver are the same switch, so its own MACs are in its tables. Effects from that do not happen in real use.
- **A cable loop on the switch is no test bed for routing or next hops.** Both ends share one L2 table: VLAN devices
  on the far port inherit the switch MAC unless you give them their own, and a frame routed out of one port comes
  back in at the other, hits the static next hop entry there and is dropped by port isolation at the second
  ingress. The drop counter then blames the wrong hop. Use a separate host (two VLAN devices in network namespaces
  with their own MACs) and capture on its NIC; before believing a count, check with a ping that each leg works.
  On RTL838x and RTL839x the isolation mask also applies to frames routed in hardware (there is no
  PORT_ISO_RESTRICT_ROUTE_CTRL as on RTL930x): a route offloaded between ports outside each other's mask drops the
  frame in hardware, loop or not. Route offload on these families has to leave such ingress ports to the CPU.
- **Check what a test needs before running it**, not after: every `require_command` in the test and the scripts it
  sources, the tools it calls without checking (`dc`, `bc`), and the kernel parts behind device types and tc actions.
  A missing piece often fails silently: without `ip_gre` both erspan cases of `tc_flower` are red, skip_hw included,
  and looked like a missing offload. After a run, grep the logs for "command not found", "Unknown device type" and
  "qdisc kind is unknown".
- **An offloaded flower rule reports packets, not bytes** (the PIE counter of a rule counts one or the other, never
  both; every family). Tests that put their measuring rule on a host port that is a switch port, as `tc_police` does,
  then read 0 bps. Measure like a real host NIC: `ethtool -K <host port> hw-tc-offload off` for that test.
- **The switch CPU is a weak traffic source.** mausezahn on an RTL8380 sends about 1250 frames/s of 1000 bytes (about
  10 Mbit/s) and about 33 Mbit/s with 8000-byte frames. Rates in `tc_police` (10 Mbit/s, 2000 pps), `sch_tbf_root`
  (400 Mbit/s) and the backlog of `sch_red` are out of reach; lower them below what the CPU sends and say so with the
  result. A policer that drops nothing (its drop counter stays at 0) was never reached.
- A test stopped by a time limit looks like "passed what ran". Check that the last case of the script was reached.
- `mausezahn` (netsniff-ng 0.6.8 and 0.6.9) builds broken VLAN frames with `-Q` on these big-endian CPUs: it copies
  the TCI and the EtherType after the tag byte by byte in memory order, so `-Q 10` goes out as VLAN 2560 and the
  payload as LLC (netsniff-ng issue #225, open since 2020). Every case that sends tagged frames with it is red
  (tc_flower PCP and VLAN match, tc_actions 2nd_vlan_push, and on RTL8380 the bridge_vlan_mcast case "router port
  only" turned green with a fixed mausezahn). Check a tagged frame with tcpdump against one sent through a VLAN
  device. A fix (shifts instead of byte copies, not submitted upstream) is commit da9562f8c in
  https://github.com/ehb/netsniff-ng (branch `mausezahn-vlan-byte-order`); `git format-patch` it into
  `feeds/packages/net/netsniff-ng/patches/` of the build tree.
- `tc_actions` mirred_egress_to_ingress needs `act_ct`, which OpenWrt does not package; leave both cases out
  (`TESTS=`). The 2nd_vlan_push cases do not reset `RET` and inherit a failure from the case before them.
- To tell the driver from the test, run the red case with veth pairs instead of switch ports: set `NETIF_TYPE=veth`
  and `NETIF_CREATE=yes` in `forwarding.config` (it overrides the environment). Red there too: not the switch.
- **Narrow a red test down with the test itself first.** A hand-made script that "does the same" (namespaces instead of
  the VRFs the selftests use, other MACs, other order) can pass while the selftest still fails, and then clears
  suspects it never exercised. Reproduce the failure with your script, or vary one thing inside the selftest run.

### Known red cases and their cause (observed on RTL8380, 6.18)

The kernel interface (no driver can do it today):
- `bridge_mdb` include/exclude and `bridge_mld` "blocked S,G": switchdev passes only MAC and VID of an MDB entry
  (`struct switchdev_obj_port_mdb`), neither the source nor the group IP, so no driver can offload source filtering.
  The chips do have IP multicast entries keyed by source and group, but the bridge cannot fill them.
- Two groups with the same MAC (239.1.1.1 and 239.129.1.1): when a port leaves one, the driver takes it out of the
  shared L2 entry and the other group stops arriving there. Needs a bridge/DSA change: the series "pair the MDB
  additions and deletions" (netdev, v2 2026-12, see openwrt#27138) fixes it on RTL8380 (0/100 -> 100/100, the MDB
  selftests unchanged). Flooding hides it when the driver ignores `mcast_flood`.

A deliberate choice:
- `bridge_mdb` IPv6 include/exclude: the test uses ff0e::1, whose MAC 33:33:00:00:00:01 is the one of ff02::1. The
  driver refuses that MAC on purpose (RFC 4541, commit 64ad16993d) so that all-nodes traffic is always flooded.

A limit of the chip:
- `sch_red`: RTL838x has no RED/WRED in hardware; the test hangs a software `red` under an offloaded `tbf`, and frames
  the switch bridges never pass the software qdisc (no backlog, no marks, a division by zero in the script).

The test on these CPUs:
- `bridge_mld` "exclude timeout": the case works with 5 s timers, too short for these CPUs; red with veth pairs as well.

Not offloaded yet (driver work, check open PRs first):
- `bridge_vlan_mcast` "flood unknown vlan multicast packets to router port only": was listed here (multicast router
  ports, openwrt#18780), but on RTL8380 it passed once mausezahn was fixed (see above; not an A/B in one image).
  Recheck with a fixed mausezahn before working on router ports.
- `tc_actions` `mirred redirect` with `skip_sw`, and on main also `gact ok` (the tc `pass` action).

## Hardening kernel

Before a PR, run the selftests on a kernel with:

    CONFIG_KERNEL_PROVE_LOCKING CONFIG_KERNEL_DEBUG_ATOMIC_SLEEP CONFIG_KERNEL_SLUB_DEBUG CONFIG_KERNEL_SLUB_DEBUG_ON
    CONFIG_KERNEL_WQ_WATCHDOG
    (kernel config) CONFIG_DMA_API_DEBUG CONFIG_DEBUG_LIST CONFIG_DEBUG_SG CONFIG_DEBUG_NOTIFIERS CONFIG_DEBUG_NET
    # CONFIG_DMA_API_DEBUG_SG is not set

KASAN does not exist for MIPS. It fits into 128 MB (about 50 MB free at runtime) and is slow. Watch
`/proc/lockdep_stats` (`debug_locks`): lockdep switches itself off after the first report. On jffs2 overlays the first
report is a known `fs_reclaim`/`f->sem` one that has nothing to do with the switch; for test kernels only,
`lockdep_set_novalidate_class(&f->sem)` in `jffs2_i_init_once()` keeps lockdep alive for the network tests.
Two other reports we saw are kernel ones as well (u64_stats in `tcf_action_update_stats` and in macvlan broadcast
counting on 32-bit). Everything else it reports in the driver is a real bug, even when all tests are green.

The hardening kernel is slow: the configuration part of `bridge_mdb` (large scale dump, all in software) did not
finish in 40 minutes. Run that part on a normal kernel, or only `TESTS="fwd_test ctrl_test"` on the hardening one.
A watchdog reset without an oops is a hang, and dmesg is gone after it: keep a serial console capture running during
long test runs.

## Measuring throughput

- Route or NAT through the switch CPU with a host on each side; one and four TCP streams (four streams cost more
  per packet and react differently to changes).
- Same image, different boots: 5-8 % apart. Compare in one boot with a runtime switch, alternate the two states
  and repeat.
- perf on MIPS 4KEc: no hardware counters, the sampling timer cannot interrupt code with interrupts off, so the
  profile mostly shows the idle loop. Count cycles with `get_cycles()` (c0 count, half the CPU clock on RTL838x)
  around the code in question and expose them as parameters (`core_param()`); calibrate the rate against
  `/proc/uptime`.
- **Put a counter on the path the packets really take.** Follow the caller down from where the work starts, not the
  function whose name fits: `__skb_get_hash_net()` dissects and hashes by itself, the similar `___skb_get_hash()` is
  only used by `skb_get_hash_perturb()`. A counter in the wrong function stays at zero and costs a whole run.
- **Check before a long run that the setup does what you think.** The traffic path works (a ping through the device;
  the selftests stop the firewall, and with it NAT), every new counter moves in a short trial, and the change is active
  in the running image. A run with zeros or timeouts is no result; the script should refuse to start instead.
- **On these cores cold caches dominate, not arithmetic.** Code that runs once per packet is evicted by the rest of
  the forwarding path before the next packet, and memory is slow (RTL838x: 8-bit DDR3). Measured on RTL8380 for the
  software flow hash: 14-18 us per packet cold, 3.7-3.9 us when the same hash is computed again right after. Estimates
  from instruction counts are therefore far too low, and making such code faster helps little; not calling it per
  packet is what helps, and it also spares the rest of the path. To check, run the same work twice in a row and count
  both passes separately.

## Reading registers

Read and write switch registers with `devmem` from busybox; the driver gets no new debugfs files for register dumps.
Meaningful debugfs entries in the modules are welcome for state that only the driver holds (FDB holds, L3 routes).

- `devmem` takes the physical address: the switch block starts at `0x1b000000` (RTL8380 `DMA_IF_CTRL` is
  `devmem 0x1b009f58`). The KSEG1 address `0xbb...` from driver and SDK reads `0x00000000` without an error.
- Check the address calculation against a value you already know (a counter that `ethtool -S` also shows) before
  you trust a reading. A wrong offset reads zeros or another register and looks like a finding; the RTL8380 port MIB
  counters, for example, are laid out backwards from the end of each port's block.
- **Read only registers the SDK documents, and per-port registers only for ports the chip has.** Reading the whole
  switch block (`0x0000-0xffff`) reset an RTL8380M twice: once over an undocumented address, once in the MAC block of
  ports 0-5, which the RTL8380M does not have. Build the address list from the SDK header (`*_ADDR` defines with their
  port range), filter the ports, and write a progress mark to flash while dumping, so a reset shows where it happened.
  Tables (VLAN, untagged, MSTI, portmasks, ROUTING) go through the table access registers, like `otto_table_exec()`.
- Not every odd FDB entry is a bug. A bridge with a single port turns promiscuity off for it and syncs its static FDB
  entries into the port's unicast list (`br_fdb_sync_static()`); DSA installs those as host entries of the standalone
  database. With two ports they are gone.

## Counters

- **Know what a counter counts before reading it.** On rtl_otto the `tx_packets`/`rx_packets` of a switch port
  (`/sys/class/net/<port>/statistics`, `ip -s link`) come from the hardware MIB via `get_stats64`, so they count what
  the switch sends, not what the CPU sends. Other drivers report the kernel's own count there.
- **Calibrate drop reason counters** (debugfs `realtek_otto_stats/drop_counters`, read-to-clear) with a drop you cause
  on purpose before you trust a reason name; the SDK leaves several of them unnamed. A broadcast that port isolation
  keeps from one port is no drop (the frame still goes elsewhere) and is not counted; use a unicast to a learnt address.

## Tools the tests need beyond the package list

`bc` (sch_ets, sch_tbf_root), `dc` (bridge_mdb), `readlink -e`, `mktemp`, `seq`, `stat` from coreutils, iputils
`ping`. A missing tool does not always stop the test: `sch_ets` ran into its time limit with 28 red cases and "bc: command not found" in the
log. Grep the logs for "command not found" before reading results.
