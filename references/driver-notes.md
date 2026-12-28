# Driver notes: what cost us a review round or a bug

## What the kernel tells the driver, and when

- Read what the core already passes on, and which `ds->` flags gate it, before you write a notifier or a scan. Example:
  `port_set_host_flood()` comes when a port turns promiscuous (bridge ports do when a VLAN upper of the bridge has an
  address of its own), but only if `dsa_switch_supports_uc_filtering()`.
- DSA does not pass on a change of only the flags of a bridge's own VLANs (new PVID, untagged); a switchdev blocking
  notifier sees it. Notifiers come before the change is complete: queue a work that takes RTNL and read the state there.
- The kernel reports some events twice: deleting a neighbour gives FAILED, then the removal.
- `dsa_fdb_present_in_other_db()` compares only within one `db.type`. Where VIDs share L2 keys across `DSA_DB_PORT` and
  `DSA_DB_BRIDGE`, check both before you remove a CPU port entry.
- **Connecting a callback for another family: follow its caller.** `otto_dsa_83xx_setup()` and `otto_dsa_93xx_setup()` do not call the same.
  A missing init hides behind the reset value: change the register in U-Boot and see whether the driver sets it back.
- **Look up what the core does when your callback fails.** With unicast filtering DSA does not bring a port up whose
  address `port_fdb_add()` refuses. Accept it if the port can trap unknown addresses instead (`l2-bucket.sh` 5 to 8).
- `port_bridge_join()`: `-EOPNOTSUPP` leaves the bridge in software, any other error fails the enslavement.
- After a failed join DSA calls the leave callback as well, for a LAG with `dp->lag` still set (6.18.68), which a normal leave has
  cleared. `NETDEV_CHANGEUPPER` comes before the bridge has taken its new MAC.
- On join and leave DSA passes on only learning, the three flood flags and `BR_PORT_LOCKED`. Reset what else you keep
  per port (MAB, isolated) in `port_bridge_join()`.
