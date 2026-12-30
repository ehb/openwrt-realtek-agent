# RTL839x

## Edgecore ECS4100-28P

RTL8392M, OpenWrt main at 1b64222f86 (kernel 6.18.71), 2026-12-29, three loops. The device itself is not in main yet. Run by plappermaul
([issue 11](https://github.com/ehb/openwrt-realtek-agent/issues/11)). Of 76 tests 43 pass, 22 have red cases and 11 have no result: 558 cases pass and
130 are red. On 2026-12-25, with main at b1a5dd519, it was 473 and 161. The kernel log has the message of `l3-ipv4-via-ipv6`, as on RTL838x.

All green: `bridge-bad-source` 8, `bridge-basics` 18, `bridge-foreign-port` 18, `bridge-jumbo` 6, `bridge-leave-vlan-crash` 1, `bridge-qinq` 17,
`bridge-unaware-isolation` 4, `bridge-vlan-leave` 6, `bridge-wire-rate` 3, `conduit-frames` 4, `conduit-stats` 2, `eth-tx-reclaim` 3, `fdb-cross-db-vlan` 6,
`fdb-dump` 8, `l2-bucket` 9, `l3-bridge-vid` 9, `l3-forwarding-off` 10, `l3-gateway-gone` 4, `l3-gateway-idle` 6, `l3-gateway-late` 7, `l3-gateway-move` 2,
`l3-ipv4-host-route` 8, `l3-ipv6-host-route` 10, `l3-ipv6-src-route` 3, `l3-isolation` 4, `l3-standalone-vlan-routing` 3, `l3-table-full` 4, `l3-vlan-many` 7,
`l3-vlan-separation` 13, `l3-vrf` 22, `l3-zero-prefix` 9, `lag-hw` 16, `lag-multicast` 14, `nexthop-conflicts` 9, `nft-order` 1, `port-separation` 10,
`port-speeds` 15, `tc-actions` 1, `tc-flower-lag` 7, `tc-lastused` 3, `tc-rate` 2, `tc-stats` 4, `tc-vs-l3` 12.

**Red here, not on RTL838x:**

| Test | Passed | Red cases | Reason |
|---|---|---|---|
| `port-congestion` | 2/3 | 3 | bursts to one port lose 9 % while another port is full. On RTL838x openwrt#27609 fixed that, the thresholds of RTL839x are not looked at yet |
| `l3-bridge-port-vlan` | 5/7 | 1 | with a VLAN device on a port of a VLAN-aware bridge the router reaches neither side: the switch has no L2 entry for the MAC address of the port in the VLAN of the device. On RTL838x a fix makes it pass, it is not on main yet |
| `tc-flower` | 66/82 | K, `ip_proto` and the second and last fragment | a rule for a protocol alone (`ip_proto udp`) misses the IP fragments behind the first one. They have no L4 header, and the driver matches the type of that. On RTL838x they are matched |
| `tc-flower-many` | 10/11 | X1 | the third of four rules with different keys is refused. On RTL930x it is the fourth |
| `tc-redirect` | 23/37 | 9c | a redirect to a port that joined a bond after that sends nothing. Not looked at yet |

`tc-flower-many` S1 to S5, whether two blocks act as one, are skipped: the driver takes at most 128 rules for a port here.

**Red as on [RTL838x](rtl838x.md), for the reasons given there:** `bridge-ageing` 2, 3, `bridge-ageing-range` 2, `bridge-fdb-flush` 1, 2, `bridge-multicast` M2,
`bridge-port-vlan-upper` 1 to 5, `bridge-vrrp` 1, 3, 5, `host-delivery` 3 to 8, `l3-hw-contract` 9, 10, `l3-ipv4-via-ipv6` 2, 3, 5, `l3-lag` 1, 3, 6 to 11,
`l3-mtu` 2, 6, 8a, `lag-static-fdb` 1 to 9, 11, 15 to 18, `rx-checksum`, `tc-flower` A9 and the rest of K, `tc-mirror` 12, 14, `tc-offload-off` 3, 4,
`tc-redirect` 1, 3 to 8, `tc-shared-block` 1, 7, 9, `two-bridges` 3, 4, 7 to 12.

No result, as main or the image does not have the function: `bridge-hairpin`, `cpu-forward-rate`, `l3-flowtable`, `l3-write-failure`, `port-pause`,
`ptp-hwtstamp`, `qos-ets-qtbf`, `qos-prio`, `qos-red`, `tc-sample`, `write-fault`.

The runs below are from an older main, and much of what is red there is fixed since.

## HPE 1920-48G

RTL8393M (HPE 1920-48G), OpenWrt main b46cd5b9d, 2026-12-16, initramfs, firewall stopped, three loops. Two runs in one
boot: the first with the tests at 83013bc, the second with the tests at ca1373a. openwrt#27421 was not tested here.

- The image is b46cd5b9d without patches, from a minimal rtl839x config plus the packages the tests need and, for the
  bench, devmem, dynamic debug, kprobes and the function tracer (dynamic ftrace). The overlay only adds the tests and
  takes lan1 to lan7 out of the LAN bridge. run-all prints `r4199+3922-3b2bc55dcb` because `scripts/getver.sh` names the
  merge base with the build tree's tracking ref, which was stale; the commit built is 3922 commits after it.
- The boot was cold, but run 1 started about an hour later. Before it the ports were only brought up and down and
  carried checks of the cable pairs (untagged broadcast frames of ethertype 0x88b5 between standalone ports); nothing
  configured a VLAN. `l3-standalone-vlan-routing` notes the hour.
- mausezahn is from netsniff-ng 0.6.9 (packages feed 368503dd); 0.6.8 did not build here with GCC 15.

### `run-all.sh`

Cases passed:

| Test | run 1 (83013bc) | run 2 (ca1373a) |
|---|---|---|
| `bridge-basics` | 10/17 | 10/17 |
| `bridge-leave-vlan-crash` | left out | left out |
| `bridge-multicast` | 2/10 | 2/10 |
| `bridge-qinq` | 7/10 | 7/10 |
| `bridge-unaware-isolation` | 2/4 | 2/4 |
| `fdb-cross-db-vlan` | 4/6 | 4/6 |
| `host-delivery` | 20/32 | 20/32 |
| `l2-bucket` | 4/5 | 4/5 |
| `l3-bridge-vid` | 0/1 | 0/1 |
| `l3-gateway-gone` | not in 83013bc | 3/4 |
| `l3-gateway-move` | 2/2 | 2/2 |
| `l3-hw-contract` | abort* | 6/6 |
| `l3-ipv6-src-route` | 3/3 | 3/3 |
| `l3-isolation` | 1/4 | 1/4 |
| `l3-standalone-vlan-routing` | 1/2 | 1/2 |
| `l3-vlan-separation` | 10/13 | 11/13 |
| `l3-write-failure` | skipped | skipped |
| `lag-hw` | 14/15 | 14/15 |
| `nexthop-conflicts` | 6/9 | 5/9 |
| `port-separation` | 7/9 | 7/9 |
| `qos-ets-qtbf` | abort | abort |
| `tc-vs-l3` | abort after 7 | abort after 6 |
| `two-bridges` | 2/6 | 2/6 |

\* "interface lan3 not found": most likely lan3 was not back yet from the namespace of `bridge-qinq`, as in run 2, where
the left column shows it missing after `bridge-qinq`. In run 2 run-all marks `l3-hw-contract` LEFT (lan3 came back while
it ran) and counts 2 tests ok; run alone after run 2 it is 6/6 and ok. Case 5 is skipped in both: "the tagged leg to
lan3.20 does not work". `bridge-leave-vlan-crash` was left out because it crashes RTL838x main; not tried here.

`qos-ets-qtbf` stops at its baseline ping in both runs. The scripts that both runs have are the same in 83013bc and
ca1373a except `l3-bridge-vid` and `run-all.sh`, so the other differences come from the runs, not from the scripts (run 2
started from what run 1 left).

Red cases, in both runs unless noted:

| Test | Cases |
|---|---|
| `bridge-basics` | U2, U3, U5, A2, A3, L1, L3 |
| `bridge-multicast` | M1 to M7, M9 |
| `bridge-qinq` | 3, 5, 10 |
| `bridge-unaware-isolation` | 1b, 3 |
| `fdb-cross-db-vlan` | 2, 4b |
| `host-delivery` | 3a to 8a, 3b to 8b |
| `l2-bucket` | 4 |
| `l3-bridge-vid` | 0: the route is not offloaded (`rt_trap`) |
| `l3-gateway-gone` | 2 (run 2 only, the test is new) |
| `l3-isolation` | 1 to 3 |
| `l3-standalone-vlan-routing` | 1 |
| `l3-vlan-separation` | 8b, 8c; 10 in run 1 |
| `lag-hw` | 12 |
| `nexthop-conflicts` | 1c, 2b, 3b; 3a in run 2 |
| `port-separation` | 1, 9 (the controls) |
| `two-bridges` | 1, 3, 4, 5 |

Against the main column of [rtl838x.md](rtl838x.md), of the tests that ran, the counts differ only in `l3-vlan-separation`,
`tc-vs-l3`, and in run 1 in `nexthop-conflicts` (6/9) and `l3-hw-contract`. The reasons given in rtl838x.md were not
checked on RTL839x.

### Not looked at yet: the client sends 12 of 20

`l3-vlan-separation` 8b (both runs) and 10 (run 1; 20 sent in run 2) fail on `sent=12`. A copy of `l3-vlan-separation`
with counters around each send, in the same boot after run 2, showed it again in 8b and 10:

- ping counts 20, but takes 3.1 s;
- lan4, the client, counts 12 handed to it (the first four `ethtool -S` counters of a DSA port are its software counters),
  `eth0` tx_packets +12, lan2 `dot1dTpPortInDiscards` +12. The other 8 do not reach lan4;
- in the other eleven sends lan4 counts 20 to 24, and ping takes about 1 s.

In both, lan2 drops every frame at ingress: in 8b its bridge is down, in 10 it is standalone without lan2.99. Where the other
8 go is not known; ping with `-q` does not print a local send error and counts that frame as transmitted. `tc-vs-l3`
stops with the same count, "the client sent 12 of 20 frames" (run 1 at case 8, run 2 at case 7); its counters were not
looked at.

Unrelated: 8c fails in run 1, run 2 and the copy on `cpu_tx=3`, where 2 are allowed.

### The test rig

- On this switch ports sometimes come back from a namespace later than the 1 s the tests wait after `ip netns del`. In
  run 2 the left column shows lan3 missing after `bridge-qinq` and `lag-hw`, lan4 after `lag-hw` and `tc-vs-l3`, lan3
  coming back during `l3-hw-contract`, and lan3 keeping 02:00:00:00:55:11 after `bridge-unaware-isolation`, whose cleanup
  sets the address back 1 s after `ip netns del` and ignores the error.
- `run-all.sh` needs `diff`, which OpenWrt's busybox leaves out by default (`BUSYBOX_DEFAULT_DIFF`). It is not in the
  package list and not checked: in run 1 run-all printed "diff: command not found" after every test, and the left column
  read 0. Yet run 1 left lan3 and lan4 with test MAC addresses (02:00:00:00:01:01, 02:00:00:00:20:02), and run 2 started
  from there, with a small awk stand-in for `diff`.

### Kernel selftests

Not run.

## NETGEAR GS750E

RTL8393M rev D (6290), squashfs, cold boots, firewall stopped for each run. The management port was separate.
I checked each Gigabit Ethernet loop with untagged frames (EtherType `0x88b5`) before starting. The tests ran
on the switch with the tools in RAM and `NOHW` unset. No userspace daemon added routes.

### IPv6 host routes, 2026-12-18

I ran only [`l3-ipv6-host-route`](https://github.com/ehb/openwrt-realtek-agent/blob/ce1c18fc9a6914fe67a8ba3ef7009097e43382ba/tests/l3-ipv6-host-route.sh)
on plain main [c943fbc8b](https://github.com/openwrt/openwrt/commit/c943fbc8b7ceb5f01c05da382a099eb99f75f883)
and on [openwrt/openwrt#27611 at ccc7a3212](https://github.com/openwrt/openwrt/pull/27611/commits/ccc7a321223444c5cef508fa20e63c96b56b1854).
Both builds used Linux 6.18.68 with identical OpenWrt and kernel configs. Tests at `ce1c18f` (sum `c0dfe410`).
I used `-b` with the main logs on the second run.

    bash run-all.sh -t l3-ipv6-host-route lan3 lan5 lan7 lan9

Both builds received 20 replies to each set of 20 probes. The numbers below are CPU TX packet counts on the VLAN interfaces
(towards A/B, or just the named direction in 2a and 2b). The hop limit was 63 wherever measured.
Cases 8a and 8b count packets at the wrong router instead.

| Case | Check | main (5/10) | #27611 (10/10) |
|---|---|---|---|
| 1 | No host routes | PASS, 21/20 | PASS, 21/20 |
| 2a | Direct /128 to A | FAIL, 20 rt_trap | PASS, 0 rt_offload |
| 2b | Direct /128 to B | FAIL, 20 rt_trap | PASS, 0 rt_offload |
| 3 | Prefix via A | FAIL, 0/20 | PASS, 0/0 |
| 4 | Delete a worse route to A | FAIL, 20/20 | PASS, 0/0 |
| 5 | Resolve A again | FAIL, 20/21 | PASS, 0/0 |
| 6 | 1,200 route add/delete pairs on a dummy | PASS, 20/20 rt_trap unchanged | PASS, 0/0 rt_offload unchanged |
| 7 | Delete both host routes | PASS, 20/20 | PASS, 20/20 |
| 8a | Direct /128 to C under MAC pressure | PASS, 0 misdirected, rt_trap | PASS, 0 misdirected, rt_trap |
| 8b | Route to C via a gateway under MAC pressure | PASS, 0 misdirected, rt_trap | PASS, 0 misdirected, rt_trap |

In cases 8a and 8b I sampled the routes separately with `ip -6 route show root 2001:db8:66::/48`.
On both builds the covering /48 via A showed `rt_offload` while the more specific /128 showed `rt_trap`.
B received all 20 replies and A saw no requests for C in either case.

The [RTL839x driver uses a source MAC per route](https://github.com/openwrt/openwrt/blob/ccc7a321223444c5cef508fa20e63c96b56b1854/target/linux/realtek/files-6.18/drivers/net/dsa/rtl_otto/otto_l3.c#L5980-L6012).
The RTL930x router MAC and egress interface allocation path still needs a test on RTL930x hardware.

The runner reported no kernel warnings or leftover state on either build. I did not run the kernel selftests.

<details>
<summary>Runner output and per-case logs for both builds (switch clock unsynchronised)</summary>

Plain main

```text
# run-all, tests ce1c18fc9a6914fe67a8ba3ef7009097e43382ba (sum c0dfe410), on lan3 lan5 lan7 lan9 (6.18.68, r-c943fbc8b, 2026-12-17 15:44:33)
# system type		: Realtek RTL8393M rev D (6290)
test                          PASS  FAIL  SKIP  NOTE  kernel  left   sec  result
l3-ipv6-host-route               5     5     0     0       0     0    97  FAIL

l3-ipv6-host-route: FAIL: 2a. host route to A: the switch forwards                   rx=20/20 cpu_tx=20 hlim=63 rt_trap
l3-ipv6-host-route: FAIL: 2b. host route to B: the switch forwards                   rx=20/20 cpu_tx=20 hlim=63 rt_trap
l3-ipv6-host-route: FAIL: 3. a prefix through host A as well                         rx=20/20 cpu_tx=0/20 hlim=63/63
l3-ipv6-host-route: FAIL: 4. a worse route to A came and went                        rx=20/20 cpu_tx=20/20 hlim=63/63
l3-ipv6-host-route: FAIL: 5. neighbour A deleted and resolved again                  rx=20/20 cpu_tx=20/21 hlim=63/63
logs: /tmp/agent-bench/output
0 test(s) ok, 1 not ok, 0 skipped

# l3-ipv6-host-route on lan3-lan5 / lan7-lan9 (6.18.68, 2026-12-17 15:44:35)
PASS: 1. without host routes: all arrive                         rx=20/20 cpu_tx=21/20
FAIL: 2a. host route to A: the switch forwards                   rx=20/20 cpu_tx=20 hlim=63 rt_trap
FAIL: 2b. host route to B: the switch forwards                   rx=20/20 cpu_tx=20 hlim=63 rt_trap
FAIL: 3. a prefix through host A as well                         rx=20/20 cpu_tx=0/20 hlim=63/63
FAIL: 4. a worse route to A came and went                        rx=20/20 cpu_tx=20/20 hlim=63/63
FAIL: 5. neighbour A deleted and resolved again                  rx=20/20 cpu_tx=20/21 hlim=63/63
PASS: 6. 1200 routes elsewhere came and went                     rx=20/20 cpu_tx=20/20 rt_trap before, rt_trap after
PASS: 7. host routes deleted: forwarded as in the beginning      rx=20/20 cpu_tx=20/20
PASS: 8a. no router MAC address left: host route to C            rx=20/20, 0 to the wrong router, rt_trap
PASS: 8b. no router MAC address left: C through a gateway        rx=20/20, 0 to the wrong router, rt_trap
SUMMARY: PASS=5 FAIL=5
```

With #27611

```text
# run-all, tests ce1c18fc9a6914fe67a8ba3ef7009097e43382ba (sum c0dfe410), on lan3 lan5 lan7 lan9 (6.18.68, r-ccc7a3212, 2026-12-17 23:14:38)
# system type		: Realtek RTL8393M rev D (6290)
test                          PASS  FAIL  SKIP  NOTE  kernel  left   sec  result
l3-ipv6-host-route              10     0     0     0       0     0    97  ok

changed against /tmp/agent-bench/baseline:
  l3-ipv6-host-route: 2a. host route to A: the switch forwards: FAIL -> PASS
  l3-ipv6-host-route: 2b. host route to B: the switch forwards: FAIL -> PASS
  l3-ipv6-host-route: 3. a prefix through host A as well: FAIL -> PASS
  l3-ipv6-host-route: 4. a worse route to A came and went: FAIL -> PASS
  l3-ipv6-host-route: 5. neighbour A deleted and resolved again: FAIL -> PASS
logs: /tmp/agent-bench/output
1 test(s) ok, 0 not ok, 0 skipped

# l3-ipv6-host-route on lan3-lan5 / lan7-lan9 (6.18.68, 2026-12-17 23:14:40)
PASS: 1. without host routes: all arrive                         rx=20/20 cpu_tx=21/20
PASS: 2a. host route to A: the switch forwards                   rx=20/20 cpu_tx=0 hlim=63 rt_offload
PASS: 2b. host route to B: the switch forwards                   rx=20/20 cpu_tx=0 hlim=63 rt_offload
PASS: 3. a prefix through host A as well                         rx=20/20 cpu_tx=0/0 hlim=63/63
PASS: 4. a worse route to A came and went                        rx=20/20 cpu_tx=0/0 hlim=63/63
PASS: 5. neighbour A deleted and resolved again                  rx=20/20 cpu_tx=0/0 hlim=63/63
PASS: 6. 1200 routes elsewhere came and went                     rx=20/20 cpu_tx=0/0 rt_offload before, rt_offload after
PASS: 7. host routes deleted: forwarded as in the beginning      rx=20/20 cpu_tx=20/20
PASS: 8a. no router MAC address left: host route to C            rx=20/20, 0 to the wrong router, rt_trap
PASS: 8b. no router MAC address left: C through a gateway        rx=20/20, 0 to the wrong router, rt_trap
SUMMARY: PASS=10 FAIL=0
```

</details>

### Earlier run on plain main, 2026-12-17

OpenWrt main [b46cd5b9d](https://github.com/openwrt/openwrt/commit/b46cd5b9d451a27891431e1f0dbfa0abb2313943),
Linux 6.18.67, [tests at 4136262](https://github.com/ehb/openwrt-realtek-agent/tree/4136262a056bd1a9b28e5e0d8ce4490c8393ec19/tests)
(sum `d407bb6f`). The first test started 218 s after a cold boot. Three loops (lan3-lan4, lan5-lan6, lan7-lan8)
and lan9 free. As on the HPE, I left out `bridge-leave-vlan-crash`. I added GNU sleep during `l2-bucket`
because BusyBox sleep rejected fractional seconds. The test scripts were unchanged.

Of 25 scripts, 5 passed, 17 failed, 2 aborted and 1 was skipped. The runner counted 138 PASS, 52 FAIL and
2 SKIP lines. Both the kernel and left columns were zero throughout. Fractions exclude skipped cases.

| Test | Passed | Failed cases or notes |
|---|---|---|
| `l3-standalone-vlan-routing` | 1/2 | 1 |
| `l3-ipv6-src-route` | 3/3 |  |
| `eth-tx-reclaim` | 2/3 | 2 |
| `fdb-cross-db-vlan` | 4/6 | 2, 4b |
| `bridge-basics` | aborted |  |
| `bridge-multicast` | 2/10 | M1, M2, M3, M4, M5, M6, M7, M9 |
| `port-separation` | 7/9 | 1, 9 |
| `l2-bucket` | 7/8 | 4 |
| `host-delivery` | 20/32 | 3a, 3b, 4a, 4b, 5a, 5b, 6a, 6b, 7a, 7b, 8a, 8b |
| `bridge-unaware-isolation` | 2/4 | 1b, 3 |
| `bridge-qinq` | 7/10 | 3, 5, 10 |
| `l3-hw-contract` | 6/6 | 5 skipped |
| `l3-vlan-separation` | 13/13 |  |
| `l3-bridge-vid` | 0/1 | 0 |
| `nexthop-conflicts` | 6/9 | 1c, 2b, 3b |
| `l3-isolation` | 1/4 | 1, 2, 3 |
| `tc-vs-l3` | 10/12 | 9, 10 |
| `tc-flower` | 24/29 | K (five checks) |
| `tc-rate` | 2/2 |  |
| `l3-write-failure` | skipped |  |
| `qos-ets-qtbf` | aborted |  |
| `two-bridges` | 2/6 | 1, 3, 4, 5 |
| `l3-gateway-gone` | 3/4 | 2 |
| `l3-gateway-move` | 2/2 |  |
| `lag-hw` | 14/15 | 12 |

- `bridge-basics` stopped at "no link on lan3 or lan5". Run again on its own it passed 10/17, failing U2,
  U3, U5, A2, A3, L1 and L3. The rerun is outside the totals.
- `qos-ets-qtbf` stopped at the baseline ping. The forward hook was absent. `l3-write-failure` needs the
  fault injection patch. `l3-hw-contract` skipped case 5 because the tagged leg to lan4.20 did not work.
- In `lag-hw` case 12 the route showed `rt_offload`, yet `cpu_tx=64` and `gw=0/64`. In
  `l3-gateway-gone` case 2 the route still showed `rt_trap` after 20 s. I have not investigated the other
  failures on this revision.
