# Hardware tests for OpenWrt realtek (`rtl_otto`)

They run on the switch itself, with one to three cables that connect its ports in pairs. They cover what the kernel's
`net/forwarding` selftests do not ask (hardware routing, next hops on a shared `(MAC, VID)` table, tc rules against routes,
QinQ, bonds, ETS and TBF in hardware), and ask some of what those do ask in a fraction of the time.

Use a test device that is connected to nothing but the PC you work from: one port to the PC, the cable loops, no link to
any other network. A loop that ends up in a bridge floods everything behind that bridge, so plug the loops in when `run-all.sh -p`
asks for them. A reboot puts the ports back into their bridge: unplug the loops before, or see `-p` below. While a test runs, the switch
forwards between the loop ports, has addresses and routes from 192.0.0.0/16, 198.18.0.0/15, 198.51.0.0/16 and
203.0.0.0/16, and may stop routing other traffic for a moment.

## Running all of them

Copy the directory to the switch with `push.sh`: a tar stream over ssh (dropbear has no scp), with the commit it is
from in `VERSION` and a checksum compared on both sides. Then run them there:

    bash push.sh root@switch /tmp/tests [<commit>]

    bash run-all.sh -p <r1> <p1> <r2> <p2> <r3> <p3>   one to three loops, right after a cold boot
      -p                 stop the firewall and take the ports out of their bridges, until the next reboot
      -t "<test> ..."    only these, also as patterns such as "l3-*"
      -r                 go on with an interrupted run, or run again what was not ok: the rest is taken over from -o
      -f <port>          one more free port (default: the third loop)
      -o <dir>           where the logs go   -b <logs>    compare with an earlier run: every case and check that changed

Before the first test it checks what the tests need and lists what is missing, refuses a port that carries the ssh
session, and before each test brings the loop ports up and waits for their link. `-p` changes nothing in
`/etc/config`: it takes the ports out of the bridge with a `uci` change that is not committed. `uci revert
network` and a `network reload`, or a reboot, bring them back; `uci commit network` keeps them out for good, which suits a switch
that is only there for tests.

Booting an initramfs over TFTP works as well. Its ports are in the bridge after every boot, so plug the loops in when `-p` asks for
them, or have a script in `files/etc/uci-defaults/` of your image take the ports out. Watch U-Boot the first time: on a D-Link
DGS-1210-10P, stopping it on the console starts a recovery mode that joins all ports. Loops can stay plugged in there if you first cut
their ports off, see `references/device-and-agents.md`.

It prints one table: cases passed, failed, skipped, warnings in the kernel log, and what a test did not put back; below
it every FAIL, ABORT, NOTE and SKIP line in full. An ABORT is a set-up that did not work and is counted apart from a
FAIL. When it ends, also by Ctrl-C or an abort, it writes its exit code and the time to `DONE` in the log directory: a
script that waits for a run looks for that file. Run it without and with your patch, the second time with `-b`, so that
what is red on your family anyway does not get in the way. Post the whole output: it names the tests, the SoC and the
OpenWrt revision. All tests with three loops take about an hour and a half on an RTL8380M.

For scripts, the log directory holds `info` (device, model, revision, ports, `-t` filter and start, as `NAME='value'`), `results` (one line per finished
test, the last columns as in the table) and per test `.txt`, `.dmesg` and `.left`. In a `.txt`, `PASS: ` and `FAIL: ` are followed by the
name of the case and, after two spaces or more, by what was measured. With the same ports the names are the same in every run. Failed
checks follow below their case, each with six spaces and a dash in front. `SKIP: `, `NOTE: ` and `ABORT: ` are followed by plain text.

`regs.sh` prints a fixed list of settings of the switch, with their names from the SDK: what the driver never writes keeps the value it
had after power-on or from the boot loader, and that differs between devices. It only reads, no counters and no MAC addresses. Run it right
after a cold boot and once more after the tests, and post the first output with your results.

Without a serial console, start `netwatch.sh` first: it reboots the switch when the PC has not answered for about a
minute, at most three times, which also undoes `-p`. Then give `run-all.sh` an `-o` in flash, as `/tmp` does not
survive the reboot. That is for a switch nobody is near: the loops are in the bridge again then, so only do it if the
configuration in flash keeps their ports out of it.

    setsid sh netwatch.sh </dev/null >/dev/null 2>&1 &   (targets: the ssh client, or name them)

