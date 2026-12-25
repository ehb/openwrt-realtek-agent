# RTL930x

## Horaco ZX-SW82TS-L2P

RTL9302D rev B, OpenWrt main at dad8b7a10, 2026-12-22, three loops. Run by mensi
([issue 13](https://github.com/ehb/openwrt-realtek-agent/issues/13)). Of 68 tests 22 pass, 36 have red cases, 3 aborted and 7 are skipped. The
kernel log has only the message of `l3-ipv4-via-ipv6`, as on RTL838x.

All green: `bridge-basics` 18, `bridge-jumbo` 6, `bridge-leave-vlan-crash` 1, `bridge-qinq` 17, `bridge-unaware-isolation` 4,
`bridge-wire-rate` 3, `conduit-stats` 2, `eth-tx-reclaim` 3, `fdb-cross-db-vlan` 6, `l2-bucket` 9, `l3-bridge-port-vlan` 7,
`l3-bridge-vid` 8, `l3-forwarding-off` 10, `l3-gateway-gone` 4, `l3-gateway-move` 2, `l3-hw-contract` 7, `l3-ipv6-src-route` 3,
`nexthop-conflicts` 9, `port-pause` 6, `port-separation` 10, `tc-actions` 1, `tc-rate` 4.

**Fixed on main since,** and green there on this device: `bridge-vlan-leave`, `conduit-frames`, `fdb-dump`. `tc-lastused` 2, 3 and `tc-flower` A4b
should be, by 1052fed55.

**Red here, not on RTL838x:**

| Test | Passed | Red cases | Reason |
|---|---|---|---|
| `l3-vlan-separation` | 7/13 | 2, 3, 4, 6, 7, 9 | the router MAC address counts in every VLAN, so the switch also routes from VLANs that are only bridged. mensi has a fix |
| `l3-standalone-vlan-routing`, `l3-isolation` | 1/3, 3/4 | 2; 3 | a trap for moved static addresses also takes the frames of the CPU's own (ee34bf3d0). mensi has a fix |
| `port-speeds` | 8/15 | 2d, 2e, 3 | at 10 Mbit/s frames of 300 bytes pass and those of 700 do not, whoever sends them; at 100 Mbit/s three of five long frames in a burst are lost. 2.5 Gbit/s is fine. Not understood yet. The PHY is an RTL8224; openwrt#27787 is about one at 10 Mbit/s as well |
| `port-congestion`, `qos-prio`, `qos-red`, `tc-redirect` | 1/3, abort | 1, 3; 8 | they set a port to 10 Mbit/s, see `port-speeds` |
| `l3-gateway-idle` | 4/6 | 3, 6 | a third to a half of the stream is lost, where RTL838x hands it to the CPU. Perhaps openwrt#27753 |
| `l3-ipv4-host-route` | 2/8 | 2 to 6 | the routes trap, the driver leaves direct host routes to RTL83xx. mensi has a fix |
| `l3-ipv6-host-route` | 8/10 | 8 | without a free router MAC address the shorter route takes the packets, to the wrong router |
| `lag-hw` | 14/16 | 11b; 11c | with layer3+4 nothing arrives; with layer2 all stations use one member. 11c passes with a patch (mensi tested it). 11b is open: with openwrt#27818 in addition the frames reach the CPU, but they do not leave the bond |
| `tc-mirror` | 5/13 | 2, 5, 7 to 10 | the copy of an untagged frame carries a tag with VLAN 1, as on RTL931x. A patch fixes it, 11/13 (mensi tested it) |
| `tc-flower` | 54/70 | A2 | a trapped frame does not reach the other ports, openwrt#27863 |
| `tc-flower` | | K `ip_proto` | a rule for a protocol leaves out the later fragments. Not looked at yet |
| `tc-flower-many` | 7/10 | X1 | the fourth rule of a port is refused. Not looked at yet |
| `host-delivery` | 16/38 | 3d to 8d | PTP does not reach a bridge port. Not looked at yet |

**Faults of the tests, changed since:** `qos-ets-qtbf` aborted because it sent its first ping while the links were still down, and `tc-sample` was
skipped because `tc-offload-off` had left a rule on the port. `port-congestion` 2 passed although nothing arrived at all.

**openwrt#27818 works here, too:** `bridge-foreign-port` goes from 6 to 15 of 15 with it (mensi, 2026-12-25).

**Red as on [RTL838x](rtl838x.md), for the reasons given there:** `bridge-ageing` 2, 3, `bridge-ageing-range` 2, `bridge-fdb-flush` 1, 2,
`bridge-foreign-port` 1, 2, `bridge-multicast` M2, `bridge-port-vlan-upper` 1 to 5, `bridge-vrrp` 1, 3, 5, `host-delivery` a, b, e,
`l3-gateway-late` 2, `l3-ipv4-via-ipv6` 2, 3, 5, `l3-lag`, `l3-mtu` 2, 4, 6, 8a, `l3-standalone-vlan-routing` 3, `l3-vrf`, `lag-static-fdb` 1 to
9, 11, `nft-order` 4, `tc-flower` A6 and K, `tc-flower-lag`, `tc-flower-many` O1, O2, `tc-mirror` 12, 14, `tc-offload-off` 3, 4, `tc-redirect` 1,
3 to 7, `tc-shared-block` 1, 7, 9, `tc-vs-l3` 9, 10, `two-bridges` 3, 4, 7 to 11.

## Linksys LGS328C

RTL9301, Linksys LGS328C, OpenWrt main at 8cf07bd66, 2026-12-22, three loops. Run by plappermaul
([issue 10](https://github.com/ehb/openwrt-realtek-agent/issues/10)). No warnings in the kernel log.

### `run-all.sh`

Cases passed:

| Test | main |
|---|---|
| `bridge-basics` | abort, no link yet |
| `bridge-jumbo` | 6/6 |
| `bridge-leave-vlan-crash` | 1/1 |
| `bridge-multicast` | 10/11 |
| `bridge-qinq` | 10/10; 17/17 with the later cases (RTL9303, bloqaudio, 2026-12-24, openwrt#27744) |
| `bridge-unaware-isolation` | 4/4 |
| `bridge-vrrp` | 4/10 |
| `eth-tx-reclaim` | 3/3 |
| `fdb-cross-db-vlan` | 6/6 |
| `host-delivery` | 16/38 |
| `l2-bucket` | 9/9 |
| `l3-bridge-vid` | 8/8 |
| `l3-forwarding-off` | 10/10 |
| `l3-gateway-gone` | 4/4 |
| `l3-gateway-move` | 2/2 |
| `l3-hw-contract` | 7/7 |
| `l3-ipv6-host-route` | 8/10 |
| `l3-ipv6-src-route` | 3/3 |
| `l3-isolation` | 3/4 |
| `l3-mtu` | 11/19 |
| `l3-standalone-vlan-routing` | 1/2 |
| `l3-vlan-separation` | 7/13 |
| `l3-write-failure` | skipped, needs a patched driver |
| `lag-hw` | 14/15 |
| `lag-multicast` | 10/14* |
| `nexthop-conflicts` | 9/9 |
| `port-congestion` | abort, no `sch_prio` or `sch_tbf` in the image |
| `port-separation` | 10/10 |
| `qos-ets-qtbf` | 10/12 |
| `tc-flower` | 43/47* |
| `tc-rate` | 3/3 |
| `tc-vs-l3` | 9/11 |
| `two-bridges` | 4/6 |

\* The test was at fault, or may have been: `lag-multicast` did not notice that the driver refuses `mcast_flood off`, and
`tc-flower` read the link of a port too early. Both are changed since.

### Red here, green on RTL838x

- `l3-vlan-separation` 2, 3, 4, 6, 7, 9: the switch also routes frames from VLANs the bridge itself is not in, see above.
- `l3-standalone-vlan-routing` 2, `l3-isolation` 3: the route is shown as offloaded, but the CPU sends every packet, see above.
- `l3-ipv6-host-route` 8: without a free router MAC address the host route stays in software, and the shorter route in the
  hardware takes its packets to the wrong router. Not looked at yet.
- `host-delivery` d: one of four protocols is missing on `lan1`. Not looked at yet.

### Red on other families too

- `l3-mtu` 2, 6: packets larger than the MTU of the outgoing device are routed, or vanish without an ICMP message. 4: the same
  for the MTU of a route, openwrt#27773.
- `qos-ets-qtbf` T3a, T4c: PCP 0 and 1 are swapped, fixed with openwrt#27760 after this run.
- `tc-flower` A6, `tc-vs-l3` 9, 10: the rule that was added first wins, whatever its `pref`. `tc-flower` K `protocol ip`: it
  also matches tagged frames.
- `lag-hw` 11b: a bond with layer3+4, which the driver does not offload here, passes no traffic, as on RTL931x.
- `host-delivery` a, b, e and `bridge-vrrp` 1, 3, 5: addresses of a macvlan and promiscuous mode on a bridge do not reach the
  hardware.
- `two-bridges` 3, 4: one FDB per VLAN ID for all bridges.
- `bridge-multicast` M2: two groups with the same MAC address.
