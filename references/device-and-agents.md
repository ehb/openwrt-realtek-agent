# Test device and agents

## The test device

- Keep the test switch isolated on your PC with a timestamped serial console log (OpenWrt reboots on oops), and know how to reach
  U-Boot and TFTP-boot an initramfs.
- Keep loop ports unbridged in the default config, write logs to `/tmp` (`/root` survives flashes and fills flash), and block
  flash/reboot unless `readlink /overlay/.fs_state` is `2` and no loop port is bridged.
- Halt U-Boot only while connected solely to your PC (vendor recovery may bridge all ports). Isolate loop ports before U-Boot network
  commands (RTL838x: `mw.l <0xbb004100 + 4 * port> 0`; Linux restores it).
- Take a lease file (holder, purpose, time) before touching the switch; stop if held. Assume no base state.
- RAM-boot for quick tests. Flash a new kernel or big change only after it has booted from RAM and has network. Put risky RX,
  CPU-port, or ring changes behind a module parameter with the old behaviour as default. Flash for throughput and long runs because
  RAM images reduce free memory.
- Retry TFTP with Ctrl-C after 3 s without progress (U-Boot stalls). Any reboot after RAM-boot returns to flash, so verify `/` is
  `tmpfs` and re-boot from RAM.
- Flash by verifying the checksum, running `sysupgrade -T`, invoking `setsid sysupgrade` in its own ssh call, and checking uptime.

## The build-and-flash agent

- Run one cheaper-model agent per device, briefed with this section and `references/build-agent-template.md`. Limit it to the test
  device (no public posts, code, or commits), and stop after two identical failures.
- Prioritize open-PR fixes, then device images, then compile checks; ask before spending over 15 minutes on one unspecified run.
- Every order names the image, tests with expected outcomes, output path, stop rule, and duration for long runs. Check builds by log
  (`"Image"`, no `"FAILED"`), take tests from a commit, and run them detached.
- Report unexpected outcomes right after that test (red, green, abort, warning, reboot): quote lines verbatim, save log and `dmesg`
  before reflashing, and continue unless told to stop.
- If a run misses its expected log line, report last lines and device state without killing it; close private wait loops before
  reporting.
- Keep reports to ~15 lines (image, checksum, uptime, verdicts, verbatim failures/warnings, skipped tests) with no interpretation.
- For unattended runs, bind the lease to the script PID with an exit trap, set wait deadlines, check
  `/proc/sys/kernel/random/boot_id` (treat a reboot as a result), and run one queue in one script.
- Bisect faster by swapping `.ko` files, starting with the image's own module as control (reloaded `rtl_otto` fails some RTL838x
  tests); check module size and confirm on flash.

## The main session

- Compile-check commits fast by copying driver files into `build_dir/.../linux-<version>/` and running Kbuild
  (`make target/linux/compile` rebuilds from scratch after `files-*` edits); lock the tree against concurrent `make`.
- Build the device image first and run compile checks while it tests. Build other subtargets only when DTS, Kconfig (like
  `CONFIG_IP_MULTIPLE_TABLES`), kernel patches, a single-subtarget driver, or SMP code changed, since `rtl_otto` and `rteth` compile
  all families.
- Verify the change was active whenever a result looks too good or too bad.
