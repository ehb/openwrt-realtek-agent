# Upstream check

## Merged

    git fetch origin main
    git log --oneline <your-last-base>..FETCH_HEAD -- target/linux/realtek target/linux/generic package/kernel
    git log --oneline -S"<function_name>" -- target/linux/realtek
    git grep -n "<REGISTER_NAME>" -- target/linux/realtek

## Open PRs, issues, and forks

- Before opening a PR, search open realtek PR diffs (`gh pr diff <n> -R openwrt/openwrt`) for the functions you change, not only
  their titles.
- Search open PRs (including drafts), issues, comments, and symbol mentions:
  - `gh pr list -R openwrt/openwrt --state open --search "realtek <topic>"`
  - `gh issue list -R openwrt/openwrt --search "<topic>"`
  - `gh api repos/openwrt/openwrt/issues/<n>/comments`
  - `gh api -X GET search/issues -f q='repo:openwrt/openwrt <function_name>'`
- Check active forks (`gh api repos/<user>/openwrt/branches`, then `compare/main...<user>:<branch>`, checking `ahead_by` and linked
  PRs). Refresh active contributors with:
  `gh api -X GET search/issues -f q='repo:openwrt/openwrt is:pr realtek updated:>=<date>' --jq '.items[].user.login'`
- Publish unfinished work on `main` in branch `realtek-<family>-wip-<topic>` with a summary file (see
  `https://github.com/ehb/openwrt/tree/realtek-838x-wip-stack`). Find WIP branches with:
  `for u in <user> ...; do gh api "repos/$u/openwrt/branches?per_page=100" --jq '.[].name' | grep wip | sed "s,^,$u:,"; done`

## Kernel lists

- `lore.kernel.org` blocks automated fetches; use Patchwork instead:
  `https://patchwork.kernel.org/api/1.3/series/?project=netdevbpf&q=<keyword>&order=-date` and
  `https://patchwork.kernel.org/api/1.3/series/<id>/mbox/`
- Search `realtek`, `rtl83`, `rtl93`, `pse`, `bridge: mcast`, `mrouter`, and your DSA callback; `changes-requested` with no newer
  version usually means stalled.

## On a hit

- Rebase on merged work instead of redoing it; for an open PR or branch, build on it, test it on your family and
  report there, or ask the author. Agree on overlaps first.
- Wire a sister PHY or family into the existing driver rather than writing a copy.
