---
name: openwrt-realtek-agent
description: Work on the OpenWrt realtek switch target before changing code, building, flashing, or running selftests. Triggers - realtek, rtl838x, rtl839x, rtl930x, rtl931x, rtl_otto, otto_, rteth, DSA, selftest, bridge_vlan, no_forwarding, local_termination, PIE, L2 table, SDK, OpenWrt PR.
---

# OpenWrt realtek target rules

Aims: hardening and refactoring before features, one path for all families, small PRs.

| Read | Before |
|---|---|
| `references/upstream-check.md` | patching, PR builds, comments |
| `references/driver-notes.md` | editing `rtl_otto`, `rteth`, boards |
| `references/testing.md` | tests, measurements, register reads |
| `references/device-and-agents.md` | flashing, RAM-boot, build agent (`build-agent-template.md`) |
| `tests/README.md` | running or adding our tests |
| `references/chip-support.md` | choosing what to work on: what each chip can do, what the driver lacks, and which commits show how |

Three mistakes take the switch down: dumping a register range, bridging a cable loop, and flashing without recovery.

## Where the driver is heading

- Keep one module per topic (`otto_l2`, `otto_vlan`, `otto_lag`, `otto_pie`, `otto_qos`); `otto_dsa.c` only wires them to DSA.
- Put family code in `static` functions behind `struct otto_<topic>_cfg`, tied by `struct otto_dsa_cfg`. Only L3 finds its config
  itself and keeps those of all families in `otto_l3.c` for now.
- Split distinct hardware designs below a common file, as L3 is: `otto_l3.c`, `otto_l3pie.c` (RTL83xx), and `otto_l3tbl.c` (RTL93xx).
- Modules never call `otto_l3_*()` themselves: they report a change through a helper in `otto_dsa.c` (`otto_dsa_fdb_port_changed()`), so
  that L3 can become optional.
- Enable features by filling a family's config struct (RTL931x still lacks L3 and matching flower rules); add missing fields or
  callbacks in a separate commit first.

## 1. Before writing code

1. Learn chip capabilities from the SDK of all four families, the programming guide, or measurements; driver config structs only
   show what is wired. SDK: https://github.com/ddejean/dms-1250-oss-release under `sdk/sdk_rtk_switch/rtk-sdk` (`src/dal/`:
   `maple`=RTL838x, `cypress`=RTL839x, `longan`=RTL930x, `mango`=RTL931x).
2. Check maintainers' open PRs and recent review comments on your files.
3. Run the area's test on plain `main` first, or add one to `tests/`.
4. If red on your family, check https://github.com/ehb/openwrt/blob/realtek-838x-wip-stack/STACK.md; if green there, take your
   family's registers from its SDK and post in your device issue.

## 2. Code

- Write one function for all families via config structs, never `if (family)`; use regmap for registers.
- Copy a mainline sister driver's pattern, name it in the PR, and verify its locks and calls on our kernel.
- Refuse any setting the hardware cannot implement exactly across the whole kernel interface.
- Name DSA symbols `otto_<module>_` (`otto_mac_set_eee()`), shared DSA `otto_dsa_`, ethernet `rteth_`; add `_838x_` or `_83xx_` only
  if chip-specific, and keep SDK register names.
- Avoid forward declarations (move functions up in a separate commit), tiny one-caller helpers, and old-path leftovers. Lines a second
  function needs move to a helper in a commit before.
- Count the work: inside a loop over routes, rules, or entries walk no list and read no table twice (index it, or read it before the
  loop), and queue no work with nothing left to do. Never restart a list walk after a change (O(n^2)): collect with a reference, then
  change.
- Never write comments that repeat code or history; comment only where code looks wrong on purpose or falls short.
- Order local variables longest first, one line per type (`scripts/decl-order.py`), and indent register fields two spaces under their
  register.

## 3. Commits

- Submit bug fixes in their own PR. Order refactors before features, split above 200 lines, and never fix an earlier commit later.
- Explain what and why in two to four sentences, listing tested SoCs, before/after results, untested areas, hot-path numbers, and
  limit changes.
- Start the subject of a bug fix with "fix" and name the commit it repairs in `Fixes:`. End a refactor with "No functional change.", or
  name what does change. No tags in brackets.
- After the last rework check every statement and number in the commit texts, the PR text and the comments near the change against
  code and log. Over half of what the review bot found in our PRs was one that no longer fit.
- Wrap text and trailers at 100 chars (except URLs), use 12-digit `Fixes:`, add `Assisted-by: agent:model`, put human `Signed-off-by`
  last, and cite commits by subject.

## 4. Testing

- Read `references/testing.md` in full before explaining a red test; a green test proves nothing until it failed without the fix.
- Smallest proof: run `tests/run-all.sh -t` on the case that flips red to green plus tests touching changed functions; skip extra
  runs unless a decision depends on them, as the next full run covers the rest.
- Run kernel selftests only if asked or our tests miss the area.
- Prove a fix right after a cold boot, because earlier tests fill tables the driver never writes. Prove a PR on an image of `main`
  plus only this PR.
- Measure on a free test device instead of guessing; ask the human before design choices or unassigned flashes.

## 5. Pull requests and comments

- Keep two or three open PRs unless told otherwise.
- Upstream generic kernel patches first and backport them; never extend unmerged kernel series in OpenWrt. Keep a PR that needs
  another one in draft, name that one, and test without it as well.
- Keep PR descriptions to half a page without history, and name the families that are not tested.
- Shrink PRs in review: fix asked items and the same flaw elsewhere, defer the rest, and resolve review-bot comments first.
- Show a concrete trigger for bugs found by reading code, or maintainers keep simpler code.
- Rebase onto `main` on each push, and whenever a PR in the same area merges.
- Have a human approve agent-drafted comments; follow `AI_POLICY.md` in `openwrt/packages`.

**Before a push:**

Follow this order or you test twice: self-check, another-model review, shortening pass, device test, then human sign-off.

1. Check sections 2, 3, and relevant `references/driver-notes.md` items against surrounding code, citing file and line. Every limit, cost,
   or "as before" that your own text or a reviewer names is open work: fix it, or say why not. Maintainers ask about exactly these.
   Most findings are state after an event or a failed write, and entries somebody else still uses.
2. Have another model (or fresh session without your reasoning) review the whole tree using commit text and untested scope (stacked
   PRs together). Prompt of the review bot: `openwrt/actions-shared-workflows` (`llm-review-prompts/llm-pr-review.md`, `.github/llm-review-rules.md`).
   Before you follow a finding, check it against the code or a measurement, and what else relied on the old way.
3. Give a fresh session the finished commit, measured values, and required behaviour, without shortening ideas; maintainers read every
   line.
4. Test on the device. In `git range-diff` against the PR head every change belongs to a review comment or the commit text. Keep
   `Tested-by` only on commits the tester ran.
5. A conflict-free rebase can still break code (a `bool` check turns `return -1` into true, a symbol vanished, or a row format
   changed). Diff against the last tested state (only what main changed may be left), compile each commit alone, and check every
   reader or writer of changed state.
