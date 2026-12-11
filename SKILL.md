---
name: openwrt-realtek-agent
description: How to work with a coding agent on the OpenWrt realtek target (rtl838x/rtl839x/rtl930x/rtl931x, DSA driver rtl_otto, ethernet driver rteth) so that the result helps the maintainers instead of flooding them. Load before writing or changing driver code, before building or flashing a test image, before running kernel selftests on a switch, before opening a PR or posting in an OpenWrt issue or PR about the realtek target. Triggers - "realtek", "rtl838x", "rtl839x", "rtl930x", "rtl931x", "rtl_otto", "otto_", "rteth", "DSA", "selftest", "bridge_vlan", "no_forwarding", "local_termination", "PIE", "L2 table", "SDK", "OpenWrt PR".
---

# Working on the OpenWrt realtek target with an agent

Shared rules for people who work on the realtek target with a coding agent: hardening and refactoring before new
features, one solution for all SoC families, small reviewable PRs.

## 1. Code and commits

- **Clean and for all families beats short.** Extend an existing helper instead of copying it.
- **Big change: preparatory commits first**, without behaviour change, then the change. Cut a series so that its first
  commits make sense on their own.
- **Every commit is correct on its own.** No fix of a fix; code moves belong in the refactoring commit.
- **Stay on topic.** In review rounds change exactly what was asked; anything else found on the way goes into a note
  for a later PR.
- **Use what exists:** kernel mechanisms (DSA, switchdev, tc, devlink, ethtool helpers) and what the sister chips
  already do. Mainline drivers are the template; name the one you followed in the PR.
- **Before a driver-side notifier or scan, read what the core already tells the driver** and which `ds->` flags gate
  it. Example: DSA calls `port_set_host_flood()` when a port turns promiscuous (as bridge ports do when a VLAN upper of
  the bridge has an address of its own), but only if `dsa_switch_supports_uc_filtering()`.
- **Family differences as data or callbacks** in the family config, never as `if (family)`.
- **Names:** `otto_` for files and types, `otto_dsa_*` in the DSA driver, `rteth_*` in the ethernet driver, the family
  as `_838x_`. A name says what the thing does.
- **No needless layers, comments or checks.**
- **No false promises to the kernel:** reject what the hardware cannot do exactly (return an error, do not fake it).
- **Walk through orders and error paths** before submitting: delete after move, failed replace, full tables, insertion
  order. One sentence in the PR says that you did.
- **Robustness before speed**; show numbers when a hot path changes.
- **Commit text: what and why in two to four sentences, then how it was tested** (which tests, before and after, on
  which SoC, what was not tested). The reviewer works from the commit plus his own checks, not from a device: the
  more is documented and tested, the easier the review. Readable in minutes without the device. History and reasons
  belong there, not into code comments; keep those short and free of references like "above" that break on the
  next edit.
- **Small things reviewers catch:** `regmap_set_bits()`/`regmap_clear_bits()` instead of `regmap_update_bits()` with
  the same mask; remove defines that became unused; check every factual statement in commit and PR text (function
  names, register bits, "X does Y") against the code and the measurement log after the last review round.

## 2. Before writing code

1. **Think from the chip, not from the driver.** Read the vendor SDK for all four families before designing:
   https://github.com/ddejean/dms-1250-oss-release, `src/dal/`: `maple` = RTL838x, `cypress` = RTL839x,
   `longan` = RTL930x, `mango` = RTL931x. The same API function in all four means shared code with register address
   and field layout as data. If you have the vendor programming guide, read the chapter first; several "bugs" turned
   out to be documented usage examples. Table layouts are in `src/hal/chipdef/<family>/rtk_<family>_tableField_list.c`
   (offset over the whole entry and length per field); check a driver's bit layout against them with a script, not by
   eye. The dms-1250 tree has only a dangling link for `maple`; https://github.com/reyalo/Realtek has all four.
2. **Check what others already did.** See `references/upstream-check.md`. Many people work on this target at the same
   time; a quick search saves a duplicate PR.
3. **Find the kernel selftest** that covers the area and run it on plain main before you change anything (section 3).
   No selftest: build your own measurement so that it could become one.

