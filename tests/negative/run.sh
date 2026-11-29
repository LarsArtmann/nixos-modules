#!/usr/bin/env bash
# tests/negative/run.sh — copy-mutate-prove harness for collection modules.
#
# Method ported verbatim from SystemNix scripts/negative-test-lints.sh (the
# 2026-08-27 round-2 harness): copy the git-tracked file set with working-tree
# contents but WITHOUT .git (a plain-directory flake sees ALL files, so
# mutations always take effect), apply ONE mutation per case, then
# `nix build --impure` the contract check FROM THE COPY and assert:
#   expect=fail → build fails AND the log contains the contract marker
#                 (an unrelated eval error does NOT count)
#   expect=pass → build succeeds (green controls)
#
# Parallel groups interleave on the console (and in the aggregate log), so
# every case also appends its outcome line — and on failures the build
# output tail — to a PER-GROUP log under ~/.cache/negative-collection/
# groups/<group>.log. Groups that recorded a failure are printed in full
# after the summary; a green run deletes the directory again.
#
# Never trust an exit-0 check you wrote without proving it FAILS on the
# historical bug shape it was built from.
#
# Usage:
#   bash tests/negative/run.sh                  # all cases (groups run in parallel)
#   CASES=bootmirror bash tests/negative/run.sh # filter by case group(s, comma-sep)
#   PARALLEL=0 bash tests/negative/run.sh       # serialize (debug triage)
#   KEEP=1 bash tests/negative/run.sh           # keep workdir for triage
#   bash tests/negative/run.sh --help
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SYSTEM="$(uname -m)-linux"
WORK="$(mktemp -d "${XDG_CACHE_HOME:-$HOME/.cache}/negative-collection.XXXXXX")"
[ "${KEEP:-0}" = "1" ] || trap 'rm -rf "$WORK"' EXIT

ALL_GROUPS="bootmirror hottier hotdirmigrate wififailover timeoutaudit startlimit tmpcleaner shapeaudit portregistry gatuscoverage mountgating memwatermark dynamicuser capgrant lib optionsjson modloc"

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
	sed -n 's/^# \?//p' "$0" | sed -n '2,30p'
	echo "groups:"
	for g in $ALL_GROUPS; do
		echo "  $g"
	done
	exit 0
fi

# Sweep stale workdirs from runs whose session died before the EXIT trap
# fired; scratch is rebuildable, 48h is past any triage window, and a live
# run's own mtime is always fresh — concurrency-safe.
find "${XDG_CACHE_HOME:-$HOME/.cache}" -maxdepth 1 -type d \
	-name 'negative-collection.*' -mmin +2880 -exec rm -rf {} + 2>/dev/null

FILTER="${CASES:-}"

LOG="${CASES_LOG:-$HOME/.cache/negative-collection/cases.log}"
mkdir -p "$(dirname "$LOG")"
: >"$LOG"

# Per-group diagnostics: one file per group so parallel appends never
# interleave a multi-line build tail with another group's output.
GROUPS_DIR="$(dirname "$LOG")/groups"
rm -rf "$GROUPS_DIR"
mkdir -p "$GROUPS_DIR"

say() {
	printf '%s\n' "$*"
	printf '%s\n' "$*" >>"$LOG"
}

make_copy() {
	local dir="$WORK/$1"
	mkdir -p "$dir"
	(cd "$REPO_ROOT" && git ls-files -z | rsync -a --files-from=- --from0 . "$dir/")
	printf '%s' "$dir"
}

build_check() {
	local dir="$1" check="$2"
	nix build --impure -L --no-link --print-out-paths \
		--expr "(builtins.getFlake \"path:$dir\").checks.$SYSTEM.$check" 2>&1
}

