#!/usr/bin/env bash
# Mock of the `ping` call wifi-failover/watch.sh makes
# (`ping -4 -n -I <iface> -c1 -W <t> -w <t2> <target>`): exit 0 when
# $WFSM_PROBES/<iface>/<target> says "up". No carrier on the interface is a
# failed ping, as it is for the real one. Every call appends one line to
# $WFSM_PROBES/<iface>/calls/<target> so a scenario can count probe rounds.
set -euo pipefail

iface="" target=""
while [ $# -gt 0 ]; do
	case "$1" in
	-I)
		iface="$2"
		shift 2
		;;
	-c | -W | -w) shift 2 ;;
	-4 | -n) shift ;;
	*)
		target="$1"
		shift
		;;
	esac
done
if [ -z "$iface" ] || [ -z "$target" ]; then
	echo "mock-ping: expected -I <iface> and a target, got: $*" >&2
	exit 2
fi
: "${WFSM_PROBES:?}" "${WFSM_SYSFS:?}"
mkdir -p "$WFSM_PROBES/$iface/calls"
echo x >>"$WFSM_PROBES/$iface/calls/$target"
carrier="$(cat "$WFSM_SYSFS/class/net/$iface/carrier" 2>/dev/null || echo 0)"
state="$(cat "$WFSM_PROBES/$iface/$target" 2>/dev/null || echo down)"
[ "$carrier" = "1" ] && [ "$state" = "up" ]
