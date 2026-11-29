#!/usr/bin/env bash
set -euo pipefail

# wifi-failover-watch — standby failover for the static-IP ethernet interface.
#
# WHY THIS EXISTS
#   The eno1 default route is static (metric 0). Kernel routes are NOT removed
#   on carrier loss (only on admin down), so pulling the cable leaves the
#   metric-0 default in the table blackholing ALL traffic while the NetworkManager
#   WiFi route (metric 100) sits unused. This daemon deletes the pinned eno1
#   defaults on carrier loss (the NM fallback route takes over instantly) and
#   re-adds the primary route when the cable returns (metric 0 wins again).
#
# DESIGN CONSTRAINTS
#   - CARRIER is the first trigger and fires within one poll. It is not enough
#     on its own: an ISP outage leaves the link up, the pinned route stays, and
#     the box stays blackholed until someone pulls the cable.
#   - UPLINK REACHABILITY is an OPT-IN second trigger (reachabilityCheck.*).
#     It fails over only on sustained evidence: every probe target silent
#     through the primary interface for failoverAfterSeconds AND the fallback
#     path proven working in the same round. This is deliberately slower than
#     the dual-wan route-health-monitor that was disabled for failing over on
#     2x 2s probe blips. The primary route is then DEMOTED (same gateway,
#     demoteMetric) instead of deleted: ordinary traffic prefers the fallback,
#     while device-bound probes keep testing the primary and promote it back
#     after failbackAfterSeconds of consecutive answers.
#   - ONE evidence rule everywhere. A daemon that starts during an outage (a
#     deploy restarts this unit) gets a SHORT first window, two probe intervals
#     instead of failoverAfterSeconds, so the box is not blackholed for a whole
#     window; it is never zero, because the first packet after a link comes up
#     can be lost to neighbour resolution and one silent round must never fail
#     over. A cable flap during an outage, and a daemon start into its own
#     demotion, resume demoted: the primary route is not re-pinned until the
#     uplink answers again.
#   - Both probes need LOOSE reverse-path filtering on their interface (the
#     module sets it): strict rp_filter drops every reply that arrives on the
#     interface that does not hold the best default route, which is exactly
#     the fallback under test and the demoted primary.
#   - STANDBY model, never ECMP: the fallback interface here is typically a
#     phone hotspot (metered). No packet splitting, ever. Fallback traffic is
#     never capped here, it is MEASURED: bytes through the fallback are logged
#     per episode and at every fallbackUsageAlertBytes; alertCommand turns
#     those events into whatever the consumer wants (a desktop notice, chat).
#   - When neither path works (ISP dead, hotspot off) nothing is rerouted: the
#     verdict is a HOLD journal line and an outage alert.
#   - Idempotent and tolerant: missing interface / missing route / route already
#     present are all no-ops. Only state TRANSITIONS are acted on and logged.

ENO1_IF="${ENO1_IF:-eno1}"
FALLBACK_IF="${FALLBACK_IF:-wlan0}"
# Deployed unit injects GW from services.wifi-failover.gateway or
# networking.defaultGateway (modules/wifi-failover/default.nix); this default
# is a manual-tree-run fallback only.
GW="${GW:-192.168.1.1}"
POLL="${POLL_INTERVAL:-1}"
DEBUG_POLL="${DEBUG_POLL:-0}"
# Opt-in uplink reachability trigger
# (services.wifi-failover.reachabilityCheck.*).
PROBE_ENABLED="${PROBE_ENABLED:-0}"
PROBE_TARGETS="${PROBE_TARGETS:-}"
PROBE_INTERVAL="${PROBE_INTERVAL:-5}"
PROBE_FAILOVER_AFTER="${PROBE_FAILOVER_AFTER:-30}"
PROBE_FAILBACK_AFTER="${PROBE_FAILBACK_AFTER:-120}"
PROBE_TIMEOUT="${PROBE_TIMEOUT:-2}"
DEMOTE_METRIC="${DEMOTE_METRIC:-10000}"
# Fallback traffic accounting (measurement only, never a cap).
USAGE_ALERT_BYTES="${USAGE_ALERT_BYTES:-}"
ALERT_COMMAND="${ALERT_COMMAND:-}"
# A hook that hangs (a user bus that never answers) must never stall route
# maintenance. Seconds, overridable for the state-machine harness.
ALERT_TIMEOUT="${ALERT_TIMEOUT:-10}"
# The HOLD verdict repeats at most this often in the journal, and this often
# on the desktop, while nothing can be done.
HOLD_LOG_EVERY=300
HOLD_ALERT_EVERY=1800