# run_case <group> <name> <check> <expect: fail|pass> <marker-regex> <sed-file> <sed-expr>|-
run_case() {
	local group="$1" name="$2" check="$3" expect="$4" marker="$5" file="$6" expr="$7"

	if [ -n "$FILTER" ] && [[ ",$FILTER," != *",$group,"* ]]; then
		return 0
	fi

	local dir
	dir=$(make_copy "$group-$name")

	if [ "$expr" != "-" ]; then
		if ! sed -i "$expr" "$dir/$file"; then
			say "FAIL [$group/$name]: harness bug — sed failed on $file"
			return 0
		elif ! cmp -s "$REPO_ROOT/$file" "$dir/$file"; then :; else
			say "FAIL [$group/$name]: harness bug — mutation was a no-op on $file"
			return 0
		fi
	fi

	local out status=0
	out=$(build_check "$dir" "$check") || status=$?

	local glog="$GROUPS_DIR/$group.log"
	# record: outcome line → console + aggregate log + the group transcript.
	record() {
		say "$1"
		printf '%s\n' "$1" >>"$glog"
	}
	# diagnose: full build-output tail → GROUP log only (the aggregate log
	# keeps the 3-line excerpt; deep triage context stays per group).
	diagnose() {
		{
			printf '    check=%s expect=%s marker=%s\n' "$check" "$expect" "$marker"
			tail -n 40 <<<"$out" | sed 's/^/    /'
		} >>"$glog"
	}

	case "$expect" in
	fail)
		if [ "$status" -eq 0 ]; then
			record "FAIL [$group/$name]: mutation PASSED the $check build — phantom-green contract (marker: $marker)"
		elif ! grep -qE "$marker" <<<"$out"; then
			record "FAIL [$group/$name]: build failed but marker '$marker' absent — caught by accident, not the contract:"
			grep -m3 'error:' <<<"$out" | sed 's/^/    /' >>"$LOG"
			diagnose
		else
			record "PASS [$group/$name]: $check failed with the expected marker"
		fi
		;;
	pass)
		if [ "$status" -eq 0 ]; then
			record "PASS [$group/$name]: $check correctly stayed green"
		else
			record "FAIL [$group/$name]: $check should have stayed green but failed:"
			grep -m3 -E 'error:|contract' <<<"$out" | sed 's/^/    /' >>"$LOG"
			diagnose
		fi
		;;
	*)
		record "FAIL [$group/$name]: harness bug — unknown expect value '$expect' (silent fall-through class)"
		;;
	esac
}

ALL_GROUPS="bootmirror hottier hotdirmigrate wififailover timeoutaudit startlimit tmpcleaner shapeaudit portregistry gatuscoverage mountgating memwatermark dynamicuser capgrant lib optionsjson modloc"

