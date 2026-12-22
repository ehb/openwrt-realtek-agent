# Hardware tests for OpenWrt realtek (`rtl_otto`)

They run on the switch itself, with one to three cables that connect its ports in pairs. They cover what the kernel's
`net/forwarding` selftests do not ask (hardware routing, next hops on a shared `(MAC, VID)` table, tc rules against routes,
QinQ, bonds, ETS and TBF in hardware), and ask some of what those do ask in a fraction of the time. A reviewer still expects
results of the kernel selftests in a PR.

Use a test device that is connected to nothing but the PC you work from: one port to the PC, the cable loops, no link to
any other network. A loop that ends up in a bridge floods everything behind that bridge. While a test runs, the switch
forwards between the loop ports, has addresses and routes from 192.0.0.0/16, 198.18.0.0/15, 198.51.0.0/16 and
203.0.0.0/16, and may stop routing other traffic for a moment.

## Running all of them

Copy the directory to the switch with `push.sh`: a tar stream over ssh (dropbear has no scp), with the commit it is
from in `VERSION` and a checksum compared on both sides. Then run them there:

    bash push.sh root@switch /root/tests [<commit>]

    bash run-all.sh -p <r1> <p1> <r2> <p2> <r3> <p3>   one to three loops, right after a cold boot
      -p                 stop the firewall and take the ports out of their bridges, until the next reboot
      -t "<test> ..."    only these          -f <port>    one more free port (default: the third loop)
      -o <dir>           where the logs go   -b <logs>    compare with an earlier run: every case and check that changed

Before the first test it checks what the tests need and lists what is missing, refuses a port that carries the ssh
session, and before each test brings the loop ports up and waits for their link. `-p` changes nothing in
`/etc/config`: it takes the ports out of the bridge with a `uci` change that is not committed. Do not run `uci commit`
afterwards; `uci revert network` and a `network reload`, or a reboot, bring them back.

It prints one table: cases passed, failed, skipped, warnings in the kernel log, and what a test did not put back; below
it every FAIL, ABORT, NOTE and SKIP line in full. An ABORT is a set-up that did not work and is counted apart from a
FAIL. When it ends, also by Ctrl-C or an abort, it writes its exit code and the time to `DONE` in the log directory: a
script that waits for a run looks for that file. Run it without and with your patch, the second time with `-b`, so that
what is red on your family anyway does not get in the way. Post the whole output: it names the tests, the SoC and the
OpenWrt revision. All tests with three loops take about half an hour on an RTL8380M.

Without a serial console, start `netwatch.sh` first: it reboots the switch when the PC has not answered for about a
minute, at most three times, which also undoes `-p`. Then give `run-all.sh` an `-o` in flash, as `/tmp` does not
survive the reboot.

    setsid sh netwatch.sh </dev/null >/dev/null 2>&1 &   (targets: the ssh client, or name them)

## A new test case: veth first

