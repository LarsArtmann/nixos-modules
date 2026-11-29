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
#   - STANDBY model, never ECMP: the fallback interface here is typically a
#     phone hotspot (metered). No packet splitting, ever. Fallback traffic is
#     never capped here, it is MEASURED: bytes through the fallback are logged
#     per episode and at every fallbackUsageAlertBytes; alertCommand turns
#     those events into whatever the consumer wants (a desktop notice, chat).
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
# The HOLD verdict repeats at most this often while nothing can be done.
HOLD_LOG_EVERY=300

log() { echo "wifi-failover: $*"; }

alert() {
	# <event> <summary> <body>. Best-effort: a failing hook never stops the
	# watch loop. Events: failover, usage, restore, fallback-lost.
	[ -n "$ALERT_COMMAND" ] || return 0
	"$ALERT_COMMAND" "$1" "$2" "$3" 2>/dev/null || log "WARN: alert command failed (event $1)"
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

start_demoted() {
	# Daemon start during an outage: do not re-pin a dead uplink for a whole
	# failover window (every deploy restarts this unit).
	del_primary_defaults "FAILOVER: uplink unreachable at startup; demoting pinned default route" keep-demoted
	ensure_demoted_default
	fallback_reason="uplink unreachable through ${ENO1_IF} (daemon restarted during an outage)"
	probe="down"
	log "startup probe: uplink unreachable through ${ENO1_IF} and fallback ${FALLBACK_IF} answers; starting on the fallback"
}

promote_primary() {
	local reachable_for=$(( EPOCHSECONDS - ok_since )) line
	local -a demoted=()
	mapfile -t demoted < <(demoted_v4_lines)
	for line in "${demoted[@]}"; do
		[ -n "$line" ] || continue
		del_route_line "$line" || log "WARN: could not delete the demoted default route (${line})"
	done
	add_primary_default "RESTORE: uplink reachable again for ${reachable_for}s; primary default route via ${GW} re-added (primary again, fallback ${FALLBACK_IF} back to hot standby)"
	probe="up"
	fail_since=0
	ok_since=0
}

# One reachability round, every PROBE_INTERVAL seconds while the carrier is up.
reachability_round() {
	if probe_via "$ENO1_IF"; then
		fail_since=0
		if [ "$probe" != "down" ]; then
			probe="up"
			return
		fi
		[ "$ok_since" -gt 0 ] || ok_since=$EPOCHSECONDS
		[ $(( EPOCHSECONDS - ok_since )) -ge "$PROBE_FAILBACK_AFTER" ] || return
		promote_primary
		return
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
		return
	fi
	[ "$fail_since" -gt 0 ] || fail_since=$EPOCHSECONDS
	local silent_for=$(( EPOCHSECONDS - fail_since ))
	[ "$silent_for" -ge "$PROBE_FAILOVER_AFTER" ] || return
	if fallback_usable; then
		fallback_reason="uplink unreachable through ${ENO1_IF} for ${silent_for}s (cable still connected)"
		del_primary_defaults "FAILOVER: uplink unreachable for ${silent_for}s (carrier up); demoting pinned default route" keep-demoted
		ensure_demoted_default
		probe="down"
		log "active default route now: $(active_default)"
		return
	fi
	# Nothing to gain: the fallback cannot carry traffic either. Keep the
	# primary route, say so at most every HOLD_LOG_EVERY seconds, and start a
	# fresh evidence window (the fallback may come up later in the outage).
	local why="no default route"
	if has_fallback_default; then
		why="no answer to the probe"
	fi
	if [ "$hold_logged" -eq 0 ] || [ $(( EPOCHSECONDS - hold_logged )) -ge "$HOLD_LOG_EVERY" ]; then
		hold_logged=$EPOCHSECONDS
		log "HOLD: uplink unreachable through ${ENO1_IF} for ${silent_for}s but fallback ${FALLBACK_IF} is not usable (${why}); keeping the primary route"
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
				alert restore "Internet back on ${ENO1_IF}" "${FALLBACK_IF} carried $(human_bytes "$used") over $(( EPOCHSECONDS - usage_since ))s"
			else
				log "FALLBACK USAGE: ${used} bytes through ${FALLBACK_IF} over $(( EPOCHSECONDS - usage_since ))s; fallback route gone, no default route left"
				alert fallback-lost "Fallback ${FALLBACK_IF} is gone" "No default route left. ${FALLBACK_IF} carried $(human_bytes "$used") over $(( EPOCHSECONDS - usage_since ))s"
			fi
			fallback_active=0
		fi
		return
	fi
	now_bytes="$(iface_bytes "$FALLBACK_IF")"
	if [ "$fallback_active" != "1" ]; then
		[ -n "$now_bytes" ] || return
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
		alert failover "Internet now via ${FALLBACK_IF}" "${fallback_reason}. ${note}."
		return
	fi
	[ -n "$now_bytes" ] || return
	if [ "$now_bytes" -lt "$usage_last" ]; then
		# Counter reset (interface re-enumerated): restart the episode at zero.
		usage_base=0
	fi
	usage_last="$now_bytes"
	used=$(( now_bytes - usage_base ))
	if [ -n "$USAGE_ALERT_BYTES" ] && [ $(( used - usage_alerted )) -ge "$USAGE_ALERT_BYTES" ]; then
		usage_alerted=$(( usage_alerted + USAGE_ALERT_BYTES ))
		log "FALLBACK USAGE: ${used} bytes through ${FALLBACK_IF} after $(( EPOCHSECONDS - usage_since ))s on fallback"
		alert usage "Hotspot data: $(human_bytes "$used")" "${FALLBACK_IF} has carried $(human_bytes "$used") in $(( EPOCHSECONDS - usage_since ))s on fallback"
	fi
}

log "starting carrier watch (primary=${ENO1_IF} gw=${GW}, fallback=${FALLBACK_IF}, poll=${POLL}s)"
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
# the primary route is demoted and the fallback carries traffic).
probe="unknown"
fail_since=0
ok_since=0
hold_logged=0
# Fallback usage episode.
fallback_active=0
fallback_reason="unknown"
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
			if [ "$PROBE_ENABLED" = "1" ] && [ "$first_up" = "1" ] && ! probe_via "$ENO1_IF" 2 && fallback_usable; then
				start_demoted
			else
				add_primary_default "RESTORE: carrier back on ${ENO1_IF} — default route via ${GW} re-added (primary again, fallback ${FALLBACK_IF} stays as hot standby)"
				probe="unknown"
			fi
			fail_since=0
			ok_since=0
			hold_logged=0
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
			probe="unknown"
			fail_since=0
			ok_since=0
			hold_logged=0
		fi
		last="down"
	fi
	usage_tick
	sleep "$POLL"
done