# ── bootmirror: the 2026-10-17 gen-922 stale-boot class ──
# These legs moved from SystemNix scripts/negative-test-lints.sh when the
# module was delegated to the collection (the mutations target the module
# source, which now lives HERE).
group_bootmirror() {
	run_case bootmirror green-control boot-mirror-contract pass - \
		'modules/boot-mirror/default.nix' '-'
	run_case bootmirror watcher-dropped boot-mirror-contract fail 'PathChanged must watch' \
		'modules/boot-mirror/default.nix' 's|loader/entries"\];|loader/entriez"];|'
	# The condition mutation trips the module's OWN self-pinned assertion (its
	# message wins over the test pin — the contract gate surfaces module
	# assertions first), so the marker is the module's wording.
	run_case bootmirror condition-dropped boot-mirror-contract fail 'the mount condition must stay' \
		'modules/boot-mirror/default.nix' 's|ConditionPathIsMountPoint = mirror;|ConditionPathIsMountPoint = src;|'
	run_case bootmirror nofail-dropped boot-mirror-contract fail 'stay nofail' \
		'modules/boot-mirror/default.nix' 's|"nofail"|"nofail-mutated"|'
	# The diff-gate self-pin (module asserts the gate's shape at eval):
	# neutering the verification diff trips the module's OWN assertion —
	# the gate itself is runtime-only, the eval pin is what makes the
	# harness able to bite here at all. The sed is anchored on
	# `Information" ${src}` — the script line's tail — so it CANNOT hit
	# the pin's copy of the fragment (which ends at `Information''`); a
	# pattern like `s|diff -r|diff -q|` would mutate BOTH consistently and
	# the case would go phantom-green (found live 2026-11-13).
	run_case bootmirror diffgate-stripped boot-mirror-contract fail 'the diff -r verification gate must stay' \
		'modules/boot-mirror/default.nix' 's|Information" ${src}|InformationX ${src}|'
	run_case bootmirror tier-stripped boot-mirror-contract fail 'background IO tier' \
		'modules/boot-mirror/default.nix' 's|^          ioTier.background$|          { }|'
	# VM leg: the degradation pin must BITE — flipping the expected mount
	# Result makes the runtime check fail on its own assert message (the
	# only VM-build leg in the harness; ~3min).
	run_case bootmirror vm-degradation-unpinned boot-mirror-vm fail 'expected the mount to carry the failure' \
		'tests/boot-mirror-vm.nix' 's|== "exit-code"|== "success"|'
	# Deaf-trigger class (2026-11-22): restoring RemainAfterExit on the sync
	# service must trip the module's OWN pin (a path unit cannot re-trigger
	# an active(exited) target).
	run_case bootmirror remainafterexit-restored boot-mirror-contract fail 'must not set RemainAfterExit' \
		'modules/boot-mirror/default.nix' 's|RemainAfterExit = false;|RemainAfterExit = true;|'
	# VM leg: the same mutation with the eval pin neutered in the same sed
	# script, so the build reaches the runtime assertion — the second entry
	# write must then go UNMIRRORED (the deaf trigger) and fail on its own
	# message (~3min).
	run_case bootmirror vm-deaf-trigger boot-mirror-vm fail 'path trigger is deaf' \
		'modules/boot-mirror/default.nix' 's|RemainAfterExit = false;|RemainAfterExit = true;|; s|!= true;|!= "never";|'
}

# ── hottier: the wants-not-requires + *Directory= trap classes ──
group_hottier() {
	run_case hottier green-control hot-tier-contract pass - \
		'modules/hot-tier/default.nix' '-'
	run_case hottier wants-dropped hot-tier-contract fail 'must want \(NOT require\) the journal mount' \
		'modules/hot-tier/default.nix' 's|^            wants = \[(mountUnit m.mountPoint)\];$|            # wants stripped for negative test|'
	run_case hottier neutralization-dropped hot-tier-contract fail 'must neutralize the upstream LogsDirectory' \
		'modules/hot-tier/default.nix' 's|^                LogsDirectory = lib.mkForce \[\];$|                # neutralization stripped for negative test|'
	run_case hottier heal-renamed hot-tier-contract fail 'ownership-heal chown ExecStartPre must be present' \
		'modules/hot-tier/default.nix' 's|logdir-own|logdir-mutated|'
	run_case hottier nofail-dropped hot-tier-contract fail 'mount options must stay exactly' \
		'modules/hot-tier/default.nix' 's|^        "nofail"$|        "nofail-mutated"|'
}

# ── hotdirmigrate: the live-writer guard, 226/NAMESPACE, phantom-binary,
#    and boot-gating classes ──
group_hotdirmigrate() {
	run_case hotdirmigrate green-control hot-dir-migrate-contract pass - \
		'modules/hot-dir-migrate/default.nix' '-'
	run_case hotdirmigrate liveness-stripped hot-dir-migrate-contract fail 'liveness sweep must be present' \
		'modules/hot-dir-migrate/default.nix' 's|pidDir in /proc|pidDir in /procX|'
	run_case hotdirmigrate rwpaths-narrowed hot-dir-migrate-contract fail 'ReadWritePaths must be exactly' \
		'modules/hot-dir-migrate/default.nix' 's|^              cfg.projectsDir$|              "/projects-mutated"|'
	run_case hotdirmigrate bootgated-restored hot-dir-migrate-contract fail 'must NOT be boot-gated' \
		'modules/hot-dir-migrate/default.nix' 's|^        unitConfig.RequiresMountsFor = \[cfg.mountPoint\];$|        wantedBy = ["multi-user.target"];\n        unitConfig.RequiresMountsFor = [cfg.mountPoint];|'
	run_case hotdirmigrate cap-stripped hot-dir-migrate-contract fail "CAP_SYS_PTRACE" \
		'modules/hot-dir-migrate/default.nix' 's|CAP_CHOWN CAP_FOWNER CAP_DAC_OVERRIDE CAP_SYS_PTRACE|CAP_CHOWN CAP_FOWNER CAP_DAC_OVERRIDE|'
	run_case hotdirmigrate flock-dropped hot-dir-migrate-contract fail 'must carry util-linux' \
		'modules/hot-dir-migrate/default.nix' 's|^          pkgs.util-linux$|          # util-linux stripped|'
}