log() { echo "wifi-failover: $*"; }

alert() {
	# <event> <summary> <body>. Best-effort: a failing or hanging hook never
	# stops the watch loop. Events: failover, usage, restore, fallback-lost,
	# outage, outage-over.
	[ -n "$ALERT_COMMAND" ] || return 0
	if ! timeout "$ALERT_TIMEOUT" "$ALERT_COMMAND" "$1" "$2" "$3" >/dev/null 2>&1; then
		log "WARN: alert command failed or timed out (event $1)"
	fi
}

carrier() {
	# Reading /sys/class/net/<if>/carrier fails (EINVAL) while the link is down
	# and the file does not exist when the interface is absent — both mean "no".
	cat "/sys/class/net/${ENO1_IF}/carrier" 2>/dev/null || echo 0
}

default_lines() {
	# Default-route lines bound to one interface ("$1" = -4 | -6), empty when
	# none. grep reads to EOF, so no early-exit SIGPIPE under pipefail.
	ip "$1" route show default 2>/dev/null | grep -E "dev ${2}( |$)" || true
}

pinned_v4_lines() {
	# Primary defaults that still outrank the fallback (metric 0 or any
	# metric other than the demoted copy).
	local all
	all="$(default_lines -4 "$ENO1_IF")"
	[ -n "$all" ] || return 0
	grep -Ev " metric ${DEMOTE_METRIC}( |$)" <<<"$all" || true
}

demoted_v4_lines() {
	local all
	all="$(default_lines -4 "$ENO1_IF")"
	[ -n "$all" ] || return 0
	grep -E " metric ${DEMOTE_METRIC}( |$)" <<<"$all" || true
}

has_pinned_default() { [ -n "$(pinned_v4_lines)" ]; }
has_demoted_default() { [ -n "$(demoted_v4_lines)" ]; }
has_fallback_default() { [ -n "$(default_lines -4 "$FALLBACK_IF")" ]; }
has_primary_v6_default() { [ -n "$(default_lines -6 "$ENO1_IF")" ]; }

active_default() {
	local line
	line="$(ip -4 route show default 2>/dev/null | head -1 || true)"
	echo "${line:-NONE (no fallback route present)}"
}

del_route_line() {
	# The kernel ANNOTATES routes of a carrier-down link with the `linkdown`
	# keyword (ip-route(8)) — `ip route del` rejects it ("linkdown is garbage"),
	# so strip every annotation occurrence before handing the line back.
	# Optional first arg "-6" selects the IPv6 family (otherwise the v6 lines
	# from `ip -6 route show` are fed to the v4 parser, which rejects the v6
	# address and the eviction never works).
	local fam="-4"
	if [ "${1:-}" = "-6" ]; then
		fam="-6"
		shift
	fi
	local line="$1"
	local -a words=() clean=()
	read -r -a words <<<"$line"
	local w
	for w in "${words[@]}"; do
		if [ "$w" != "linkdown" ]; then
			clean+=("$w")
		fi
	done
	ip "$fam" route del "${clean[@]}"
}

