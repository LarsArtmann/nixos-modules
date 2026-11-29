#!/usr/bin/env bash
# State-machine regression for modules/wifi-failover/watch.sh.
#
# The VM test (tests/wifi-failover.nix) proves the daemon against a real
# kernel (real routes, real pings, the hardened unit) and costs minutes per
# run. This harness proves the DECISIONS cheaply, on every system, in CI: the
# same watch.sh text runs against mocked `ip` and `ping` (one route-table
# file; one verdict file per interface and target), carrier and byte counters
# are served from a directory in place of /sys/class/net, and each scenario
# asserts the journal markers, the resulting route table and the alert hook's
# log. One second is one second, because the thresholds are wall-clock by
# design; the whole run takes about a minute.
#
# Topology under test: eth0 is the cable (pinned metric-0 default via
# 192.168.0.1), wlan0 the hotspot standby (metric 100 via 192.168.0.2). The
# ISP path answers 203.0.113.10 only and the hotspot path 198.51.100.20 only:
# "any target answers" is what makes a path reachable.
#
# Environment (set by tests/wifi-failover-state-machine.nix):
#   WFSM_WATCH           the watch.sh text with /sys/class/net/ redirected
#   WFSM_ALERT_COMMAND   an executable that logs "<event>|<summary>|<body>"
# `ip` and `ping` on PATH must be the mocks from this directory.
#
# Failure marker (tests/negative/): "wifi-failover-state-machine: FAIL".
set -euo pipefail

WATCH="${WFSM_WATCH:?}"
export WFSM_ALERT_COMMAND="${WFSM_ALERT_COMMAND:?}"

pinned="default via 192.168.0.1 dev eth0"
demoted="default via 192.168.0.1 dev eth0 metric 10000"
standby="default via 192.168.0.2 dev wlan0 metric 100"
isp_target="203.0.113.10"
hotspot_target="198.51.100.20"

export WFSM_ROUTES="" WFSM_PROBES="" WFSM_ALERTS="" WFSM_SYSFS=""
LOG=""
DAEMON_PID=""
SCENARIO="setup"

fail() {
	echo "wifi-failover-state-machine: FAIL [$SCENARIO] $*" >&2
	if [ -n "$LOG" ]; then
		cat "$LOG" >&2
	fi
	exit 1
}

stop() {
	if [ -n "$DAEMON_PID" ]; then
		kill "$DAEMON_PID" 2>/dev/null || true
		wait "$DAEMON_PID" 2>/dev/null || true
		DAEMON_PID=""
	fi
}
trap stop EXIT

# Liveness is a growing poll count (DEBUG_POLL=1 writes one line per poll),
# never kill -0: a child bash has not reaped yet still answers kill -0, and a
# daemon blocked in a hook for a second is not dead either. When the count
# stalls, /proc/<pid>/stat settles it: state Z (or no process left) means it
# exited, and `wait` then returns at once with its status.
alive() {
	local before after stat state status=0 deadline=$(( EPOCHSECONDS + 15 ))
	before="$(grep -c 'DEBUG poll=' "$LOG" || true)"
	while :; do
		after="$(grep -c 'DEBUG poll=' "$LOG" || true)"
		if [ "$after" -gt "$before" ]; then
			return 0
		fi
		# The state follows the ") " that closes comm; comm itself may hold spaces.
		stat="$(cat "/proc/$DAEMON_PID/stat" 2>/dev/null || true)"
		state="${stat##*) }"
		state="${state%% *}"
		case "$state" in
		"Z" | "")
			wait "$DAEMON_PID" 2>/dev/null || status=$?
			fail "the daemon died (exit status ${status})"
			;;
		esac
		if [ "$EPOCHSECONDS" -ge "$deadline" ]; then
			fail "the daemon stopped polling for 15s but is still running (hung)"
		fi
		sleep 0.2
	done
}

