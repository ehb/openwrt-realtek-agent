# SPDX-License-Identifier: GPL-2.0-only
# shellcheck shell=bash
# Shared by the tests, not a test itself: . "$(dirname "$0")/lib.sh"

# linked [<namespace>:]<port> ...: 0 once all of them have had a link for two seconds, 1 if that takes too long.
# Name both ends of each cable. The kernel looks at a PHY once per second: until then a switch port still shows the link it
# had before its far end went down or into a namespace, and a test that believes it loses its first frames.
linked() {
	local e c held=0
	for _ in $(seq 1 30); do
		c=
		for e in "$@"; do
			case $e in
			*:*) c=$c$(ip netns exec "${e%%:*}" cat "/sys/class/net/${e#*:}/carrier" 2>/dev/null || echo 0) ;;
			*) c=$c$(cat "/sys/class/net/$e/carrier" 2>/dev/null || echo 0) ;;
			esac
		done
		case $c in *0*) held=0 ;; *) held=$((held + 1)) ;; esac
		[ $held = 3 ] && return 0
		sleep 1
	done
	return 1
}
# The same, or the test ends here
need_link() { linked "$@" || { echo "ABORT: no link on one of: $*"; exit 1; }; }

# link_save <port> ...: remember autonegotiation and flow control, for link_restore <port> ... in the cleanup.
# A test that leaves flow control off changes what the next one measures. Until somebody sets it, a port offers flow control
# while "ethtool -a" shows rx and tx off, and writing those back ends the offer: with autoneg take them from what it offers.
declare -A ANEG PAUSE
link_save() {
	local p
	for p in "$@"; do
		ANEG[$p]=$(ethtool "$p" 2>/dev/null | awk '/Auto-negotiation:/ {print $2}')
		PAUSE[$p]=$({ ethtool "$p"; ethtool -a "$p"; } 2>/dev/null | awk '
			/Advertised pause frame use:/ {o = $0; sub(/.*: */, "", o)}
			/^Autonegotiate:/ {a = $2} /^RX:/ {r = $2} /^TX:/ {t = $2}
			END {
				if (a == "on" && o != "") {
					r = o ~ /^Symmetric/ ? "on" : "off"
					t = o == "Symmetric" || o == "Transmit-only" ? "on" : "off"
				}
				if (a r t != "") print "autoneg", a, "rx", r, "tx", t
			}')
	done
}
link_restore() {
	local p
	for p in "$@"; do
		[ "${ANEG[$p]:-}" = on ] && ethtool -s "$p" autoneg on 2>/dev/null
		# shellcheck disable=SC2086
		[ -n "${PAUSE[$p]:-}" ] && ethtool -A "$p" ${PAUSE[$p]} 2>/dev/null
	done
	return 0
}