# Delete default routes bound to the primary interface, v4 then v6.
#   $1 reason        logged once per deleted v4 route
#   $2 all           every v4 default, the demoted copy included
#      keep-demoted  only the routes that outrank the fallback
# Routes are read ONCE and then deleted one by one. The first version looped
# on a `grep | head -1` assignment: under `set -euo pipefail` that SIGPIPEs
# grep when >=2 routes match (the multi-pinned-route case) and a zero-match
# grep killed the daemon mid-failover via set -e (restart into start-limit =
# dead resolver of the exact blackhole this daemon exists to prevent).
del_primary_defaults() {
	local reason="$1" scope="$2" line
	local -a lines=()
	if [ "$scope" = "all" ]; then
		mapfile -t lines < <(default_lines -4 "$ENO1_IF")
	else
		mapfile -t lines < <(pinned_v4_lines)
	fi
	for line in "${lines[@]}"; do
		[ -n "$line" ] || continue
		log "${reason} (${line})"
		del_route_line "$line" || {
			log "WARN: failed to delete v4 default route; traffic may still pin to ${ENO1_IF}"
			break
		}
	done
	# IPv6 defaults ride the same dead uplink. They are removed, not demoted,
	# and return with the next router advertisement or network reconfigure.
	local -a v6=()
	mapfile -t v6 < <(default_lines -6 "$ENO1_IF")
	for line in "${v6[@]}"; do
		[ -n "$line" ] || continue
		log "FAILOVER: removing pinned IPv6 default route (${line})"
		del_route_line -6 "$line" || {
			log "WARN: failed to delete v6 default route"
			break
		}
	done
	ip route flush cache 2>/dev/null || true
}

# Re-add `default via GW dev <primary>` (metric 0 beats the fallback again).
#   $1 the RESTORE message to log
add_primary_default() {
	if has_pinned_default; then
		return 0
	fi
	if ip route add default via "${GW}" dev "${ENO1_IF}"; then
		log "$1"
		ip route flush cache 2>/dev/null || true
	else
		log "WARN: could not add default route via ${GW} on ${ENO1_IF}"
	fi
}

ensure_demoted_default() {
	# The demoted copy loses against every ordinary default route, so it only
	# serves sockets bound to the primary: the failback probe rides it.
	if has_demoted_default; then
		return 0
	fi
	if ip -4 route replace default via "${GW}" dev "${ENO1_IF}" metric "${DEMOTE_METRIC}"; then
		ip route flush cache 2>/dev/null || true
	else
		log "WARN: could not add demoted default route via ${GW} on ${ENO1_IF} (metric ${DEMOTE_METRIC}); failback probes cannot leave the primary"
	fi
}

probe_via() {
	# True when ANY probe target answers an echo request sent out interface
	# "$1" ("$2" = passes over the target list, default 1). `ping -I <iface>`
	# binds the socket to the device (SO_BINDTODEVICE, iputils ping.c
	# bind_to_device), so the packet rides that interface's own route to the
	# target, never the table's best default.
	local if_name="$1" passes="${2:-1}" pass target
	for (( pass = 1; pass <= passes; pass++ )); do
		for target in "${PROBE_TARGET_LIST[@]}"; do
			[ -n "$target" ] || continue
			if ping -4 -n -I "$if_name" -c1 -W "$PROBE_TIMEOUT" -w $(( PROBE_TIMEOUT + 1 )) "$target" >/dev/null 2>&1; then
				return 0
			fi
		done
	done
	return 1
}

fallback_usable() {
	has_fallback_default && probe_via "$FALLBACK_IF"
}

resume_demoted() {
	# The cable came back mid-outage: the uplink was unreachable before it
	# went out, so the primary route returns DEMOTED and stays there until the
	# failback window proves the uplink again. A network config that
	# re-installs the pinned route on carrier gain is evicted at once.
	del_primary_defaults "FAILOVER: pinned default route re-installed on carrier gain while the uplink is unreachable; removing it again" keep-demoted
	ensure_demoted_default
	log "FAILOVER: carrier back on ${ENO1_IF} but the uplink was unreachable before the cable went out; keeping the primary route demoted (active default route now: $(active_default))"
}

resume_at_start() {
	probe="down"
	fallback_reason="uplink unreachable before the daemon restarted (demoted primary default route found at start)"
	fallback_inherited=1
	log "FAILOVER: demoted primary default route found at daemon start; keeping the uplink demoted until it answers again (active default route now: $(active_default))"
}

