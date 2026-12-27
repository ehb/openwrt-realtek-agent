# RTL838x

RTL8380M (D-Link DGS-1210-10P), three loops, connected to nothing but a PC.

## `run-all.sh` on main 1052fed55, 2026-12-23

One run of 85 minutes after a cold boot. Of 67 tests 31 pass, 28 have red cases and 8 are skipped. The kernel log has only the message
of `l3-ipv4-via-ipv6`, see there; it still comes during `l3-mtu`. A run on main c1de32302
with a patch for flower rules on LAG members, booted from RAM, had the same result, case by case, but for two tests: `fdb-dump` passes 8 of 8
since openwrt#27799, and `tc-flower-lag` 8 of 8 with the patch. `bridge-qinq` has seven more cases since, 17 of 17.

All green: `bridge-basics` 18, `bridge-jumbo` 6, `bridge-leave-vlan-crash` 1, `bridge-qinq` 10, `bridge-unaware-isolation` 4,
`bridge-vlan-leave` 6, `bridge-wire-rate` 5, `conduit-frames` 4, `conduit-stats` 2, `eth-tx-reclaim` 3, `fdb-cross-db-vlan` 6,
`l2-bucket` 9, `l3-bridge-port-vlan` 7, `l3-bridge-vid` 8, `l3-forwarding-off` 10, `l3-gateway-gone` 4, `l3-gateway-move` 2,
`l3-hw-contract` 7, `l3-ipv4-host-route` 8, `l3-ipv6-host-route` 10, `l3-ipv6-src-route` 3, `l3-isolation` 4, `l3-vlan-separation` 13,
`lag-hw` 16, `lag-multicast` 14, `nexthop-conflicts` 9, `port-congestion` 3, `port-separation` 10, `tc-actions` 1, `tc-lastused` 3,
`tc-rate` 4.

| Test | Passed | Red cases | Reason |
|---|---|---|---|
| `bridge-ageing` | 1/3 | 2, 3 | DSA keeps the shorter ageing time when a longer one is set, fixed in Linux 7.5 |
| `bridge-ageing-range` | 2/4 | 2, 3 | 0 means "never" to the switch, and 6872 s overflow 32 bits; 3 passes since openwrt#27897 |
| `bridge-fdb-flush` | 1/3 | 1, 2 | Linux flushes its own entries only, openwrt#27759, 3/3 with it |
| `bridge-foreign-port` | 6/15 | 1, 2 | unknown unicast does not reach bridge ports of other drivers, openwrt#27818 |
| `bridge-multicast` | 10/11 | M2 | DSA does not count the entries of a user port by MAC address |
| `bridge-port-vlan-upper` | 15/26 | 1 to 5 | the switch also forwards the frames of `lan1.10` in the bridge that has `lan1` |
| `bridge-vrrp` | 4/10 | 1, 3, 5 | an address that the router shares with a station is known in one place only |
| `fdb-dump` | 1/8 | S1 to S3, L1 to L3, B1 | the driver goes on when a netlink message is full, openwrt#27799 |
| `host-delivery` | 24/40 | 3a to 8a, 3e to 8e, 3b to 8b | a second address (macvlan) and a promiscuous bridge do not reach the hardware |
| `l3-gateway-idle` | 4/6 | 2, 5 | the CPU routes while the kernel checks a gateway that only receives, openwrt#27753 |
| `l3-gateway-late` | 5/7 | 2 (6.5 s, 14.5 s) | a route that starts to wait for its gateway can inherit the long pause of an older one |
| `l3-ipv4-via-ipv6` | 2/5 | 2, 3, 5 | IPv4 routes with an IPv6 gateway are refused. **Reboot after it**: the driver holds the bridge of the test for good |
| `l3-lag` | 5/16 | 1, 3, 6 to 11 | routes through a LAG stay with the CPU; 3b as the next one |
| `l3-mtu` | 14/23 | 2, 6, 8a; 4 | the MTU of the outgoing device is ignored; that of an IPv4 route, openwrt#27773 |
| `l3-standalone-vlan-routing` | 2/3 | 3 | the route traps for good if somebody else had the address of the gateway |
| `l3-vrf` | 4/12 | 2, 4 to 6 | the l3mdev rule, which stays after the last VRF, turns the offload off, openwrt#27774 |
| `lag-static-fdb` | 4/14 | 1 to 9, 11 | static entries on a bond are not offloaded |
| `nft-order` | 6/7 | 4 | rules are placed in the order they were added, openwrt#27761 |
| `port-pause` | 3/6 | 2 to 4 | the MAC ignores what `ethtool -A` sets with autoneg off, openwrt#27800 |
| `tc-flower` | 65/71 | A6; K | as `nft-order`; `protocol ip` also matches tagged frames; a match on port 0 or on ICMP type 0 leaves out the fragments, which have no header and count as 0 for tc |
| `tc-flower-lag` | 3/7 | 2, 3, 4, 6 | the members of a LAG look alike to a rule |
| `tc-flower-many` | 9/11 | O1, O2 | as `nft-order` |
| `tc-mirror` | 11/14 | 12 to 14 | the switch applies the port mirror and the flower rules side by side, whatever their order; 13 was a fault of the test, changed since |
| `tc-offload-off` | 5/7 | 3, 4 | a rule stays in the switch when it is deleted after `hw-tc-offload off`, all DSA drivers. **Reboot after it** |
| `tc-redirect` | 16/31 | 1, 3 to 6 | the redirect obeys port isolation and the VLAN tag of the target |
| `tc-shared-block` | 3/6 | 1, 7, 9 | a rule for a block of two ports is refused for the second one |
| `tc-vs-l3` | 10/12 | 9, 10 | as `nft-order` |
| `two-bridges` | 4/11 | 3, 4, 7 to 11 | one FDB per VID: VLAN-aware bridges with the same VID share it |