# ── wififailover: the gateway-resolution + dual-wan conflict classes, the
# reachability guards, and the watch daemon's decision logic ──
# The eval legs build the VIOLATING CONFIG in the contract fixture (the
# module's assertions or the contract pins must throw). The state-machine
# legs mutate watch.sh and build wifi-failover-state-machine (the SAME script
# against mocked ip/ping; a failure carries the harness marker). The three
# VM legs build wifi-failover-vm (~4min each) and prove the runtime pins bite
# against a real kernel.
group_wififailover() {
	run_case wififailover green-control wifi-failover-contract pass - \
		'tests/wifi-failover-contract.nix' '-'
	run_case wififailover gateway-null wifi-failover-contract fail 'needs a gateway' \
		'tests/wifi-failover-contract.nix' 's|gateway = "192.168.9.1";|gateway = null;|'
	run_case wififailover dual-wan-conflict wifi-failover-contract fail 'conflicts with services.dual-wan' \
		'tests/wifi-failover-contract.nix' 's|dualWanEnabled = false;|dualWanEnabled = true;|'
	# A failover window shorter than two probe rounds is the 2x 2s-blip class
	# that got the dual-wan probe disabled; the module must refuse it.
	run_case wififailover failover-window-too-short wifi-failover-contract fail 'must cover at least two' \
		'tests/wifi-failover-contract.nix' 's|probeFailoverAfter = 30;|probeFailoverAfter = 5;|'
	run_case wififailover failback-window-too-short wifi-failover-contract fail 'must be at least one probe' \
		'tests/wifi-failover-contract.nix' 's|probeFailbackAfter = 120;|probeFailbackAfter = 2;|'
	run_case wififailover demote-metric-too-low wifi-failover-contract fail 'must be at least 1000' \
		'tests/wifi-failover-contract.nix' 's|probeDemoteMetric = 10000;|probeDemoteMetric = 999;|'
	# Strict reverse-path filtering drops every probe reply that arrives on
	# the interface without the best default route; the module must set loose
	# mode on BOTH of its interfaces (the pin names each).
	run_case wififailover rpf-strict wifi-failover-contract fail 'loose reverse-path filtering on the primary interface' \
		'modules/wifi-failover/default.nix' 's|rp_filter" = 2;|rp_filter" = 1;|'
	run_case wififailover rpf-in-carrier-only-mode wifi-failover-contract fail 'carrier-only mode must leave reverse-path filtering alone' \
		'modules/wifi-failover/default.nix' 's|boot.kernel.sysctl = lib.mkIf cfg.reachabilityCheck.enable {|boot.kernel.sysctl = {|'
	# State-machine legs: the bug shapes the first rewrite of watch.sh
	# actually carried (a bare `|| return` under set -e exits 1 and kills the
	# loop on every "window not elapsed" path) and the behaviors that only
	# the mocked scenarios can prove cheaply.
	run_case wififailover sm-bare-return wifi-failover-state-machine fail 'the daemon died' \
		'modules/wifi-failover/watch.sh' 's/|| return 0/|| return/'
	run_case wififailover sm-startup-window-unseeded wifi-failover-state-machine fail 'daemon start during an outage: the journal never matched' \
		'modules/wifi-failover/watch.sh' 's|fail_since=$(( EPOCHSECONDS - PROBE_FAILOVER_AFTER + 2 \* PROBE_INTERVAL ))|fail_since=0|'
	run_case wififailover sm-cable-flap-repins wifi-failover-state-machine fail 'cable back in an outage' \
		'modules/wifi-failover/watch.sh' 's|&& \[ "$probe" = "down" \]; then|\&\& [ "$probe" = "never" ]; then|'
	run_case wififailover sm-eviction-stripped wifi-failover-state-machine fail 'pinned re-installed: the journal never matched' \
		'modules/wifi-failover/watch.sh' 's|^\t\t\tdel_primary_defaults "FAILOVER: pinned default route re-appeared while the uplink is unreachable; removing it again" keep-demoted$|\t\t\ttrue|'
	run_case wififailover sm-demoted-route-missing wifi-failover-state-machine fail 'ISP dead: the route table never became' \
		'modules/wifi-failover/watch.sh' 's|ip -4 route replace default via|ip -4 route replaceX default via|'
	# The 2026-11-29 pre-fix shape: a daemon start into its own demotion
	# re-pinned the dead route for the short first window and announced a
	# failover that was no transition.
	run_case wififailover sm-restart-repins wifi-failover-state-machine fail 'restart into the demotion: the journal never matched' \
		'modules/wifi-failover/watch.sh' 's|elif \[ "$PROBE_ENABLED" = "1" \] && \[ "$first_up" = "1" \] && ! has_pinned_default && has_demoted_default; then|elif false; then|'
	run_case wififailover sm-restart-announces wifi-failover-state-machine fail 'a restart into the demotion must not announce a failover' \
		'modules/wifi-failover/watch.sh' 's|if \[ "$fallback_inherited" = "1" \]; then|if false; then|'
	# VM legs (real kernel, hardened unit, strict rp_filter host).
	run_case wififailover vm-rpf-strict wifi-failover-vm fail 'the module must set loose reverse-path filtering on both of its interfaces' \
		'modules/wifi-failover/default.nix' 's|rp_filter" = 2;|rp_filter" = 1;|'
	run_case wififailover vm-raw-cap-stripped wifi-failover-vm fail 'cable in: the daemon journal never showed' \
		'modules/wifi-failover/default.nix' 's|then "CAP_NET_ADMIN CAP_NET_RAW"|then "CAP_NET_ADMIN"|'
	run_case wififailover vm-demote-outranks-fallback wifi-failover-vm fail 'the demoted primary must lose against the fallback' \
		'modules/wifi-failover/watch.sh' 's|metric "${DEMOTE_METRIC}"; then|metric 1; then|'
}