## A new test case: veth first

Whoever works on a red test often finds that it does not cover everything the chip can do. Add the missing cases first and open a pull
request here, before the one for the driver: then everybody measures with the same test.

1. See whether the case fits into an existing test. A new test starts as a copy of a similar one. `bridge-bad-source.sh` is short and has
   all the parts: checks of the ports, cleanup, a control case, and verdicts in the format described above.
2. Enter a new test in `list()` of `run-all.sh`, with the number of loops it needs, and in the table below.
3. Say in the pull request what you saw: green on veth, red or green on plain main and on which family, green with the fix if there is one.

Source `lib.sh` and call `need_link <port> <namespace>:<port> ...` with **all** cable ends once the far ends are in their
namespaces. A switch port shows its old link for up to a second after the far end moved, so its own `carrier` is not enough.
A test that changes the speed or the flow control of a port calls `link_save` before and `link_restore` in its cleanup.

What `lib.sh` waits for. The `need_...` ones end the test when it takes too long, the others return 1:

| Helper | Until |
|---|---|
| `need_link <end> ...`, `linked <end> ...` | all ends have a steady link |
| `need_cap <errfile> [<where>]`, `cap_wait <errfile>` | tcpdump listens |
| `cap_end [-w] "<pid> ..." <errfile> ...` | tcpdump has written what it has seen; then it ends the capture, and the test if the capture had died before |
| `netns_wait <port> ...` | the ports are back from a deleted namespace |
| `bond_ready [<namespace>:]<bond> ...` | the members of the bond are up |
| `route_wait <-4 or -6> <prefix> [<flags>] [<seconds>]` | the route shows `rt_offload`, or the flags you name; `route_flag` prints what it shows now |
| `need_offload <-4 or -6> <prefix> [<seconds>]` | the same for a test about routes in the switch: SKIP if the driver offloads none |
| `cpu_calm <device> ...` | the CPU has sent nothing there for a second |

`colons <hex digits>` sets `HEX` to the bytes as mausezahn wants them, for short frames without starting a process: on these CPUs each one takes 15 to 30 ms.

A verdict has to rest on something that was seen:

- "Nothing arrived" and "the CPU saw nothing" need a capture that runs: wait for `listening`, ABORT without it, and let a
  control case see something in the same capture. Check that the frames were sent, too.
- A set-up the driver refuses is a SKIP. If it takes none of the rules of a test, the whole test is one, not green.
- Wait up to 5 s for a port counter in sysfs. RTL931x reads them every 3 s.
- Keep it fast: poll every 0.1 to 0.3 s for the state a step needs (`listening`, a carrier, `rt_offload`, an answer), with a limit, not a fixed
  `sleep`. A fixed time is for "nothing more comes". Afterwards the counter-check still has to turn the same cases red.
- End a capture with `cap_end`, with `-w` for one into a file: tcpdump loses what came in the last second when it is ended too early. As text (`-l`) it loses nothing.
  "Nothing arrived" also needs a capture that was alive until then, which `cap_end` checks.

A case that is meant to catch the switch has to pass where Linux does all the work, then fail on plain main and pass
with the fix. `veth.sh` runs a test or `run-all` on veth pairs on any Linux machine, as root, in namespaces of its own,
with `NOHW=1`:

    sudo bash veth.sh 2 bridge-basics
    sudo bash veth.sh 3 run-all -t "lag-hw two-bridges"

## Tests

Arguments are the loops in pairs, switch port first, then its far end: `<r1> <p1> <r2> <p2> ..`. Exceptions are noted. Called
without arguments a script prints its usage.

