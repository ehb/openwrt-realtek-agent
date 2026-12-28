# Test results per family

What passes on plain OpenWrt main, and why the rest does not. One file per family, always the latest run; older ones are in the
git history.

**The suite has 75 tests** since 2026-12-27 07:35 UTC.

It grows every few hours: 19 tests on 2026-12-16, 33 on 2026-12-21, 65 on 2026-12-23. Each run below had all the tests there were at
that time, so compare green with "Tests then", not with another row. Many new tests come with a bug we found and stay red on main until
its fix is merged.

| Family | Switch | OpenWrt main | Run (UTC) | Tests then | Green | Red | Skipped, aborted |
|---|---|---|---|---|---|---|---|
| [RTL838x](rtl838x.md) | RTL8380M, D-Link DGS-1210-10P | 30e256f72 | 2026-12-23 to 28 | 75 | 36 | 28 | 11 |
| [RTL838x](rtl838x.md), all our patches | the same | 30e256f72 and [118 commits](https://github.com/ehb/openwrt/blob/realtek-838x-wip-stack/STACK.md) | 2026-12-28 09:35 | 75 | 68 | 3 | 4 |
| [RTL839x](rtl839x.md) | RTL8393, Edgecore ECS4100-28P | 1052fed55 | 2026-12-23 17:45 | 33 | 22 | 8 | 3 |
| [RTL839x](rtl839x.md#hpe-1920-48g) | RTL8393M, HPE 1920-48G | b46cd5b9d | 2026-12-16 22:30 | 23 | 3 | 16 | 4 |
| [RTL839x](rtl839x.md#netgear-gs750e) | RTL8393M, NETGEAR GS750E | b46cd5b9d | 2026-12-17 16:18 | 26 | 5 | 17 | 4 |
| [RTL930x](rtl930x.md) | RTL9302D, Horaco ZX-SW82TS-L2P | dad8b7a10 | 2026-12-24 22:44 | 68 | 22 | 36 | 10 |
| [RTL930x](rtl930x.md#linksys-lgs328c) | RTL9301, Linksys LGS328C | 8cf07bd66 | 2026-12-22 14:26 | 33 | 16 | 14 | 3 |
| [RTL931x](rtl931x.md) | RTL9311, Linksys LGS352C | 792357f2e | 2026-12-24 10:34 | 67 | 20 | 17 | 30 |
| [RTL931x](rtl931x.md#plasma-cloud-psx28) | RTL9312, Plasma Cloud PSX28 | 1e7005674 | 2026-12-27 12:07 | 75 | 22 | 18 | 35 |

The time is the end of the run for RTL838x, and when the results were posted for the others. RTL838x on main comes from several runs.

**The same 33 tests on every family:** RTL838x 24 green, RTL839x (ECS4100-28P) 22, RTL930x 16, RTL931x 11. The driver routes nothing in
hardware on RTL931x, so most `l3-*` tests are skipped there.

The GS750E also ran `l3-ipv6-host-route` alone on c943fbc8b (2026-12-17): 5 of 10 cases on main, 10 with
[#27611](https://github.com/openwrt/openwrt/pull/27611).

## Adding yours

1. Build plain main, without patches of your own. Boot it cold and stop the firewall.
2. Copy the tests with their `VERSION` file and run `run-all.sh` with as many loops as you have (see
   [../README.md](../README.md)). Two loops are enough for most tests.
3. Open a pull request with `results/<family>.md`, or paste the whole output into an issue and we add it.
   Its first line names the version of the tests and the time.

Reasons are welcome but not needed: a red case without one tells the next person where to look. Say "not looked at yet" instead
of guessing.