# Budgets are generous on purpose: this box stalls for seconds under load (a
# run failed on an eight-second silence once), and every budget here is only
# an upper bound. The timing that matters lives inside the daemon.
# within <seconds> <ERE> <what>: the journal must match within the budget.
within() {
	local seconds="$1" regex="$2" what="$3" deadline=$(( EPOCHSECONDS + $1 ))
	while ! grep -qE -- "$regex" "$LOG"; do
		kill -0 "$DAEMON_PID" 2>/dev/null || alive
		if [ "$EPOCHSECONDS" -ge "$deadline" ]; then
			alive
			fail "$what: the journal never matched /$regex/ within ${seconds}s"
		fi
		sleep 0.1
	done
}

# within_after <seconds> <ERE> <count> <what>: like within, but the match count
# must exceed <count> (for markers an earlier phase of the scenario already
# wrote once).
within_after() {
	local seconds="$1" regex="$2" count="$3" what="$4" deadline=$(( EPOCHSECONDS + $1 ))
	while [ "$(grep -cE -- "$regex" "$LOG" || true)" -le "$count" ]; do
		kill -0 "$DAEMON_PID" 2>/dev/null || alive
		if [ "$EPOCHSECONDS" -ge "$deadline" ]; then
			alive
			fail "$what: no new match for /$regex/ within ${seconds}s"
		fi
		sleep 0.1
	done
}

count_log() { grep -cE -- "$1" "$LOG" || true; }

# hook_within <seconds> <ERE> <what>: the alert hook's log must match within
# the budget (the journal marker is written just before the hook runs, so a
# scenario never counts events without this wait).
hook_within() {
	local seconds="$1" regex="$2" what="$3" deadline=$(( EPOCHSECONDS + $1 ))
	while ! grep -qE -- "$regex" "$WFSM_ALERTS"; do
		kill -0 "$DAEMON_PID" 2>/dev/null || alive
		if [ "$EPOCHSECONDS" -ge "$deadline" ]; then
			alive
			fail "$what: the hook never received /$regex/ within ${seconds}s (events so far: $(tr '\n' ';' <"$WFSM_ALERTS"))"
		fi
		sleep 0.1
	done
}

journal_lacks() {
	if grep -qE -- "$1" "$LOG"; then
		fail "$2: the journal must not match /$1/"
	fi
}

# reset: fresh world, both paths healthy, cable in, production-shaped table.
reset() {
	W="$(mktemp -d)"
	WFSM_ROUTES="$W/routes"
	WFSM_PROBES="$W/probes"
	WFSM_ALERTS="$W/alerts.log"
	WFSM_SYSFS="$W/sysfs"
	LOG="$W/journal.log"
	export WFSM_ROUTES WFSM_PROBES WFSM_ALERTS WFSM_SYSFS
	mkdir -p "$WFSM_PROBES/eth0" "$WFSM_PROBES/wlan0" "$WFSM_SYSFS/class/net/eth0/statistics" "$WFSM_SYSFS/class/net/wlan0/statistics"
	cable up
	printf '1\n' >"$WFSM_SYSFS/class/net/wlan0/carrier"
	bytes wlan0 0 0
	isp up
	hotspot up
	printf '%s\n%s\n' "$pinned" "$standby" >"$WFSM_ROUTES"
	: >"$WFSM_ALERTS"
	: >"$LOG"
}

# daemon [VAR=value ...]: start the watch with one second between probe
# rounds, three-second windows and a usage alert every 200000 bytes.
daemon() {
	(
		# env applies its assignments left to right, so a scenario's override wins.
		exec env ENO1_IF=eth0 FALLBACK_IF=wlan0 GW=192.168.0.1 POLL_INTERVAL=0.2 DEBUG_POLL=1 \
			PROBE_ENABLED=1 PROBE_TARGETS="$isp_target,$hotspot_target" PROBE_INTERVAL=1 \
			PROBE_FAILOVER_AFTER=3 PROBE_FAILBACK_AFTER=3 PROBE_TIMEOUT=1 DEMOTE_METRIC=10000 \
			USAGE_ALERT_BYTES=200000 ALERT_COMMAND="$WFSM_ALERT_COMMAND" "$@" bash "$WATCH"
	) >>"$LOG" 2>&1 &
	DAEMON_PID=$!
}