promote_primary() {
	# The uplink answered for PROBE_FAILBACK_AFTER: drop the demoted copy and
	# put the metric-0 default back.
	local reachable_for=$(( EPOCHSECONDS - ok_since )) line
	local -a demoted=()
	mapfile -t demoted < <(demoted_v4_lines)
	for line in "${demoted[@]}"; do
		[ -n "$line" ] || continue
		del_route_line "$line" || log "WARN: could not delete the demoted default route (${line})"
	done
	if has_pinned_default; then
		log "RESTORE: uplink reachable again for ${reachable_for}s; primary default route already present, demoted copy removed (primary again, fallback ${FALLBACK_IF} back to hot standby)"
	elif ip route add default via "${GW}" dev "${ENO1_IF}"; then
		log "RESTORE: uplink reachable again for ${reachable_for}s; primary default route via ${GW} re-added (primary again, fallback ${FALLBACK_IF} back to hot standby)"
	else
		log "WARN: uplink reachable again but could not add default route via ${GW} on ${ENO1_IF}; staying on the fallback"
		return 0
	fi
	ip route flush cache 2>/dev/null || true
	probe="up"
	fail_since=0
	ok_since=0
}

human_seconds() {
	local s="$1"
	if [ "$s" -ge 3600 ]; then
		echo "$(( s / 3600 ))h$(( (s % 3600) / 60 ))m"
	elif [ "$s" -ge 60 ]; then
		echo "$(( s / 60 ))m$(( s % 60 ))s"
	else
		echo "${s}s"
	fi
}

# One reachability round, every PROBE_INTERVAL seconds while the carrier is up.
# Every exit is status 0: the loop calls this as a plain command under `set -e`.
reachability_round() {
	if probe_via "$ENO1_IF"; then
	fail_since=0
	if [ "$hold_since" -ne 0 ]; then
		alert outage-over "Internet back on ${ENO1_IF}" "The uplink through ${ENO1_IF} answers again after $(human_seconds $(( EPOCHSECONDS - hold_since ))). No route was changed while it was down."
		hold_since=0
		hold_logged=0
	fi
	if [ "$probe" != "down" ]; then
		probe="up"
		return 0
	fi
	[ "$ok_since" -gt 0 ] || ok_since=$EPOCHSECONDS
	[ $(( EPOCHSECONDS - ok_since )) -ge "$PROBE_FAILBACK_AFTER" ] || return 0
	promote_primary
	return 0
	fi
	ok_since=0
	if [ "$probe" = "down" ]; then
		# Still dead. A deploy or a networkd reconfigure re-installs the
		# metric-0 default behind our back: evict it again at once.
		if has_pinned_default; then
			del_primary_defaults "FAILOVER: pinned default route re-appeared while the uplink is unreachable; removing it again" keep-demoted
			log "active default route now: $(active_default)"
		fi
		ensure_demoted_default
		return 0
	fi
	[ "$fail_since" -gt 0 ] || fail_since=$EPOCHSECONDS
	local silent_for=$(( EPOCHSECONDS - fail_since ))
	[ "$silent_for" -ge "$PROBE_FAILOVER_AFTER" ] || return 0
	if fallback_usable; then
		fallback_reason="uplink unreachable through ${ENO1_IF} for ${silent_for}s (cable still connected)"
		del_primary_defaults "FAILOVER: uplink unreachable for ${silent_for}s (carrier up); demoting pinned default route" keep-demoted
		ensure_demoted_default
		probe="down"
		hold_since=0
		hold_logged=0
		log "active default route now: $(active_default)"
		return 0
	fi
	# Nothing to gain: the fallback cannot carry traffic either. Keep the
	# primary route, say so at most every HOLD_LOG_EVERY seconds, and start a
	# fresh evidence window (the fallback may come up later in the outage).
	local now=$EPOCHSECONDS
	local why="no default route" hint="Connecting the ${FALLBACK_IF} hotspot switches traffic to it."
	if has_fallback_default; then
		why="no answer to the probe"
		hint="The ${FALLBACK_IF} route is up but it does not reach the internet either."
	fi
	[ "$hold_since" -gt 0 ] || hold_since=$now
	if [ "$hold_logged" -eq 0 ] || [ $(( now - hold_logged )) -ge "$HOLD_LOG_EVERY" ]; then
		hold_logged=$now
		log "HOLD: uplink unreachable through ${ENO1_IF} for ${silent_for}s but fallback ${FALLBACK_IF} is not usable (${why}); keeping the primary route"
	fi
	if [ "$hold_alerted" -eq 0 ] || [ $(( now - hold_alerted )) -ge "$HOLD_ALERT_EVERY" ]; then
		hold_alerted=$now
		alert outage "No internet: ${ENO1_IF} uplink unreachable" "${ENO1_IF} has not reached the internet for $(human_seconds $(( now - hold_since ))) and the fallback ${FALLBACK_IF} cannot take over (${why}). Nothing is rerouted; internet returns when the ISP recovers. ${hint}"
	fi
	fail_since=0
}

