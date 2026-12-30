# Testing on the switch

## Running kernel selftests

- Selftests in `tools/testing/selftests/drivers/net/dsa/`: `bridge_vlan_aware`, `bridge_vlan_unaware`, `bridge_vlan_mcast`,
  `bridge_mdb`, `bridge_mld`, `bridge_locked_port`, `no_forwarding`, `local_termination`, `tc_actions`; in `net/forwarding/`:
  `tc_flower`, `tc_police`, `sch_tbf_root`, `sch_ets`, `mirror_vlan`, `bridge_port_isolation`, `min_max_mtu`, `router_*` (skip
  `tc_taprio`).
- Cable two unbridged port pairs (three for `NUM_NETIFS=6` like `tc_police`), stop the firewall during runs and restart it
  afterwards (no NAT meanwhile), and run `local_termination` last (VLAN-leave crashes).
- Start each test with `setsid` and kill its process group on timeout so runs never overlap. Then
  remove what is left, reboot, and check that the last case was reached. `WAIT_TIME=3
  PING_COUNT=3 PING_TIMEOUT=2` is safe for IPv6 DAD; drop `cfg_test_dump` from `bridge_mdb` for driver work (49152 dummy entries).
  State both in the PR.
- Required packages (`procps-ng-pkill` needs `procps-ng`); kernel needs `CONFIG_NET_L3_MASTER_DEV=y` (plus `KERNEL_PERF_EVENTS`,
  `KALLSYMS`, `DEBUG_FS` for measurements):

    bash bc dc jq mausezahn tcpdump ip-full ip-bridge tc-tiny ethtool-full iputils-ping net-mtools ncat
    coreutils-timeout coreutils-sleep coreutils-date coreutils-readlink coreutils-mktemp coreutils-cut
    coreutils-seq coreutils-stat coreutils-realpath diffutils grep sed gawk iperf3 smcroute procps-ng procps-ng-pkill
    kmod-vrf kmod-veth kmod-dummy kmod-macvlan kmod-sched kmod-sched-core kmod-sched-prio kmod-sched-red
    kmod-sched-ets kmod-sched-act-vlan kmod-sched-act-pedit kmod-sched-act-sample kmod-sched-flower
    kmod-sched-act-police kmod-ifb kmod-gre kmod-gre6

- Verify runs by counting `TEST:` lines (missing tools often exit 0) and grepping for `"command not found"`, `"Unknown device type"`,
  and `"qdisc kind is unknown"`.

### A red test is not a red driver

**Set-up and left-over state**
- Both ends of a loop share the switch MAC and IPv6 link-local address, breaking DAD. Set unique host MACs while test ports are down
  and wait for DAD (`STABLE_MAC_ADDRS` is too late); keep switch ports on the switch MAC for single-router-MAC offload.
- Move far-end ports into namespaces before creating a router bridge, or the bridge fails DAD and IPv6 neighbours stay `FAILED`.
- Loop ports share one L2 table, so re-entering routed frames hit the static next hop and drop for isolation. Prefer a separate host
  with unique VLAN MACs, or isolate standalone ports and check which port dropped.
- Abort if `nft list ruleset | grep "hook forward"` matches, because fw4 blocks non-zone ports.
- Set the bridge MAC so a lower random dummy MAC does not disable routing offload. Share one IP across many test devices to stay
  under RTL838x's 255 route rows.
- Ping every leg first; when standalone ports filter VLANs, a VLAN upper drops replies (`dot1dTpPortInDiscards`).
- Selftests can leave a 10 s ageing time (DSA bug), causing learnt entries to vanish; use static entries or reboot. Raise ageing on
  all ports before testing long ageing, as hardware uses the shortest.
- Run `pkill -x smcrouted` between tests to avoid router multicast failures. Keep the kernel's `l3mdev` rule
  (`ip -4/-6 rule add pref 1000 l3mdev`) for VRF tests.
