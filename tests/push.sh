#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Copies this directory to a switch, with the commit it is from, and checks that it arrived as it is here.
#
# dropbear has no scp, so it goes as a tar stream over ssh. VERSION on the switch names the commit (with "+changes" when
# the directory differs from it), and run-all.sh prints it with a checksum of the scripts; the same checksum is compared
# here. The target directory is emptied first: a /tmp directory is gone after every reboot anyway.
#
# Usage: bash push.sh <ssh target> [<directory on the switch> [<commit>]]     e.g. bash push.sh root@switch /tmp/tests HEAD
#   <commit>: the tests as they are in that commit; without it, as they are in this directory now
set -u
SSH=${SSH:-ssh}	# with options, if need be
TARGET=${1:-}; DEST=${2:-/root/tests}; COMMIT=${3:-}
[ -n "$TARGET" ] || { sed -n '9s/^# \{0,1\}//p' "$0"; exit 2; }
case "$DEST" in /*/?*) ;; *) echo "ABORT: $DEST is no directory of its own (say /root/tests)"; exit 2 ;; esac
DIR=$(cd "$(dirname "$0")" && pwd)
VER=$(git -C "$DIR" log -1 --format=%h -- . 2>/dev/null)
[ -n "$VER" ] && [ -n "$(git -C "$DIR" status --porcelain -- . 2>/dev/null)" ] && VER="$VER+changes"
if [ -n "$COMMIT" ]; then
	VER=$(git -C "$DIR" rev-parse --short "$COMMIT^{commit}") || { echo "ABORT: no commit $COMMIT"; exit 1; }
	SRC=$(mktemp -d); trap 'rm -rf "${SRC:?}"' EXIT
	# as committed: with autocrlf set, git on Windows would write CR LF into the archive
	git -C "$DIR" -c core.autocrlf=false archive "$COMMIT" . | tar -C "$SRC" -xf - && [ -f "$SRC/run-all.sh" ] ||
		{ echo "ABORT: no tests in commit $COMMIT"; exit 1; }
	DIR=$SRC
fi
# in the same order here and there: without LC_ALL=C the shells may sort a.sh and a-b.sh differently
SUM=$(LC_ALL=C; cat "$DIR"/*.sh | md5sum | cut -c1-8)
tar -C "$DIR" -cf - --exclude=VERSION . |
	$SSH "$TARGET" "rm -rf '$DEST' && mkdir -p '$DEST' && tar -C '$DEST' -xf - &&
		echo '${VER:-unknown}' > '$DEST/VERSION'" ||
	{ echo "ABORT: copying to $TARGET:$DEST failed"; exit 1; }
THERE=$($SSH "$TARGET" "LC_ALL=C; cat '$DEST'/*.sh | md5sum" | cut -c1-8)
[ "$THERE" = "$SUM" ] || { echo "ABORT: $TARGET:$DEST has sum $THERE, here $SUM"; exit 1; }
echo "tests ${VER:-of unknown version} (sum $SUM) in $TARGET:$DEST"
