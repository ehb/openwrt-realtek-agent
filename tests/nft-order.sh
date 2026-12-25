#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Rules that nft offloads ("flags offload" of a netdev chain) act in the order of their chain
#
# nft hands its rules to the same driver code as tc flower, but all rules of a chain have one priority, each brings a mask
# of its own, and nft frees that mask once the transaction is done. The first rule of the chain that matches a frame decides.
# A driver that tells masks apart by their address can take the mask of a new rule for that of an old one.
#
# Runs ON the switch with two cable loops: H1 <-> S1 and S2 <-> H2. S1 and S2 are in one bridge, the chain is on S1.
#   1  four rules in one transaction, two that drop and two behind them that let more addresses through
#   2  the same rules in two transactions
#   3  prefixes of different length that overlap, dropped or let through, added in transactions of one to five rules
#   4  the same after some were deleted and others added
#   5  frames with a VLAN tag: nft looks behind it, so "ip daddr" matches them too (for tc "protocol ip" does not)
#   6  the chain is deleted: nothing is left in the table
# What has to happen is worked out from the chain as nft lists it.
#
# Usage: bash nft-order.sh <h1> <s1> <s2> <h2>
#   SEED=<n>: another random order (default 1)     NFT=<path>: another nft
#   NOHW=1: a chain without offload (reference run on veth pairs)
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. "$(dirname "$0")/lib.sh" || exit 1

H1=${1:-}; S1=${2:-}; S2=${3:-}; H2=${4:-}
if [ -z "$H1" ] || [ -z "$S1" ] || [ -z "$S2" ] || [ -z "$H2" ]; then
	echo "Usage: $0 <h1> <s1> <s2> <h2>"
	echo "  Cable loops required: h1-s1 and s2-h2 (all 4 outside any bridge)"
	exit 2
fi
NFT=${NFT:-nft}
for cmd in ip bridge "$NFT" awk tcpdump; do
	command -v "$cmd" >/dev/null 2>&1 || { echo "ABORT: missing $cmd"; exit 1; }
done
for p in "$H1" "$S1" "$S2" "$H2"; do
	[ -d "/sys/class/net/$p" ] || { echo "ABORT: interface $p not found"; exit 1; }
	[ ! -e "/sys/class/net/$p/master" ] || { echo "ABORT: $p is in a bridge"; exit 1; }
done

BR=br_nfo
RANDOM=${SEED:-1}
OFFLOAD="flags offload;"; THROUGH="fwd to \"$S2\""	# an offloaded accept is not a rule every driver takes
[ -n "${NOHW:-}" ] && { OFFLOAD=; THROUGH=accept; }
N=64	# addresses, 198.18.0.0 and up
PASS=0
FAIL=0
T=$(mktemp -d); TD=
M1=02:00:00:00:0e:01; M2=02:00:00:00:0e:02
H1MAC=$(cat "/sys/class/net/$H1/address")