# ── lib: the pure-eval contracts (tests/lib-eval.nix) must bite ──
group_lib() {
	run_case lib green-control lib-eval pass - \
		'lib/systemd.nix' '-'
	run_case lib lifecycle-guard-stripped lib-eval fail 'lifecycle keys must throw' \
		'lib/systemd.nix' 's|^    "ExecStart"$|    "ExecStartMutated"|'
	run_case lib fs-guard-stripped lib-eval fail 'contamination guard must throw' \
		'lib/filesystems.nix' 's|prefix = "discard=async";|prefix = "discard=asyncMutated";|'
	run_case lib iotier-drifted lib-eval fail 'ioTier.build must stay BE/7' \
		'lib/default.nix' 's|IOSchedulingPriority = 7;|IOSchedulingPriority = 3;|'
}

# ── optionsjson: the path-provenance proof (tests/options-json.nix) must
#    bite — a wrong expected-suffix makes every declaration "outside
#    territory" and the provenance throw fires ──
group_optionsjson() {
	run_case optionsjson green-control options-json pass - \
		'tests/options-json.nix' '-'
	run_case optionsjson provenance-broken options-json fail 'provenance broken for' \
		'tests/options-json.nix' 's|hasSuffix "/modules/|hasSuffix "/modules-mutated/|'
}

