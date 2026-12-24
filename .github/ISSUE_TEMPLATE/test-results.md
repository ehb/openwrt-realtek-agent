---
name: Test results
about: The output of run-all.sh on your switch, red or green
title: "Test results: <device> (<SoC>)"
labels: "test results"
---

<!-- One issue per device, and it stays open. If yours has one already, add the new run there as a comment:
https://github.com/ehb/openwrt-realtek-agent/issues?q=label%3A%22test+results%22 -->

- Device:
- OpenWrt: plain snapshot / own build of commit ... / with these patches: ...
- Loops:

<details><summary>Output of run-all.sh</summary>

```
paste all of it here: it names the tests, the SoC and the revision
```

</details>

If something is red that is green for others, the logs help: `tar czf /tmp/logs.tgz -C /tmp realtek-tests` on the switch.
