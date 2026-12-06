#!/bin/bash
#
#  Health guard for a tile server.
#
#  renderd can die and leave the server answering requests from whatever is
#  already in the cache: Apache keeps serving tiles on disk, and only the ones
#  which were never drawn or were expired 404, so nothing looks down from
#  outside. That is how tiles04 served stale tiles for thirteen hours after an
#  OOM kill on 2026-12-06.
#
#  Run from ogf-renderd-health.timer every five minutes. Exits non-zero, which
#  fails the unit, when renderd is not running, its socket is gone, or a
#  style's replication state has stopped advancing.
#
#  A recent OOM kill is reported as a note rather than a failure: a renderd
#  which has been restarted and is running again must not report down for the
#  rest of the window.
#
#  Optional: KUMA_PUSH_URL in /etc/opengeofiction/renderd-health.env pushes
#  up/down to an Uptime Kuma push monitor. Without it the result is only the
#  state file below and the failed unit.
#
#  A host which does not replicate - the tiles07 test instance - sets
#  REPLICATION_CHECK=none in the same file. renderd itself is still checked.
#

set -u

STATE=/run/ogf-renderd-health.state
REPLICATION_STATE_DIR=/var/www/html/tile/public_html
REPLICATION_MAX_AGE=3600
REPLICATION_CHECK=${REPLICATION_CHECK:-files}
problems=()
notes=()

if ! systemctl is-active --quiet renderd; then
	problems+=("renderd not active ($(systemctl is-active renderd 2>/dev/null), last result $(systemctl show -p Result --value renderd 2>/dev/null))")
fi

# renderd removes its socket on a clean exit. A running daemon always has one
if [ ! -S /run/renderd/renderd.sock ]; then
	problems+=("renderd socket /run/renderd/renderd.sock missing")
fi

if systemctl show -p Result --value renderd 2>/dev/null | grep -q 'oom-kill'; then
	notes+=("last result oom-kill")
fi
lastoom=$(journalctl -u renderd --since '-30 min' --no-pager 2>/dev/null \
	| grep 'killed by the OOM killer' | tail -1 | awk '{print $3}')
if [ -n "${lastoom:-}" ]; then
	notes+=("oom-kill at $lastoom")
fi

# tileReplicate.sh rewrites this only after a diff with content is applied, so
# an hour of silence is a stalled replication, not a quiet map
if [ "$REPLICATION_CHECK" != "none" ]; then
	now=$(date +%s)
	for f in "${REPLICATION_STATE_DIR}"/*-replication-in-state.txt; do
		[ -e "$f" ] || continue
		age=$(( now - $(stat -c %Y "$f") ))
		if [ "$age" -gt "$REPLICATION_MAX_AGE" ]; then
			style=$(basename "$f" -replication-in-state.txt)
			problems+=("$style replication state is ${age}s old")
		fi
	done
fi

note_str=""
[ "${#notes[@]}" -gt 0 ] && note_str=" note: $(IFS='; '; echo "${notes[*]}")"

if [ "${#problems[@]}" -eq 0 ]; then
	printf '%s ok renderd=active%s\n' "$(date -u +%FT%TZ)" "$note_str" > "$STATE"
	msg="renderd ok on $(hostname)${note_str}"
	rc=0
else
	printf '%s FAIL %s%s\n' "$(date -u +%FT%TZ)" "$(IFS='; '; echo "${problems[*]}")" "$note_str" > "$STATE"
	for p in "${problems[@]}"; do
		echo "UNHEALTHY: $p" >&2
	done
	msg="$(hostname): ${problems[*]}${note_str}"
	rc=1
fi

if [ -n "${KUMA_PUSH_URL:-}" ]; then
	status=up
	[ "$rc" -ne 0 ] && status=down
	curl -fsS -m 10 --get "$KUMA_PUSH_URL" \
		--data-urlencode "status=$status" \
		--data-urlencode "msg=$msg" >/dev/null 2>&1 \
		|| echo 'WARN: failed to push status to Uptime Kuma' >&2
fi

exit "$rc"
