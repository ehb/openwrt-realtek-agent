# Test results per family

What passes on plain OpenWrt main today, and why the rest does not. One file per family, always the latest state; older ones
are in the git history.

| Family | Tested on | OpenWrt main | `run-all.sh` | File |
|---|---|---|---|---|
| RTL838x | RTL8380M, D-Link DGS-1210-10P | 1052fed55 | 31 of 59 green, 8 skipped | [rtl838x.md](rtl838x.md) |
| RTL839x | RTL8393, Edgecore ECS4100-28P | 1052fed55 | 22 of 30 green, 3 skipped or aborted | [rtl839x.md](rtl839x.md) |
| RTL839x | RTL8393M, HPE 1920-48G | b46cd5b9d | 3 of 23 green | [rtl839x.md](rtl839x.md#hpe-1920-48g) |
| RTL839x | RTL8393M, NETGEAR GS750E | b46cd5b9d | 5 of 25 green | [rtl839x.md](rtl839x.md#netgear-gs750e) |
| RTL839x | RTL8393M, NETGEAR GS750E | c943fbc8b | IPv6 host routes only, 5/10 cases on main and 10/10 with [#27611](https://github.com/openwrt/openwrt/pull/27611) | [rtl839x.md](rtl839x.md#netgear-gs750e) |
| RTL930x | RTL9301, Linksys LGS328C | 8cf07bd66 | 16 of 30 green, 3 skipped or aborted | [rtl930x.md](rtl930x.md) |
| RTL931x | RTL9311, Linksys LGS352C | 8cf07bd66 | 8 of 18 green, 15 skipped or aborted | [rtl931x.md](rtl931x.md) |

## Adding yours

1. Build plain main, without patches of your own. Boot it cold and stop the firewall.
2. Copy the tests with their `VERSION` file and run `run-all.sh` with as many loops as you have (see
   [../README.md](../README.md)). Two loops are enough for most tests.
3. Open a pull request with `results/<family>.md`, or paste the whole output into an issue and we add it.

Reasons are welcome but not needed: a red case without one tells the next person where to look. Say "not looked at yet" instead
of guessing.
