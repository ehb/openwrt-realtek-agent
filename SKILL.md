---
name: openwrt-realtek-agent
description: How to work with a coding agent on the OpenWrt realtek target (rtl838x/rtl839x/rtl930x/rtl931x, DSA driver rtl_otto, ethernet driver rteth) so that the result helps the maintainers instead of flooding them. Load before writing or changing driver code, before building or flashing a test image, before running kernel selftests on a switch, before opening a PR or posting in an OpenWrt issue or PR about the realtek target. Triggers - "realtek", "rtl838x", "rtl839x", "rtl930x", "rtl931x", "rtl_otto", "otto_", "rteth", "DSA", "selftest", "bridge_vlan", "no_forwarding", "local_termination", "PIE", "L2 table", "SDK", "OpenWrt PR".
---

# Working on the OpenWrt realtek target with an agent

Aims: hardening and refactoring before new features, one solution for all SoC families, small reviewable PRs.

| Read | Before |
|---|---|
| `references/upstream-check.md` | a patch, a build for a PR, a comment |
| `references/driver-notes.md` | changing `rtl_otto` or `rteth`, adding a board |
| `references/testing.md` | running a test; **in full** before you interpret a red one |
| `references/device-and-agents.md` | flashing, or briefing a build agent (sheet to fill in: `references/build-agent-template.md`) |
| `tests/README.md` | running or adding our own hardware tests |

**Three things take the switch down:** reading a whole range of registers (`testing.md`), a cable loop whose ports end up in a bridge, also
after a reboot, and a flash without a way back (`device-and-agents.md`).

## Where the driver is heading

Not announced anywhere, but the code merged since December 2026 shows it. New code should fit in:

- **One module per topic:** `otto_l2`, `otto_vlan`, `otto_lag`, `otto_pie`, `otto_qos` and so on. `otto_dsa.c` only connects them to DSA.
- **A module that differs between the families has a `struct otto_<topic>_cfg`,** one per family next to its functions, and
  `struct otto_dsa_cfg` ties them together.
  What only one family does is `static` in its module and called through that struct. The code around it does not know the chip.
  L3 is the last one that still finds its struct by itself.
