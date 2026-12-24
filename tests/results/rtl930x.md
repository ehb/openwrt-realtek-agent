# RTL930x

RTL9301, Linksys LGS328C, OpenWrt main at 8cf07bd66, 2026-12-22, three loops. Run by plappermaul
([issue 10](https://github.com/ehb/openwrt-realtek-agent/issues/10)). No warnings in the kernel log.

## `run-all.sh`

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

## Red here, green on RTL838x

- `l3-vlan-separation` 2, 3, 4, 6, 7, 9: the switch also routes frames from VLANs the bridge itself is not in. Not looked at yet.
- `l3-standalone-vlan-routing` 2, `l3-isolation` 3: the route is shown as offloaded, but the CPU sends every packet. Not looked at
  yet.
- `l3-ipv6-host-route` 8: without a free router MAC address the host route stays in software, and the shorter route in the
  hardware takes its packets to the wrong router. Not looked at yet.
- `host-delivery` d: one of four protocols is missing on `lan1`. Not looked at yet.

## Red on other families too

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
