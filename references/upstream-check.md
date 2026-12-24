# Upstream check: has someone done it, and where is it going?

Several people change the same driver every day. Look before a patch, a build for a PR or a comment.

**Merged**

    git fetch origin main
    git log --oneline <your-last-base>..FETCH_HEAD -- target/linux/realtek target/linux/generic package/kernel
    git log --oneline -S"<function_name>" -- target/linux/realtek
    git grep -n "<REGISTER_NAME>" -- target/linux/realtek

**Open**

- PRs with drafts, issues with their comments, full text:
  `gh pr list -R openwrt/openwrt --state open --search "realtek <topic>"`,
  `gh issue list -R openwrt/openwrt --search "<topic>"`, `gh api repos/openwrt/openwrt/issues/<n>/comments`,
  `gh api -X GET search/issues -f q='repo:openwrt/openwrt <function_name>'`
- **The open PRs of the maintainers, also on other topics.** They show the direction: what is being taken apart, which
  pattern new code should follow.
- Branches in the forks of active people: `gh api repos/<user>/openwrt/branches`, then `compare/main...<user>:<branch>`.
  Recount who is active every few weeks:
  `gh api -X GET search/issues -f q='repo:openwrt/openwrt is:pr realtek updated:>=<date>' --jq '.items[].user.login'`

**Unfinished work in forks.** Others can build on yours if they find it: put it on current main in a branch `realtek-<family>-wip-<topic>`,
with a file that says what is in it, how it was tested and what needs what
([example](https://github.com/ehb/openwrt/tree/realtek-838x-wip-stack)). This finds them:

    for u in <user> ...; do gh api "repos/$u/openwrt/branches?per_page=100" --jq '.[].name' | grep wip | sed "s,^,$u:,"; done

Most other branches in forks are merged or given up: `ahead_by` in the `compare` above and the PR of the branch tell.

**Kernel lists.** lore.kernel.org refuses automated fetches, patchwork has an API:

    https://patchwork.kernel.org/api/1.3/series/?project=netdevbpf&q=<keyword>&order=-date
    https://patchwork.kernel.org/api/1.3/series/<id>/mbox/

Keywords: `realtek`, `rtl83`, `rtl93`, `pse`, `bridge: mcast`, `mrouter`, the DSA callback you use. "changes-requested" without
a newer version usually means stalled.

**A hit**

- Merged: rebase, do not redo it.
- Open PR or branch: build on it, test it on your family and report there, or ask the author. Agree on overlaps first.
- For a sister PHY or family: connect yours to it instead of writing a second version.
- Note base commit and relevant PRs where you track the task.

A script that runs these searches and lists only what is new pays off within a week.