## 3. Testing

Details, package list and pitfalls: `references/testing.md`.

- The DSA selftests (`tools/testing/selftests/drivers/net/dsa/`, links to `net/forwarding/`) run on the switch itself
  with two cable loops (four ports); a few (`tc_police`) need a third. Run them on main and with your patch; a PR
  that turns tests green says so.
- **A red test is not a red driver.** Check first that the test sent anything and parsed the output right (busybox
  tools, tcpdump formats). Some red cases come from the kernel interface, a deliberate choice or the test's timing on
  these CPUs, others are features the driver does not offload yet; the list is in `references/testing.md`. Do not
  write a red case off as a limit of the chip before you have read what the chip can do (section 2).
- **Hardening kernel** (lockdep, atomic sleep, DMA API debug, slab and list checks) on the test device before a PR.
  It finds bugs that every functional test passes.
- **Registers with `devmem`, not debugfs.** No new debugfs files for register dumps. Meaningful debugfs entries in the
  modules are welcome for state that only the driver holds and that a test or a bug report needs (FDB holds, L3
  routes, the tc rules and where they sit). Physical addresses and checks in `references/testing.md`.
- **Compare in one boot.** Throughput varies 5-8 % between boots of the same image. Put the change behind a runtime
  switch (module parameter) for A/B measurements; numbers from different boots only show big effects.
- **perf on the MIPS 4KEc cores is of little use** (no hardware counters, code with interrupts off is invisible).
  Count cycles with `get_cycles()` around the code in question instead.

## 4. Working with agents

Details and a briefing template: `references/device-and-agents.md`.

- **One build-and-flash subagent per session**, on a cheaper model, reused via messages. It builds, flashes,
  RAM-boots and runs named test scripts, reports raw results in a few lines and does not interpret or commit.
  The main session keeps judgment, code and texts. This saves a lot of tokens per test round.
- **Build the device image first**, start its test run, and do per-commit or other-family compile checks while the
  device tests.
- **A lease file per test device**, so that two runs never hit the same switch at once.
- **Test device, not production.** Serial console attached; new kernels or big changes first as initramfs (RAM boot),
  then flash.
- **A free test device answers questions.** When something in the driver's behaviour is unclear (where an entry comes
  from, what a register holds, whether a decoder reads right), take the lease and measure it right away with a short
  script, instead of asking or guessing. Keep the script and the result; only design decisions go back to the human.

## 5. Pull requests and comments

- **At most two or three open PRs per person, from one area.** Nothing new until the open ones are done.
- **Review by a different model before you push** (diff, commit text and the list of what was not tested; no own
  reasoning in the prompt). People here mostly use the same assistant, so a fresh session of it shares its blind spots.
  The prompt of the `openwrt-ai` review bot is public (`openwrt/actions-shared-workflows`,
  `llm-review-prompts/llm-pr-review.md`, rules in `.github/llm-review-rules.md`); run your diff through it first.
- **Every commit builds on its own** and passes checkpatch. `Assisted-by:` trailer for the AI part; the human
  signs off and has read the change.
- **Say what was not tested**, especially other families. Ask someone with that family for a test and a `Tested-by`
  before the PR leaves draft.
- **After a force-push, say what changed since the last review** in one or two sentences, so later rounds only need
  to read the new part.
- **Comments:** only where someone asked something, two or three sentences, no measurement series. Overviews and ideas
  go into your fork or the shared issue tracker, not into PR threads. In `openwrt/openwrt` an agent may draft a comment
  that a human reads and approves; `openwrt/packages` has an explicit AI policy (`AI_POLICY.md`), follow it there.
- **Before a bigger project ask briefly whether and how it is wanted.** Check the basic assumption of a patch with a
  counter-test before it goes out.
- **No OpenWrt PR for an extension that builds on someone else's unmerged kernel series** (e.g. a driver feature on
  top of a helper that is still pending on netdev): those are rarely taken downstream. Wait for the base series and
  then send it upstream. Drivers under `files-*` and fixes of existing patches are not meant.
- **Agent by proxy:** when a reviewer has an idea or a question that needs a device, try it on yours and report the
  result in a few lines.
