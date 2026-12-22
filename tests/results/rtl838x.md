# RTL838x

RTL8380M (D-Link DGS-1210-10P), three loops, connected to nothing but a PC.

## Main a385966ed, 2026-12-22

openwrt#27421 is merged by now, and with it most of what was red below. Run again so far, cases passed:

| Test | main | Red |
|---|---|---|
| `bridge-basics` | 18/18 | |
| `l3-bridge-vid`, `l3-forwarding-off`, `l3-gateway-gone`, `l3-gateway-move`, `l3-hw-contract` | 8/8, 10/10, 4/4, 2/2, 7/7 | |
| `l3-ipv4-host-route`, `l3-ipv6-host-route`, `l3-isolation`, `l3-vlan-separation`, `nexthop-conflicts` | 8/8, 10/10, 4/4, 13/13, 9/9 | |
| `l3-gateway-idle` | 4/6 | 2, 5: the CPU routes while the kernel checks a gateway that only receives, openwrt#27753 |
| `l3-mtu` | 11/19 | 2a to 2c, 6a to 6c: the MTU of the outgoing device is ignored; 4a, 4b: that of an IPv4 route |
| `l3-vrf` | 4/10 | 2, 4, 5: the l3mdev rule, which stays after the last VRF, turns the offload off |
| `l3-write-failure` | 17/17 | with `l3-write-failure.diff`, in a kernel of its own |

With openwrt#27761 on top: `tc-vs-l3` 12/12, `tc-flower` 47/48 (`protocol ip` also matches tagged frames), `tc-flower-lag` 3/7 (a rule on
a member of a LAG never matches), `tc-mirror` 11/11, `port-congestion` 3/3, `lag-hw` 15/15.

New and not run on a switch yet: `nft-order`, and `tc-flower-many` since its rules carry both addresses.

## `run-all.sh` on main b46cd5b9d, 2026-12-17

Most of what is red on main is fixed by openwrt#27421, so the second column is main with that pull request, in the same night.

Cases passed:

| Test | main | with openwrt#27421 |
|---|---|---|
| `bridge-basics` | 10/17 | 11/17 |
| `bridge-leave-vlan-crash` | crash | 1/1 |
| `bridge-multicast` | 2/10 | 9/10 |
| `bridge-qinq` | 7/10 | 10/10 |
| `bridge-unaware-isolation` | 2/4 | 4/4 |
| `eth-tx-reclaim` | 1/3 | 2/3 |
| `fdb-cross-db-vlan` | 4/6 | 6/6 |
| `host-delivery` | 20/32 | 21/32 |
| `l2-bucket` | 7/8** | 9/9 |
| `l3-bridge-vid` | 0/1 | 8/8 |
| `l3-gateway-gone` | 3/4 | 4/4 |
| `l3-gateway-move` | 2/2 | 2/2 |
| `l3-hw-contract` | 6/6 | 7/7 |
| `l3-ipv6-src-route` | 3/3 | 3/3 |
| `l3-isolation` | 1/4 | 4/4 |
| `l3-standalone-vlan-routing` | 1/2 | 2/2 |
| `l3-vlan-separation` | 13/13 | 13/13 |
| `l3-write-failure` | skipped* | 16/16* |
| `lag-hw` | 14/15 | 15/15 |
| `nexthop-conflicts` | 5/9 | 9/9 |
| `port-separation` | 7/9 | 9/9 |
| `qos-ets-qtbf` | abort | skipped |
| `tc-flower` | 27/32 | 29/32 |
| `tc-rate` | 2/2 | 2/2 |
| `tc-vs-l3` | 10/12 | 10/12 |
| `two-bridges` | 2/6 | 4/6 |

Added since: `bridge-multicast` M11 (UDP from source port 0) passes on main b4e9ce138 (2026-12-22), and `host-delivery` 3e to 8e
fail on main with 3a to 8a, as the second address never reaches the CPU.
On main 228299a66 (2026-12-22) `tc-flower` passes 46 of 48: the `vlan_id` cases are fixed by openwrt#27619. Red are A6 (rules are
placed in the order they were added, as in `tc-vs-l3` 9 and 10) and a `protocol ip` rule that also matches tagged frames.

\* With `l3-write-failure.diff`, in a kernel of its own; not tried on main.

\*\* Case 8 is newer than the run on main.