cleanup() {
	trap "" INT TERM
	[ -n "$TD" ] && kill "$TD" 2>/dev/null
	"$NFT" delete table netdev nfo 2>/dev/null
	for n in nfo_1 nfo_2; do ip netns del $n 2>/dev/null; done
	for _ in 1 2 3 4 5 6 7 8 9 10; do	# until the ports are back from the namespaces
		[ -d "/sys/class/net/$H1" ] && [ -d "/sys/class/net/$H2" ] && break
		sleep 1
	done
	sleep 1	# sysfs shows them a moment before ip finds them
	ip link set "$H1" address "$H1MAC" 2>/dev/null
	for p in "$S1" "$S2"; do ip link set "$p" nomaster 2>/dev/null; done
	ip link del $BR 2>/dev/null
	rm -rf "${T:?}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

chain() {	# a new, empty chain
	"$NFT" delete table netdev nfo 2>/dev/null
	"$NFT" -f - 2>"$T/err" <<EOF
table netdev nfo {
	chain c {
		type filter hook ingress device "$S1" priority 10; policy accept; $OFFLOAD
	}
}
EOF
}
rule() { echo "add rule netdev nfo c ip daddr 198.18.0.$1/$2 $3"; }	# <first address> <prefix length> <verdict>
commit() {	# the rules on stdin in one transaction, which nft takes as a whole or not at all
	"$NFT" -f - 2>"$T/err" && return 0
	cp "$T/err" "$T/refused"; echo x >>"$T/count"; return 1
}
probe() {	# one frame to each address from H1. The numbers that arrive at H2 go to $T/got, one line per copy
	: >"$T/caperr"	# the last one says "listening" as well
	ip netns exec nfo_2 tcpdump -l -nn -i "$H2" -Q in "udp dst port 9 and ether src $M1" >"$T/cap" 2>"$T/caperr" & TD=$!
	for _ in 1 2 3 4 5 6 7 8 9 10; do grep -q listening "$T/caperr" && break; sleep 1; done
	ip netns exec nfo_1 bash -c 'for ((i = 0; i < $1; i++)); do echo >"/dev/udp/198.18.0.$i/9" || exit 1; done' - $N 2>"$T/err" ||
		{ echo "ABORT: not sent: $(head -1 "$T/err")"; exit 1; }
	sleep 2
	kill "$TD" 2>/dev/null; wait "$TD" 2>/dev/null; TD=
	awk '{for (i = 1; i < NF; i++) if ($i == ">") {split($(i + 1), a, "."); if (a[1] == 198) print a[4]}}' "$T/cap" >"$T/got"
}
model() {	# <first|last>: the rule that decides. "<number> <1 if it arrives>" for each address
	"$NFT" list chain netdev nfo c 2>/dev/null | awk -v n=$N -v which="$1" '
		$1 == "ip" && $2 == "daddr" {
			split($3, p, "/"); split(p[1], a, "."); size = 2 ^ (32 - (p[2] == "" ? 32 : p[2]))
			for (i = a[4] + 0; i < a[4] + size; i++) if (which == "last" || !(i in go)) go[i] = $4 != "drop"
		}
		END {for (i = 0; i < n; i++) print i, (i in go) ? go[i] : 1}'
}
compare() {	# <name>
	local r what
	# An empty chain lets everything through, and the frames would only confirm that
	case $1 in [1-5].*) "$NFT" list chain netdev nfo c 2>/dev/null | grep -q 'ip daddr' ||
		{ echo "SKIP: $1: the driver took none of the rules: $(head -1 "$T/refused" 2>/dev/null | cut -c1-90)"; return; } ;; esac
	probe; model first >"$T/want"; model last >"$T/last"
	what="$("$NFT" list chain netdev nfo c 2>/dev/null | grep -c 'ip daddr') rules, order matters for $(diff "$T/want" "$T/last" | grep -c '^<')"
	r=$(awk 'FILENAME == ARGV[1] {n[$1]++; next}
		{t++; g = n[$1] + 0; if (g == $2) next; bad++; l = l " " $1 (g > $2 ? ($2 ? " twice" : " got through") : " lost")}
		END {print bad + 0, t + 0, l}' "$T/got" "$T/want")
	if [ "${r%% *}" = 0 ]; then
		PASS=$((PASS + 1)); printf "PASS: %-52s %s\n" "$1" "$what"
	else
		# shellcheck disable=SC2086
		set -- "$1" $r
		FAIL=$((FAIL + 1)); printf "FAIL: %-52s %s\n" "$1" "$what; $2 of $3 addresses wrong:"
		shift 3; echo "      - $*" | cut -c1-150
	fi
}
random_rules() {	# <number>: in transactions of one to five
	local left=$1 k len size v
	while [ "$left" -gt 0 ]; do
		k=$((RANDOM % 5 + 1)); [ $k -gt "$left" ] && k=$left
		for _ in $(seq 1 $k); do
			len=$((28 + RANDOM % 5)); size=$((1 << (32 - len))); v=drop
			[ $((RANDOM % 2)) = 1 ] && v=$THROUGH
			rule $((RANDOM % N / size * size)) $len "$v"
		done >"$T/tx"
		commit <"$T/tx"
		left=$((left - k))
	done
}

echo "# nft-order on $H1-$S1 / $S2-$H2 ($(uname -r), $(date '+%F %T'))"
ip link add $BR type bridge vlan_filtering 1 mcast_snooping 0
for p in "$S1" "$S2"; do ip link set "$p" master $BR; ip link set "$p" up; done
ip link set $BR up
for n in 1 2; do
	d=$H1; [ $n = 2 ] && d=$H2
	ip netns add nfo_$n; ip link set "$d" netns nfo_$n
	ip netns exec nfo_$n sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
	ip -n nfo_$n link set "$d" up
done
# From H1 all addresses are behind one router, whose MAC the bridge has on S2
ip -n nfo_1 link set "$H1" address $M1
ip -n nfo_1 addr add 192.0.2.1/24 dev "$H1"
ip -n nfo_1 neigh add 192.0.2.254 lladdr $M2 dev "$H1" nud permanent
ip -n nfo_1 route add 198.18.0.0/15 via 192.0.2.254 || { echo "ABORT: no route in the namespace"; exit 1; }
need_link "$S1" "$S2" "nfo_1:$H1" "nfo_2:$H2"
sleep 2
bridge fdb add $M2 dev "$S2" master static vlan 1

chain || { echo "SKIP: no offloaded netdev chain (CONFIG_NF_TABLES_NETDEV): $(head -1 "$T/err" | cut -c1-90)"; exit 0; }
compare "control: no rules"
[ $FAIL = 0 ] || { echo "SUMMARY: PASS=$PASS FAIL=$FAIL"; exit 1; }
for v in drop "$THROUGH"; do
	rule 1 32 "$v" | commit || { echo "SKIP: no offload of \"ip daddr ... $v\" (fwd needs kmod-nft-netdev): $(head -1 "$T/err" | cut -c1-90)"; exit 0; }
done

chain
{ rule 1 32 drop; rule 16 30 drop; rule 16 29 "$THROUGH"; rule 16 28 "$THROUGH"; } | commit
compare "1. four rules, one transaction"

chain
{ rule 1 32 drop; rule 16 30 drop; } | commit
{ rule 16 29 "$THROUGH"; rule 16 28 "$THROUGH"; } | commit
compare "2. the same in two transactions"

chain; random_rules 48
compare "3. overlapping rules in small transactions"

"$NFT" -a list chain netdev nfo c | awk '/ip daddr/ && ++n % 3 == 0 {print "delete rule netdev nfo c handle " $NF}' | "$NFT" -f - 2>"$T/err" ||
	{ FAIL=$((FAIL + 1)); echo "FAIL: 4. rules not deleted: $(head -1 "$T/err" | cut -c1-90)"; }
random_rules 24
compare "4. some deleted, others added"

chain
{ rule 1 32 drop; rule 16 30 drop; } | commit
for p in "$S1" "$S2"; do bridge vlan add dev "$p" vid 10; done
bridge vlan add dev "$S2" vid 10 untagged	# arrives without its tag, for the capture
bridge fdb add $M2 dev "$S2" master static vlan 10
ip -n nfo_1 link add link "$H1" name "$H1.10" type vlan id 10
ip -n nfo_1 link set "$H1.10" up
ip -n nfo_1 neigh add 192.0.2.254 lladdr $M2 dev "$H1.10" nud permanent
ip -n nfo_1 route replace 198.18.0.0/15 via 192.0.2.254 dev "$H1.10" onlink src 192.0.2.1 || { echo "ABORT: no route on the VLAN device"; exit 1; }
compare "5. frames with a VLAN tag"
ip -n nfo_1 route replace 198.18.0.0/15 via 192.0.2.254 dev "$H1"
ip -n nfo_1 link del "$H1.10"

"$NFT" delete table netdev nfo
compare "6. the chain deleted"
[ ! -s "$T/count" ] || echo "NOTE: $(wc -l <"$T/count") transactions refused, the last with: $(head -1 "$T/refused" | cut -c1-90)"

echo "SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
