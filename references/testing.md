# Testing on the switch

## Kernel selftests

`tools/testing/selftests/drivers/net/dsa/` (links to `net/forwarding/`): `bridge_vlan_aware`, `bridge_vlan_unaware`,
`bridge_vlan_mcast`, `bridge_mdb`, `bridge_mld`, `bridge_locked_port`, `no_forwarding`, `local_termination`, `tc_actions`.
Also useful in `net/forwarding/`: `tc_flower`, `tc_police`, `sch_tbf_root`, `sch_ets`, `mirror_vlan`,
`bridge_port_isolation`, `min_max_mtu`, `router_*`. Not `tc_taprio` (no TSN).

Two pairs of switch ports connected by cable, e.g. lan4-lan5 and lan6-lan8; in each pair one port plays the host.
`NUM_NETIFS=6` (`tc_police`) takes a third pair. No port may be in a bridge.

    export PING6="ping -6"
    cd <selftests>/drivers/net/dsa
    ./bridge_vlan_aware.sh lan4 lan5 lan6 lan8

- Stop the firewall before and start it afterwards; without it there is no NAT either.
- `local_termination` last: it has crashed kernels when a port left a bridge with VLANs.
- The full set takes about 50 minutes on an RTL8380 (`no_forwarding` about 25). Start each test with `setsid` and kill the
  whole process group at the limit: `timeout` kills only the shell. A timed out `bridge_mdb` left 66 `br-test*`
  bridges behind, and the switch ran out of memory.
- **Shorter waits, same verdicts:** `WAIT_TIME=3 PING_COUNT=3 PING_TIMEOUT=2` instead of 5, 10, 5, checked on RTL8380 for
  the bridge tests and local_termination. Less cuts into IPv6 DAD. Say in the PR which values you used.
- `bridge_mdb`: "Large scale dump" adds 49152 entries to dummy devices, up to 660 of 790 s. Delete `cfg_test_dump` from
  `cfg_test()` for driver work, and say so.

### Packages the image needs

busybox is not enough (6.18, December 2026):

    bash bc dc jq mausezahn tcpdump ip-full ip-bridge tc-tiny ethtool-full iputils-ping net-mtools ncat
    coreutils-timeout coreutils-sleep coreutils-date coreutils-readlink coreutils-mktemp coreutils-cut
    coreutils-seq coreutils-stat coreutils-realpath diffutils grep sed gawk iperf3 smcroute procps-ng procps-ng-pkill
    kmod-vrf kmod-veth kmod-dummy kmod-macvlan kmod-sched kmod-sched-core kmod-sched-prio kmod-sched-red
    kmod-sched-ets kmod-sched-act-vlan kmod-sched-act-pedit kmod-sched-act-sample kmod-sched-flower
    kmod-sched-act-police kmod-ifb kmod-gre kmod-gre6

`procps-ng-pkill` needs `procps-ng` in the list as well. Kernel: `CONFIG_NET_L3_MASTER_DEV=y` (VRF); for measurements
`KERNEL_PERF_EVENTS`, `KALLSYMS`, `DEBUG_FS`.

A missing piece often fails silently: without `readlink -e` every script ends with rc=0 and no `TEST:` line, without
`bc` `sch_ets` has 28 red cases, without `ip_gre` the erspan cases of `tc_flower` look like a missing offload. Count
TEST lines, not rc, and grep the logs for "command not found", "Unknown device type" and "qdisc kind is unknown".

### A red test is not a red driver

**Tools**
- busybox `ping`/`ping6` do not know `-i 0.1`: the test hides the error and sends nothing. Use iputils, and
  `export PING6="ping -6"` when you call a test directly.
- busybox has no `paste`: the pipe behind it stays empty, and a check that looks for differences there is always green.
- musl `getopt()` stops at the first positional argument. `router_broadcast.sh` puts flags after `$dip`: 14 of 16 red, on
  veth as well. Move them before it.
