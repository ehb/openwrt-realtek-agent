#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Verify tagged DSA_DB_PORT host FDB handling on rtl_otto:
#   1. Standalone port with VLAN upper installs no VID 100 entries.
#   2. VLAN upper + macvlan on a single-port vlan_filtering=1 bridge installs
#      both primary and macvlan MACs in VID 100.
#   3. Destroying the bridge while the VLAN upper still exists leaves 0 stale
#      VID 100 entries (no leak on bridge_leave).
#   4. Cross-DB coexistence: shared MAC in VID 100 held by both DSA_DB_PORT
#      (brA / p1.100) and DSA_DB_BRIDGE (brB / p2 vid 100) survives deleting
#      either side first, and disappears once both are removed.
#
# Runs on the switch on two free ports (no cables required).
# Requires debugfs /sys/kernel/debug/realtek_otto_fdb/fdb.
# Usage: sh fdb-cross-db-vlan.sh <port1> <port2>
set -eu

P1=${1:-}
P2=${2:-}
[ -n "$P1" ] && [ -n "$P2" ] || { echo "Usage: $0 <free-port1> <free-port2>"; exit 2; }
FDB=/sys/kernel/debug/realtek_otto_fdb/fdb
[ -r "$FDB" ] || { echo "ABORT: $FDB not readable (enable DEBUG_FS)"; exit 1; }
for p in "$P1" "$P2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is already in a bridge"; exit 1; }
done

M_BR="00:00:de:ad:be:ee"
M_MV="00:00:de:ad:be:ef"
M1=$(cat "/sys/class/net/$P1/address")
PASS=0
FAIL=0

check() {
	name=$1; ok=$2; detail=${3:-}
	if [ "$ok" = 1 ]; then
		PASS=$((PASS + 1))
		printf "PASS: %-56s  %s\n" "$name" "$detail"
	else
		FAIL=$((FAIL + 1))
		printf "FAIL: %-56s  %s\n" "$name" "$detail"
	fi
}

has_v100() {
	grep -i -q "mac $1 vid 100 " "$FDB"
}

count_v100() {
	grep -i -c "vid 100 " "$FDB" || true
}

# rtl_otto can keep VLAN 100 of one bridge in another VID, to have its addresses apart from those of the other bridge. The entry
# of br_fdb_b is there if it goes with the VLAN
held_by_b() {
	a=$(grep -i -c "mac $M_BR vid " "$FDB" || true)
	bridge vlan del dev br_fdb_b vid 100 self; sleep 1
	b=$(grep -i -c "mac $M_BR vid " "$FDB" || true)
	bridge vlan add dev br_fdb_b vid 100 self; sleep 1
	[ "$b" -lt "$a" ]
}

cleanup() {
	trap "" INT TERM
	ip link del mv_test0 2>/dev/null || true
	ip link del br_fdb_a 2>/dev/null || true
	ip link del br_fdb_b 2>/dev/null || true
	ip link del "$P1.100" 2>/dev/null || true
}
trap cleanup EXIT
trap "exit 130" INT TERM

echo "# fdb-cross-db-vlan on $P1, $P2 ($(uname -r), $(date '+%F %T'))"
ip link set "$P1" up
ip link set "$P2" up

[ "$(count_v100)" -eq 0 ] || { echo "ABORT: VLAN 100 is in use on this switch"; exit 1; }

# 1. Standalone VLAN upper must not write VID 100 host entries
ip link add name "$P1.100" link "$P1" type vlan id 100
ip link set "$P1.100" up
sleep 1
n=$(count_v100)
[ "$n" -eq 0 ] && ok=1 || ok=0
check "1. standalone $P1.100 installs no VID 100 FDB entry" "$ok" "vid100_count=$n"

# 2. Single-port vlan_filtering=1 bridge + macvlan on $P1.100
ip link add br_fdb_a type bridge vlan_filtering 1
ip link set br_fdb_a address "$M_BR"
ip link set br_fdb_a up
ip link set "$P1" master br_fdb_a
ip link add link "$P1.100" name mv_test0 type macvlan mode private
ip link set mv_test0 address "$M_MV"
ip link set mv_test0 up
sleep 1
has_v100 "$M1" && has_v100 "$M_MV" && has_v100 "$M_BR" && ok=1 || ok=0
check "2. vf=1 bridge installs primary + macvlan + br MAC in VID 100" "$ok" "vid100_count=$(count_v100)"

# 3. Destroy bridge while $P1.100 + mv_test0 remain -> 0 leaks
ip link del br_fdb_a
sleep 1
n=$(count_v100)
[ "$n" -eq 0 ] && ok=1 || ok=0
check "3. bridge_leave cleans all VID 100 DSA_DB_PORT entries" "$ok" "vid100_count=$n"

# 4. Cross-DB coexistence: br_fdb_a ($P1.100 -> DSA_DB_PORT) + br_fdb_b ($P2 vid 100 -> DSA_DB_BRIDGE)
ip link add br_fdb_a type bridge vlan_filtering 1
ip link set br_fdb_a address "$M_BR"
ip link set br_fdb_a up
ip link set "$P1" master br_fdb_a

ip link add br_fdb_b type bridge vlan_filtering 1
ip link set br_fdb_b address "$M_BR"
ip link set br_fdb_b up
ip link set "$P2" master br_fdb_b
bridge vlan add dev "$P2" vid 100 master
bridge vlan add dev br_fdb_b vid 100 self
sleep 1

# 4a. Delete DSA_DB_PORT side -> M_BR must stay (held by DSA_DB_BRIDGE), M_MV must go
ip link del br_fdb_a
sleep 1
held_by_b && ! has_v100 "$M_MV" && ok=1 || ok=0
check "4a. del DSA_DB_PORT preserves shared M_BR in DSA_DB_BRIDGE" "$ok" "entries of M_BR: $a, without the VLAN $b"

# 4b. Re-add DSA_DB_PORT side, then delete DSA_DB_BRIDGE side -> M_BR must stay (held by DSA_DB_PORT)
ip link add br_fdb_a type bridge vlan_filtering 1
ip link set br_fdb_a address "$M_BR"
ip link set br_fdb_a up
ip link set "$P1" master br_fdb_a
sleep 1
ip link del br_fdb_b
sleep 1
has_v100 "$M_BR" && has_v100 "$M_MV" && ok=1 || ok=0
check "4b. del DSA_DB_BRIDGE preserves shared M_BR in DSA_DB_PORT" "$ok" "vid100_count=$(count_v100)"

# 4c. Delete remaining side -> 0 VID 100 entries left
ip link del br_fdb_a
ip link del mv_test0
ip link del "$P1.100"
sleep 1
n=$(count_v100)
[ "$n" -eq 0 ] && ok=1 || ok=0
check "4c. removing both sides leaves 0 VID 100 entries" "$ok" "vid100_count=$n"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