| Script | Loops | What it verifies |
|---|---|---|
| `bridge-basics.sh` | 2 | Learning, moving, ageing, flood flags, VLAN membership, other TPIDs, priority tags, no PVID, locked ports and MAB, with and without VLAN filtering (as `bridge_vlan_unaware`, `bridge_vlan_aware`, `bridge_locked_port`) |
| `bridge-wire-rate.sh` | 2, better 3 | Frames of 64, 512 and 1518 bytes at the rate of the cable, none lost, and two senders for one port keep it full. RTL838x sends them with its packet generator, elsewhere the CPU sends a few |
| `bridge-vlan-leave.sh` | 2, better 3 | A port that leaves a VLAN: the switch forgets what it learnt on it there, and nothing else, so a host that has moved gets its frames |
| `port-pause.sh` | 2 | A congested port sends pause frames, or none, and a sender obeys them, or not, as `ethtool -A` says and not as the PHYs have negotiated. Needs `ethtool-full` |
| `port-speeds.sh` | `<h1> <s1> <s2> <h2>` | Frames of every length and short bursts pass a port at 100 and at 10 Mbit/s. Run it first when a test that makes a port slow is red |
| `bridge-fdb-flush.sh` | 2 | Flushing the FDB of a bridge port, of one of its VLANs or of the whole bridge also makes the switch forget what it learnt, and nothing else (RSTP daemons rely on it) |
| `bridge-hairpin.sh` | 2 | `hairpin on` of a bridge port: known, unknown, broadcast and multicast frames come back out of the port they came in on, once, with and without VLANs; not when it is off, isolated or out of the bridge; a LAG does it or refuses |
| `bridge-port-vlan-upper.sh` | `<s1> <h1> <s2> <h2>` | A VLAN device on a port of a VLAN-unaware bridge gets its frames and the bridge does not, whichever came first; also with a MAC of its own, in a second bridge, down and gone |
| `port-vlan-bridge.sh` | 3 | VLAN devices of two ports of a VLAN-unaware bridge are in a second bridge: the switch forwards between them, broadcast and unknown addresses arrive once and at no other port; a station that moves to a WLAN and back, isolated ports, STP state, a device that is down or has left |
| `bridge-ageing.sh` | 2, `[port]` | A longer ageing time after a short one reaches the switch, on the same bridge and on the next one, also while a port that left with the short time stays out |
| `bridge-ageing-range.sh` | 2 | An ageing time of 0 and very long ones: forgotten at once, and not too early |
| `bridge-bad-source.sh` | `<h1> <s1> <s2> <h2>` | A frame whose source is a group address, broadcast or all zeros goes to no other port and is not learnt, as in a Linux bridge, with and without VLAN filtering |
| `bridge-foreign-port.sh` | 2 | A bridge port of another driver (a dummy device in place of a WLAN or a tunnel) gets unknown unicast and broadcast from the switch, each port one copy, also after it left and came back, as its `flood` flag says, and in its VLANs only |
| `bridge-multicast.sh` | 2 | Entries by hand, IGMPv2/v3 and MLDv1/v2 joins and leaves, groups that share a MAC address, groups of the bridge itself, 224.0.0.x and ff02::1, port down and up, queries with their VLAN tag (as `bridge_mdb`, `bridge_vlan_mcast`, without source lists) |
| `port-separation.sh` | 2 | Nothing passes between ports that are not bridged together: standalone, two bridges, different PVIDs, isolated ports; 7 kinds of frames in 11 VLANs (as `no_forwarding`) |
| `host-delivery.sh` | 1 | The CPU gets what is meant for it, in eight set-ups: own and second address, broadcast, groups, promiscuous, STP, LLDP, 802.1X, PTP (as `local_termination`) |
| `bridge-qinq.sh` | 2 | 802.1ad: S-tag pushed and popped, C-tag left alone, no leaks between S-VLANs, the port back on an 802.1Q bridge |
| `bridge-unaware-isolation.sh` | 2 | Two VLAN-unaware bridges learn the same MAC address separately, keep 802.1Q tags, and `bridge fdb` shows no VID of the driver |
| `two-bridges.sh` | 3 | Two bridges with a host of the same MAC address each, also after the twin has spoken; VLAN-unaware, VLAN-aware with different and with the same VLAN; a static entry that both have and one deletes; mixed tagged and untagged ports, the router in both, routes between the VLANs of one, and broadcasts that the CPU gets as well |
| `bridge-mst.sh` | 3 | Multiple spanning trees: an instance blocks its own VLANs in its own bridge and nothing else, with a second bridge that has the same VLAN, without MST or with it; a port that joins a LAG later (iproute2 6.11 or later) |
| `bridge-jumbo.sh` | 2 | Jumbo frames of many sizes between ports and to and from the CPU, compared byte by byte, and MTU 1500 afterwards |
| `bridge-vrrp.sh` | 2 | VRRP with a virtual MAC address: this switch and another router on the bridge take turns, without and with VLAN filtering |
| `bridge-leave-vlan-crash.sh` | `<port>` | Leaving a VLAN-unaware bridge while a VLAN upper exists does not crash the kernel |
| `fdb-cross-db-vlan.sh` | `<port> <port>` | Tagged host entries of a port and of its bridge: none left over, none removed for the other |
| `l2-bucket.sh` | 2 | More addresses in one bucket of the L2 table than it and the CAM take: all get their frames, move and are flushed; the same for the addresses of standalone ports |
| `fdb-dump.sh` | 3 | `bridge fdb show` lists every address of a port once: 1000 static ones, 900 learned ones on each of two ports, and those behind a bond; prints how long the list takes |
| `l3-hw-contract.sh` | 2 | IPv4 and IPv6 routed by the switch: TTL, Time Exceeded, frames for another MAC address are bridged, the longest prefix wins, a changed router MAC |
| `l3-ipv6-host-route.sh` | 2 | IPv6 host routes to a device, without a gateway: forwarded by the switch in both directions, and nothing left once deleted |
| `l3-ipv4-host-route.sh` | 2 | The same for IPv4 (openwrt#27702), and a host route that moves from one device to another |
| `l3-ipv4-via-ipv6.sh` | 2 | IPv4 routes with an IPv6 gateway are taken and work, also after a better route is deleted. Reboot when it fails: the driver may hold the bridge of the test for good |
| `l3-prefix-order.sh` | 2 | IPv4 and IPv6 routes that cover each other come and go in random order: the switch takes the same one as Linux |
| `l3-zero-prefix.sh` | 0 | A route to 0.0.0.0/8 (as VPN clients use 0.0.0.0/1) or 127.77.0.0/16 that needs the CPU is replaced by a plain one: the driver lets go of the old one and its device |
| `l3-table-full.sh` | 0 | The route table is full and a route waits: it gets the row that a deleted or a replaced route leaves, 0.0.0.0/8 again among them |
| `l3-mtu.sh` | 2 | Routed packets larger than the MTU of the way out: fragmented, or refused with ICMP, and forwarded by the switch again once the MTU is back; jumbo frames into a network with 1500; also with an IPv6 MTU of its own |
| `l3-lag.sh` | 3 | Routes out of a bond in no bridge, IPv4 and IPv6: by the switch and exactly once, while members go down, leave and join again, and once another port has given up the address of the gateway |
| `l3-flowtable.sh` | 2 or 3 | Connections the firewall let through (nft flowtable, `flags offload`) are routed by the switch exactly as Linux would, and nothing else is; idle, closed and moved ones leave it. Needs `kmod-nft-offload` |
| `l3-forwarding-off.sh` | 2 | No hardware routing where Linux does not forward: `ip_forward=0` before and after the route, forwarding off on the ingress device, IPv6 `all.forwarding=0` |
| `l3-vrf.sh` | 2 | A VRF changes the routing of its own devices only: the switch routes next to an empty VRF and to the rule it leaves behind, and never what comes in through one, also when the first port joins a bridge that is in it already |
| `l3-standalone-vlan-routing.sh` | 1, `[port]` | Routing between VLAN uppers of one standalone port, received tagged. First after a cold boot. With another port also after a bridge had the address of the gateway |
| `l3-vlan-separation.sh` | 2 | Routing only from VLANs Linux routes, also while VLANs, uppers and the PVID change |
| `l3-vlan-many.sh` | 2 | The same with 300 VLANs, more than the switch has entries for: the CPU routes the rest, and what is only bridged stays so. Needs `socat` |
| `l3-switch-macs.sh` | 2 | Routes out of 20 devices with an address each: every frame leaves with the right one, and when a device goes, a route that waited takes its place in the switch |
| `l3-bridge-vid.sh` | 2, `[port]` | Routes through a bridge while its VID changes, and added before its first port; the flag has to match what happens |
| `l3-bridge-port-vlan.sh` | 2 | Routing between VLAN devices on a bridge port or a bond in a bridge, with a VLAN-aware and a VLAN-unaware bridge |
| `l3-isolation.sh` | 2 | Routing against port isolation: between standalone ports, from a bridge, out of the same port |
| `l3-gateway-gone.sh` | 2 | A route that waits for the switch to learn its gateway goes to hardware by itself, and lets go of the address when the neighbour goes |
| `l3-gateway-idle.sh` | 2 | A gateway that only receives stays in hardware: the driver reports it in use while the switch routes to it, and the CPU routes no more than 2 % of a one-way stream, IPv4 and IPv6 |
| `l3-gateway-late.sh` | 1 | A route goes to the switch within seconds after its gateway has spoken up, also while the route of another silent gateway has waited for longer, IPv4 and IPv6 |
| `l3-gateway-move.sh` | 3 | A gateway moves between an ordinary and an isolated port without any event |
| `nexthop-conflicts.sh` | 2 | One gateway `(MAC, VID)` wanted twice: two standalone routes, a static bridge entry, a bridge route, in both orders |
| `eth-tx-reclaim.sh` | 1 | The ethernet driver frees sent frames also when nothing is received, or programs with a small send buffer stop |
| `conduit-frames.sh` | 2 | What eth0 sends for itself leaves through no port |
| `conduit-stats.sh` | 1 | eth0 counts the packets and bytes it sends and receives, with `LONG=1` also past 4 GiB (a few minutes, `kmod-pktgen`) |
| `rx-checksum.sh` | 1 | The CPU notices UDP, TCP and ICMP packets with a wrong checksum, IPv4 and IPv6, instead of trusting the switch, which checks only the frame |
| `cpu-forward-rate.sh` | 2, `[file]` | How many packets per second the CPU routes, without a second machine: a number to compare, no verdict. With a file, such as a module parameter, for 0 and 1 written to it in turns. RTL838x only, whose packet generator is the load |
| `l3-ipv6-src-route.sh` | 0 | A route next to a source-specific one is let go once deleted: its network device can be removed |
| `l3-write-failure.sh` | 2 | Routes recover from a table write that fails, and no old gateway comes back. Needs a test kernel with `write-fault.diff`, skipped without |
| `write-fault.sh` | 2, 3 for the bond | What is left when any table write fails: a route, a tc rule, a VLAN device of a bridge and a port that joins a bond, done and undone, with one write that fails or all from one on. 8 minutes, needs a test kernel with `write-fault.diff`, skipped without. Reboot afterwards |
| `tc-vs-l3.sh` | 2 | tc flower against routes: drop and trap win whichever came first, counters start at 0, `pref` order, full tables |
| `tc-flower.sh` | 2 | Every key of a tc flower rule matches what it says and nothing else; pass, trap, mirror and the counter |
| `tc-flower-lag.sh` | 3 | A tc flower rule on a member of a bond acts on that member only, also after it lost its link, left and joined again |
| `tc-flower-many.sh` | 2 | tc flower rules until the table is full, deleted and added again; overlapping ones in random order, for IPv6 also with both addresses: `pref` decides, never the order of adding; rules for IPv4, IPv6 and all frames on one port; a later rule for the same frame when the first block is full |
| `nft-order.sh` | `<h1> <s1> <s2> <h2>` | Rules nft offloads (`flags offload`) act in the order of their chain, also when they come in several transactions, and match tagged frames too. Needs `kmod-nft-netdev` |
| `tc-mirror.sh` | `<h1> <s1> <s2> <h2> <s3> <h3>` | Port mirror (`matchall`, `mirred egress mirror`): received, sent and CPU frames, both directions, two ports to one, and what is left once a rule is deleted. Copies with a VLAN tag in front for an analyser behind another switch need `kmod-sched-act-vlan` |
| `tc-redirect.sh` | `<h1> <s1> <s2> <h2>` | `mirred egress redirect` and `mirror` of a flower rule between two ports in one bridge, in two, in none, isolated, and in VLANs the target is not in: the frame arrives once and unchanged, also while the ports join, leave or get isolated, or the driver leaves the rule to Linux |
| `tc-lastused.sh` | `<h> <s>` | When an offloaded rule was last used, as `tc -s` shows it. Run it by itself in the first five minutes after boot as well: only then it sees whether that survives jiffies starting again at 0 |
| `tc-stats.sh` | `<h1> <s1> <s2> <h2>` | A flower rule counts every packet it acts on and no other, from 0 after it is added again, also when it is added at wire rate (RTL838x) |
| `tc-offload-off.sh` | `<h1> <s1> <s2> <h2>` | A tc rule leaves the switch when it is deleted after `hw-tc-offload off`. Reboot when it fails: the rule stays in the switch |
| `tc-actions.sh` | `<h1> <s1> <s2> <h2>` | Flower rules that change a frame: a rewritten DSCP with the ECN bits and the checksum right, and `skbedit priority` at a full port, alone and with police. Needs `kmod-sched` and `kmod-sched-ets` |
| `tc-vlan-modify.sh` | `<h1> <s1> <s2> <h2> <s3> <h3>` | `action vlan modify id` on a bridge port: the frame is filtered, learnt, looked up and sent in the new VLAN only, and the host gets it there. Where the switch cannot do that exactly as Linux does, the CPU gets the frames. Needs `kmod-sched-act-vlan` |
| `tc-shared-block.sh` | 2 | A rule for a tc block or an nft chain of two ports acts on both, counts both, and stays on one when the other leaves; two rules of one pref keep their order for a port that joins later |
| `tc-sample.sh` | `<h1> <s1> <s2> <h2>` | `action sample` of a flower rule: how many samples psample gets, port, rate, length and bytes of each, no copy in the stack, forwarding unchanged, frames for the CPU as well, two ports at once, and that deleting ends it. Needs `socat` and `kmod-sched-act-sample` |
| `tc-rate.sh` | 2 | Police on a port (`matchall` and flower), for one address and for broadcasts, and a root tbf: the rate, that others are not limited, that deleting ends it, and that what the chip cannot do is refused |
| `lag-hw.sh` | 3 | Bond of the first two loops: both members used, hash policies, failover, joining and leaving, routing |
| `lag-static-fdb.sh` | 3 | A static FDB entry on a bond that takes no unknown frames, while members go down, leave and join again, when the entry is moved to a port and back, and with the same address in two VLANs |
| `lag-multicast.sh` | 3 | A multicast group on that bond: every frame once while members fail, leave and join, and nothing once the group is deleted |
| `port-congestion.sh` | 3 | Bursts to one port arrive while another port gets twice what it can send |
| `qos-red.sh` | 3 | RED keeps the queue of a slow port short, and the ports without it stay as they are |
| `qos-ets-qtbf.sh` | `<h1> <swp1> <swp2> <h2>` | Root ETS (strict and weighted), TBF per queue, refused set-ups stay in software |
| `ptp-hwtstamp.sh` | 2 | PTP hardware clock (set, step, frequency) and hardware timestamps of all four event messages, with ptp4l over one cable, once more while the ports of the other loops have no link; on RTL838x also what the switch itself notes; PTP frames that are trapped on a bridge port do not cross the bridge, and those of others go through it unchanged. Needs `linuxptp` |
| `qos-prio.sh` | `<h1> <s1> <s2> <h2>` | Which priority a frame gets, seen at a full port with strict queues: from its tag, its DSCP or the port, and what `dcb app` and `dcb apptrust` change. Needs an offloaded ETS |

What the switch has to do may not be done by the CPU: that is a failure. `NOHW=1` accepts it, and then the tests pass on veth
pairs of any Linux machine, which tells a broken test from a broken switch. A `NOTE` line says what a result does not prove. A
routing test is skipped when the driver leaves no flag (`rt_offload`, `rt_trap`) on a route at all.

## Packages

`run-all.sh` starts with a list of what it does not find, and which tests need it. An image for all of them:

- `bash`, `ip-full`, `ip-bridge`, `gawk`, `diffutils`, `iputils-ping`, `tcpdump`, `mausezahn`, `ethtool-full`, `tc-full` or `tc-tiny`, `dcb`, `devlink`,
  `iperf3`, `linuxptp`, `nftables`, `socat`, and `devmem` (busybox) on RTL838x
- `kmod-bonding`, `kmod-dummy`, `kmod-macvlan`, `kmod-vrf`, `kmod-nft-netdev`, `kmod-nft-offload`
- `kmod-sched`, `kmod-sched-core`, `kmod-sched-flower`, `kmod-sched-ets`, `kmod-sched-prio`, `kmod-sched-red`, `kmod-sched-act-police`, `kmod-sched-act-sample`
- `CONFIG_KERNEL_DCB=y`, `CONFIG_NET_L3_MASTER_DEV=y`

## Other families and drivers

What is red on a family today, and why, is in [results/](results/README.md). Is yours missing or out of date? Please add it.

Only `fdb-cross-db-vlan.sh` (debugfs), `l3-write-failure.sh` and `write-fault.sh` need `rtl_otto`. The far ends go into network namespaces,
which DSA drivers allow; `mlxsw`, `prestera` and `rocker` do not (6.18).