# ── the four A1a audit gates (moved from SystemNix 2026-11-13): each module
#    detection neuter + each contract-fixture violation must break the build ──
group_timeoutaudit() {
	run_case timeoutaudit green-control timeout-audit-contract pass - \
		'modules/timeout-audit/default.nix' '-'
	run_case timeoutaudit default-neutered timeout-audit-contract fail 'must default to 3min' \
		'modules/timeout-audit/default.nix' 's|"3min"|"1min"|'
}

group_startlimit() {
	run_case startlimit green-control start-limit-audit-contract pass - \
		'modules/start-limit-audit/default.nix' '-'
	run_case startlimit detection-neutered start-limit-audit-contract fail 'must flag a StartLimitBurst-in-serviceConfig offender' \
		'modules/start-limit-audit/default.nix' 's|? StartLimitBurst|? StartLimitBurstMutated|'
	run_case startlimit fixture-stripped start-limit-audit-contract fail 'must flag a StartLimitBurst-in-serviceConfig offender' \
		'tests/start-limit-audit-contract.nix' 's|StartLimitBurst = 5;|enable = true;|'
}

group_tmpcleaner() {
	run_case tmpcleaner green-control tmp-cleaner-audit-contract pass - \
		'modules/tmp-cleaner-audit/default.nix' '-'
	run_case tmpcleaner detection-neutered tmp-cleaner-audit-contract fail 'must flag an inline /tmp' \
		'modules/tmp-cleaner-audit/default.nix' 's|"/tmp/\*"|"/tmpMutated/*"|'
	run_case tmpcleaner exemption-broken tmp-cleaner-audit-contract fail 'the systemd-private exclusion form must pass' \
		'tests/tmp-cleaner-audit-contract.nix' 's|\*systemd-private-\*|*privatX-*|'
}

group_shapeaudit() {
	run_case shapeaudit green-control systemd-shape-audit-contract pass - \
		'modules/systemd-shape-audit/default.nix' '-'
	run_case shapeaudit class1-neutered systemd-shape-audit-contract fail 'Type=oneshot combined with an invalid Restart' \
		'modules/systemd-shape-audit/default.nix' 's|^    "always"$|    "always-mutated"|'
	run_case shapeaudit class7-neutered systemd-shape-audit-contract fail 'unbounded TimeoutStartSec' \
		'modules/systemd-shape-audit/default.nix' 's|"multi-user.target"|"multi-user-mutated.target"|'
	run_case shapeaudit class9-neutered systemd-shape-audit-contract fail 'nested inside unitConfig' \
		'modules/systemd-shape-audit/default.nix' 's|^    "TimeoutStartSec"$|    "TimeoutStartSec-mutated"|'
	run_case shapeaudit class1-fixture-stripped systemd-shape-audit-contract fail 'class marker missing' \
		'tests/systemd-shape-audit-contract.nix' 's|Restart = "always";|Restart = "no";|'
	# class 11 (2026-11-22 deaf-trigger class): neuter the detector, then
	# strip the fixture — both must surface the class marker.
	run_case shapeaudit class11-neutered systemd-shape-audit-contract fail 'triggering a RemainAfterExit=yes service' \
		'modules/systemd-shape-audit/default.nix' 's|remainAfterExitOn (svc.serviceConfig.RemainAfterExit or false)|false|'
	run_case shapeaudit class11-fixture-stripped systemd-shape-audit-contract fail 'class marker missing' \
		'tests/systemd-shape-audit-contract.nix' 's|RemainAfterExit = true;|RemainAfterExit = false;|'
}

# ── portregistry: the never-hardcode-localhost:PORT class ──
group_portregistry() {
	run_case portregistry green-control port-registry-audit-contract pass - \
		'modules/port-registry-audit/default.nix' '-'
	run_case portregistry membership-neutered port-registry-audit-contract fail 'membership half must flag the offender' \
		'modules/port-registry-audit/default.nix' 's|assertion = offenders == {};|assertion = true;|'
	run_case portregistry collision-neutered port-registry-audit-contract fail 'collision half must name both claimants' \
		'modules/port-registry-audit/default.nix' 's|builtins.length names > 1|builtins.length names > 99|'
	run_case portregistry escape-broken port-registry-audit-contract fail 'allowPorts must silence' \
		'modules/port-registry-audit/default.nix' 's|++ cfg.allowPorts|++ []|'
	run_case portregistry fixture-stripped port-registry-audit-contract fail 'membership half must flag the offender' \
		'tests/port-registry-audit-contract.nix' 's|--port 8150|--port 8099|'
}

