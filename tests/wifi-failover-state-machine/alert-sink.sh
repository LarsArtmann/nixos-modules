#!/usr/bin/env bash
# Stand-in for a consumer's alertCommand: appends "<event>|<summary>|<body>"
# to the scenario's alert log.
printf '%s|%s|%s\n' "$1" "$2" "$3" >>"${WFSM_ALERTS:?WFSM_ALERTS must point at the alert log}"
