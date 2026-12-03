#!/bin/sh
#
# carp_wan_health.sh - demote this node's CARP VIPs when its WAN cannot reach
# the public internet, and restore them once it can again.
#
# Install on BOTH opnsense01 and opnsense02 as /usr/local/sbin/carp_wan_health.sh
# (mode 0755). The script is symmetric: each node judges only its own WAN.
#   - 01 unhealthy, 02 healthy  -> 01 demoted, 02 takes every VIP
#   - 01 recovers               -> demotion removed, 01 preempts back
#   - both unhealthy            -> both demoted equally, nothing gained or lost
#
# Run from Monit as a "check program" (equivalent monitrc):
#
#   check program carp_wan_health with path "/usr/local/sbin/carp_wan_health.sh"
#       with timeout 60 seconds
#       if status != 0 then alert
#
# Monit is only the scheduler and alerter. All failover logic and hysteresis
# live here, so time-to-failover = FAIL_THRESHOLD x Monit polling interval.
#
# Exit status: 0 = healthy and not demoted, 1 = unhealthy or still demoted.
#
# Test without changing anything:  DRYRUN=1 sh carp_wan_health.sh
# (no CARP change, no state-file writes, no syslog; prints what it would do)
# Suspend (e.g. during maintenance):  touch /usr/local/etc/carp_wan_health.disable

# ---- settings ---------------------------------------------------------------

# IP literals on purpose: a DNS outage alone should not cause a failover.
PING_TARGETS="1.1.1.1 8.8.8.8 9.9.9.9"
HTTP_TARGETS="https://1.1.1.1/ https://8.8.8.8/ https://9.9.9.9/"

FAIL_THRESHOLD=3   # consecutive bad runs before demoting
OK_THRESHOLD=5     # consecutive good runs before restoring (avoids flapping)
DEMOTE_BY=240      # same weight the kernel uses for an interface going down

STATE_DIR=/var/run/carp_wan_health   # cleared at boot, like the kernel counter
DISABLE_FILE=/usr/local/etc/carp_wan_health.disable
TAG=carp_wan_health

# ---- helpers ----------------------------------------------------------------

log() {
	if [ -n "$DRYRUN" ]; then echo "DRYRUN: would log: $*"
	else logger -p daemon.notice -t "$TAG" "$*"; fi
}

# State-file writes are skipped in DRYRUN so a test run never moves the
# fail/ok counters toward a real demotion or restore.
put() { [ -n "$DRYRUN" ] || echo "$2" > "$STATE_DIR/$1"; }
drop() { [ -n "$DRYRUN" ] && return 0; for f; do rm -f "$STATE_DIR/$f"; done; }

read_num() { # file -> integer, 0 if missing or garbage
	n=$(cat "$1" 2>/dev/null)
	case "$n" in ''|*[!0-9]*) echo 0 ;; *) echo "$n" ;; esac
}

# Writing net.inet.carp.demotion ADDS the written value to the kernel counter
# (it is an adjustment, not an absolute set), so we record what we added and
# subtract exactly that on recovery. Other demotion sources are left alone.
adjust_demotion() { # signed amount
	if [ -n "$DRYRUN" ]; then
		echo "DRYRUN: would run: sysctl net.inet.carp.demotion=$1"
	else
		sysctl net.inet.carp.demotion="$1" >/dev/null
	fi
}

demote() {
	adjust_demotion "$DEMOTE_BY"
	put demoted "$DEMOTE_BY"
	log "WAN unhealthy ($1): CARP demoted by $DEMOTE_BY, now $(sysctl -n net.inet.carp.demotion)"
}

restore() {
	ours=$(read_num "$STATE_DIR/demoted")
	cur=$(sysctl -n net.inet.carp.demotion)
	# Never subtract more than is there (e.g. someone reset it by hand).
	[ "$ours" -gt "$cur" ] && ours=$cur
	[ "$ours" -gt 0 ] && adjust_demotion "-$ours"
	drop demoted
	log "$1: CARP demotion of $ours removed, now $(sysctl -n net.inet.carp.demotion)"
}

check_icmp() { # pass if any target answers
	for t in $PING_TARGETS; do
		ping -4 -q -c 2 -t 3 "$t" >/dev/null 2>&1 && return 0
	done
	return 1
}

check_http() { # pass if any target returns any HTTP response
	for u in $HTTP_TARGETS; do
		/usr/local/bin/curl -ks -o /dev/null --connect-timeout 3 -m 6 "$u" && return 0
	done
	return 1
}

# ---- main -------------------------------------------------------------------

mkdir -p "$STATE_DIR"

if [ -f "$DISABLE_FILE" ]; then
	[ -f "$STATE_DIR/demoted" ] && restore "disabled by $DISABLE_FILE"
	drop fails oks
	exit 0
fi

reason=""
check_icmp || reason="icmp"
check_http || reason="${reason:+$reason+}http"

if [ -z "$reason" ]; then
	drop fails
	[ -f "$STATE_DIR/demoted" ] || exit 0
	oks=$(( $(read_num "$STATE_DIR/oks") + 1 ))
	if [ "$oks" -ge "$OK_THRESHOLD" ]; then
		drop oks
		restore "WAN healthy for $oks runs"
		[ -n "$DRYRUN" ] && exit 1
		exit 0
	fi
	put oks "$oks"
	echo "WAN healthy $oks/$OK_THRESHOLD, still demoted"
	exit 1
fi

drop oks
fails=$(( $(read_num "$STATE_DIR/fails") + 1 ))
put fails "$fails"
if [ ! -f "$STATE_DIR/demoted" ] && [ "$fails" -ge "$FAIL_THRESHOLD" ]; then
	demote "$reason failed $fails runs"
fi
echo "WAN unhealthy: $reason failed ($fails consecutive)"
exit 1
