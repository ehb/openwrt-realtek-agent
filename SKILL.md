---
name: openwrt-realtek-agent
description: How to work with a coding agent on the OpenWrt realtek target (rtl838x/rtl839x/rtl930x/rtl931x, DSA driver rtl_otto, ethernet driver rteth) so that the result helps the maintainers instead of flooding them. Load before writing or changing driver code, before building or flashing a test image, before running kernel selftests on a switch, before opening a PR or posting in an OpenWrt issue or PR about the realtek target. Triggers - "realtek", "rtl838x", "rtl839x", "rtl930x", "rtl931x", "rtl_otto", "otto_", "rteth", "DSA", "selftest", "bridge_vlan", "no_forwarding", "local_termination", "PIE", "L2 table", "SDK", "OpenWrt PR".
---

# Working on the OpenWrt realtek target with an agent

Aims: hardening and refactoring before new features, one solution for all SoC families, small reviewable PRs.

| Read | Before |
|---|---|
| `references/upstream-check.md` | a patch, a build for a PR, a comment |
| `references/driver-notes.md` | changing `rtl_otto` or `rteth` |
| `references/testing.md` | running a test; **in full** before you interpret a red one |
| `references/device-and-agents.md` | flashing, or briefing a build agent (sheet to fill in: `references/build-agent-template.md`) |
| `tests/README.md` | running or adding our own hardware tests |

## 1. Before writing code

1. **Think from the chip, not from the driver.** Read the vendor SDK for all four families:
   https://github.com/ddejean/dms-1250-oss-release, `src/dal/`: `maple` = RTL838x (only a dangling link there, take it
   from https://github.com/reyalo/Realtek), `cypress` = RTL839x, `longan` = RTL930x, `mango` = RTL931x. The same API
   function in all four means shared code with addresses and field layouts as data. Read the chapter of the programming
   guide if you have it; several "bugs" were documented behaviour.
2. **Check what others did and where the maintainers are heading.** Before you add to a central structure or bring back
   something a maintainer removed, read their open PRs: the place may be on its way out.
3. **Run the test of the area on plain main first.** If there is none, write one and add it to `tests/`. A probe that found
   a bug or proves a fix is what the next contributor needs.
4. **Red on your family? Look for the test in [STACK.md](https://github.com/ehb/openwrt/blob/realtek-838x-wip-stack/STACK.md)**,
   the RTL838x work that is not merged yet. If a series turns it green there, read that first: your family may lack only registers, a
   table layout or a flag. Take those from its SDK, not from RTL838x, and run the test before and after. Say in the issue of your
   device that you are on it and what came out, so that nobody does it twice and one PR covers both families.

## 2. Code

- **Clean and for all families beats short.** Extend a helper instead of copying it. Family differences are data or
  callbacks in the configuration of the module, never `if (family)`.
- **Use what exists:** DSA, switchdev, tc, devlink, ethtool, and what the sister chips do. Mainline drivers are the
  template; name the one you followed in the PR.
- **No false promises to the kernel:** refuse what the hardware cannot do exactly. Go by what the interface allows, not by
  what the usual tool sends.
- **No needless layers, comments or checks.** Names: `otto_` for files and types, `otto_dsa_*` in the DSA driver,
  `rteth_*` in the ethernet driver, families as `_838x_`, or `_83xx_` for two of them, none for a function that only
  goes through family callbacks.
- **Walk through orders and error paths:** delete after move, failed replace, full tables, insertion order, and the
  write that fails: who writes again, and who else writes from the state you restored (`driver-notes.md`)?
- **Robustness before speed.** Show numbers when a hot path changes.
- **Registers keep their name from the SDK**, also where one function serves all families.
- **Style checkpatch misses:** local variables longest first, one line per type (`scripts/decl-order.py`); register
  fields indented two spaces more than their register.

## 3. Commits

- Big change: preparatory commits without behaviour change first. Every commit builds, passes checkpatch and is right
  on its own; no fix of a fix.
- **Split commits above about 200 lines:** new argument, then the code that has to cope, then the feature.
- **Text: what and why in two to four sentences, then how it was tested** (which tests, before and after, which SoC) and
  what was not. The reviewer has no device. Reasons belong here, not into code comments.
- Lines, trailers included, at most 100 characters, URLs excepted (OpenWrt's CI checks more than checkpatch).
  `Assisted-by: agent:model` for the AI part; the human has read the change and signs off.
- After the last review round check every statement (function names, bits, "X does Y", numbers) against code and log.
  Quote a commit by its subject from `git log`, not by the title of its PR.
  Measure again after you rewrote the code behind a number.

## 4. Testing

- **A red test is not a red driver, and a green one is no proof until it was red.** Run a new test on the code without
  the fix first. Do not call a red case a limit of the chip before you have read what the chip can do.
- **Use our own tests:** `tests/run-all.sh`, for one PR only those of its area (`-t`). The kernel selftests are slow:
  only when a reviewer asks, or for an area ours do not cover yet.
- Run a test that proves a fix first after a cold boot: earlier tests leave tables filled that the driver never writes.
- The hardening kernel (lockdep and others) is slow: only when something points at it (`testing.md`).
- Throughput differs by 5-8 % between boots: compare in one boot, with a runtime switch.

## 5. Working with agents

- One build-and-flash agent on a cheaper model, reused by messages. It builds, flashes, tests and reports raw results;
  it does not interpret or commit, and it reports a surprise at once. Judgment, code and texts stay in the main session.
- Device image first, compile checks while the device tests, other subtargets once at the very end.
- A lease file per test device. Test device, not production, with the serial console attached.
- **A free test device answers questions.** Measure what is unclear instead of guessing or asking; only design decisions
  go back to the human.

## 6. Pull requests and comments

- **As many open PRs as the maintainer wants to review**, two or three until you know. No OpenWrt PR for an extension of
  someone else's unmerged kernel series: wait for the series and go upstream (drivers under `files-*` and fixes of
  existing patches are not meant).
- **Stay on topic.** In a review round change what was asked, and the same flaw elsewhere if you find it; anything else
  becomes a note for a later PR.
- **Description: what it does, what to know, what was tested and what not.** No development history, half a page.
- **Review by a different model before you push:** diff, commit text and the list of what was not tested, without your
  own reasoning. Let one reviewer read all stacked PRs together once. Check every finding against the code or a
  measurement. The prompt of the `openwrt-ai` bot is public (`openwrt/actions-shared-workflows`,
  `llm-review-prompts/llm-pr-review.md`, rules in `.github/llm-review-rules.md`).
- **Fixing review findings, rebase onto main in the same push.**
- **Before a push:** `git range-diff` against the head the PR has now, the base with `git merge-base --is-ancestor`;
  every change belongs to a review comment or the commit text; `Tested-by` only on commits whose code the tester ran.
  **After a rebase or merge, also one without conflicts, diff the result against the last state you tested**: only what main
  changed may be left. Where one side moved a field or a helper, grep for every reader of the old one.
- **After a push** say in one or two sentences what changed since the last review.
- **Comments:** where someone asked, two or three sentences, no measurement series. A question like "what did I miss?"
  asks whether there is a better way: look for it before you answer. An agent may draft comments in `openwrt/openwrt`, a
  human reads and approves them; `openwrt/packages` has its own rules (`AI_POLICY.md`).
- Before a bigger project ask briefly whether and how it is wanted. Say which families were not tested, and ask someone
  who has one for a test and a `Tested-by` before the PR leaves draft. Offer the same: try a reviewer's idea on your
  device and report in a few lines.
