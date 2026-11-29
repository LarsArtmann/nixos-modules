# AGENTS.md

NixOS module collection: reusable pattern modules (`modules/`), a three-legged
testing model (`tests/`), and the systemd hardening lib (`lib/`) extracted
from — and consumed by — [SystemNix](https://github.com/LarsArtmann/SystemNix).
This repo is a flake library: it exposes `nixosModules.*`, `lib`, `checks`, a
`formatter`, the harness `apps`, and a `devShell`. Its one piece of
application code is `modules/modloc/` (a colocated CLI script its module wraps
onto PATH with `writeShellApplication`). That module is FROZEN since
2026-11-26: a standalone Go successor, `github:LarsArtmann/modloc`, replaces
it, it takes no new features, and it stays untouched until its consumer cuts
over and it is retired through `modules/_renames.nix` (ordered steps in the
"Successor and cutover" section of `modules/modloc/README.md`; retiring it
first turns every consumer's evaluation red). CI is `.github/workflows/check.yml`:
the flake checks plus the aarch64 eval pass on pushes to master and PRs.

## Commands

```sh
nix fmt                       # treefmt + alejandra (Nix files only)
nix flake check               # formatting + module-path assert + all checks
nix build .#checks.x86_64-linux.boot-mirror-contract  # one check, no VM
nix build .#checks.x86_64-linux.wifi-failover-vm      # the VM test alone
nix build .#checks.x86_64-linux.wifi-failover-state-machine  # watch.sh decisions, mocked ip/ping (a minute)
bash tests/negative/run.sh    # mutation tests — NOT part of flake check
                               # (failing groups print full transcripts from
                               #  ~/.cache/negative-collection/groups/)
CASES=bootmirror bash tests/negative/run.sh  # filter one case group
KEEP=1 bash tests/negative/run.sh            # keep mutated copy for triage
PARALLEL=0 bash tests/negative/run.sh        # serialize groups (triage)
bash tests/negative/run.sh --help            # usage + group list
nix develop                                  # harness/dev shell (bash/git/rsync/jq/nix)
nix build --rebuild -L .#checks.x86_64-linux.module-list  # re-EXECUTE a
                              # build and compare against the existing store
                              # paths (nix 2.34.9: "rebuild + compare" — exit 0
                              # means the fresh build was identical; use -L to
                              # see the builder actually run)
```

- `nix flake check` on x86_64-linux builds the wifi-failover VM test — slow.
  Build individual checks when iterating.
- aarch64-linux carries every pure-eval check (formatting, lib-eval, the
  eval-contracts, module-list); only the VM checks are x86_64-only. Prove
  eval portability with `nix flake check --all-systems --no-build` (building
  the aarch64 derivations needs aarch64 builders).
- `tests/lib-eval.nix` (→ `checks.*.lib-eval`) pins the pure lib contracts
  (76: harden family, scan surface, generators, serviceTypes, mkFilesystem,
  mkStateDir, mkSecretCheck, mkDesktopNotifyService, wrapWithMemoryLimit,
  ioTier); its failure messages double as the negative-harness `lib` group
  markers. It has found two real bugs (parseMemoryBytes bare-byte crash;
  mkDesktopNotifyService's mkMerge-wrapper-as-harden-args shape — fixed both
  sides 2026-11-13).
- `tests/options-json.nix` (→ `checks.*.options-json`) renders each module's
  own options to JSON and proves every declaration resolves inside
  `modules/<name>/` (the path-provenance claim behind paths-not-imports).
- `tests/wiring.nix` (→ `checks.*.tests-wiring`) mechanically proves every
  top-level `tests/*.nix` file is wired into flake.nix AND every flake
  `./tests/*.nix` reference resolves (the 7→8→10 hand-count churn class,
  killed; both directions bite-proven 2026-11-13).
- The formatting gate (`nix fmt` / `checks.formatting`) is treefmt over Nix
  files: alejandra (style) + deadnix (dead bindings) + statix (idiom).
  Markdown/JSON/YAML are deliberately NOT formatter-gated: dprint.json was
  removed 2026-11-12 — its plugins are remote-fetched WASM at runtime, which
  cannot run inside hermetic flake checks.

## Flake surface

- `nixosModules.<name>` — auto-discovered from every `modules/<dir>` holding
  a `default.nix`; `_`-prefixed dirs are helper space and are skipped.
  Entries are PATHS, never import-applied modules: import-application strips
  the "declared in" provenance from `options.json`. An `assert` in flake.nix
  fails `nix flake check` the moment an import-applied entry appears.
- `lib` — `import ./lib lib`: the portable systemd hardening spine (depends
  on nixpkgs lib ONLY). Fleet-bound helpers (ports registry, gatus, OIDC/DNS
  gates, rocm, filesystems) deliberately stay SystemNix-side — the split
  contract lives in `lib/README.md`.
- `checks` — per-module tests plus `module-list`, an introspection check that
  forces evaluation of every discovered module path; surface changes show up
  as a check-input diff.

## Relationship to SystemNix (forked-during-migration)

SystemNix keeps local copies of the lib helpers while its consumers migrate
to these imports; the final re-point happens when the last consumer moves.
Consequences when editing `lib/`:

- Parity between the copies matters. Do not "improve" one side silently —
  `bash tests/parity/run.sh` (or `nix run .#parity-diff`) is the STANDING
  semantic guard: 22 helpers × identical inputs × normalized JSON comparison
  against the SystemNix checkout (SYSTEMNIX_PATH overrides). RUN IT after
  every `lib/` change here or SystemNix-side; the negative-test legs guard
  this repo's own contracts independently.
- Consumers pin by rev, so shipped option aliases are effectively permanent.

## Module conventions (enforced, not stylistic)

- Every module is inert until `services.<name>.enable = true` and never
  changes configuration without setting an option.
- Collection code uses plain / `mkDefault` priorities only; `mkForce` is a
  consumer right. (Deliberate in-repo exception: `serviceDefaults` — lib, not
  a module — uses `mkForce` internally to beat nixpkgs defaults.)
- Breaking option changes go through `modules/_renames.nix`
  (`mkRenamedOptionModule` / `mkRemovedOptionModule` plus a reason string);
  entries are kept forever.
- Fleet integrations (service registry entries, monitoring wiring,
  `onFailure` template units) are consumer-side. An
  `options ? services.<registry>` guard inside the module cannot survive the
  enclosing `mkIf cfg.enable` — layer integrations at the consumer's
  delegation site.
- Module shape: `modules/<name>/default.nix` plus a README with the
  consumption snippet, plus colocated scripts (e.g. `watch.sh`) pulled into
  `writeShellApplication` via `builtins.readFile`. Header comments carry the
  problem/solution narrative — preserve them when editing.
- Contracts a module relies on are SELF-ASSERTED at eval time (boot-mirror
  asserts its own path-unit shape, mount condition, nofail, IO tier), so a
  regression fails `nix flake check` instead of surfacing as a stale boot.

## systemd unit patterns (lib)

Units compose via `lib.mkMerge` of positionally distinct fragments:

```nix
serviceConfig = lib.mkMerge [
  { Type = "oneshot"; ExecStart = …; }  # lifecycle: OUTSIDE harden
  (harden { MemoryMax = "1G"; })
  (serviceOneshotDefaults {})
  ioTier.background
];
```

- `harden {}` / `hardenUser` — the hardening fragment. It THROWS at eval if
  given lifecycle keys (`ExecStart*`, `Type`, `Restart`,
  `RemainAfterExit`, …); merge those outside via `mkMerge`. Unknown keys pass
  through verbatim (mind capitalisation: `MemoryMax`, not `memoryMax`).
- Pass `MemoryMax` INTO `harden`, never merge it separately: the default
  `MemoryHigh` (80%) derives from the `MemoryMax` ARGUMENT, and a separately
  merged MemoryMax leaves MemoryHigh pinned to the 512M default. Systemd
  memory percentages resolve against TOTAL RAM, not MemoryMax.
- `serviceDefaults` (Restart=always, mkForce) is for long-running daemons and
  CRASHES `Type=oneshot` units — use `serviceOneshotDefaults` (Restart=no,
  5min TimeoutStartSec floor) for oneshots. The `*User` variants drop
  mkForce for Home Manager units.
- `onFailure` / `onFailureP0` reference `notify-failure@%n.service` template
  units the CONSUMER must provide.
- One `harden {}` call per unit when `CapabilityBoundingSet` is in play —
  two plain strings cannot merge.
- Unit generators (`mkPoolDirUnit`, `mkSqliteBackupUnit`,
  `mkMetricTextfileCollector`) return `{ services.<name>; timers.<name>; }`
  for caller-side `systemd = mk… { … };`. Their invariants are documented in
  `lib/default.nix` comments — do not relax them at call sites.
- `unitExecText` / `extractPortLiterals` are the shared scan surface for
  consumer-side eval audits (port registry, gatus coverage) — a new Exec key
  or Environment form added there lands in both audits at once.

## Testing model (three legs)

1. **Eval-contract checks** (`tests/boot-mirror.nix` →
   `checks.x86_64-linux.boot-mirror-contract`): eval a fixture host with the
   module enabled, gate on `config.assertions` (module assertions throw
   here), then pin observable unit shapes with `lib.throwIfNot` chains. No
   VM needed when the contract is eval-observable. A FUNCTIONAL variant
   (`tests/modloc-contract.nix` → `checks.*.modloc-contract`) instead runs the
   REAL built binary against fixtures with known counts and diffs the full
   output; every leg ends in its own `fail "<marker>"` line so a negative
   mutation can require that exact marker (the `modloc` group), and a leg
   whose precondition depends on the sandbox (an unreadable directory) probes
   it and reports VACUOUS instead of passing silently.
   A third shape, `tests/wifi-failover-state-machine.nix` →
   `checks.*.wifi-failover-state-machine`, is the FUNCTIONAL variant for a
   daemon: the real `watch.sh` text runs against mocked `ip` and `ping`
   (sysfs reads redirected to a directory) and twelve scenarios assert the
   route table, the journal markers and the alert hook's log. Prove a daemon
   decision there first; reach for the VM only for what needs a kernel.
2. **VM tests** (`tests/wifi-failover.nix` → `wifi-failover-vm`,
   `tests/boot-mirror-vm.nix` → `boot-mirror-vm`, `tests/hot-tier-journal.nix`
   - `tests/hot-tier-caddy.nix` → hot-tier VMs, `tests/hot-dir-migrate.nix` →
     `hot-dir-migrate-vm`):
     `runNixOSTest` exercising the REAL deployed ExecStart binary; a veth
     PEER's admin state simulates cable carrier (peer down = NO-CARRIER with
     the route still pinned — the exact production bug shape).
3. **Negative mutation tests** (`tests/negative/run.sh`): copy the
   git-tracked tree WITHOUT `.git`, apply ONE sed mutation per case, build
   the check from the copy with `nix build --impure`, and require the
   failure to carry the CONTRACT MARKER (an unrelated eval error does not
   count). Green controls prove the harness bites. Run after touching module
   assertions; not wired into `nix flake check`.

Cross-file contracts: the wifi-failover VM test and state-machine check
assert on journal markers (`FAILOVER: carrier lost`,
`FAILOVER: uplink unreachable`, `FAILOVER: demoted primary default route`,
`RESTORE: carrier back`,
`RESTORE: uplink reachable`, `HOLD:`, `FALLBACK ACTIVE:`,
`FALLBACK USAGE:`) and the `DEBUG_POLL=1` environment override — renaming log
lines in `watch.sh` breaks both. In a VM script never match the journal with a
`journalctl | grep -q` pipeline: the driver's shell runs under `pipefail` and
`grep -q`'s early exit SIGPIPEs a journal that outgrows the pipe buffer;
pull the journal and match in Python.

## Gotchas

- Nix `[f x]` is a TWO-element list (function + arg) — an application
  inside a list literal needs parens: `[(f x)]`. The same phantom-falsehood
  family: `f x.y` parses as `f (x.y)`, never `(f x).y` — parenthesize
  selects over applications. (Both cost debugging hours 2026-11-13; the
  misparse is invisible to every linter — the AST IS the misparse.)
- `tests/negative/run.sh` copies only git-TRACKED files (`git ls-files`) —
  untracked new files silently miss the mutation copies.
- `writeShellApplication` shellchecks a script BEFORE any contract leg runs,
  so a negative-harness mutation must stay shellcheck-clean or the build
  fails "by accident" (marker absent): replacing an `echo` that is a
  variable's last use trips SC2034. Mutate message text instead of deleting
  the line (modloc, 2026-11-24).
- A PATH tool's zero-argument run is the common case. `modloc` shipped with
  a required `<repo>`: a bare run printed only the header and exited 0, and
  the owner's first live read was "does not work". CLI modules default to
  the current directory (as scc does) and never exit 0 on a bare header —
  say what was empty, on stderr.
- bash `cd "$path"` parses a leading `-` as options (`cd: -d: invalid
  option`): a CLI that accepts `--` must follow through with `cd -- "$path"`
  (modloc, 2026-11-24). And `find` inside a `pipefail` pipeline aborts on
  ANY unreadable subdirectory; when a partial scan is acceptable, neutralize
  the status with `|| <one-line warning>` instead of `|| true` so the user
  learns the result is partial.
- `tests/*.nix` are functions with three signatures: VM tests take `{pkgs}`
  (wifi-failover uses it for its alert sink and `ping`); eval-contract tests
  and the state-machine check take `{lib, pkgs, module}`
  (boot-mirror, hot-tier, hot-dir-migrate, wifi-failover); the lib contract test takes `{lib, pkgs, collectionLib}`
  (lib-eval). All wired in flake.nix (tests-wiring enforces both
  directions).
- Unit names with dashes: a literal `after = ["boot-mirror.mount"]` names a
  nonexistent unit (systemd escapes dashes: `boot\x2dmirror.mount`). Use
  `unitConfig.RequiresMountsFor`, which implies Requires=+After= on the real
  mount (see boot-mirror comments).
- VM tests: plain `config.fileSystems` definitions are DISCARDED wholesale
  by the VM machinery (`qemu-vm.nix` replaces `config.fileSystems` with
  `mkVMOverride cfg.fileSystems` from `virtualisation.fileSystems`) —
  declare test mounts the VM way
  (`virtualisation.fileSystems."/path" = …`) or module assertions reading
  `config.fileSystems.<path>` eval against a missing attribute (cost ~4h on
  boot-mirror-vm, 2026-11-13).
- VM tests: NEVER `mount`/`umount` a path by hand when a mount unit exists
  for it — RequiresMountsFor-triggered syncs may already have mounted it, a
  manual mount STACKS a second mount, and a later umount only removes the
  top one while the unit stays active underneath (boot-mirror-vm,
  2026-11-13). Drive it with `systemctl start/stop 'boot\x2dmirror.mount'`
  instead — synchronous, no stacked mounts, no monitor lag.
- VM tests + systemd failure semantics (empirical, pinned 2026-11-13): a
  start job that dies on a RequiresMountsFor dependency reports
  "dependency" as the JOB result only — the SERVICE's `Result` attribute
  keeps its last run's value; the MOUNT carries the failure
  (`Result=exit-code`), and the service ends `inactive` (never re-ran).
  Assert on the mount's Result + the service's ActiveState, and
  `machine.fail()` the job.
- `harden {}` defaults an empty `CapabilityBoundingSet`; anything needing
  caps (e.g. `chown`) must pass them explicitly.
- CHANGELOG.md follows Keep a Changelog — add an entry for notable changes.
- SystemNix fork status: ZERO open divergences — `parseMemoryBytes` AND the
  `mkDesktopNotifyService` harden-call shape were fixed BOTH sides
  2026-11-13, and the `watch.sh` comment divergence dissolved when SystemNix
  delegated its wifi-failover module wholesale to this collection's flake
  input (no SystemNix copy remains; only the `networking.local.gateway`
  feed lives there). The former SystemNix `flake.lib` anomaly (harden
  failing `attribute 'genAttrs' missing`) was ROOT-CAUSED and FIXED
  2026-11-13: their flake called `import ./lib { inherit (nixpkgs) lib; }`
  — but lib/default.nix takes a SIMPLE `lib:` parameter, which binds the
  whole WRAPPER attrset (only `{ lib }:` patterns select the field). Fix:
  `import ./lib lib`. The perSystem `import (root + "/lib") lib` idiom was
  always correct. General trap worth remembering repo-side too: a simple
  parameter and an attrset-pattern are NOT interchangeable call shapes.
- CI (`.github/workflows/check.yml`) runs `nix flake check -L` + the aarch64
  eval pass on every push to master and PR; the negative harness stays manual
  (`nix build --impure` cannot run inside flake checks). First run
  (43336330142) was RED: contract checks that embed
  `system.build.toplevel.drvPath` in their derivation env cannot build on a
  fresh store — they pass on a warm store only (phantom-green class; fixed
  2026-11-13 by gating on `config.assertions` directly). Green since run
  43338694884 (VMs included). Never re-introduce drvPath-in-env forcing.
- Dependency policy (T8, 2026-11-13): github-actions float on @vN major
  tags and Dependabot maintains them (`.github/dependabot.yml`, weekly,
  grouped; merge bump PRs only on a green CI run). Flake inputs stay
  MANUAL: `nix flake update` + `nix flake check` + harness + parity diff
  before pushing the lock (nixpkgs tracks unstable — expect churn).
  Renovate automation for the lock is an owner opt-in (ROADMAP).
- docs-gates (adopted 2026-11-12, config in `.docs-gates.json`, fleet
  defaults; PINNED as a flake input 2026-11-13 — locked rev, not the
  floating github: ref that once re-flagged archived reports on upstream
  rule drift): `docs-gates run .` inside `nix develop`, or
  `nix run .#docs-gates -- run .` — gates freshness/audit-all/annotate/
  routing/cadence over the status-report corpus. Run it before archiving
  or after harvesting §f items; a red freshness gate names the exact
  unharvested report row. Bumping it = the manual flake-update flow.
- statix is a FIXED rule set (W01-W23; toml disables only — no custom-rule
  API). The select-parenthesization lint was PARKED with evidence
  (ROADMAP): the `f x.y` misparse class is invisible post-parse, and the
  lexical `[a b]` shape is idiomatic — discriminating needs type info
  (upstream-statix material, not a repo-local gate).
- The auto-commit daemon commits whatever the working tree holds when it
  fires, in heuristic chunks — an INTERRUPTED session can therefore land
  master eval-RED (2026-11-22: the class-11 user-manager extension landed
  with `lib.mapAttrsToList` fed `lib.attrNames` output — a list into a
  set-typed builtin, an unconditional throw; the daemon also resurrected
  the deleted `dprint.json` twice, byte-identical — now gitignored).
  START a session by running the gates on CURRENT master; never assume
  HEAD is green because the last session ended clean.
- A status report is a claim, not a gate result. The 2026-11-26 modloc
  report said its §f harvest was done while the insertion script had failed
  on an assert and written nothing, and the daemon committed the report
  first. Write "harvest done" only after `git status` shows the TODO rows on
  disk and `nix run .#docs-gates -- run .` is green.
- SECURITY.md: vulnerabilities go through GitHub private security advisories,
  never public issues.

## High-value references

- `lib/README.md` — the split contract: what moved here vs stayed SystemNix,
  and the forked-during-migration kill path.
- `modules/_renames.nix` — migration-ledger policy for breaking changes.
- `modules/<name>/README.md` — per-module consumption snippet + pinned
  contracts.
- `lib/port-guard.nix` header — the berth-pattern port handoff contract.
- Living docs: `FEATURES.md` (feature inventory), `TODO_LIST.md` (open work),
  `ROADMAP.md` (direction), `docs/DOMAIN_LANGUAGE.md` (glossary).