- **Two kinds of hardware for one job are two files below a common one.** L3 is next (openwrt/openwrt#28045, open): `otto_l3.c` keeps the
  routes of Linux, `otto_l3pie.c` writes them as PIE rules (RTL83xx), `otto_l3tab.c` into the tables of RTL93xx.
- **A family gets a feature by filling in its struct,** not by a path of its own. RTL931x is the furthest behind: its L3 struct is empty
  and it takes no flower rule that matches on anything, while the chip has routing tables and a PIE.

If your patch needs a second copy or asks for the family, the struct lacks a field or a callback: add that first, in a commit of its own.
Where a review says something else, the review wins.

## 1. Before writing code

1. **Think from the chip, not from the driver.** Read the SDK for all four families. It is in the GPL source of the D-Link DMS-1250,
   https://github.com/ddejean/dms-1250-oss-release, folder `sdk/sdk_rtk_switch/rtk-sdk`; all SDK paths here start there. In
   `src/dal/`, `maple` = RTL838x, `cypress` = RTL839x, `longan` = RTL930x, `mango` = RTL931x. Several "bugs" were documented
   behaviour.
2. **See where the maintainers are heading:** their open PRs and their latest review comments on your files. The place you build
   on may be on its way out, and no review by a model tells you that.
3. **Run the test of the area on plain main first.** There is none? Write one and add it to `tests/`.
4. **Red on your family? Look for the test in [STACK.md](https://github.com/ehb/openwrt/blob/realtek-838x-wip-stack/STACK.md)**,
   the RTL838x work that is not merged yet. If it is green there, your family may lack only registers, a table layout or a flag:
   take those from its SDK, not from RTL838x. Say in the issue of your device that you are on it.

## 2. Code

- **One function for all families.** Differences are data or callbacks in the configuration of the module, never `if (family)`.
  `family_id` and `soc_info` have one user left. Registers go through regmap.
- **Mainline drivers are the template.** Do it as a sister driver does, and name it in the PR. Check its locks and calls against our
  kernel before you copy.
- **Refuse what the hardware cannot do exactly.** Go by what the interface allows, not by what the usual tool sends.
- **Most review findings are writes that fail and entries somebody else still uses:** `driver-notes.md`.
- **Names:** `otto_<module>_` for files, types and functions of the DSA driver (`otto_mac_set_eee()`), `otto_dsa_` for what belongs to no
  module, `rteth_` in the ethernet driver. Then the family, `_838x_`, or `_83xx_` for two of them, none if the function would work on
  the others as it is. Registers keep their name from the SDK.
- What the maintainers ask for in reviews: no forward declaration (move the function up in a commit of its own), no helper for a few
  lines with one caller, nothing left that speaks of the old way.
- **Comments:** none that repeats the code or tells its history, one where the code looks wrong on purpose or falls short of what
  it promises.
- Style checkpatch misses: local variables longest first, one line per type (`scripts/decl-order.py`); register fields
  indented two spaces more than their register.

## 3. Commits

- **Order:** fixes of existing code (a PR of their own), then moves, renames and helpers without a change in behaviour, then the
  feature. Split again above about 200 lines. No commit repairs an earlier one.
- **Text:** what and why in two to four sentences, how it was tested (which tests, before and after, which SoC) and what was not.
  The reviewer has no device. Numbers for a hot path, a reason for a changed timeout or limit.
- At most 100 characters per line, trailers too, URLs excepted. `Fixes:` with 12 digits, `Assisted-by: agent:model`, and last the
  `Signed-off-by` of the human who has read the change.
- After the last rework check every statement and number in the text against code and log. Quote a commit by its subject, not by
  the title of its PR.

## 4. Testing

- **A red test is not a red driver, and a green one is no proof until it was red without the fix.** Do not call it a limit of the
  chip before you have read what the chip can do.
- **Our own tests:** `tests/run-all.sh`, for a PR only those of its area (`-t`). Kernel selftests only when a reviewer asks or ours
  do not cover the area, the hardening kernel only when something points at it.
- Prove a fix right after a cold boot: earlier tests leave tables filled that the driver never writes.
- Throughput differs by 5-8 % between boots: compare in one boot, with a runtime switch.
- **A free test device answers questions.** Measure instead of guessing or asking. What goes to the human: design decisions, and
  flashing or rebooting a device that you were not given for that.
- Builds, flashing and test runs go to scripts that run in the background, or to one agent on a cheaper model if you can start one. It
  reports raw results. Judgment, code and texts stay in the main session.

## 5. Pull requests and comments

- **As many open PRs as the maintainer wants to review**, two or three until you know. Ask before a bigger project.
- Generic kernel code goes to its mailing list first and comes back as a backport. Do not extend someone else's unmerged kernel
  series in OpenWrt. A PR that needs another open one says so, stays a draft until then, and is tested without it as well.
- **Description:** what it does, what to know, what was tested and what not. No history, half a page. For families you do not have,
  ask someone for a test and a `Tested-by` before the PR leaves draft, and offer the same.
- **A review round makes a PR smaller, not bigger.** Change what was asked, and the same flaw elsewhere; the rest is a later PR. Deal
  with the review bot before a maintainer looks. Say in one or two sentences what changed.
- For something you found by reading, show a case where it happens. Without one the maintainer rather keeps the simple code.
- Rebase onto main in the same push, and unasked when a PR of the same area was merged.
- **Comments:** where someone asked, two or three sentences. "What did I miss?" asks for a better way: look for it before you
  answer. A human reads and approves what an agent drafts; `openwrt/packages` has its own rules (`AI_POLICY.md`).

**Before a push:**

1. Go through sections 2 and 3 and the parts of `driver-notes.md` that touch your change, with the code around the diff open. Answer
   each point with file and line, not with "done".
2. Let a different model look for bugs with the whole tree at hand, not only the diff: much of what maintainers still found lay in
   code the diff does not show. Give it the commit text and what was not tested, not your reasoning, and stacked PRs together once.
   No second model? Take a fresh session that has not seen your reasoning.
   Check every finding against the code or a measurement, and before you take a proposal, what else relied on the old way. A gap you
   know yourself is a finding, too: close it, or name it in the PR. The prompt of the `openwrt-ai` bot is public
   (`openwrt/actions-shared-workflows`, `llm-review-prompts/llm-pr-review.md`, rules in `.github/llm-review-rules.md`).
3. `git range-diff` against the head the PR has now: every change belongs to a review comment or the commit text. `Tested-by` only
   on commits whose code the tester ran.
4. After a rebase or merge, also one without conflicts, diff against the last state you tested: only what main changed may be left.
   Where one side moved a field or a helper, grep for every reader of the old one.