iface_bytes() {
	# rx+tx of interface "$1" from sysfs; prints nothing when unreadable.
	local rx tx
	rx="$(cat "/sys/class/net/$1/statistics/rx_bytes" 2>/dev/null)" || return 0
	tx="$(cat "/sys/class/net/$1/statistics/tx_bytes" 2>/dev/null)" || return 0
	echo $(( rx + tx ))
}

human_bytes() {
	local bytes="$1"
	if [ "$bytes" -ge 1073741824 ]; then
		echo "$(( bytes / 1073741824 )).$(( (bytes % 1073741824) * 10 / 1073741824 )) GiB"
	elif [ "$bytes" -ge 1048576 ]; then
		echo "$(( bytes / 1048576 )) MiB"
	else
		echo "$(( bytes / 1024 )) KiB"
	fi
}

usage_tick() {
	# Counts the bytes the fallback carries while it IS the active default
	# (no primary route outranks it). Measurement only, never a cap.
	local now_bytes used note
	if has_pinned_default || ! has_fallback_default; then
		if [ "$fallback_active" = "1" ]; then
			used=$(( usage_last - usage_base ))
			if has_pinned_default; then
				log "FALLBACK USAGE: total ${used} bytes through ${FALLBACK_IF} over $(( EPOCHSECONDS - usage_since ))s on fallback"
				alert restore "Internet back on ${ENO1_IF}" "${FALLBACK_IF} carried $(human_bytes "$used") over $(human_seconds $(( EPOCHSECONDS - usage_since )))."
			else
				log "FALLBACK USAGE: ${used} bytes through ${FALLBACK_IF} over $(( EPOCHSECONDS - usage_since ))s; fallback route gone, no usable default route left"
				alert fallback-lost "Fallback ${FALLBACK_IF} is gone" "No usable default route left. ${FALLBACK_IF} carried $(human_bytes "$used") over $(human_seconds $(( EPOCHSECONDS - usage_since )))."
			fi
			fallback_active=0
		fi
		return 0
	fi
	now_bytes="$(iface_bytes "$FALLBACK_IF")"
	if [ "$fallback_active" != "1" ]; then
		[ -n "$now_bytes" ] || return 0
		fallback_active=1
		usage_base="$now_bytes"
		usage_last="$now_bytes"
		usage_alerted=0
		usage_since=$EPOCHSECONDS
		note="Data use is logged"
		if [ -n "$USAGE_ALERT_BYTES" ]; then
			note="Data use is logged and alerted every $(human_bytes "$USAGE_ALERT_BYTES")"
		fi
		log "FALLBACK ACTIVE: default route now ${FALLBACK_IF} (${fallback_reason})"
		if [ "$fallback_inherited" = "1" ]; then
			fallback_inherited=0
			return 0
		fi
		alert failover "Internet now via ${FALLBACK_IF}" "${fallback_reason}. ${note}."
		return 0
	fi
	[ -n "$now_bytes" ] || return 0
	if [ "$now_bytes" -lt "$usage_last" ]; then
		# Counter reset (interface re-enumerated): restart the episode at zero.
		usage_base=0
	fi
	usage_last="$now_bytes"
	used=$(( now_bytes - usage_base ))
	if [ -n "$USAGE_ALERT_BYTES" ] && [ $(( used - usage_alerted )) -ge "$USAGE_ALERT_BYTES" ]; then
		usage_alerted=$(( usage_alerted + USAGE_ALERT_BYTES ))
		log "FALLBACK USAGE: ${used} bytes through ${FALLBACK_IF} after $(( EPOCHSECONDS - usage_since ))s on fallback"
		alert usage "Hotspot data: $(human_bytes "$used")" "${FALLBACK_IF} has carried $(human_bytes "$used") in $(human_seconds $(( EPOCHSECONDS - usage_since ))) on fallback."
	fi
}

