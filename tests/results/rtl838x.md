# RTL838x

RTL8380M (D-Link DGS-1210-10P), three loops, connected to nothing but a PC.

## `run-all.sh` on main d7f5a2a31, 2026-12-22

One run of 60 minutes after a cold boot, no message in the kernel log. Of 47 tests 27 pass, 17 have red cases and 3 are skipped.
Four tests that are newer ran on their own right after it.

All green: `bridge-basics` 18, `bridge-jumbo` 6, `bridge-leave-vlan-crash` 1, `bridge-qinq` 10, `bridge-unaware-isolation` 4,
`eth-tx-reclaim` 3, `fdb-cross-db-vlan` 6, `l2-bucket` 9, `l3-bridge-port-vlan` 7, `l3-bridge-vid` 8, `l3-forwarding-off` 10,
`l3-gateway-gone` 4, `l3-gateway-move` 2, `l3-hw-contract` 7, `l3-ipv4-host-route` 8, `l3-ipv6-host-route` 10, `l3-ipv6-src-route` 3,
`l3-isolation` 4, `l3-standalone-vlan-routing` 2, `l3-vlan-separation` 13, `lag-hw` 16, `lag-multicast` 14, `nexthop-conflicts` 9,
`port-congestion` 3, `port-separation` 10, `tc-mirror` 11, `tc-rate` 2.

| Test | Passed | Red cases | Reason |
|---|---|---|---|
| `bridge-ageing` | 1/3 | 2, 3 | DSA keeps the shorter ageing time when a longer one is set, fixed in Linux 7.5 |
| `bridge-ageing-range` | 2/4 | 2, 3 | 0 means "never" to the switch, and 6872 s overflow 32 bits |
| `bridge-foreign-port` | 6/15 | 1, 2 | unknown unicast does not reach bridge ports of other drivers |
| `bridge-multicast` | 10/11 | M2 | DSA does not count the entries of a user port by MAC address |
| `bridge-vrrp` | 4/10 | 1, 3, 5 | an address that the router shares with a station is known in one place only |
| `conduit-frames` | 3/4 | 2 | frames that eth0 sends itself leave at the port of an earlier frame |
| `fdb-dump` | 3/8 | S1 to S3, L3, B1 | 467 of 1000 addresses missing: the driver goes on when a netlink message is full |
| `host-delivery` | 24/40 | 3a to 8a, 3e to 8e, 3b to 8b | a second address (macvlan) and a promiscuous bridge do not reach the hardware |
| `l3-gateway-idle` | 4/6 | 2, 5 | the CPU routes while the kernel checks a gateway that only receives, openwrt#27753 |
| `l3-ipv4-via-ipv6` | 2/5 | 2, 3, 5 | IPv4 routes with an IPv6 gateway are refused. **Reboot after it**: the driver holds the bridge of the test for good |
| `l3-mtu` | 11/19 | 2, 6; 4 | the MTU of the outgoing device is ignored; that of an IPv4 route, openwrt#27773 |
| `l3-vrf` | 4/12 | 2, 4 to 6 | the l3mdev rule, which stays after the last VRF, turns the offload off, openwrt#27774 |
| `lag-static-fdb` | 4/14 | 1 to 9, 11 | static entries on a bond are not offloaded |
| `nft-order` | 6/7 | 4 | rules are placed in the order they were added, openwrt#27761 |
| `tc-flower` | 46/50 | A6; K `protocol ip` | as `nft-order`; `protocol ip` also matches tagged frames |
| `tc-flower-lag` | 3/7 | 2, 3, 4, 6 | the members of a LAG look alike to a rule |
| `tc-flower-many` | 9/11 | O1, O2 | as `nft-order` |
| `tc-offload-off` | 5/7 | 3, 4b | a rule stays in the switch when it is deleted after `hw-tc-offload off`, all DSA drivers. **Reboot after it** |
| `tc-redirect` | 10/20 | 1, 3a, 4e to 7 | the redirect obeys port isolation and the VLAN tag of the target |
| `tc-vs-l3` | 10/12 | 9, 10 | as `nft-order` |
| `two-bridges` | 4/6 | 3, 4 | one FDB per VID: VLAN-aware bridges with the same VID share it |

Skipped: `l3-write-failure` (needs `l3-write-failure.diff`, 17/17 with it), `qos-ets-qtbf` and `qos-prio` (no ETS offload on main).

### Newer tests

These are not in the run above. They ran on 2026-12-23, on main with fixes that do not touch what they check.

| Test | Passed | Red cases | Reason |
|---|---|---|---|
| `bridge-fdb-flush` | 1/3 | 1, 2 | Linux flushes its own entries only, openwrt#27759, 3/3 with it |
| `bridge-port-vlan-upper` | 15/26 | 1 to 5 | the switch also forwards the frames of `lan1.10` in the bridge that has `lan1` |
| `bridge-vlan-leave` | 4/6 | 2, 4 | the switch keeps the addresses learnt in a VLAN after the port has left it |
| `bridge-wire-rate` | 5/5 | | |
| `conduit-stats` | 2/3 | 3 | the byte counters of eth0 have 32 bits and start again after 4 GiB, only seen with `LONG=1` |
| `l3-lag` | 5/16 | 1, 3, 6 to 11 | routes through a LAG stay with the CPU; 3b as the next one |
| `l3-standalone-vlan-routing` | 2/3 | 3 | the route traps for good if somebody else had the address of the gateway |
| `port-pause` | 3/6 | 2 to 4 | the MAC ignores what `ethtool -A` sets with autoneg off |
| `tc-mirror` | 11/14 | 12 to 14 | the switch applies the port mirror and the flower rules side by side, whatever their order |
| `two-bridges` | 4/11 | 3, 4, 7 to 11 | as above, with more cases |

They skip themselves, as main does not have the function: `bridge-hairpin`, `l3-flowtable`, `ptp-hwtstamp`, `qos-red`, `tc-sample` and
most of `tc-actions`.

With fixes that are not merged yet all of these pass, except `bridge-multicast` M2, `two-bridges` 4 (tagged ports in both bridges) and
what only runs with the newest of them.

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
