# Driver notes

## Connecting callbacks and reading kernel events

- Compare scopes first: Linux sets most things per bridge, port, VLAN, or queue, while the chip has one address table by VID, one
  ageing time, and mostly one map from priority to queue. Give each bridge an ID of its own, take the value that is safe for all, or
  refuse the second one, and test two bridges or ports that want different things.
- Check what DSA already forwards and which `ds->` flags gate it first: `port_set_host_flood()` runs on promiscuous ports only when
  `dsa_switch_supports_uc_filtering()` is true.
- DSA does not forward flag-only changes on a bridge's own VLANs (PVID or untagged); catch them in a switchdev blocking notifier and
  read the final state in a work item under RTNL.
- Kernel events can repeat: deleting a neighbour sends FAILED and then deletion.
- `dsa_fdb_present_in_other_db()` checks only one `db.type`; when VIDs span `DSA_DB_PORT` and `DSA_DB_BRIDGE`, check both before
  removing a CPU port entry.
- Trace callers when wiring a callback for another family because `otto_dsa_83xx_setup()` and `otto_dsa_93xx_setup()` differ; alter
  the register in U-Boot to prove the driver restores it.
- With unicast filtering, DSA fails port open if `port_fdb_add()` fails; accept it when the port traps unknown unicast
  (`l2-bucket.sh` 5 to 8).
- In `port_bridge_join()`, `-EOPNOTSUPP` keeps the bridge in software; any other error aborts enslavement.
- After a failed LAG join, DSA calls leave with `dp->lag` still set. `NETDEV_CHANGEUPPER` arrives before the bridge updates its MAC.
- On bridge join and leave, DSA replays only learning, flood flags, and `BR_PORT_LOCKED`; reset other per-port state (MAB, isolated)
  in `port_bridge_join()`.
- Bridge entries without a VID (bridge MAC, host, MDB) are not replayed when `vlan_filtering` toggles; keep their VID while the
  bridge exists.
- Bridges install static addresses in every port VLAN even while `vlan_filtering` is off.
- A bridge macvlan can share its MAC with a port station (VRRP), so a static CPU entry steals frames (`tests/bridge-vrrp.sh`).
- Trap unsupported routes in the FIB notifier instead of refusing them: a refused replace leaks the old route's reference and blocks
  netdev removal (`tests/l3-ipv4-via-ipv6.sh`).
- Return the callback error from `port_fdb_dump()`, or dumps stop early when netlink fills.
- IPv6 forwards by `mtu6`, not MTU, and no notifier reports `mtu6` changes.
- Guard switchdev callbacks with their change mask (`flags.mask` in `port_bridge_flags()`).
- `TC_*_REPLACE` runs before grafting; if a later step fails, re-offload the old qdisc with its statistics.
- Refuse tc fields hardware ignores: `chain_index`, `protocol`, policer MTU or average rate, TBF `overhead`, `mpu`, and `linklayer`,
  RED `limit`, and shared police indices.
- Refuse overlapping tc rules in either insertion order, including matchall mirrors.
- Every flower rule takes one packet counter; RTL838x has only 256 switch-wide, regardless of free PIE entries.
- Rules in an nft chain share one priority; nft frees key and mask after commit, so keep no pointers to them.
- Because nft sends `flags offload` rules and `flow_dissector_key_vlan` lacks big-endian bitfields, refuse partial VID masks.
- CPU-sent frames are already in `sch->bstats`; add only hardware-forwarded frames.

## Writing hardware state and handling failures

- Order multi-entry writes so every step handles frames safely: install catch-alls first and remove them last. To move an allow list
  ending in a trap, put a trap at slot 0, add the new end trap, move later rules, then overwrite slot 0.
- Update hardware state (masks, cookies, `offloaded`, devlink/tc/FIB flags) after writes succeed, and update desired state beforehand
  so later events do not reinstall stale entries.
- Fail the setup if something it requires (PIE template, reserved range) fails, and allow retries; `phy_package_init_once()` sets
  its flag before running.
