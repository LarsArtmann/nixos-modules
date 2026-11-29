#!/usr/bin/env bash
# Mock of the `ip route` subset wifi-failover/watch.sh calls. State: one line
# per IPv4 default route in $WFSM_ROUTES, IPv6 defaults behind a "v6 " prefix.
# Simplification: a route's key is its whole line. The kernel keys routes by
# prefix and metric; the daemon only ever distinguishes lines by device and
# metric, so the two agree on every table it builds.
set -euo pipefail

table="${WFSM_ROUTES:?WFSM_ROUTES must point at the route table file}"
family="-4"
args=()
for arg in "$@"; do
	case "$arg" in
	-4 | -6) family="$arg" ;;
	*) args+=("$arg") ;;
	esac
done

lines_of_family() {
	if [ "$family" = "-6" ]; then
		grep '^v6 ' "$table" | cut -c4- || true
	else
		grep -v '^v6 ' "$table" || true
	fi
}

rewrite() {
	cat >"${table}.tmp"
	mv "${table}.tmp" "$table"
}

if [ "${args[0]:-}" != "route" ]; then
	echo "mock-ip: only 'ip [-4|-6] route ...' is mocked, got: $*" >&2
	exit 2
fi
case "${args[1]:-}" in
show) lines_of_family ;;
flush) ;;
add | replace)
	line="${args[*]:2}"
	if [ "$family" = "-6" ]; then
		line="v6 ${line}"
	fi
	if grep -Fxq "$line" "$table"; then
		if [ "${args[1]}" = "add" ]; then
			echo "RTNETLINK answers: File exists" >&2
			exit 2
		fi
		exit 0
	fi
	printf '%s\n' "$line" >>"$table"
	;;
del)
	line="${args[*]:2}"
	if [ "$family" = "-6" ]; then
		line="v6 ${line}"
	fi
	if ! grep -Fxq "$line" "$table"; then
		echo "RTNETLINK answers: No such process" >&2
		exit 2
	fi
	{
		grep -Fxv "$line" "$table" || true
	} | rewrite
	;;
*)
	echo "mock-ip: unmocked 'ip route' verb: $*" >&2
	exit 2
	;;
esac