# ── gatuscoverage: the every-service-monitored class ──
group_gatuscoverage() {
	run_case gatuscoverage green-control gatus-coverage-audit-contract pass - \
		'modules/gatus-coverage-audit/default.nix' '-'
	run_case gatuscoverage classA-neutered gatus-coverage-audit-contract fail 'class A must name the uncovered port' \
		'modules/gatus-coverage-audit/default.nix' 's|uncovered = lib.subtractLists (coveredPorts ++ cfg.allowPorts) inUsePorts;|uncovered = [];|'
	run_case gatuscoverage classB-neutered gatus-coverage-audit-contract fail 'class B must flag' \
		'modules/gatus-coverage-audit/default.nix' 's|unregisteredLoopback = lib.unique (lib.subtractLists allowed loopbackUrlPorts);|unregisteredLoopback = [];|'
	run_case gatuscoverage fixture-stripped gatus-coverage-audit-contract fail 'class A must name the uncovered port' \
		'tests/gatus-coverage-audit-contract.nix' 's|tcp://dot.mullvad.net:853|http://127.0.0.1:8099/health|'
}

# ── the four A1b audit gates (moved from SystemNix 2026-11-13): each module
#    detection neuter + each contract-fixture violation must break the build ──
group_mountgating() {
	run_case mountgating green-control mount-gating-audit-contract pass - \
		'modules/mount-gating-audit/default.nix' '-'
	run_case mountgating detection-neutered mount-gating-audit-contract fail 'the guard must flag an ungated ReadWritePaths-under-/mnt/ unit' \
		'modules/mount-gating-audit/default.nix' 's|lib.hasPrefix "/mnt/"|lib.hasPrefix "/mnt-mutated/"|'
	run_case mountgating dash-neutered mount-gating-audit-contract fail 'the dash-under-declared-mount class must flag' \
		'modules/mount-gating-audit/default.nix' 's|lib.hasPrefix "-" p|lib.hasPrefix "-never" p|'
	run_case mountgating fixture-stripped mount-gating-audit-contract fail 'the guard must flag an ungated ReadWritePaths-under-/mnt/ unit' \
		'tests/mount-gating-audit-contract.nix' 's|/mnt/pool/backups/cv|/srv/plain/backups/cv|'
}

group_memwatermark() {
	run_case memwatermark green-control memory-watermark-audit-contract pass - \
		'modules/memory-watermark-audit/default.nix' '-'
	run_case memwatermark threshold-neutered memory-watermark-audit-contract fail 'the guard must flag a sub-50% watermark' \
		'modules/memory-watermark-audit/default.nix' 's|high \* 2 < max|high * 99 < max|'
	run_case memwatermark fixture-stripped memory-watermark-audit-contract fail 'the guard must flag a sub-50% watermark' \
		'tests/memory-watermark-audit-contract.nix' 's|MemoryMax = "2G";|MemoryMax = "512M";|'
}

group_dynamicuser() {
	run_case dynamicuser green-control dynamic-user-audit-contract pass - \
		'modules/dynamic-user-audit/default.nix' '-'
	run_case dynamicuser detection-neutered dynamic-user-audit-contract fail 'the guard must flag a secret owned by a DynamicUser name' \
		'modules/dynamic-user-audit/default.nix' 's|builtins.elem owner dynamicUserNames|false|'
	run_case dynamicuser fixture-stripped dynamic-user-audit-contract fail 'the guard must flag a secret owned by a DynamicUser name' \
		'tests/dynamic-user-audit-contract.nix' 's|owner = "dynapp";|owner = "root";|'
}