Skipped, as main or the image does not have the function: `bridge-hairpin`, `l3-flowtable`, `l3-write-failure` (needs
`l3-write-failure.diff`), `ptp-hwtstamp`, `qos-ets-qtbf`, `qos-prio`, `qos-red`, `tc-sample` and most of `tc-actions`.

**Main 694008109 with the open pull requests #27061, #27753, #27761, #27773, #27774, #27800, #27809, #27818, #27823 and #27834 and two that
are not sent yet, 2026-12-24:** no case got worse. The cases that name one of these numbers pass, also `l3-gateway-late`, `tc-flower-lag`,
`tc-flower-many` and `tc-vs-l3`. `tc-rate` 14 of 15 with `matchall` police (2d: DSA does not tell the driver the protocol), `qos-ets-qtbf` 12
and `qos-prio` 3 with ETS and TBF.

`cpu-forward-rate`: 10600 packets/s on main, 14500 with the new version of #27061 (a runtime switch in one boot), 15100 with all of the above.

**Main 792357f2e with all fixes that are not merged yet, 2026-12-24** (branch [realtek-838x-wip-stack](https://github.com/ehb/openwrt/tree/realtek-838x-wip-stack),
see its `STACK.md`): of 69 tests 60 pass, 6 have red cases, 3 are skipped. Red are `bridge-fdb-flush` and `bridge-multicast` M2 as on main,
`two-bridges` 4 (tagged ports in both bridges), one case of `bridge-hairpin`, a bug of the Linux bridge, `tc-redirect` 8b, where one frame
of 44 was missing (green in five more runs), and `rx-checksum`. `cpu-forward-rate`: 17900 packets/s.

Two tests came after the table. That branch does not touch what they check, so main is the same:
- `rx-checksum` 0 of 5: the driver calls every TCP, UDP and ICMP checksum right, but the switch only checks the frame, openwrt#26031.
- `bridge-bad-source` 2 of 8: the switch forwards frames whose source is a group address, broadcast or all zeros, and learns the zeros. With
  bit 9 of 0x3200 set by hand 6 of 8, only the zeros are left.

`l3-vlan-many` came later still: 7 of 7 on main 792357f2e with openwrt#27860, where the switch routes 251 of the 300 VLANs, and on the
branch above, where it routes 124.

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