- "Random" failures are nearly always left-over state; count runs per boot before you call a test flaky.
- Bring ports back up after deleting namespaces (`run-all.sh` does this).

**Tools and counters**
- Use iputils `ping` with `export PING6="ping -6"` (busybox ignores `-i 0.1`) and GNU `paste`. Put flags before `$dip` in
  `router_broadcast.sh` because musl `getopt()` stops at positional arguments.
- On big-endian CPUs, `mausezahn -Q` swaps VLAN bytes (use `ehb/netsniff-ng` branch `mausezahn-vlan-byte-order` or a VLAN device) and
  `-A`/`-B` reverse IPs. Pass `sp=` with `mausezahn -t udp dp=...`, as RTL931x drops UDP port 0.
- `local_termination` expects `"msg type :"` while tcpdump 4.99 prints `"msg type:"` (27 PTP cases). Skip `mirred_egress_to_ingress`
  in `tc_actions` (`TESTS=`) because OpenWrt lacks `act_ct` (`2nd_vlan_push` inherits it).
- Count arrived frames, not PIE match counters (earlier blocks can trap). Set `net.ipv4.icmp_echo_ignore_all=1` on router gateways
  when reading TX counters, keeping a return route for `rp_filter`. Turn off `hw-tc-offload` on host ports for `tc_police` (flower
  counts packets, not bytes).

### Narrowing down a failure

- Before naming a cause, run a control without the suspected change. After two wrong guesses, ask a fresh session with symptoms,
  measurements, and what is ruled out, without your guess.
- Capture on ports to verify packets left, then check veth (`NETIF_TYPE=veth`, `NETIF_CREATE=yes` in `forwarding.config`).
- Vary one thing inside the real test (`TESTS=<case>`, `PAUSE_ON_FAIL=yes`). If setup breaks mid-run, restart instead of interpreting
  output. Check kernel log timestamps, not only verdicts.

### Known red cases

- Kernel limits: `bridge_mdb` include/exclude and `bridge_mld` "blocked S,G" (switchdev passes only MAC and VID); leaving one of two
  groups sharing a MAC (`239.1.1.1`, `239.129.1.1`) silences the other; `mirror_vlan` 2 of 4 (mirroring to a VLAN upper re-enters with
  `offload_fwd_mark=1`; test with `skip_sw` to a port).
- Deliberate: `bridge_mdb` IPv6 include/exclude uses `ff0e::1`, whose MAC matches `ff02::1` and is refused so all-nodes traffic
  floods (RFC 4541).
- Slow CPUs: `bridge_mld` "exclude timeout" (5 s timers) and `sch_ets.sh` (CPU cannot fill 1 Gbit/s TBF; needs `sch_plug`).

## Writing our own tests

- Inject write faults via a module parameter (`tests/write-fault.diff`), verify the fault fired, and
  match by table and row instead of call count; fail all writes briefly rather than counting injections.
- Judge by arrived packets, not flags; pair "no loss" with a queue-filling control, check under- and over-delivery, and check
  persistent entries mid-test.
- A test that nothing arrives needs a control that shows the frames were sent, and a check that they were not flooded.
- Wait for a state (carrier, `rt_offload`, `listening`) with a time limit, not for a fixed time.
- Leave margin for bridge ARP, ND, and MLD frames when counting CPU TX.
- Script traps: use `FILENAME == ARGV[1]` in `awk` instead of `NR == FNR` (so an empty first capture does not pass), clear tcpdump
  logs before waiting for `listening`, count sent packets since `ping -w` stops on ICMP error, note `tc` omits `"used 0 sec"`, and
  `$!` of a shell function is the shell, not `tcpdump`.
- Verify new scripts on veth inside `unshare -nm` with a fresh `/sys`, moving veths out before deleting the namespace.

## Hardening kernel

- Use only for locking, context, DMA, list, or reference changes, running only that area's tests (fits 128 MB, no MIPS KASAN;
  `bridge_mdb`: `TESTS="fwd_test ctrl_test"`).
