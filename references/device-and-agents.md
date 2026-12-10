# Test device and agents

## The test device

- **Keep a test switch apart from anything in use.** Agents flash, RAM-boot and break it; that is its job.
- **Serial console attached permanently.** With it every failed image costs a few minutes, without it a bricked
  switch costs an evening. Note how to reach U-Boot and how to TFTP-boot an initramfs before you need it.
- **Log the console all the time,** not only when something is already wrong: a logger that writes everything the
  console prints to a file with timestamps. An oops, a lockdep report or the last lines before a watchdog reset are
  gone from dmesg after the reboot (OpenWrt panics and reboots on an oops), and a crash during a long test run
  happens when nobody watches. With the log the cause is one grep away.
- **New kernel or big change: RAM boot first** (initramfs image via U-Boot), flash only when it boots and has network.
- **Risky changes in the RX path, CPU port or rings as runtime switches** (module parameter, default = old behaviour).
  A fixed patch that takes the network away can only be rescued over serial.
- **Vendor U-Boot recovery modes may switch all ports to plain switching without STP.** Do not halt U-Boot while test
  cable loops are plugged in; the loop becomes a broadcast storm into your network. A normal reboot or a sysupgrade
  with the loops plugged in was harmless when measured.
- **Lease the device.** A file on the development machine (holder, purpose, time) that every session and every agent
  takes before touching the switch and gives back afterwards. Busy: report and stop, do not wait in a loop.
- **No base state.** Every test sets up what it needs (ports out of the bridge, firewall on/off, test addresses) and
  checks it, instead of relying on the previous test having cleaned up.
- **Flashing:** copy the image, compare the checksum, `sysupgrade -T`, then start `sysupgrade` detached (`setsid`, own
  ssh call, nothing else on that line) and check the uptime afterwards. A sysupgrade sent to the background together
  with other commands once did not flash at all, and the next measurement ran on the old image.

## The build-and-flash agent

One subagent per session on a cheaper model, reused via messages for every build and test round. It saves the main
session the build logs and the waiting. Brief it once in a file it reads at the start:

- **Limits:** only the test device; nothing public (no push, no comments); never edits driver code; never commits.
  Takes the lease, gives it back. Fails twice the same way: stop and report with a log excerpt.
- **Build:** which script, which image name parts, where the log is, how to see success (an "Image" line, no "FAILED",
  the output directory exists; do not trust the exit code alone).
- **Bring to device:** flash or RAM-boot script, port and cable checks before, which ports must not be in a bridge.
- **Tests:** where the selftests come from, how to start them detached, where results go.
- **Report:** at most about 15 lines: image and checksum, kernel and uptime, OK/FAIL per test with the names of the
  failed cases, kernel warnings with count, file paths, what did not run. **No interpretation**; that is the main
  session's job, and an agent that explains its own results tends to explain them away.

Each order to the agent names the image, the tests in order, where to write results and what to do when something
unexpected shows up (usually: stop and report).

## The main session

- Reads SDK, guide and code; designs; writes patches and texts; judges results.
- Hands every build, flash and test run to the agent and does something else meanwhile (reading, the next patch).
- Writes findings down where the work is tracked (an issue in your fork, a notes file), not only in the chat.
- When a result looks too good or too bad, checks that the change was really active in that run before believing it.