- `local_termination` (6.18) looks for `msg type :`, tcpdump 4.99 prints `msg type:`: 27 PTP cases red.
- `mausezahn -Q` (netsniff-ng 0.6.8, 0.6.9) swaps the tag bytes on big-endian CPUs, `-Q 10` becomes VLAN 2560
  (netsniff-ng #225). Red: tc_flower PCP and VLAN, tc_actions 2nd_vlan_push. Fix: commit da9562f8c in
  https://github.com/ehb/netsniff-ng (branch `mausezahn-vlan-byte-order`), as a patch in
  `feeds/packages/net/netsniff-ng/patches/`, or send through a VLAN device.
- `tc_actions` mirred_egress_to_ingress needs `act_ct`, which OpenWrt does not package: leave it out (`TESTS=`).
  2nd_vlan_push inherits a failure from the case before it.

- `mausezahn -t udp dp=...` without `sp=` sends from port 0, which RTL931x drops.
- `mausezahn -B <first>-<last>` (and `-A`) sends every address with its bytes reversed on big-endian CPUs.
- tc leaves out "used 0 sec": a rule that was used just now shows no "used" at all.
- awk `NR == FNR` takes the second file for the first when that one is empty: "nothing arrived" turns green. Use
  `FILENAME == ARGV[1]`, and run each new test once with an empty capture.
- A script that waits for `listening` in tcpdump's messages has to empty that file before each start, or the last one's counts.
- `ping -w` ends at the first ICMP error, so it sends fewer frames than you planned: count what was sent.

**Set-up**
- **Both ends of a loop share the switch MAC**, and with it the IPv6 link-local address. DAD fails on the side that comes
  up later, neighbours point at the switch itself, and cases flip with link timing. Give the host ports a MAC of their own
  while all test ports are down, then wait until no address is tentative (`STABLE_MAC_ADDRS` comes too late). Leave the
  switch ports on the switch MAC, or routes out of them stay in software on families with a single one.
- **The bridge of the router has that link-local address too.** Move the far ends into their namespaces before you create it:
  if its DAD fails, the kernel cannot solicit IPv6 neighbours, and a gateway that is alive ends up `FAILED`.
- **A loop is a poor test bed for routing.** Both ends share one L2 table: a frame routed out of one port comes back in
  at the other, finds the static next hop entry there and is dropped for isolation, and the drop counter blames the
  wrong hop. Use a separate host with a MAC of its own per VLAN device. With a loop, let the driver look up standalone
  ports apart from bridges, and do not blame the route before you know which port dropped the frame.
- fw4 rejects input and forwarding on ports outside its zones, which looks like a black hole in the driver. Abort if
  `nft list ruleset | grep "hook forward"` finds something.
- A bridge takes the lowest MAC of its ports. A dummy port with a random one then decides whether a route is offloaded:
  set the bridge's address.
- Every address and network of a device takes a route row (255 on RTL838x). Once they are full the CPU routes everything: give
  many test devices one common address.
- Ping every leg before you measure. On a driver whose standalone ports filter by VLAN, a "gateway" on a VLAN device there
  answers nothing (`dot1dTpPortInDiscards`).

**State left behind**
- **The switch can stay at a 10 s ageing time** after the kernel selftests, whatever later bridges ask for (DSA bug, fixed in
  net-next in late 2026). Learnt addresses vanish during a test and their frames are flooded. Use static entries, or reboot.
- The switch ages by the shortest time of all its ports, also of those in another bridge or in none any more. A test of a long
  time has to raise theirs first, or it is green on every driver.
- A left `smcrouted` breaks `router` (multicast MAC mismatch): `pkill -x smcrouted` between tests.
- The kernel adds the `l3mdev` rule with the first VRF and never removes it. Leave it there: later VRF tests fail without
  (`ip -4/-6 rule add pref 1000 l3mdev`). Before openwrt/openwrt#27774 `rtl_otto` offloaded no routes next to it.
- **A table entry the driver never writes keeps its boot value**, until some test touches it. Frames routed out of
  `lan8.10` left untagged after a cold boot, 0 of 20, and tagged once any bridge had used VID 10. Prove a fix first after
  a cold boot.
- A port that comes back from a deleted namespace is down. `run-all.sh` brings all ports up before each test; after a test you
  started by hand do it yourself.
- A watchdog reboot without an oops need not be a hang: hundreds of kernel messages in a row keep the CPU busy on a console of
  115200 baud. If the same test survives `dmesg -n 1`, look for what floods the log.
- "Random" failures are nearly always left-over state. Count runs per boot before you call a test flaky.
- A time limit on the waiting machine does not stop the test on the switch: the next one runs beside it, and both
  results are worthless. Kill its process group, remove its leftovers and reboot first. Check that the last case was
  reached.

**What a number means**
- A PIE counter counts matches, not forwarded frames: a trap in an earlier block wins and the route row still counts.
  Count what arrives.
- The TX counter of a router device counts both directions. Let the gateway stay silent
  (`net.ipv4.icmp_echo_ignore_all=1`) and count its received requests. Without its route back `rp_filter` drops those too.
- An offloaded flower rule reports packets, not bytes: `tc_police` reads 0 bps. For that test
  `ethtool -K <host port> hw-tc-offload off`.
- **The CPU is a weak sender:** mausezahn on an RTL8380 sends about 1250 frames/s of 1000 bytes, or 33 Mbit/s with
  8000-byte frames. The rates of `tc_police`, `sch_tbf_root`, `sch_ets` and `sch_red` are out of reach; lower them and
  say so. A test of a limit has to offer clearly more than the limit, or it measures the sender. Several senders take turns
  on the one core, so each sends in bursts; one process with a schedule for all streams does not.
  RTL838x has a packet generator for L2 frames at wire rate: `hw_send` in `tests/lib.sh`. The far end has to drop them in the
  switch (`hw_sink`), or the CPU gets them all and stands still. Afterwards a port, also one that took no part, may accept frames and send
  none, link up, no drop counted (20 of 100 starts on lan3 of a DGS-1210-10P, 0 of 98 without the generator). Only a counter of the chip such as
  `tx_BroadcastPkts` shows it; `devmem 0x1b00003c 32 4` (reset of the queues) heals it, and `hw_end` does that. Do not wait for its done bit, count the frames, and never send its stop
  command: the next start then ignores its count.
- With flow control on, a full port pauses its sender, and with it all streams alike: priorities look broken. Turn it off at both
  ends, and back on afterwards (`link_save`, `link_restore` in `tests/lib.sh`).
- Do not count injected failures: the driver may write more than it did when you counted. Let all writes fail for a moment.
- "No loss" proves nothing until a control shows that the queue fills at all, and more frames than sent are no success either:
  count both ways. Bursts at a fixed interval can keep step with the congestion (30 ms on RTL838x): make the gaps uneven.
- Tests that divide by a fixed `sleep` read 6 to 11 % too much, because `tc | jq` takes 0.5 to 1 s under load. Use
  `/proc/uptime` and the port MIB.

**Narrowing down**
1. Did the test send anything? Capture on the ports.
2. Red on veth pairs too (`NETIF_TYPE=veth`, `NETIF_CREATE=yes` in `forwarding.config`)? Then it is not the switch.
3. Vary one thing inside the real test (`TESTS=<case>`, `PAUSE_ON_FAIL=yes`). A hand-made copy can pass while the test
   still fails, and clears suspects it never exercised.
4. The set-up turns out broken during a run: stop, fix, start again. Do not interpret what it produced.
5. Read the times in the kernel log, not only the verdicts. A test was green while the driver had stopped trying again.

### Known red cases and their cause (6.18)

On every family. What a chip cannot do and what its driver does not do yet is in `tests/results/`.

The kernel interface:
- `bridge_mdb` include/exclude, `bridge_mld` "blocked S,G": switchdev passes only MAC and VID, no source or group IP.
- Two groups with one MAC (239.1.1.1, 239.129.1.1): a port leaving one silences the other. "pair the MDB additions and
  deletions" (netdev, v2 2026-12) fixes it. Flooding hides it when the driver ignores `mcast_flood`.
- `mirror_vlan` 2 of 4: mirroring to a VLAN upper comes back in with `offload_fwd_mark=1`. Test with `skip_sw` to a port.

A deliberate choice:
- `bridge_mdb` IPv6 include/exclude uses ff0e::1, which shares its MAC with ff02::1. The driver refuses that MAC so that
  all-nodes traffic is always flooded (RFC 4541, commit 64ad16993d).

The test on these CPUs:
- `bridge_mld` "exclude timeout": its 5 s timers are too short.
- `sch_ets.sh` tests the slow path: ETS below a 1 Gbit/s TBF, which the CPU never fills. Needs `sch_plug` as well.

## Our own tests

`tests/README.md` lists them, `tests/run-all.sh` runs them and compares with an earlier run. For new ones:
- **Red before green.** Run it on the code without the fix. If it is green there, it proves nothing yet: find out what
  repairs or hides the fault (the kernel reported a deleted neighbour twice, and only the first attempt had failed). For
  behaviour that already works, break it on purpose and look at the verdict.
- **Error paths need a switch that makes them happen**, e.g. a module parameter that lets the next n table writes fail
  (`tests/l3-write-failure.diff`, for all tables `tests/write-fault.diff`). Let the test check that the fault really occurred, and
  name the write by table and row, not by its number: both ends of a loop write to the same rows, in the order their links come up.
- **Judge by what arrives, not by a flag.** A route may be back in hardware for a good reason.
- "Nothing arrives" needs a control in which everything arrives; "it arrives" proves nothing where the switch floods.
- What has to stay has to be looked at in between: an entry another step deleted has not aged.
- Wait for the state a step needs (carrier, no tentative address, an FDB entry) instead of a fixed `sleep`. Leave room for
  the frames a bridge sends by itself (ARP, ND, MLD) when you count what the CPU sent.
- Ports as arguments, prerequisites checked up front, a PASS or FAIL line with numbers per case, cleanup on exit of what
  you changed and nothing else, a line in `tests/README.md`.
- First on veth pairs inside `unshare -nm` (mount a fresh `/sys`), where all but the check for hardware has to pass. Move
  veth ports out before you delete their namespace. `$!` of a shell function is the shell, not the `tcpdump` in it.
- Again after every change, also of what it counts.

## What a build of one subtarget covers

Every subtarget compiles `rtl_otto` and `rteth` for all four families. The others add only their kernel configuration,
such as `CONFIG_IP_MULTIPLE_TABLES` in otto_l3.c.

## Hardening kernel

Not for every PR: only when the change can affect what it checks (locking, contexts, DMA, lists, references). Then the
tests of that area are enough, no kernel selftests.

    CONFIG_KERNEL_PROVE_LOCKING CONFIG_KERNEL_DEBUG_ATOMIC_SLEEP CONFIG_KERNEL_SLUB_DEBUG CONFIG_KERNEL_SLUB_DEBUG_ON
    CONFIG_KERNEL_WQ_WATCHDOG
    (kernel config) CONFIG_DMA_API_DEBUG CONFIG_DEBUG_LIST CONFIG_DEBUG_SG CONFIG_DEBUG_NOTIFIERS CONFIG_DEBUG_NET
    # CONFIG_DMA_API_DEBUG_SG is not set

- Fits into 128 MB, is slow, and there is no KASAN on MIPS. `bridge_mdb`: only `TESTS="fwd_test ctrl_test"`.
- Lockdep turns itself off after the first report (`debug_locks` in `/proc/lockdep_stats`). On a jffs2 overlay that is a
  known `fs_reclaim`/`f->sem` one: for test kernels `lockdep_set_novalidate_class(&f->sem)` in `jffs2_i_init_once()`.
- Also the kernel's: u64_stats in `tcf_action_update_stats` and in macvlan on 32 bit. Anything else in the driver is a
  bug.
- A watchdog reset without an oops takes dmesg with it: log the serial console. It shows whether it was a hang or a flood of messages.

## Measuring throughput

- Packets per second through the CPU: `tests/cpu-forward-rate.sh` on RTL838x needs no second machine. Give it a module parameter,
  and it compares 0 and 1 in one boot; the values of one setting stay within 5 %.
- Throughput: route or NAT through the CPU with a host on each side, one and four TCP streams.
- Compare in one boot with a runtime switch, alternate and repeat.
- perf is of little use on MIPS 4KEc: no hardware counters, code with interrupts off is invisible. Count `get_cycles()`
  around the code (half the CPU clock on RTL838x, calibrate against `/proc/uptime`).
- Put the counter on the path the packets take: `__skb_get_hash_net()` does not call `___skb_get_hash()`. Let the script
  refuse to start when a counter does not move or the path does not work; zeros are no result.
- **Cold caches dominate, not arithmetic.** The software flow hash takes 14 to 18 us per packet cold and 3.8 us right
  after. Making such code faster helps little, not calling it per packet does.
- A test for one PR runs on main plus that PR, not on your stack.
- A measurement of sending without receiving checks that the CPU receives nothing: a standalone port passes every frame
  to the CPU. Drop the frames at a port in a bridge that is down, as `eth-tx-reclaim.sh` does.

## Reading registers

`devmem` from busybox; no new debugfs files for register dumps. Debugfs is welcome for state only the driver holds.
Without `devmem`, on any image, for example at the reporter of a bug:
`dd if=/sys/kernel/debug/regmap/dummy-ethernet-switch@0x1b000000/registers bs=15 skip=$((0xREG/4)) count=1`. Never read
the whole file or range: registers of ports the model does not have can hang the bus, and the switch reboots.

- It takes the physical address, the switch starts at `0x1b000000` (RTL8380 `DMA_IF_CTRL` = `0x1b009f58`). The `0xbb...`
  address from driver and SDK reads 0 without an error.
- Check the calculation against a value you know. RTL8380 port MIBs are laid out backwards in each port's block.
- **Read only what the SDK documents, and only ports the chip has.** A read over the whole block reset an RTL8380M twice.
  Build the list from the SDK header and write a progress mark to flash while dumping.
  Tables go through the table access registers, like `otto_table_exec()`.
- A bridge with a single port syncs its static FDB entries into the port's unicast list (`br_fdb_sync_static()`), and DSA
  installs them as host entries. That is no bug.

## Counters

- `/sys/class/net/<port>/statistics`, `ip -s link` and `ethtool -S --groups eth-mac` come from the hardware MIB. The
  `tx_packets` at the top of plain `ethtool -S` are the CPU's and stay 0 for bridged traffic.
  `ping` counts frames as transmitted that never left; compare with the counters of the port.
  What the CPU received from a port only a capture on it shows (`tcpdump -p`), with a broadcast as control.
- Calibrate a drop reason (debugfs `realtek_otto_stats/drop_counters`, cleared by reading) with a drop you cause. A
  broadcast that isolation keeps from one port is not counted; use a unicast to a learnt address.
