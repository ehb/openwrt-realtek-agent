# Upstream check: has someone already done it?

The realtek target changes daily and several people work on the same driver. Before a patch, a build for a PR or a
comment, look at all of the following, not only at merged code.

## 1. Merged

    git fetch origin main
    git log --oneline <your-last-base>..FETCH_HEAD -- target/linux/realtek target/linux/generic package/kernel

Search code and commit texts for the function, register and chip names you are about to touch:

    git log --oneline -S"<function_name>" -- target/linux/realtek
    git grep -n "<REGISTER_NAME>" -- target/linux/realtek

## 2. Not merged

- Open PRs including drafts and `[WiP]`:
  `gh pr list -R openwrt/openwrt --state open --search "realtek <topic>"`
- Issues with their comments (read the comments, not only the title):
  `gh issue list -R openwrt/openwrt --search "<topic>"`, `gh api repos/openwrt/openwrt/issues/<n>/comments`
- Full-text search: `gh api -X GET search/issues -f q='repo:openwrt/openwrt <function_name>'`
- Branches in the forks of the people active on the target, also without a PR:
  `gh api repos/<user>/openwrt/branches`, then `compare/main...<user>:<branch>`.
- **Know who is active, and keep the list current.** Authors and reviewers of recent realtek PRs and issues:
  `gh api -X GET search/issues -f q='repo:openwrt/openwrt is:pr realtek updated:>=<date>' --jq '.items[].user.login'`
  counted per login, the same for issues. Keep the handles in your own notes and look into their forks before you
  build something. Redo the count every few weeks: people join, and one who works on a sister family is easy to
  miss, although that work is often exactly what yours should build on.

## 3. Kernel mailing lists

lore.kernel.org refuses automated fetches. patchwork has an open API:

    https://patchwork.kernel.org/api/1.3/series/?project=netdevbpf&q=<keyword>&order=-date
    https://patchwork.kernel.org/api/1.3/series/<id>/mbox/

Useful keywords for this target: `realtek`, `rtl83`, `rtl93`, `pse`, `bridge: mcast`, `mrouter`, the DSA callback you
are about to use. A patch state of "changes-requested" without a newer version usually means the series is stalled.

## 4. What to do with a hit

- It exists and is merged: rebase, do not redo it.
- It exists as an open PR or fork branch: build on it, test it on your family and report there, or ask the author.
  Overlapping open PRs are agreed on before anyone builds further.
- It exists for a sister PHY or family: connect your family to it instead of writing a second version.
- Write the result (base commit, relevant PRs) down where you track the task, so the next session does not search again.

## 5. Automate it

A small script that runs the searches above since the last run and lists only what is new (commits in the target,
new or changed PRs and issues on your topics, new comments in threads you follow, new fork branches, new patchwork
series) pays off within a week. Run it before every build that is meant for a PR.