group_capgrant() {
	run_case capgrant green-control capability-grant-audit-contract pass - \
		'modules/capability-grant-audit/default.nix' '-'
	run_case capgrant detection-neutered capability-grant-audit-contract fail 'the guard must flag ungranted DAC caps' \
		'modules/capability-grant-audit/default.nix' 's|builtins.elem c dacCaps|false|'
	run_case capgrant allow-broken capability-grant-audit-contract fail 'the guard must flag ungranted DAC caps' \
		'modules/capability-grant-audit/default.nix' 's|!builtins.elem name cfg.allow|false|'
	run_case capgrant fixture-stripped capability-grant-audit-contract fail 'the guard must flag ungranted DAC caps' \
		'tests/capability-grant-audit-contract.nix' 's|User = "app";|User = "root";|'
}

# ── modloc: the bare-run silent-header class (2026-11-24) — each CLI behavior
#    tests/modloc-contract.nix pins must be load-bearing in modloc.sh ──
group_modloc() {
	run_case modloc green-control modloc-contract pass - \
		'modules/modloc/modloc.sh' '-'
	run_case modloc cwd-default-dropped modloc-contract fail 'a bare run must scan the current directory' \
		'modules/modloc/modloc.sh' 's|repos=(".")|repos=()|'
	run_case modloc help-dropped modloc-contract fail 'help must exit 0' \
		'modules/modloc/modloc.sh' 's#-h | --help)#-hh | --help)#'
	run_case modloc prevalidate-dropped modloc-contract fail 'every path must be validated before the header is printed' \
		'modules/modloc/modloc.sh' 's|exit 1$|true|'
	run_case modloc dash-path-broken modloc-contract fail 'a path starting with - must scan after --' \
		'modules/modloc/modloc.sh' 's|cd -- "|cd "|'
	run_case modloc other-relabeled modloc-contract fail 'files outside every marker must land on OTHER' \
		'modules/modloc/modloc.sh' 's|else "OTHER" end|else "OTHERX" end|'
	run_case modloc walk-tolerance-dropped modloc-contract fail 'an unreadable subdirectory must not abort the scan' \
		'modules/modloc/modloc.sh' 's|echo "modloc: unreadable paths.*>&2|false|'
	run_case modloc empty-notice-dropped modloc-contract fail 'an empty scan must say so on stderr' \
		'modules/modloc/modloc.sh' 's|files under|files underneath|'
}
pids=()
for g in $ALL_GROUPS; do
	if [ -n "$FILTER" ] && [[ ",$FILTER," != *",$g,"* ]]; then
		continue
	fi
	if [ "${PARALLEL:-1}" = "1" ]; then
		"group_$g" &
		pids+=($!)
	else
		"group_$g"
	fi
done

if [ "${PARALLEL:-1}" = "1" ] && [ "${#pids[@]}" -gt 0 ]; then
	failed_groups=0
	for pid in "${pids[@]}"; do
		wait "$pid" || failed_groups=$((failed_groups + 1))
	done
	# A group function "fails" only on harness bugs (sed/no-op guards return
	# 0); run_case outcomes are recorded in the log and counted below.
	[ "$failed_groups" -eq 0 ] || say "FAIL: $failed_groups group worker(s) exited non-zero (harness bug class)"
fi

passed=$(grep -c '^PASS ' "$LOG" || true)
failed=$(grep -c '^FAIL' "$LOG" || true)

# Order the log by group for readability (parallel appends interleave).
sort -t'[' -k2,2 -o "$LOG" "$LOG" 2>/dev/null || true
cat "$LOG"

say "----"
say "passed=$passed failed=$failed"

# Surface every failing group's transcript in full (parallel mode cannot
# print these inline without interleaving); a green run cleans up.
if [ "$failed" -gt 0 ]; then
	for g in $ALL_GROUPS; do
		glog="$GROUPS_DIR/$g.log"
		if [ -e "$glog" ] && grep -q '^FAIL' "$glog"; then
			say "──── failing group transcript: $glog"
			cat "$glog"
		fi
	done
else
	rm -rf "$GROUPS_DIR"
fi

[ "$failed" -eq 0 ]
