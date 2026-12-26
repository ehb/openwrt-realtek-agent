# RTL931x

RTL9311, Linksys LGS352C, three loops. Run by plappermaul ([issue 8](https://github.com/ehb/openwrt-realtek-agent/issues/8)).

## `run-all.sh` on main 792357f2e, 2026-12-24

Of 67 tests 20 pass, 17 have red cases and 30 are skipped. No warnings in the kernel log. The driver offloads neither
routes nor flower rules on this family, so most `l3-*` and many `tc-*` tests are skipped.

All green: `bridge-basics` 18, `bridge-leave-vlan-crash` 1, `bridge-qinq` 17, `bridge-unaware-isolation` 4, `bridge-vlan-leave` 6,
`bridge-wire-rate` 3, `conduit-frames` 4, `conduit-stats` 2, `eth-tx-reclaim` 3, `fdb-cross-db-vlan` 6, `fdb-dump` 7,
`l3-ipv4-via-ipv6` 6, `l3-ipv6-src-route` 3, `port-separation` 10, `qos-ets-qtbf` 12, `qos-prio` 3, `tc-actions` 1,
`tc-rate` 3. `tc-flower` 8 and `tc-redirect` 21 passed too, but they say nothing: the driver took none of their rules, and the tests counted that
as a pass. They are skipped since.

| Test | Passed | Red cases | Reason |
|---|---|---|---|
| `bridge-ageing` | 1/3 | 2, 3 | as on RTL838x: DSA keeps the shorter ageing time, fixed in Linux 7.5 |
| `bridge-fdb-flush` | 1/3 | 1, 2 | as on RTL838x: Linux flushes its own entries only, openwrt#27759 |
| `bridge-foreign-port` | 6/15 | 1, 2 | as on RTL838x: openwrt#27818 |
| `bridge-jumbo` | 5/6 | 2 | one ping of 2000 bytes came back damaged. It was 8999 in the first run, 3200 and 8999 in the second. Not looked at yet |
| `bridge-multicast` | 9/11 | M2; M11 | as on RTL838x; the chip drops UDP from source port 0 |
| `bridge-port-vlan-upper` | 11/24 | 1 to 5 | as on RTL838x: the switch also forwards the frames of `lan1.10` in the bridge that has `lan1` |
| `bridge-vrrp` | 4/10 | 1, 3, 5 | as on RTL838x: an address that the router shares with a station is known in one place only |
| `host-delivery` | 22/38 | a, b, e | as on RTL838x: a second address (macvlan) and a promiscuous bridge do not reach the hardware |
| `l2-bucket` | 8/9 | 3 | all 80 addresses got their frames, but only 75 of the 80 frames they sent were seen. Probably the test: this family reads its counters every 3 s, and it looked after 2. Changed since |
| `l3-bridge-port-vlan` | 5/7 | 1a, 1b | as `bridge-port-vlan-upper` |
| `lag-hw` | 14/16 | 11b; 11c | with layer3+4 nothing arrives; with layer2 all 16 stations use one member. Patches exist, not tested on this family |
| `lag-static-fdb` | 4/14 | 1 to 9, 11 | as on RTL838x: static entries on a bond are not offloaded |
| `port-congestion` | 2/3 | 3 | while another port is full, 4.7 % of bursts to a free one are lost. Not looked at yet |
| `tc-mirror` | 5/14 | 2, 5, 7 to 10, 12 | the copy of an untagged frame carries a tag with VLAN 1. Changed on main since 171a771d4, not tested on this family |
| `two-bridges` | 4/11 | 3, 4, 7 to 11 | as on RTL838x: one FDB per VID |

Red through a fault of the test: `l3-gateway-idle` and `l3-lag` should be skipped without route offload, `tc-mirror` 13 and 14 without
flower offload. `bridge-ageing-range` was skipped because busybox `sleep` took no fractions there. All four are changed since.

Since the run of 2026-12-22 on 8cf07bd66 (33 tests, 8 green): `qos-ets-qtbf` passes with openwrt#27760, and `bridge-qinq` with
openwrt#27744, also on RTL9313 (bloqaudio).
