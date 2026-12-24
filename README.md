# openwrt-realtek-agent

Hardware tests for the OpenWrt realtek target (RTL838x, RTL839x, RTL930x, RTL931x; DSA driver `rtl_otto`, ethernet driver
`rteth`), and shared rules for people who work on it with a coding agent.

## Test your switch

You need a switch you can spare for an afternoon, a PC with ssh, and two or three patch cables. No kernel knowledge.

Or let your coding agent do it: clone this repository, start the agent in it and say "test my switch". `AGENTS.md` tells it what to
do and what to ask you first. The cables stay your job.

The switch has to run OpenWrt, or be [supported by it](https://openwrt.org/toh/start).

1. **Flash a current snapshot and add these packages** while the switch still has internet:

       apk update
       apk add bash ip-full ip-bridge iputils-ping gawk diffutils tcpdump mausezahn tc-full ethtool-full socat \
         kmod-bonding kmod-macvlan kmod-dummy kmod-vrf kmod-sched-core kmod-sched-flower kmod-sched-prio \
         kmod-sched-red kmod-sched-ets kmod-sched-act-sample kmod-nft-netdev

   Too big for your flash? Leave some out from the end. `run-all.sh` lists what is missing, and those tests abort. No snapshot
   can run the tests for `linuxptp` and `dcb` yet. The firmware selector and the image builder fail with `iputils-ping` at
   the moment (openwrt/openwrt#27639), but they
   take the others. In a build of your own it works.
2. **Then connect the switch to your PC and to nothing else.** A cable loop that ends up in a bridge floods everything behind it.
3. **Copy the tests** from the PC:

       git clone https://github.com/ehb/openwrt-realtek-agent
       bash openwrt-realtek-agent/tests/push.sh root@<switch> /tmp/tests

4. **Start them on the switch, with the loops not plugged in yet:**

       cd /tmp/tests; bash run-all.sh -p lan3 lan4 lan5 lan6 lan7 lan8

   This takes the six ports out of their bridge and then waits for the cables. Now plug in lan3-lan4, lan5-lan6 and lan7-lan8.
   With two cables name four ports. All tests take about an hour and a half on an RTL8380M. In a hurry? Add
   `-t "bridge-basics port-separation l3-vlan-separation lag-hw"`.
5. **[Post the whole output](https://github.com/ehb/openwrt-realtek-agent/issues/new?template=test-results.md)**, red or green.
   One issue per device, and it stays open: if yours [has one already](https://github.com/ehb/openwrt-realtek-agent/issues?q=label%3A%22test+results%22), comment there.
   Nobody expects all green: [this is what plain OpenWrt passes today](tests/results/README.md).
6. **To run them again,** maybe with a patch, reboot first. That puts the ports back into their bridge, so either unplug the loops
   before, or run `uci commit network` once after step 4: it keeps the ports out for good, and the loops can stay.

Most wanted: a run of all tests on RTL839x, RTL930x or RTL931x, where half of them are new since the last one, and any second
device of a family, which tells the chip from the board. If you want to do more, take a red case of your family and look for the cause.
Many are [fixed for RTL838x](https://github.com/ehb/openwrt/blob/realtek-838x-wip-stack/STACK.md) and wait for somebody who can try the same on another family.

## Work on the driver with an agent

- `SKILL.md`: the rules, short.
- `references/`: how to check upstream first, how to test on the switch (kernel selftests, hardening kernel,
  measuring), how to set up a test device and a build-and-flash subagent.
- `tests/`: the tests, what each one asks, and how to write a new one.

Use with Claude Code: clone or copy this directory to `.claude/skills/openwrt-realtek-agent/` in your project (or
`~/.claude/skills/`). Other agents: point them at `SKILL.md` from your `AGENTS.md`.

Changes to the rules: as a pull request, with the reason in the description. Coordination (who works on what, test
requests for another SoC family, ideas): as issues here; bugs in the driver, code and its review belong to openwrt/openwrt.

License: GPL-2.0-only, see `LICENSE`.