log "starting carrier watch (primary=${ENO1_IF} gw=${GW}, fallback=${FALLBACK_IF}, poll=${POLL}s)"
PROBE_TARGET_LIST=()
IFS=',' read -r -a PROBE_TARGET_LIST <<<"$PROBE_TARGETS" || true
if [ "$PROBE_ENABLED" = "1" ] && [ "${#PROBE_TARGET_LIST[@]}" -eq 0 ]; then
	log "WARN: PROBE_ENABLED=1 without PROBE_TARGETS; uplink reachability check disabled"
	PROBE_ENABLED=0
fi
if [ "$PROBE_ENABLED" = "1" ]; then
	log "starting uplink reachability check (targets=${PROBE_TARGETS}, interval=${PROBE_INTERVAL}s, failover after ${PROBE_FAILOVER_AFTER}s, failback after ${PROBE_FAILBACK_AFTER}s, demote metric ${DEMOTE_METRIC})"
fi

last="init"
polls=0
first_up=1
next_probe=0
# probe: last verdict about the primary uplink: unknown | up | down ("down" =
# the primary route is demoted and the fallback carries traffic). It survives
# a carrier loss on purpose: "down" at carrier return resumes demoted.
probe="unknown"
fail_since=0
ok_since=0
# HOLD bookkeeping: hold_since is when the current outage verdict first
# fired (0 = none held), hold_logged and hold_alerted throttle its journal
# line and its desktop alert.
hold_since=0
hold_logged=0
hold_alerted=0
# Fallback usage episode.
fallback_active=0
fallback_reason="unknown"
fallback_inherited=0
usage_base=0
usage_last=0
usage_alerted=0
usage_since=0

while true; do
	c="$(carrier)"
	if [ "$DEBUG_POLL" = "1" ]; then
		polls=$((polls + 1))
		log "DEBUG poll=$polls carrier=$c last=$last uplink=$probe"
	fi
	if [ "$c" = "1" ]; then
		if [ "$last" != "up" ]; then
			log "${ENO1_IF} carrier UP"
			if [ "$PROBE_ENABLED" = "1" ] && [ "$probe" = "down" ]; then
				resume_demoted
			elif [ "$PROBE_ENABLED" = "1" ] && [ "$first_up" = "1" ] && ! has_pinned_default && has_demoted_default; then
				resume_at_start
			else
				add_primary_default "RESTORE: carrier back on ${ENO1_IF} — default route via ${GW} re-added (primary again, fallback ${FALLBACK_IF} stays as hot standby)"
				probe="unknown"
			fi
			ok_since=0
			hold_since=0
			hold_logged=0
			fail_since=0
			if [ "$PROBE_ENABLED" = "1" ] && [ "$first_up" = "1" ]; then
				# Short first window (see DESIGN CONSTRAINTS): two probe
				# intervals of silence fail over instead of a whole window.
				fail_since=$(( EPOCHSECONDS - PROBE_FAILOVER_AFTER + 2 * PROBE_INTERVAL ))
			fi
		fi
		first_up=0
		last="up"
		if [ "$PROBE_ENABLED" = "1" ] && [ "$EPOCHSECONDS" -ge "$next_probe" ]; then
			next_probe=$(( EPOCHSECONDS + PROBE_INTERVAL ))
			reachability_round
		fi
	else
		if [ "$last" != "down" ]; then
			if [ -n "$(default_lines -4 "$ENO1_IF")" ] || has_primary_v6_default; then
				fallback_reason="cable disconnected (${ENO1_IF} carrier lost)"
				del_primary_defaults "FAILOVER: carrier lost on ${ENO1_IF} — removing pinned default route" all
				log "active default route now: $(active_default)"
			fi
			ok_since=0
			hold_since=0
			hold_logged=0
			fail_since=0
		fi
		last="down"
	fi
	usage_tick
	sleep "$POLL"
done
