# RTL838x

RTL8380M (D-Link DGS-1210-10P), three loops, connected to nothing but a PC.

## Every test on main and with all our patches

Cases passed of all cases. **Bold** is red, "skip" means that the driver or the image does not have the function, "-" that there is no result.

- **main** is 30e256f72 (2026-12-27). Tests that no merged change concerned since, as far as we can tell, last ran on 1052fed55 (2026-12-23).
- **WIP stack** is that main with all fixes and features that are not merged yet: branch
  [realtek-838x-wip-stack](https://github.com/ehb/openwrt/tree/realtek-838x-wip-stack), whose `STACK.md` names the commits behind each test.
  One run of all tests, 2026-12-28. The kernel log has no warnings.
- **The same stack merged onto openwrt/openwrt#28045**, which splits the L3 code (its state of 2026-12-28, 659765b00c): the 23 tests that touch
  the moved code have the same result, case by case. `tc-redirect` has four new cases there, 37 of 37.
- A test can have more cases with the stack than on main, as it skips what the driver refuses.

Green means that the switch behaves as Linux does. For a few cases that means the frames go to the CPU, because the chip cannot do it by
itself. A test that is red or skipped on another family, and green here, is worth a look into the SDK of that family.

<!-- table -->
| Test | main | WIP stack | Why main is red or skips it |
|---|---|---|---|
| `bridge-ageing` | **1/3** | 3/3 | DSA keeps the shorter ageing time when a longer one is set, fixed in Linux 7.5 |
| `bridge-ageing-range` | **3/4** | 4/4 | 0 means "never" to the switch |
| `bridge-bad-source` | **2/8** | 8/8 | the switch forwards frames whose source is a group address, broadcast or all zeros, openwrt#27860 |
| `bridge-fdb-flush` | **1/3** | 3/3 | Linux flushes its own entries only, openwrt#27759 |
| `bridge-foreign-port` | **6/15** | 18/18 | unknown unicast does not reach bridge ports of other drivers, openwrt#27818 |
| `bridge-multicast` | **10/11** | **10/11** | M2: DSA does not count the entries of a user port by MAC address. A kernel series by glavvra4 fixes it |
| `bridge-port-vlan-upper` | **15/26** | 26/26 | the switch also forwards the frames of `lan1.10` in the bridge that has `lan1` |
| `bridge-vrrp` | **4/10** | 15/15 | an address that the router shares with a station is known in one place only |
| `host-delivery` | **24/40** | 39/39 | a second address (macvlan) and a promiscuous bridge do not reach the hardware |
| `l3-bridge-vid` | **8/9** | 9/9 | 3a: the driver looks for a gateway 0.0.0.0, openwrt#27823 |
| `l3-gateway-late` | **5/7** | 7/7 | a route that starts to wait for its gateway can inherit the long pause of an older one, openwrt#27823 |
| `l3-hw-contract` | **8/12** | 12/12 | broadcast addresses (openwrt#28019) and packets with IP options (openwrt#28032) are routed in hardware |
| `l3-ipv4-via-ipv6` | **2/5** | 6/6 | IPv4 routes with an IPv6 gateway are refused. **Reboot after it**: the driver holds the bridge of the test for good |
| `l3-lag` | **5/16** | 16/16 | routes through a LAG stay with the CPU |
| `l3-mtu` | **16/23** | 23/23 | the MTU of the outgoing device is ignored |
| `l3-standalone-vlan-routing` | **2/3** | 3/3 | the route traps for good if somebody else had the address of the gateway, openwrt#27823 |
| `lag-static-fdb` | **4/14** | 19/19 | static entries on a bond are not offloaded |
| `nft-order` | **6/7** | 7/7 | rules are placed in the order they were added, openwrt#27761 |
| `rx-checksum` | **0/5** | 5/5 | the driver calls every TCP and UDP checksum right, but the switch only checks the frame, openwrt#27999 |
| `tc-flower` | **76/84** | 141/141 | as `nft-order`; `protocol ip` also matches tagged frames; a match on port 0 or on ICMP type 0 leaves out the fragments, which have no header and count as 0 for tc |
| `tc-flower-lag` | **3/10** | 12/12 | the members of a LAG look alike to a rule, openwrt#27834 |
| `tc-flower-many` | **14/17** | 21/21 | as `nft-order`, openwrt#27761 |
| `tc-mirror` | **12/14** | 15/15 | the switch applies the port mirror and the flower rules side by side, whatever their order |
| `tc-offload-off` | **5/7** | 6/6 | a rule stays in the switch when it is deleted after `hw-tc-offload off`, all DSA drivers. **Reboot after it** |
| `tc-redirect` | **16/31** | 33/33 | the redirect obeys port isolation and the VLAN tag of the target |
| `tc-shared-block` | **3/6** | 11/11 | a rule for a block of two ports is refused for the second one |
| `tc-vs-l3` | **10/12** | 12/12 | as `nft-order`, openwrt#27761 |
| `two-bridges` | **4/12** | **11/12** | one FDB per VID: VLAN-aware bridges with the same VID share it. 4 stays red: tagged ports in both bridges |
| `bridge-hairpin` | skip | **39/40** | main refuses hairpin mode. The one red case with the stack, 5b, is a bug of the Linux bridge |
| `fdb-dump` | - | 9/9 | not run since openwrt#27799 was merged, which fixes it |
| `l3-flowtable` | skip | skip | the driver offloads no flows on this family |
| `l3-write-failure` | skip | skip | needs an image with `l3-write-failure.diff` |
| `port-pause` | - | 6/6 | not run since openwrt#27800 was merged, which fixes it |
| `ptp-hwtstamp` | skip | skip | no hardware timestamps in the driver |
| `qos-ets-qtbf` | skip | 13/13 | main offloads no ETS and no TBF here |
| `qos-prio` | skip | 5/5 | main offloads no ETS here |
| `qos-red` | skip | 10/10 | main offloads no RED here |
| `tc-sample` | skip | 15/15 | main does not sample |
| `write-fault` | - | skip | needs an image with `write-fault.diff` |
| `bridge-basics` | 18/18 | 18/18 |  |
| `bridge-jumbo` | 6/6 | 6/6 |  |
| `bridge-leave-vlan-crash` | 1/1 | 1/1 |  |
| `bridge-qinq` | 10/10 | 17/17 |  |
| `bridge-unaware-isolation` | 4/4 | 4/4 |  |
| `bridge-vlan-leave` | 6/6 | 6/6 |  |
| `bridge-wire-rate` | 5/5 | 5/5 |  |
| `conduit-frames` | 4/4 | 4/4 |  |
| `conduit-stats` | 2/2 | 2/2 |  |
| `eth-tx-reclaim` | 3/3 | 3/3 |  |
| `fdb-cross-db-vlan` | 6/6 | 6/6 |  |
| `l2-bucket` | 9/9 | 9/9 |  |
| `l3-bridge-port-vlan` | 7/7 | 7/7 |  |
| `l3-forwarding-off` | 10/10 | 10/10 |  |
| `l3-gateway-gone` | 4/4 | 4/4 |  |
| `l3-gateway-idle` | 6/6 | 6/6 |  |
| `l3-gateway-move` | 2/2 | 2/2 |  |
| `l3-ipv4-host-route` | 8/8 | 8/8 |  |
| `l3-ipv6-host-route` | 10/10 | 10/10 |  |
| `l3-ipv6-src-route` | 3/3 | 3/3 |  |
| `l3-isolation` | 4/4 | 4/4 |  |
| `l3-table-full` | 4/4 | 4/4 |  |
| `l3-vlan-many` | 7/7 | 7/7 |  |
| `l3-vlan-separation` | 13/13 | 13/13 |  |
| `l3-vrf` | 22/22 | 22/22 |  |
| `l3-zero-prefix` | 9/9 | 9/9 |  |
| `lag-hw` | 16/16 | 16/16 |  |
| `lag-multicast` | 14/14 | 14/14 |  |
| `nexthop-conflicts` | 9/9 | 9/9 |  |
| `port-congestion` | 3/3 | 3/3 |  |
| `port-separation` | 10/10 | 10/10 |  |
| `port-speeds` | 15/15 | 15/15 |  |
| `tc-actions` | 1/1 | 21/21 |  |
| `tc-lastused` | 5/5 | 3/3 |  |
| `tc-rate` | 4/4 | 26/26 |  |
<!-- /table -->

`cpu-forward-rate` measures how many packets per second the CPU routes: 10600 on main 1052fed55, 20200 with the stack.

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
- `sch_red`: the driver does not offload it here. The chip has a simple form (SRED in the SDK), and it works: a fixed loss rate between
  two thresholds. It is switched for all ports at once, the others keep their behaviour with the right thresholds.
- `tc_actions` `mirred redirect` (`skip_sw`): isolation drops redirects between front ports, also with `force=1`, and
  `COPY_TO_PORT` with `DROP` drops the copy as well. `2nd_vlan_push`: no `goto chain`, no egress ACL offload.
- `tc_flower` (`skip_sw`): no fields for `ip_ttl`, `mpls_*`, `erspan_opts`; `ip_flags` fails at `act_gact continue`. The other 8
  can pass.

What the driver does not do yet: `gact ok` (`pass`) in `tc_actions`. `bridge_vlan_mcast` "router port only" passed once mausezahn
was fixed; recheck before you work on router ports (openwrt#18780).