- Enable `CONFIG_KERNEL_PROVE_LOCKING`, `CONFIG_KERNEL_DEBUG_ATOMIC_SLEEP`, `CONFIG_KERNEL_SLUB_DEBUG`,
  `CONFIG_KERNEL_SLUB_DEBUG_ON`, `CONFIG_KERNEL_WQ_WATCHDOG`, `CONFIG_DMA_API_DEBUG`, `CONFIG_DEBUG_LIST`, `CONFIG_DEBUG_SG`,
  `CONFIG_DEBUG_NOTIFIERS`, `CONFIG_DEBUG_NET` (unset `CONFIG_DMA_API_DEBUG_SG`).
- Lockdep disables itself after the first splat (`debug_locks` in `/proc/lockdep_stats`). Known splats: jffs2 `fs_reclaim`/`f->sem`
  (`lockdep_set_novalidate_class(&f->sem)` in `jffs2_i_init_once()`) and 32-bit `u64_stats` in `tcf_action_update_stats` and macvlan;
  other driver splats are bugs.
- If `dmesg -n 1` prevents a watchdog reset without an oops, look for what floods the console log. It need not be a hang.

## Measuring throughput

- Boots vary 5 to 8 %, so compare variants inside one boot with a runtime switch; measure RTL838x CPU pps with
  `tests/cpu-forward-rate.sh` (within 5 %). Never credit a patch with less than 10 % between two images: leaving out PTP alone, which
  was not in use, cost 9 % in three boots of three.
- On MIPS 4KEc, `perf` misses interrupt-off code; time paths with `get_cycles()` (half CPU clock on RTL838x, calibrated via
  `/proc/uptime`), verify counters hit the active path (`__skb_get_hash_net()` skips `___skb_get_hash()`), and avoid per-packet calls
  because cold caches dominate arithmetic.
- For TX-only tests, confirm zero CPU RX by dropping frames on a port in a down bridge (`eth-tx-reclaim.sh`), since standalone ports
  send frames to the CPU.
- Switch CPUs send slowly: lower rate limits, schedule streams from one process, use uneven burst gaps (30 ms RTL838x congestion
  period), and measure via `/proc/uptime` and port MIBs instead of `sleep` (`tc | jq` stalls under load).
- On RTL838x, generate wire-rate L2 frames with `hw_send`, `hw_sink`, and `hw_end` (`tests/lib.sh`): count frames instead of polling
  done, and never send stop (breaks later counts). Now and then a port stops sending after it (`tx_BroadcastPkts`): reset the
  queues with `hw_heal` between cases (`hw_end` does it at the end). Turn off flow control at both ends for priority tests
  (`link_save`/`link_restore`).

## Reading registers and counters

- Use busybox `devmem` (not debugfs) for register dumps, or
  `dd if=/sys/kernel/debug/regmap/dummy-ethernet-switch@0x1b000000/registers bs=15 skip=$((0xREG/4)) count=1`. Never dump a whole
  range: absent-port registers hang the bus and reboot. Read only SDK-documented registers for present ports, mark progress on flash,
  and access tables via `otto_table_read()` and `otto_table_write()`.
- `devmem` takes physical addresses from `0x1b000000` (RTL8380 `DMA_IF_CTRL` is `0x1b009f58`); `0xbb...` silently reads 0. RTL8380
  port MIBs run backwards in each port block.
- `/sys/class/net/<port>/statistics`, `ip -s link`, and `ethtool -S --groups eth-mac` show hardware MIBs, while plain `ethtool -S`
  `tx_packets` counts CPU frames. Verify CPU RX with `tcpdump -p` plus a broadcast control.
- Calibrate `realtek_otto_stats/drop_counters` (cleared on read) with a unicast drop to a learnt address, as isolated broadcasts are
  uncounted. Single-port bridges syncing static FDB entries as host entries (`br_fdb_sync_static()`) is normal.