cable() {
	printf '%s\n' "$([ "$1" = "up" ] && echo 1 || echo 0)" >"$WFSM_SYSFS/class/net/eth0/carrier"
}

# bytes <iface> <rx> <tx>: the interface's byte counters.
bytes() {
	printf '%s\n' "$2" >"$WFSM_SYSFS/class/net/$1/statistics/rx_bytes"
	printf '%s\n' "$3" >"$WFSM_SYSFS/class/net/$1/statistics/tx_bytes"
}

# isp up|down / hotspot up|down: which targets each path answers.
isp() {
	printf '%s\n' "$1" >"$WFSM_PROBES/eth0/$isp_target"
	printf 'down\n' >"$WFSM_PROBES/eth0/$hotspot_target"
}

hotspot() {
	printf 'down\n' >"$WFSM_PROBES/wlan0/$isp_target"
	printf '%s\n' "$1" >"$WFSM_PROBES/wlan0/$hotspot_target"
}

has() { grep -Fxq "$1" "$WFSM_ROUTES"; }
require() {
	has "$1" || fail "$2: the route table lacks '$1' (table: $(tr '\n' ';' <"$WFSM_ROUTES"))"
}
forbid() {
	if has "$1"; then
		fail "$2: the route table still holds '$1'"
	fi
}
# table_matches <line>...: true when the table holds exactly these lines
# (order is the kernel's business, the mock's file order is not meaningful).
table_matches() {
	[ "$(sort "$WFSM_ROUTES" | tr '\n' ';')" = "$(printf '%s\n' "$@" | sort | tr '\n' ';')" ]
}

# table_is <what> <line>...: the table is exactly these lines RIGHT NOW (for
# "nothing must have changed" checks behind a marker that follows the action).
table_is() {
	local what="$1"
	shift
	table_matches "$@" || fail "$what: the route table is '$(sort "$WFSM_ROUTES" | tr '\n' ';')', expected '$(printf '%s\n' "$@" | sort | tr '\n' ';')'"
}
# table_becomes <what> <line>...: exactly these lines within five seconds. A
# journal marker is written BEFORE the action it announces, so every assertion
# that follows an action waits for the table to converge.
table_becomes() {
	local what="$1" deadline=$(( EPOCHSECONDS + 20 ))
	shift
	while ! table_matches "$@"; do
		kill -0 "$DAEMON_PID" 2>/dev/null || alive
		if [ "$EPOCHSECONDS" -ge "$deadline" ]; then
			alive
			fail "$what: the route table never became '$(printf '%s\n' "$@" | sort | tr '\n' ';')' (it is '$(sort "$WFSM_ROUTES" | tr '\n' ';')')"
		fi
		sleep 0.1
	done
}

alerts() { grep -c "^$1|" "$WFSM_ALERTS" || true; }
alerts_become() {
	local seconds="$1" event="$2" count="$3" what="$4" deadline=$(( EPOCHSECONDS + $1 )) got=0
	while [ "$got" -lt "$count" ]; do
		got="$(alerts "$event")"
		[ "$got" -lt "$count" ] || break
		kill -0 "$DAEMON_PID" 2>/dev/null || alive
		if [ "$EPOCHSECONDS" -ge "$deadline" ]; then
			alive
			fail "$what: the hook received $got '$event' event(s) within ${seconds}s, expected $count"
		fi
		sleep 0.1
	done
	[ "$got" -eq "$count" ] || fail "$what: expected $count '$event' events, got $got"
}
rounds() { grep -c . "$WFSM_PROBES/$1/calls/$2" || true; }

# Seconds named in a journal marker ("... for 12s ...").
seconds_in() {
	grep -oE -- "$1" "$LOG" | grep -oE '[0-9]+' | head -n 1 || true
}