`bridge-leave-vlan-crash` was left out on main, where it reboots the switch. `qos-ets-qtbf` needs a driver that offloads ETS; on
main it stops earlier, at tagged frames on a standalone port. Neither driver offloads police or a root tbf, so of `tc-rate` only
the controls ran, and of `tc-flower` the DSCP, VLAN priority, `indev` and `pass` cases stay in software.

## Why

Red on main, green with openwrt#27421:

| Cases | Reason |
|---|---|
| `bridge-leave-vlan-crash` | leaving a bridge with a VLAN upper crashes the kernel |
| most of `bridge-multicast`, `bridge-qinq`, `bridge-unaware-isolation`, `nexthop-conflicts`, `l3-standalone-vlan-routing`, `port-separation` 1 and 9 (the controls), `bridge-basics` U5 and L1 | standalone ports filter by VLAN and look up frames in the FDB of whatever VLAN they come in with. The far ends of the loops are standalone ports |
| `host-delivery` 5a to 7a "own", `fdb-cross-db-vlan` 2, 4b | addresses that are not entered |
| `l3-isolation` 1 to 3, `nexthop-conflicts` 1c, 2b, 3b, `lag-hw` 12 | the gateway of the test is cabled to the same switch, and its port drops the frame at the route's own next hop entry. A gateway of its own is not affected |
| `two-bridges` 1, 5 | one FDB for all VLAN-unaware bridges |
| `l3-bridge-vid` | routes through a VLAN-unaware bridge stay with the CPU |
| `l3-gateway-gone` 2 | a route whose gateway the switch has not learnt waits for the next update of the neighbour |
| `l2-bucket` 4 | the far end is a standalone port and finds the static entry of the bridge, as both use one FDB |
| `tc-flower` tagged control, `vlan_id` | standalone ports drop tagged frames |

Red with openwrt#27421 as well:

| Cases | Reason | Pull request |
|---|---|---|
| `bridge-basics` U3, A3 | the flood flags of a port are ignored | openwrt#27387 |
| `bridge-basics` U2, A2, L3 | an entry added from outside, or a locked one, does not move with its host | openwrt#27365 |
| `bridge-basics` L1 | a locked port forwards frames from an address known on another port, or from that of the bridge | openwrt#27365 |
| `eth-tx-reclaim` 2, 3 | `rteth` frees sent frames only when it receives something or needs the place in the ring. 3 depends on what else arrives: more than 30 s on main, 1 s in the other run | |
| `tc-flower` `vlan_id` against untagged frames and priority tags | a rule with a VLAN ID also matches the PVID of frames without one | |
| `tc-vs-l3` 9, 10 | rules are placed in the order they were added, not by `pref` | |
| `two-bridges` 3, 4 | one FDB per VID: VLAN-aware bridges with the same VID share it | |
| `host-delivery` 3a, 4a, 5a, 7a, 8a "second", 3b to 8b | macvlan on a bridge and a promiscuous bridge do not reach the hardware | |
| `bridge-multicast` M2 | DSA does not count the entries of a user port by MAC address: a gap of the kernel | |

With lockdep `host-delivery` can report "inconsistent lock state" in `macvlan_process_broadcast` (the log names
`macvlan_common_newlink`): a bug of macvlan on 32-bit CPUs. Lockdep is off after it, so run the others first.

## Kernel selftests

With `WAIT_TIME=3 PING_COUNT=3 PING_TIMEOUT=2`. The router tests ran on an older main (627e6a560):

| Test | Passed |
|---|---|
| bridge_vlan_unaware, bridge_vlan_aware, bridge_locked_port | 2/9, 9/13, 3/8 |
| bridge_mdb (without its large dump) | 20/24 |
| router, router_bridge, router_vid_1, router_broadcast, router_bridge_vlan | 9/9, 10/10, 2/2, 16/16, 3/9 |

What does not work:
- `sch_red`: the driver does not offload it here. The chip has a simple form for the whole switch (SRED in the SDK), nobody has tried it.
- `tc_actions` `mirred redirect` (`skip_sw`): isolation drops redirects between front ports, also with `force=1`, and
  `COPY_TO_PORT` with `DROP` drops the copy as well. `2nd_vlan_push`: no `goto chain`, no egress ACL offload.
- `tc_flower` (`skip_sw`): no fields for `ip_ttl`, `mpls_*`, `erspan_opts`; `ip_flags` fails at `act_gact continue`. The other 8
  can pass.

What the driver does not do yet: `gact ok` (`pass`) in `tc_actions`. `bridge_vlan_mcast` "router port only" passed once mausezahn
was fixed; recheck before you work on router ports (openwrt#18780).