- When removing a writer, callback, or flag (like `ds->needs_standalone_vlan_filtering`), check SDK init and `*_create` functions so
  no field goes uninitialized.
- After any FIB event, hardware must match a full FIB replay (replaces, deletes with successor, skipped routes); write full register
  flags, not deltas.
- When state moves (such as bridge traffic moving to a new VID), grep for callers deriving the old value (like `vlan_dev_vlan_id()`).
- On a failed write, fall back to one safe entry that traps the entire affected match, check that write too, and return success if
  a trap is what was asked for.
- After a failed write, read back every entry the state relies on (reused slots keep old rules; empty slots fall through) and accept
  every failure-path state, or deletion shifts later rows.
- Retry failed writes with fixed-interval work: trigger events with `mod_delayed_work(..., 0)` and reschedule inside the work with
  `queue_delayed_work()`; never copy existing exponential-backoff works.
- List every writer using cached state (works, moves, flag reports). On an invalidating event, cancel retries before early returns or
  re-lookup the object in the work (`l3-write-failure.sh`, `l3-gateway-gone.sh`).
- Return codes tell the caller what to do: `-ENOSPC` full, `-EOPNOTSUPP` the hardware cannot, `-ENOENT` not there.
- Access tables once per gateway, not per route, and never walk all routes for each route or neighbour.
- Every writer of a shared field takes the same lock, also the old writers you did not touch.
- For every refusal, cleared flag, and ended work, name what tries again when no further event comes (permanent neighbour, last port
  gone, table full).
- When ports share an entry, track pending retries with a per-entry port mask rather than a per-port counter.
- Before modifying or freeing a shared entry (next hop, router MAC, egress interface, VID, counter), list all holders including
  receive-only interfaces across ports, bridges, LAGs, and standalone ports.
- Offload a LAG with all members or none; `-EOPNOTSUPP` on one member leaves partial state.
- When a shared entry can later hold multiple kernel objects (like a source-specific route), drop the single-object reference
  immediately or netdev removal hangs.

## Hardware routing, traps, PIE, buffer, and PTP

- Never route more than Linux does: destination-only rules cross VLAN isolation, so test unrouted VLANs
  (`tests/l3-vlan-separation.sh`). RTL83xx needs PIE rules first; RTL930x supports VID router-MAC matching, not wired yet.
- On RTL838x and RTL839x, port isolation blocks routed frames (RTL930x has `PORT_ISO_RESTRICT_ROUTE_CTRL`); leave isolated ingress
  ports to the CPU.
- Linux treats hardware-routed gateways as idle and lets their L2 entries age out; refresh gateways periodically when a counter or
  hit bit moves (as in `mlxsw` and `prestera`).
- Verify `rteth_*_decode_tag()` clears `l2_offloaded` on every family for any new trap, or the bridge skips forwarding. RTL83xx uses
  flags; RTL93xx uses reason codes or flag-only traps (`L2_DYN_PMV`, reason 0). SDK: `system/include/private/drv/nic/nic_rtl9300.h`,
  `nic_rtl9310.h`, `system/drv/nic/nic_rtl9300.c`.
- Check driver table layouts by script against `src/hal/chipdef/<family>/rtk_<family>_tableField_list.c`, not by eye.
- Identical bit names can mean different things across chips: RTL838x splits `KEEP_FORMAT` from `KEEP_CONTENT`, while `ITAG_KEEP` on
  newer chips freezes the VID and breaks standalone-port routing.
- Copy, redirect, and route share one PIE action group, so only the lowest matching block acts (drop joins it on RTL839x, not
  RTL838x). Keep overlapping port rules in one block and test a full block (`tc-flower-many.sh` S1 to S5).
- Match PIE ingress ports with SPM over SPN when available: in a LAG, SPN and SPMM hold the lowest member while SPM holds the real
  port (`tests/tc-flower-lag.sh`). The lookup enable per port follows the LAG as well.