cable_in() {
	within 20 'eth0 carrier UP' "cable in"
	table_is "healthy" "$pinned" "$standby"
}

healthy() {
	cable_in
	within 20 'uplink=up' "healthy uplink"
}

# ── 1. Cable out and in: the carrier trigger, carrier-only mode ─────────────
SCENARIO="cable"
reset
daemon PROBE_ENABLED=0
cable_in
journal_lacks 'starting uplink reachability check' "carrier-only mode"
cable down
within 20 'FAILOVER: carrier lost on eth0 — removing pinned default route' "cable out"
table_becomes "cable out" "$standby"
within 20 'FALLBACK ACTIVE: default route now wlan0 \(cable disconnected \(eth0 carrier lost\)\)' "cable-out notice"
cable up
within 20 'RESTORE: carrier back on eth0 — default route via 192.168.0.1 re-added' "cable back"
table_becomes "cable back" "$pinned" "$standby"
within 20 'FALLBACK USAGE: total [0-9]+ bytes through wlan0 over [0-9]+s on fallback' "cable-back usage total"
alive
stop

# ── 2. ISP dead with the cable in: demote, evict, fail back ─────────────────
SCENARIO="isp-dead"
reset
daemon
healthy
isp down
within 30 'FAILOVER: uplink unreachable for [0-9]+s \(carrier up\); demoting pinned default route \(' "ISP dead"
table_becomes "ISP dead" "$demoted" "$standby"
within 20 'FALLBACK ACTIVE: default route now wlan0 \(uplink unreachable through eth0 for [0-9]+s \(cable still connected\)\)' "fallback episode"
hook_within 20 '^failover\|' "failover alert"
[ "$(alerts failover)" -eq 1 ] || fail "one failover alert expected, got $(alerts failover)"
within 20 'uplink=down' "verdict after demotion"

# A deploy re-installs the pinned route mid-outage: evicted at the next round.
printf '%s\n' "$pinned" >>"$WFSM_ROUTES"
within 20 'FAILOVER: pinned default route re-appeared while the uplink is unreachable; removing it again' "pinned re-installed"
table_becomes "pinned evicted" "$demoted" "$standby"

# The uplink flaps before it holds: the failback window restarts at every
# silent round, so the promote must come a whole window after the final up.
isp up
sleep 1
isp down
sleep 1.2
isp up
up_since=$EPOCHSECONDS
within 30 'RESTORE: uplink reachable again for [0-9]+s; primary default route via 192.168.0.1 re-added' "ISP back"
table_becomes "ISP back" "$pinned" "$standby"
failback_for="$(seconds_in 'RESTORE: uplink reachable again for [0-9]+s')"
if [ "${failback_for:-0}" -lt 3 ] || [ $(( EPOCHSECONDS - up_since )) -lt 3 ]; then
	fail "failback needs a whole window after the final answer: promoted after ${failback_for:-?}s"
fi
within 20 'FALLBACK USAGE: total [0-9]+ bytes through wlan0 over [0-9]+s on fallback' "usage total at failback"
hook_within 20 '^restore\|' "restore alert at failback"
alive
stop

# ── 3. ISP dead, hotspot off: HOLD, nothing is rerouted ─────────────────────
SCENARIO="hold-without-fallback"
reset
daemon
healthy
printf '%s\n' "$pinned" >"$WFSM_ROUTES"
isp down
within 30 'HOLD: uplink unreachable through eth0 for [0-9]+s but fallback wlan0 is not usable \(no default route\); keeping the primary route' "HOLD"
table_is "HOLD" "$pinned"
journal_lacks 'FAILOVER:' "HOLD"
journal_lacks 'FALLBACK ACTIVE' "HOLD"
hook_within 20 '^outage\|' "outage alert"
[ "$(alerts outage)" -eq 1 ] || fail "one outage alert expected, got $(alerts outage)"
isp up
hook_within 20 '^outage-over\|' "outage-over alert"
[ "$(alerts outage-over)" -eq 1 ] || fail "one outage-over alert expected, got $(alerts outage-over)"
table_is "ISP back from HOLD" "$pinned"
alive
stop

