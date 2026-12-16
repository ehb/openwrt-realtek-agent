# RTL839x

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

## `run-all.sh`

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

## Not looked at yet: the client sends 12 of 20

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

## The test rig

- On this switch ports sometimes come back from a namespace later than the 1 s the tests wait after `ip netns del`. In
  run 2 the left column shows lan3 missing after `bridge-qinq` and `lag-hw`, lan4 after `lag-hw` and `tc-vs-l3`, lan3
  coming back during `l3-hw-contract`, and lan3 keeping 02:00:00:00:55:11 after `bridge-unaware-isolation`, whose cleanup
  sets the address back 1 s after `ip netns del` and ignores the error.
- `run-all.sh` needs `diff`, which OpenWrt's busybox leaves out by default (`BUSYBOX_DEFAULT_DIFF`). It is not in the
  package list and not checked: in run 1 run-all printed "diff: command not found" after every test, and the left column
  read 0. Yet run 1 left lan3 and lan4 with test MAC addresses (02:00:00:00:01:01, 02:00:00:00:20:02), and run 2 started
  from there, with a small awk stand-in for `diff`.

## Kernel selftests

Not run.
