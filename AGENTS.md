# For the coding agent

Somebody has probably pointed you at this repository and said "go ahead". Most of them want to test their Realtek switch: follow
"Test your switch" in `README.md` and the rules below. If they want to change the driver, read `SKILL.md` first.

## Ask before you touch the switch, all in one go

- Which device is it, and is it spare? Never test on a switch that carries a network somebody needs.
- Does it run OpenWrt already, and how do you reach it (address, login)? If not: is the model supported
  (https://openwrt.org/toh/start), and does your human want to install it by the instructions there?
- What is plugged in? Once the packages are installed only the PC may be. Which port is that, and which two, four or six ports can take the loops?
- How do they get it back if it does not boot: a serial console, a stock image, a recovery mode?
- May you flash it? Name the image and the profile you mean, and check the profile against the switch (`cat /tmp/sysinfo/board_name`).

You cannot plug cables. Tell your human before you start which ones you will ask for, and when.

## Run

- A full run takes an hour and a half, longer than your tool calls last. Start it detached and read the log:

      cd /tmp/tests; setsid bash run-all.sh -p <ports> </dev/null >/tmp/run.txt 2>&1 &

- Read `/tmp/run.txt` right after the start: within seconds it says "plug in the loops now", and your human has two minutes. If that
  was too short start it again: the ports stay out of the bridge until the next reboot.
- Then look every few minutes, and start nothing beside it. It has ended when `/tmp/realtek-tests/DONE` exists, also after an abort:
  the end of `/tmp/run.txt` tells which.
- A reboot puts the ports back into their bridge, and loops there are a storm. If the switch is only for tests, offer your human
  `uci commit network` right after the start: it keeps the ports out for good. Otherwise have the loops unplugged before you reboot.
- If the switch stops answering, have the loops unplugged and the power cycled. Say in your report which test ran last.

## Read the result

- ABORT is a set-up that did not work: fix that first, often it is a missing package or a cable.
- Compare with `tests/results/` before you call something new. Red there too means it is known.
- Read `references/testing.md` in full before you explain a red case. A red test is not yet a broken driver.
- Do not change a test to make it green. If the test is wrong, say what it should do instead.

## Report

- One issue per device, with the template "Test results". If there is one for this device already, comment there.
- The whole output, not a summary of it. What you think of the cause: a few sentences, marked as a guess unless you measured it.
- Show it to your human before you post. No host names, public addresses or keys.
- A red case is no reason for a pull request yet. The people who review OpenWrt's realtek target fit into a phone box: read
  sections 1 and 6 of `SKILL.md`, look for open pull requests on the same thing, and test your fix on the device first.