# ── 4. Hotspot connected but internet-less: HOLD, then it starts working ────
SCENARIO="hold-dead-hotspot"
reset
daemon
healthy
hotspot down
isp down
within 30 'HOLD: uplink unreachable through eth0 for [0-9]+s but fallback wlan0 is not usable \(no answer to the probe\); keeping the primary route' "HOLD with a dead hotspot"
table_is "HOLD" "$pinned" "$standby"
hook_within 20 '^outage\|' "outage alert"
[ "$(alerts outage)" -eq 1 ] || fail "one outage alert expected, got $(alerts outage)"
hotspot up
within 30 'FAILOVER: uplink unreachable for [0-9]+s \(carrier up\); demoting pinned default route \(' "the hotspot came up mid-outage"
table_becomes "late fallback" "$demoted" "$standby"
hook_within 20 '^failover\|' "failover alert after the late fallback"
[ "$(alerts failover)" -eq 1 ] || fail "the failover alert supersedes the outage, got $(alerts failover)"
alive
stop

# ── 5. Daemon start during an outage: a short first window, three rounds ────
SCENARIO="startup-in-outage"
reset
isp down
daemon PROBE_FAILOVER_AFTER=30
started=$EPOCHSECONDS
within 20 'FAILOVER: uplink unreachable for [0-9]+s \(carrier up\); demoting pinned default route \(' "daemon start during an outage"
elapsed=$(( EPOCHSECONDS - started ))
if [ "$elapsed" -gt 12 ]; then
	fail "a daemon start during an outage must not wait a whole window (${elapsed}s)"
fi
if [ "$(rounds eth0 "$isp_target")" -lt 3 ]; then
	fail "one silent round must never fail over: only $(rounds eth0 "$isp_target") round(s) before the demotion"
fi
journal_lacks 'RESTORE: carrier back' "daemon start during an outage"
table_becomes "started demoted" "$demoted" "$standby"
alive
stop

# ── 6. Cable flaps during an outage: resume demoted, never re-pin ──────────
SCENARIO="cable-flap-in-outage"
reset
daemon
healthy
isp down
within 30 'FAILOVER: uplink unreachable for' "ISP dead"
cable down
within 20 'FAILOVER: carrier lost on eth0' "cable out while demoted"
table_becomes "cable out" "$standby"
cable up
within 20 'FAILOVER: carrier back on eth0 but the uplink was unreachable before the cable went out; keeping the primary route demoted' "cable back in an outage"
journal_lacks 'RESTORE: carrier back' "cable flap during an outage"
table_becomes "resumed demoted" "$demoted" "$standby"
isp up
within 30 'RESTORE: uplink reachable again for' "ISP back"
table_becomes "ISP back" "$pinned" "$standby"
alive
stop

# ── 7. Fallback traffic is measured: an alert every USAGE_ALERT_BYTES ───────
SCENARIO="usage-alerts"
reset
daemon
healthy
isp down
within 30 'FAILOVER: uplink unreachable for' "ISP dead"
within 20 'FALLBACK ACTIVE' "fallback episode"
[ "$(alerts usage)" -eq 0 ] || fail "no usage alert before any traffic"
bytes wlan0 150000 100000
hook_within 10 '^usage\|' "first usage alert"
[ "$(alerts usage)" -eq 1 ] || fail "one usage alert at 250000 bytes, got $(alerts usage)"
sleep 1
[ "$(alerts usage)" -eq 1 ] || fail "no second alert before the next threshold, got $(alerts usage)"
bytes wlan0 200000 250000
alerts_become 10 usage 2 "second usage alert"
isp up
within 30 'RESTORE: uplink reachable again for' "ISP back"
within 20 'FALLBACK USAGE: total [0-9]+ bytes through wlan0 over [0-9]+s on fallback' "episode total"
alive
stop