- RTL931x has no source port among the fixed fields of a PIE entry, and the driver never writes `rule.spn` there. Match the port through a
  template field, SPM (templates 0, 1, 4) or SLP (2, 3; by the SDK a trunk ID for LAG members), or every flower rule acts on all ports.
- Manuals swap TCP ECE and CWR in the PIE; RTL8380 matches the TCP header.
- On RTL93xx, `MIR_MODE` applies the mirror port's VLAN tag status; at 0 (like RTL838x) copies keep the original frame.
- Do not substitute mirroring for forwarding: RTL83xx mirrors dropped frames, but drops mirrors under target congestion.
- RTL838x shares 2048 256-byte pages across all ports; at ~800 pages used by a slow port, global congestion drops every queue above
  `FC_Q_EGR_DROP_THR` (36-page default; set 0 scales up to 123). `FC_P_EGR_DROP_CTRL` `0xcff` always drops, `0xff` only under
  congestion; word 0 holds queues 7 and 6, and CPU uses always-drop set 1. Check `FC_GLB_PAGE_CNT`, `FC_P_EGR_PAGE_CNT`,
  `FC_PQ_EGR_PAGE_CNT*`; drops count in ingress `dot1dTpPortInDiscards`.
- RTL83xx MACs ignore pause bits unless `MAC_FORCE_FC_EN` is set.
- PTP: omit the DSA tag while `skb_tx_timestamp()` clones the skb; `port_rxtstamp` runs every RX frame through the PTP classifier
  even when off (14 us on RTL8380). On RTL8380M, PTP requires full duplex, ports 10 and 11 share duplex, and link-down MACs use half
  duplex; `FORCE_EN` without `FORCE_LINK` holds full duplex, so poll the PHY for link.

## C, locking, and device trees

- Use `regmap_set_bits()` and `regmap_clear_bits()` instead of `regmap_update_bits()` with equal mask, and plain `regmap_write()` for
  write-1-to-clear status bits. Use the driver's enums (`enum otto_l2_action`) over local defines, and leave no unused ones.
- On 32 bits jiffies wrap five minutes after boot, a 64-bit counter takes two reads, and a product overflows before the shift.
- Use `dev_err()` for what must not happen, `dev_dbg()` for normal work, and tell the user when a chip limit changes their value.
- A stack frame above 1024 bytes is an error that only a compile shows; `struct pie_rule` takes a few hundred, so pass one in.
- Fill and read table rows with `pack_fields_u16()` and `unpack_fields_u16()` (`linux/packing.h`) and one table per family with the
  bit numbers of the SDK, not with shifts by hand: all 188 wrong bits of the PIE were in such shifts. The macros without `_u16` also
  check for overlaps, but each call costs the compiler 1 s and 300 MB: 23 of them took 26 s and 7.6 GB. A value too large for its
  field is cut, with a warning and stack trace for every row: take masks from the family's config, not from a constant.
- Keep the values and the masks of a match in two instances of one struct, not as `x` and `x_m`.
- Give a function no range and no parameter that no caller uses.
- Write the setup steps that families share once, and put what only one family needs in a callback after them.
- `guard(mutex)` holds the lock until function exit; any call added below it runs under that lock and deadlocks if it takes the same
  lock.
- When `xmit` arms a timer under the TX queue lock, read the ring under that lock in the timer handler, or SMP misses frames.
- `dsa_is_user_port(ds, p)` does not NULL-check `dsa_to_port()`; for unchecked `p`, write
  `dp = dsa_to_port(ds, p); dp && dsa_port_is_user(dp)`.
- Zero-initialize table structs (`= {}`) before lookups because readers leave fields unset under `CONFIG_INIT_STACK_NONE`.
- Use `DEV_STATS_INC()` for rare drops, and `u64_stats_add()` on `dev->tstats` once per poll for normal traffic.
- Device trees describe hardware, not settings: set LED `color` and `function` instead of `label`, and group one chip's PHYs in
  `ethernet-phy-package`.
- In install scripts, switch the boot slot after everything else is written, and follow your own recovery steps literally once.
