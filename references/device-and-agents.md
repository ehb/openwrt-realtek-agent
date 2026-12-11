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
  takes before touching the switch and gives back afterwards. Held by someone else: report and stop. Only a queue
  script of your own waits for it, with a deadline (see below).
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

**Scripts that run a series of images or tests unattended** need three things, or one crash stalls everything:
- the lease is tied to the script (released by an exit trap, with the holder's process id stored, so a later script
  can see that a lease is held by a dead process and break it);
- every wait has a deadline, including the wait for the lease or for another script;
- a reboot of the device is detected (compare `/proc/sys/kernel/random/boot_id` before and after, not only the
  uptime), recorded as a result and followed by the next item. Some selftests crash a kernel whose driver is not
  fixed yet; that is a finding, not a reason to stop. Fetch results the device still holds before flashing the next image.
Prefer one queue in one script over two scripts that wait for each other.

**Module swap for bisecting:** with the switch and ethernet drivers built as modules in one test image, each further
variant needs only the two `.ko` files (built with Kbuild in that image's kernel tree, seconds each) and an
unload/load on the device, instead of a full image and a flash per variant. Confirm the final finding with a flashed
image with built-in drivers; a driver loaded after boot does not always set up the switch like a built-in one.
Check that each swap really happened before counting its tests: an unload that fails leaves the old modules running,
and the tests then look valid for the wrong variant. Let the swap script end with one unambiguous result line, and
compare the loaded module (size in lsmod) before and after. **Start every swap series with a control variant**, the
image's own driver swapped in, and compare it with the booted image: on RTL838x a reloaded rtl_otto failed the ping
cases of the bridge selftests that the same code passed when loaded at boot, because the switch was no longer in its
reset state. Without the control that would have looked like a regression of the variant.

## The main session

- Reads SDK, guide and code; designs; writes patches and texts; judges results.
- Hands every build, flash and test run to the agent and does something else meanwhile (reading, the next patch).
- **Compile checks per commit without a full kernel build.** Any change under `target/linux/<target>/files-*` makes
  `make target/linux/compile` unpack the kernel, apply every patch and build all of it again (minutes per commit).
  For a pure compile check copy the changed driver files into the already prepared tree under
  `build_dir/.../linux-<version>/` and build only that directory with Kbuild; keep the full build for images.
- **One build tree, one user at a time.** A compile check that copies driver files into the kernel tree of the build
  tree changes what an image build running there compiles. Check that no build runs before a quick compile, or keep a
  second tree for compile checks.
- **Device image first.** When a change needs both a test image and compile checks (per-commit builds, other families
  or targets), build the image that goes onto the test device first and start the test run; the other builds follow
  while the device tests. The device run is the long pole, compile checks are not.
- Writes findings down where the work is tracked (an issue in your fork, a notes file), not only in the chat.
- When a result looks too good or too bad, checks that the change was really active in that run before believing it.