# ── 8. The fallback route vanishes while it carries traffic ─────────────────
SCENARIO="fallback-lost"
reset
daemon
healthy
isp down
within 30 'FAILOVER: uplink unreachable for' "ISP dead"
within 20 'FALLBACK ACTIVE' "fallback episode"
printf '%s\n' "$demoted" >"$WFSM_ROUTES"
within 10 'FALLBACK USAGE: [0-9]+ bytes through wlan0 over [0-9]+s; fallback route gone, no usable default route left' "fallback lost"
hook_within 10 '^fallback-lost\|' "fallback-lost alert"
[ "$(alerts fallback-lost)" -eq 1 ] || fail "one fallback-lost alert expected, got $(alerts fallback-lost)"
alive
stop

# ── 9. A short blip below the window never fails over ───────────────────────
SCENARIO="blip"
reset
daemon
healthy
# A cable cycle first: only a daemon's FIRST window is the short one.
ups="$(count_log 'uplink=up')"
cable down
within 20 'FAILOVER: carrier lost on eth0' "cable out"
cable up
within 20 'RESTORE: carrier back on eth0' "cable back"
within_after 20 'uplink=up' "$ups" "healthy again"
isp down
sleep 1
isp up
sleep 4
journal_lacks 'FAILOVER: uplink unreachable' "a one-second blip"
table_is "after the blip" "$pinned" "$standby"
alive
stop

# ── 10. A failing hook is logged and never stops the daemon ─────────────────
SCENARIO="hook-fails"
reset
daemon ALERT_COMMAND=/nonexistent-hook
healthy
cable down
within 20 'FALLBACK ACTIVE' "cable out"
within 20 'WARN: alert command failed or timed out \(event failover\)' "hook failure"
cable up
within 20 'RESTORE: carrier back on eth0' "cable back"
table_becomes "cable back" "$pinned" "$standby"
alive
stop

# ── 11. A hanging hook is cut off and never stalls route maintenance ────────
SCENARIO="hook-hangs"
reset
printf '#!/usr/bin/env bash\nsleep 30\n' >"$W/hanging-hook"
chmod +x "$W/hanging-hook"
daemon ALERT_COMMAND="$W/hanging-hook" ALERT_TIMEOUT=1
healthy
cable down
marked=$EPOCHSECONDS
within 20 'FALLBACK ACTIVE' "cable out"
within 20 'WARN: alert command failed or timed out \(event failover\)' "hook timeout"
if [ $(( EPOCHSECONDS - marked )) -gt 10 ]; then
	fail "a hanging hook stalled the daemon for $(( EPOCHSECONDS - marked ))s"
fi
cable up
within 20 'RESTORE: carrier back on eth0' "cable back"
table_becomes "cable back" "$pinned" "$standby"
alive
stop

# ── 12. A daemon start into its own demotion resumes demoted, never re-pins ──
SCENARIO="restart-demoted"
reset
isp down
printf '%s\n%s\n' "$demoted" "$standby" >"$WFSM_ROUTES"
daemon
within 20 'FAILOVER: demoted primary default route found at daemon start; keeping the uplink demoted until it answers again' "restart into the demotion"
journal_lacks 'RESTORE: carrier back' "restart into the demotion"
journal_lacks 'FAILOVER: uplink unreachable for' "restart into the demotion"
table_is "still demoted" "$demoted" "$standby"
within 20 'uplink=down' "verdict after the restart"
# The fallback state was inherited, not entered: no "now via" alert.
sleep 3
[ "$(alerts failover)" -eq 0 ] || fail "a restart into the demotion must not announce a failover, got $(alerts failover)"
table_is "still demoted after a few rounds" "$demoted" "$standby"
isp up
within 30 'RESTORE: uplink reachable again for' "ISP back after the restart"
table_becomes "ISP back after the restart" "$pinned" "$standby"
hook_within 20 '^restore\|' "restore alert after the restart"
alive
stop

echo "wifi-failover-state-machine: 12 scenarios passed"
