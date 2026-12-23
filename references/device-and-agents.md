# Test device and agents

## The test device

- **Apart from anything in use.** Agents flash, RAM-boot and break it; that is its job.
- **Serial console always attached and logged** to a file with timestamps. OpenWrt reboots on an oops, and the crash comes
  when nobody watches. Know how to reach U-Boot and TFTP-boot an initramfs before you need it.
- **New kernel or big change: RAM boot first**, flash when it boots and has network. Risky changes in the RX path, CPU port
  or rings as a module parameter with the old behaviour as default.
- **Halt U-Boot only while the switch is on your PC alone.** Vendor recovery modes may switch all ports without STP, and a cable
  loop becomes a storm. Loops can stay plugged in if you cut their ports off at the prompt, before any network command: on
  RTL838x `mw.l <0xbb004100 + 4 * port> 0`, the port isolation mask, which Linux sets again. Tried on a DGS-1210-10P.
- **A script for TFTP** watches the progress and starts over (Ctrl-C) after 3 s without any: there U-Boot often stalled in
  the middle of a transfer and lost more than a minute before it did so by itself.
- **After a RAM boot, every reboot brings back the flashed image,** also one after a crash. Check that `/` is a tmpfs before
  you believe a result, and have the scripts boot the image from RAM again.
- **Connect it to your PC, not to a network others use.** After a normal reboot ours flooded a home network: logs had
  filled the flash, the configuration was lost, and the default one had cable loops in the bridge. So:
  - the default configuration of the image keeps the loop ports out of every bridge,
  - logs go to `/tmp`, as `/root` moves along with every flash,
  - a script refuses to flash or reboot unless `readlink /overlay/.fs_state` is 2 and no loop port is in a bridge.
- **Lease the device:** a file with holder, purpose and time that every session and agent takes first. Held by someone
  else: report and stop.
- **No base state.** Every test sets up and checks what it needs.
- **Flashing:** compare the checksum, `sysupgrade -T`, then `setsid sysupgrade` in an ssh call of its own, and check the
  uptime afterwards. Behind other commands it once did not flash at all, and the next measurement ran on the old image.

## The build-and-flash agent

One per test device, on a cheaper model, as a session of its own: it takes orders by message and outlives the main session.
Its brief is this section plus a sheet with your scripts, ports and addresses (`build-agent-template.md`):

- **Limits:** only the test device, nothing public, no driver code, no commits. Fails twice the same way: stop and report.
- **Build:** script, image name, log, and how to see success (an "Image" line, no "FAILED"; not the exit code alone).
- **Device:** flash script, cable and port checks before.
- **Tests:** where they come from (a commit, not the working tree), how to start them detached, where results go.
- **Something unexpected: report it at once**, when that one test is done, not at the end of the order. That is a red case
  that is not red on the control, an abort, a kernel warning, a reboot, a new compiler warning, and also green where red was
  expected. Quote the lines, then go on, unless the order says stop. Fetch the log and dmesg of that test before the next flash.
- **A run that stands still:** know when the next line of its log is due, and look then. If it does not come, report the last
  lines and the state of the device; do not kill or restart it.
- **Watchers:** end every monitor and wait loop of your own before a report; one per script that still runs.
- **Device time:** more than 15 minutes for one item, and the order neither says how long nor why: ask first.
- **Order of work:** fixes for open pull requests first, then device images, then compile checks.
- **Report:** about 15 lines, plus the lines the order wants verbatim: image and checksum, uptime, verdict per test, failed cases and driver messages verbatim, kernel
  warnings, what did not run. **No interpretation**: an agent that explains its results tends to explain them away.

Each order names image, tests in order **with the result you expect of each**, where to write, and whether to stop when one
differs; for a long run also how long it takes. Answer a report of something unexpected right away: go on, stop, or a new order.

**Unattended series** need a lease tied to the script (exit trap, process id), a deadline for every wait, and a check of
`/proc/sys/kernel/random/boot_id`: a reboot is a result, not a reason to stop. One queue in one script, not two that wait for
each other.

**Module swap for bisecting:** with the drivers as modules a variant needs two `.ko` files and seconds instead of a flash.
Start with a control variant, the image's own driver swapped in: a reloaded rtl_otto failed tests on RTL838x that it passes
when loaded at boot. Check that each swap happened (one result line, module size). Confirm with a flashed image.

## The main session

- Reads SDK and code, designs, writes, judges. Builds and test runs go to the agent.
- **Compile check per commit without a kernel build:** copy the driver files into the prepared tree under
  `build_dir/.../linux-<version>/` and build that directory with Kbuild. `make target/linux/compile` starts from scratch after
  any change under `files-*`.
- **One build tree, one user at a time.** Scripts that touch it refuse while a `make` runs.
- Device image first, compile checks while the device tests. Other subtargets once, on the head that goes out.
- When a result looks too good or too bad, check that the change was active in that run.
- Write findings where the work is tracked, not only into the chat.
