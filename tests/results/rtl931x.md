# RTL931x

RTL9311, Linksys LGS352C, OpenWrt main at 8cf07bd66, 2026-12-22, initramfs, three loops. Run by plappermaul with the
tests before 09f0a50 ([issue 8](https://github.com/ehb/openwrt-realtek-agent/issues/8)). The driver offloads no routes on this family, so
most `l3-*` tests are skipped. No warnings in the kernel log.

## `run-all.sh`

Cases passed:

| Test | main |
|---|---|
| `bridge-basics` | 18/18 |
| `bridge-jumbo` | 5/6 |
| `bridge-leave-vlan-crash` | 1/1 |
| `bridge-multicast` | 9/11 |
| `bridge-qinq` | skipped, the driver takes no port into an 802.1ad bridge; 17/17 with openwrt#27744 (RTL9313, bloqaudio, 2026-12-24) |
| `bridge-unaware-isolation` | 4/4 |
| `bridge-vrrp` | 4/10 |
| `eth-tx-reclaim` | 3/3 |
| `fdb-cross-db-vlan` | 6/6 |
| `host-delivery` | 22/38 |
| `l2-bucket` | 8/9 |
| `l3-ipv6-host-route` | 5/10* |
| `l3-ipv6-src-route` | 3/3 |
| other `l3-*`, `nexthop-conflicts` | skipped |
| `lag-hw` | 14/15 |
| `lag-multicast` | 10/14* |
| `port-congestion` | abort, no `sch_prio` in the image |
| `port-separation` | 10/10 |
| `qos-ets-qtbf` | 10/12 |
| `tc-flower` | abort* |
| `tc-rate` | 3/3 |
| `tc-vs-l3` | abort* |
| `two-bridges` | 4/6 |

\* The test was at fault, or may have been: `l3-ipv6-host-route` did not skip without route offload, `lag-multicast` did not notice
that the driver refuses `mcast_flood off`, and `tc-flower` read the link of a port too early, probably `tc-vs-l3` as well. All
four are changed since.

## What is red, and why

- `qos-ets-qtbf` T3a, T4c: frames with PCP 0 leave through queue 1 and frames with PCP 1 through queue 0. The reset values of
  the chip swap the two, and the driver does not set them.
- `lag-hw` 11b: a bond with layer3+4, which the driver does not offload here, passes no traffic. On RTL838x a bond in software
  works. Not looked at yet.
- `bridge-jumbo` 2: pings of 3200 and 8999 bytes came back damaged, in an earlier run only 8999. Not looked at yet.
- `l2-bucket` 2: of more than 8 addresses with the same hash only 8 are learnt. Not looked at yet.
- `host-delivery` a, b, e and `bridge-vrrp` 1, 3, 5: addresses of a macvlan and promiscuous mode on a bridge do not reach the
  hardware, as on RTL838x.
- `two-bridges` 3, 4: one FDB per VLAN ID for all bridges, as on RTL838x.
- `bridge-multicast` M2: two groups with the same MAC address, as on RTL838x. M11: the chip drops UDP from source port 0.
