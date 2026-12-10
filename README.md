# openwrt-realtek-agent

Shared rules for people who work on the OpenWrt realtek target (RTL838x, RTL839x, RTL930x, RTL931x; DSA driver
`rtl_otto`, ethernet driver `rteth`) with a coding agent.

- `SKILL.md`: the rules, short.
- `references/`: how to check upstream first, how to test on the switch (kernel selftests, hardening kernel,
  measuring), how to set up a test device and a build-and-flash subagent.

Use with Claude Code: clone or copy this directory to `.claude/skills/openwrt-realtek-agent/` in your project (or
`~/.claude/skills/`). Other agents: point them at `SKILL.md` from your `AGENTS.md`.

Changes to the rules: as a pull request, with the reason in the description. Coordination (who works on what, test
requests for another SoC family, ideas): as issues here; code and its review stay in openwrt/openwrt.