Source `lib.sh` and call `need_link <port> <namespace>:<port> ...` with **all** cable ends once the far ends are in their
namespaces. A switch port shows its old link for up to a second after the far end moved, so its own `carrier` is not enough.
A test that changes the speed or the flow control of a port calls `link_save` before and `link_restore` in its cleanup.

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
| `bridge-multicast.sh` | 2 | Entries by hand, IGMPv2/v3 and MLDv1/v2 joins and leaves, groups that share a MAC address, groups of the bridge itself, 224.0.0.x and ff02::1, port down and up, queries with their VLAN tag (as `bridge_mdb`, `bridge_vlan_mcast`, without source lists) |
| `port-separation.sh` | 2 | Nothing passes between ports that are not bridged together: standalone, two bridges, different PVIDs, isolated ports; 7 kinds of frames in 11 VLANs (as `no_forwarding`) |
| `host-delivery.sh` | 1 | The CPU gets what is meant for it, in eight set-ups: own and second address, broadcast, groups, promiscuous, STP, LLDP, 802.1X, PTP (as `local_termination`) |
| `bridge-qinq.sh` | 2 | 802.1ad: S-tag pushed and popped, C-tag left alone, no leaks between S-VLANs, the port back on an 802.1Q bridge |
| `bridge-unaware-isolation.sh` | 2 | Two VLAN-unaware bridges learn the same MAC address separately, keep 802.1Q tags, and `bridge fdb` shows no VID of the driver |
| `two-bridges.sh` | 3 | Two bridges with a host of the same MAC address each, also after the twin has spoken; VLAN-unaware, VLAN-aware with different and with the same VLAN |
| `bridge-jumbo.sh` | 2 | Jumbo frames of many sizes between ports and to and from the CPU, compared byte by byte, and MTU 1500 afterwards |
| `bridge-vrrp.sh` | 2 | VRRP with a virtual MAC address: this switch and another router on the bridge take turns, without and with VLAN filtering |
| `bridge-leave-vlan-crash.sh` | `<port>` | Leaving a VLAN-unaware bridge while a VLAN upper exists does not crash the kernel |
| `fdb-cross-db-vlan.sh` | `<port> <port>` | Tagged host entries of a port and of its bridge: none left over, none removed for the other |
| `l2-bucket.sh` | 2 | More addresses in one bucket of the L2 table than it and the CAM take: all get their frames, move and are flushed; the same for the addresses of standalone ports |
| `l3-hw-contract.sh` | 2 | IPv4 and IPv6 routed by the switch: TTL, Time Exceeded, frames for another MAC address are bridged, longest prefix in any order |
| `l3-ipv6-host-route.sh` | 2 | IPv6 host routes to a device, without a gateway: forwarded by the switch in both directions, and nothing left once deleted |
| `l3-ipv4-host-route.sh` | 2 | The same for IPv4 (openwrt#27702), and a host route that moves from one device to another |
| `l3-mtu.sh` | 2 | Routed packets larger than the MTU of the way out: fragmented, or refused with ICMP, and forwarded by the switch again once the MTU is back; jumbo frames into a network with 1500 |
| `l3-forwarding-off.sh` | 2 | No hardware routing where Linux does not forward: `ip_forward=0` before and after the route, forwarding off on the ingress device, IPv6 `all.forwarding=0` |
| `l3-vrf.sh` | 2 | A VRF changes the routing of its own devices only: the switch routes next to an empty VRF and to the rule it leaves behind, and never what comes in through one |
| `l3-standalone-vlan-routing.sh` | 1 | Routing between VLAN uppers of one standalone port, received tagged. First after a cold boot |
| `l3-vlan-separation.sh` | 2 | Routing only from VLANs Linux routes, also while VLANs, uppers and the PVID change |
| `l3-bridge-vid.sh` | 2, `[port]` | Routes through a bridge while its VID changes, and added before its first port; the flag has to match what happens |
| `l3-isolation.sh` | 2 | Routing against port isolation: between standalone ports, from a bridge, out of the same port |
| `l3-gateway-gone.sh` | 2 | A route that waits for the switch to learn its gateway goes to hardware by itself, and lets go of the address when the neighbour goes |
| `l3-gateway-idle.sh` | 2 | A gateway that only receives stays in hardware: the driver reports it in use while the switch routes to it, and the CPU routes no more than 2 % of a one-way stream, IPv4 and IPv6 |
| `l3-gateway-move.sh` | 3 | A gateway moves between an ordinary and an isolated port without any event |
| `nexthop-conflicts.sh` | 2 | One gateway `(MAC, VID)` wanted twice: two standalone routes, a static bridge entry, a bridge route, in both orders |
| `eth-tx-reclaim.sh` | 1 | The ethernet driver frees sent frames also when nothing is received, or programs with a small send buffer stop |
| `l3-ipv6-src-route.sh` | 0 | A route next to a source-specific one is let go once deleted: its network device can be removed |
| `l3-write-failure.sh` | 2 | Routes recover from a table write that fails, and no old gateway comes back. Needs a test kernel with `l3-write-failure.diff`, skipped without |
| `tc-vs-l3.sh` | 2 | tc flower against routes: drop and trap win whichever came first, counters start at 0, `pref` order, full tables |
| `tc-flower.sh` | 2 | Every key of a tc flower rule matches what it says and nothing else; pass, trap, mirror and the counter |
| `tc-flower-lag.sh` | 3 | A tc flower rule on a member of a bond acts on that member only, also after it lost its link, left and joined again |
| `tc-flower-many.sh` | 2 | tc flower rules until the table is full, deleted and added again; overlapping ones in random order: `pref` decides, never the order of adding; rules for IPv4, IPv6 and all frames on one port |
| `nft-order.sh` | `<h1> <s1> <s2> <h2>` | Rules nft offloads (`flags offload`) act in the order of their chain, also when they come in several transactions. Needs `kmod-nft-netdev` |
| `tc-mirror.sh` | `<h1> <s1> <s2> <h2> <s3> <h3>` | Port mirror (`matchall`, `mirred egress mirror`): received, sent and CPU frames, both directions, two ports to one, and what is left once a rule is deleted |
| `tc-rate.sh` | 2 | Police on a port, for one address and for broadcasts, and a root tbf: the rate, and that others are not limited |
| `lag-hw.sh` | 3 | Bond of the first two loops: both members used, hash policies, failover, joining and leaving, routing |
| `lag-multicast.sh` | 3 | A multicast group on that bond: every frame once while members fail, leave and join, and nothing once the group is deleted |
| `port-congestion.sh` | 3 | Bursts to one port arrive while another port gets twice what it can send |
| `qos-ets-qtbf.sh` | `<h1> <swp1> <swp2> <h2>` | Root ETS (strict and weighted), TBF per queue, refused set-ups stay in software |
| `qos-prio.sh` | `<h1> <s1> <s2> <h2>` | Which priority a frame gets, seen at a full port with strict queues: from its tag, its DSCP or the port, and what `dcb app` and `dcb apptrust` change. Needs an offloaded ETS |

What the switch has to do may not be done by the CPU: that is a failure. `NOHW=1` accepts it, and then the tests pass on veth
pairs of any Linux machine, which tells a broken test from a broken switch. A `NOTE` line says what a result does not prove. A
routing test is skipped when the driver leaves no flag (`rt_offload`, `rt_trap`) on a route at all.

## Packages

- All: `bash`, `ip-full`, `ip-bridge`, `gawk`, `diffutils`. All that send: `iputils-ping`, `tcpdump`, `mausezahn`.
- `host-delivery`, `fdb-cross-db-vlan`: `kmod-macvlan`. `l3-bridge-vid`: `kmod-dummy`. `lag-hw`, `lag-multicast`, `bridge-basics` (L5), `port-separation` (8b): `kmod-bonding`. `tc-vs-l3`,
  `bridge-basics` (L4): `tc-tiny` or `tc-full`, `kmod-sched-core`, `kmod-sched-flower`.
- `tc-mirror`: `tc-tiny` or `tc-full`, `kmod-sched-core`. `qos-prio`: `tc-tiny` or `tc-full`, `ethtool-full`, `kmod-macvlan`,
  `kmod-sched-ets`, and for the DSCP cases `dcb` with `CONFIG_KERNEL_DCB=y`.
- `qos-ets-qtbf`: `tc-tiny` or `tc-full`, `ethtool-full`, `kmod-vrf`, `kmod-sched-core`, `kmod-sched-ets`, and
  `CONFIG_NET_L3_MASTER_DEV=y`.

## Other families and drivers

What is red on a family today, and why, is in [results/](results/README.md). Is yours missing or out of date? Please add it.

Only `fdb-cross-db-vlan.sh` (debugfs) and `l3-write-failure.sh` need `rtl_otto`. The far ends go into network namespaces,
which DSA drivers allow; `mlxsw`, `prestera` and `rocker` do not (6.18).
