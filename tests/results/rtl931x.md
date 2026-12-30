# RTL931x

RTL9311, Linksys LGS352C, three loops. Run by plappermaul ([issue 8](https://github.com/ehb/openwrt-realtek-agent/issues/8)).

## `run-all.sh` on main c8cda1bec9, 2026-12-30

Of 78 tests 30 pass, 13 have red cases and 35 are skipped or aborted: 285 cases pass, 73 are red. No warnings in the kernel log. The driver
offloads neither routes nor flower rules on this family, so most `l3-*` and many `tc-*` tests are skipped.

All green: `bridge-ageing` 3, `bridge-bad-source` 8, `bridge-basics` 18, `bridge-foreign-port` 18, `bridge-jumbo` 6, `bridge-leave-vlan-crash` 1,
`bridge-qinq` 17, `bridge-unaware-isolation` 4, `bridge-vlan-leave` 6, `bridge-wire-rate` 3, `conduit-frames` 4, `conduit-stats` 2, `eth-tx-reclaim` 3,
`fdb-cross-db-vlan` 6, `fdb-dump` 7, `l3-ipv4-via-ipv6` 6, `l3-ipv6-src-route` 3, `l3-switch-macs` 2, `l3-zero-prefix` 9, `port-separation` 10,
`port-speeds` 15, `qos-ets-qtbf` 13, `qos-prio` 3, `tc-mirror` 13, `tc-rate` 3. `nft-order`, `tc-actions`, `tc-offload-off`, `tc-redirect` and
`tc-shared-block` passed only their cases without an offloaded rule.

| Test | Passed | Red cases | Reason |
|---|---|---|---|
| `bridge-ageing-range` | 3/4 | 2 | as on RTL838x: 0 means "never" to the switch |
| `bridge-fdb-flush` | 1/3 | 1, 2 | as on RTL838x: Linux flushes its own entries only, openwrt#27759 |
| `bridge-multicast` | 9/11 | M2; M11 | as on RTL838x; the chip drops UDP from source port 0 |
| `bridge-port-vlan-upper` | 13/24 | 1 to 5 | as on RTL838x: the switch also forwards the frames of `lan1.10` in the bridge that has `lan1` |
| `bridge-vrrp` | 5/11 | 1, 3, 5 | as on RTL838x: an address that the router shares with a station is known in one place only |
| `host-delivery` | 24/40 | a, b, e | as on RTL838x: a second address (macvlan) and a promiscuous bridge do not reach the hardware |
| `l2-bucket` | 6/9 | 5, 6, 8 | a static address whose hash bucket is full goes into the CAM, where this family does not look: a port in no bridge gets no frames for it. A [fix](https://github.com/ehb/openwrt/tree/realtek-931x-wip-l2-cam) exists, not tested on this family |
| `l3-bridge-port-vlan` | 5/7 | 1a, 1b | as on RTL839x: with a VLAN device on a port of a VLAN-aware bridge the router reaches neither side: the switch has no L2 entry for the MAC address of the port in the VLAN of the device. On RTL838x a fix makes it pass, it is not on main yet |
| `lag-hw` | 15/16 | 11b | open, as on [RTL930x](rtl930x.md): with layer3+4, which the driver does not offload here, nothing arrives. There a patch that forgets the addresses behind the bond gets the frames to the CPU, but they do not leave the bond |
| `lag-static-fdb` | 5/19 | 1 to 9, 11, 15 to 18 | as on RTL838x: static entries on a bond are not offloaded |
| `port-congestion` | 2/3 | 3 | bursts to one port lose 10 % while another port is full (4.7 % on 2026-12-24), [issue 23](https://github.com/ehb/openwrt-realtek-agent/issues/23) |
| `rx-checksum` | 0/5 | 1 to 5 | as on RTL838x: the driver calls every checksum right, openwrt#27999 |
| `two-bridges` | 7/16 | 3, 4, 7 to 13 | as on RTL838x: one FDB per VID |

`qos-red` was aborted through a fault of the test: it measured the rate over 7 s, and this family reads its counters only every 3 s. Changed since.

Green since the run of 2026-12-24 on 792357f2e (67 tests, 20 green):

- `bridge-ageing` with openwrt#28131, `bridge-foreign-port` with openwrt#27818, `tc-mirror` with openwrt#27884 and `lag-hw` 11c with openwrt#27885
- `bridge-jumbo` with openwrt#27865, which turns the L2 cache on: each run before that had one or two damaged pings

`l2-bucket` 5, 6 and 8 were green in that run. Until openwrt#27933 the switch trapped every frame into a port outside a bridge whose source is
the address of another port of its own, as in this test. That probably hid the fault, but it was not measured.

## Plasma Cloud PSX28

RTL9312 with RTL8224 PHYs, OpenWrt main at 1e7005674, 2026-12-27, three loops. Run by plappermaul
([issue 19](https://github.com/ehb/openwrt-realtek-agent/issues/19)). Of 75 tests 22 pass, 18 have red cases and 35 are skipped or aborted. No warnings in
the kernel log.

**Red here, not on the LGS352C:**

| Test | Passed | Red cases | Reason |
|---|---|---|---|
| `port-speeds` | 7/15 | 2c to 2e, 3 | at 10 Mbit/s no frame of 700 bytes or more arrives, at 100 Mbit/s some large ones are lost, with CRC errors at the receiver. The same as on the Hasivo S5800W-24GT-6S+ (RTL9313, same PHY), where openwrt#27984 fixes it |
| `port-congestion` | 0/3 | 1 to 3 | needs a port at 10 Mbit/s, see `port-speeds` |
| `qos-ets-qtbf` | 9/13 | T3a to T3d | the same |
| `qos-prio` | aborted | | the same |

`bridge-jumbo` passes all 6 here.

**Red as on the LGS352C or on [RTL838x](rtl838x.md), some of it fixed on main since:** `bridge-ageing` 2, 3, `bridge-ageing-range` 2, `bridge-bad-source` 1, 2, `bridge-fdb-flush` 1, 2,
`bridge-foreign-port` 1, 2, `bridge-multicast` M2, M11, `bridge-port-vlan-upper` 1 to 5, `bridge-vrrp` 1, 3, 5, `host-delivery` a, b, e,
`l2-bucket` 5, 6, 8, `l3-bridge-port-vlan` 1, `lag-hw` 11b, 11c, `lag-static-fdb` 1 to 9, 11, `rx-checksum`, `two-bridges` 3, 4, 7 to 11.

`tc-mirror` needs kmod-veth and `qos-red` needs kmod-sched-red, which the image did not have.