- Entries of a bridge database without a VID (the bridge's address, host and MDB entries) are not replayed when
  `vlan_filtering` changes. A driver that keeps them in a VID of its own keeps that VID as long as the bridge exists.
- Every flower rule takes a packet counter. RTL838x has 256 for the whole switch: more PIE entries do not mean more rules.
- Rules of an nft chain share one priority, and nft frees key and mask after the commit: keep no pointer to them.
- Flower rules come from nft as well (`flags offload`), with other masks than tc sends. Its VLAN key is wrong on big-endian
  CPUs (`flow_dissector_key_vlan` has no bitfield order for them): refuse a partial VID mask.
- A macvlan on the bridge can share its address with a station on a port (VRRP). A static entry for the CPU port takes the
  frames away from that station (`tests/bridge-vrrp.sh`).
- **Trap a route the switch cannot forward, do not refuse it in the FIB notifier.** A refused replace also hides that the old
  route is gone: the driver keeps its reference, and the device can never be removed (`tests/l3-ipv4-via-ipv6.sh`).
- A bridge enters a static address in every VLAN of the port, even while it does not filter VLANs.
- `port_fdb_dump()` has to return the error of the callback, or the list ends early when a netlink message is full.
- IPv6 forwards by the `mtu6` of the device, not by its MTU, and no notifier reports a change of it.

## tc and qdiscs

- `TC_*_REPLACE` comes while the new qdisc is set up, before the graft. If a later step fails, the kernel destroys the new one and
  keeps the old one: that one has to be offloaded again, with its statistics.
- Refuse what the hardware would ignore: `chain_index`, `protocol`, an MTU or average rate of a policer, `overhead`, `mpu` and
  `linklayer` of a TBF, the limit of RED, a police action that two ports share by its index.
- Refuse overlapping rules in either order of insertion, a matchall mirror on the same port included.
- Frames from the CPU are in `sch->bstats` already: add only what the switch forwarded by itself.

## Writing hardware state

- **State spread over several entries has no atomic write.** Order the writes so that every step handles every frame
  right: the catch-all goes in before a narrower entry relies on it, and out after. For a list of allow rules that ends
  in a trap: trap into the first entry, the trap at its new place, the rules after the first, the first entry last.
- **Keep apart what the table holds and what the driver wants there.** The first (masks, cookies, `offloaded`, what devlink, tc and
  the FIB flags report) changes after the write or delete succeeded. The second changes before it, or the next event places the
  old state again.
- Setup that later code relies on (a PIE template, a reserved range) has to fail the setup when it fails, and can be repeated
  afterwards (`phy_package_init_once()` sets its flag before the setup has run).
- **Who removes a writer names the new one.** Dropping a core callback or flag (as
  `ds->needs_standalone_vlan_filtering`) drops every field and every check of that path. On RTL8380 the untag masks were
  never written at setup, and routed frames left untagged after a cold boot. The SDK's init and `*_create` functions show
  which fields the hardware expects.
- **After every event the switch has to hold what a replay of the whole FIB would leave there**, else its state depends on what was
  before. Check the replace, the delete that names a successor, and routes the driver skips. The same for a register: write it from
  the flags as they are now, not from what has just changed.
- When something moves (a bridge's frames to another VID), grep every place that derives the old value, e.g. L3 next
  hops taking `vlan_dev_vlan_id()` or 0.

## After a write that failed

- Fall back to one entry that is right on its own, such as a trap of the whole match: with none, a less specific entry forwards
  the frame. If that is what was asked for, report success. The fallback can fail, too: check it.
- The error tells the caller what to do: `-ENOSPC` full, `-EOPNOTSUPP` the hardware cannot, `-ENOENT` not there.
- **Judge what the entries hold now, not what was meant.** Read them back: a reused entry may still hold its previous
  owner's rule, and an empty one lets frames reach a lower entry. A read-back checks every entry the state relies on,
  not only the first, and accepts every state the failure path leaves behind. Otherwise removal takes the row for
  someone else's, leaves it in the table, and all later rows are one off from where the driver counts them.
- **Write again without waiting for a change that may never come.** A work at a fixed interval is enough. Events use
  `mod_delayed_work(.., 0)`, so that a real change runs at once; the work itself uses `queue_delayed_work()`, which
  leaves a pending run alone. A growing delay grows with every event that fails, too: those that are left in the driver are no template.
- **List everybody who writes from what the driver remembers**: works, moves, flag reports. The kernel may have moved
  on. The handler of the event that makes it wrong ends the wait before any early return, or the work looks the
  neighbour up again (`l3-write-failure.sh`, `l3-gateway-gone.sh`).
- Where ports share an entry, remember what is missing per entry with a port mask, not as a counter per port: the success of
  one port ends the wait of all.

## Shared entries and references

- **Before you overwrite, move or free a shared entry** (L2 next hop, router MAC, egress interface, VID, counter), list all its
  holders, also those without a route (an interface that only receives), and the event that puts it back. Go through the same MAC
  and VID on another port, in another bridge, behind a LAG and on a standalone port.
- **A LAG is in hardware with all members or with none.** `-EOPNOTSUPP` for one of them leaves a mix that depends on the order.
- Every writer of a field takes the same lock, the old ones you did not touch included.
- An entry that stands for one kernel object today can stand for several tomorrow (a source-specific route joins).
  Let go of the reference at that moment, or the object outlives its deletion. It shows when the network device cannot
  be removed any more ("waiting for ... to become free").

## Routing in hardware

- **Hardware must not route more than Linux does.** A rule that matches only the destination also routes frames from a
  VLAN that is only bridged, past the VLAN separation. Test what must not be routed as well
  (`tests/l3-vlan-separation.sh`). RTL83xx needs PIE rules before the routes. RTL930x can match router MACs by VID, but the driver
  does not do that yet (openwrt/openwrt#28012).
- On RTL838x and RTL839x the port isolation mask applies to routed frames too (RTL930x has
  `PORT_ISO_RESTRICT_ROUTE_CTRL`): leave such ingress ports to the CPU, or the route is a black hole.
- The kernel takes a gateway the switch routes to for an idle one and stops probing it; its L2 entry ages out. Report
  gateways as used from a periodic pass when a counter or hit bit moves, as mlxsw and prestera do.

## Traps

- **A new trap needs a decoder that knows it.** Check per family that `rteth_*_decode_tag()` clears `l2_offloaded` for
  it, or the bridge takes the frame as forwarded already. RTL83xx set flag bits, RTL93xx a reason code for some traps and
  only a flag for others (`L2_DYN_PMV` with reason 0). SDK: tag layout in `system/include/private/drv/nic/nic_rtl9300.h`
  and `nic_rtl9310.h`, mapping in `system/drv/nic/nic_rtl9300.c`.

## Registers and tables

- Table layouts: `src/hal/chipdef/<family>/rtk_<family>_tableField_list.c` in the SDK (offset, length). Check a driver's
  layout with a script, not by eye.
- The same bit name can mean something else on another chip: RTL838x tells `KEEP_FORMAT` from `KEEP_CONTENT`; the one
  `ITAG_KEEP` bit of the others freezes the VID and breaks routing on standalone ports.

- Copy, redirect and route are one action group of the PIE: where rows of several logical blocks match, only the lowest one acts. Drop
  is one of them on RTL839x; the drop action the driver uses on RTL838x is its own and counts over all hits. Rules of one port that
  can overlap belong in one logical block. Test with a full block as well (`tc-flower-many.sh` S1 to S5), not only with an empty table.
- **Match the ingress port of a PIE rule with SPM, not SPN,** where the template has it: in a LAG SPN and SPMM hold its lowest member, SPM
  the real port (measured on RTL8380, `tests/tc-flower-lag.sh`). The lookup enable per port follows the LAG as well.
- The manuals have the TCP flags ECE and CWR swapped in the PIE. On RTL8380 they are as in the TCP header.
- `MIR_MODE` of RTL93xx gives the copy the VLAN tag status of the mirror port. At 0, as on RTL838x, it is the frame as it was.
- **Mirroring is no substitute for forwarding.** RTL83xx mirror a frame that a rule drops, wherever the target is, but stop while
  the target port is congested: bursts to a slower port lost 18 to 33 %, forwarded ones none.

## Packet buffer of RTL838x

- 2048 pages of 256 bytes for all ports. By default a port that is too slow for its traffic fills about 800. Then the switch
  reports congestion, and every queue of every port loses what exceeds its threshold (`FC_Q_EGR_DROP_THR`, 36 pages): bursts in
  a strict queue, and bursts to other ports (`port-congestion.sh`: 48 % of bursts of 20 frames).
- `FC_P_EGR_DROP_CTRL` 0xcff applies the threshold of a port at all times, 0xff (the SDK) only under congestion. Four threshold
  sets, chosen per port; the first word of a set holds queues 7 and 6. The driver has the CPU port drop at all times, and gives it
  set 1, so that a change of set 0 does not reach it.
- A small limit costs TCP: one stream from 1 Gbit/s to 100 Mbit/s fell from 70 to 53 Mbit/s with 96 pages, to 64 with 255.
- `FC_GLB_PAGE_CNT`, `FC_P_EGR_PAGE_CNT` and `FC_PQ_EGR_PAGE_CNT*` show the pages in use.
- What a congested port loses is counted at the port it came in on (`dot1dTpPortInDiscards` in `ethtool -S`), not in `tx_dropped`.

## C details reviewers and compilers catch

- `regmap_set_bits()`/`regmap_clear_bits()` instead of `regmap_update_bits()` with the same mask, but plain `regmap_write()` for
  status bits that a write clears; the driver's enums
  (`enum otto_l2_action`) instead of local defines; no defines left that nobody uses.
- Guard switchdev callbacks with their change mask (`flags.mask` in `port_bridge_flags()`).
- A timer that xmit arms under the queue lock reads the ring under that lock too: on SMP a lockless check misses the
  frame xmit just counted, and nobody arms the timer again.
- With a transmit timestamp a program gets its frame back and compares it: leave the DSA tag out while `skb_tx_timestamp()` copies it.
- With `port_rxtstamp` DSA runs every received frame through the PTP classifier, 14 us each on RTL8380, also with timestamps off.
- RTL8380M: a port notes PTP messages only in full duplex, ports 10 and 11 look at the duplex mode of each other, and a MAC without a link
  is in half duplex. `FORCE_EN` without `FORCE_LINK` keeps it in full duplex, link down; the MAC reports no new link then, polling the PHY does.
- The MAC of RTL83xx ignores the pause bits you write unless `MAC_FORCE_FC_EN` is set.
- `guard(mutex)` holds to the end of the function. A call you append there runs under the lock: one that takes it as well hangs the switch.
- A list walk does not start over after every change (O(n^2)): collect with a reference, then change. No walk over all routes per
  route or neighbour, and no table access per route where one per gateway is enough.
- 32 bits: jiffies wrap five minutes after boot, a 64-bit counter takes two reads, a product overflows before the shift.
- `dev_err()` for what must not happen, `dev_dbg()` for normal work. Tell the user when a limit of the chip changes their value.
- `dsa_is_user_port(ds, p)` dereferences `dsa_to_port()` without a NULL check: for an unchecked `p` use
  `dp = dsa_to_port(ds, p); dp && dsa_port_is_user(dp)`.
- Initialise table entry structs (`= {}`) before a lookup. Not every reader fills every field, and OpenWrt builds with
  `CONFIG_INIT_STACK_NONE`. A test that flips with an unrelated patch points at this.
- Counters: `DEV_STATS_INC()` for a rare drop, `u64_stats_add()` in `dev->tstats` for the traffic, once per poll and not per frame.
- The frame limit is 1024 bytes and an error; `struct pie_rule` is a few hundred. Reuse one or pass it in. Only a compile
  shows this, not checkpatch.

## Boards, packages, scripts

- LEDs have `color` and `function`, not `label`.
- The device tree describes hardware, not settings. PHYs of one chip go into an `ethernet-phy-package`, short nodes on one line,
  no comment that repeats a property.
- Changed the content of a package? Raise `PKG_RELEASE`.
- In shell and make a loop returns only the status of its last command: `|| exit 1`. Switch the boot slot after everything else
  is written. Follow your own install and recovery steps literally: is the partition in use?
