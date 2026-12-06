# wifi-failover

Standby failover from a static-IP ethernet interface to a NetworkManager WiFi
fallback, with two triggers: cable carrier (always on, fires within one poll)
and, opt-in, uplink reachability (a dead ISP with the cable still linked). See
the module header and `watch.sh` for the full problem/solution narrative
(kernel keeps static metric-0 defaults on carrier loss; the daemon evicts them
and re-adds on carrier return).

## Usage

```nix
{
  inputs.nixos-modules.url = "github:LarsArtmann/nixos-modules";
  # ... then:
  imports = [ nixos-modules.nixosModules.wifi-failover ];

  services.wifi-failover = {
    enable = true;
    ethernetInterface = "eno1";   # static, NixOS-managed primary
    fallbackInterface = "wlan0";  # NetworkManager hot standby
    gateway = "192.168.1.1";      # or leave null + set networking.defaultGateway
    pollIntervalSeconds = 1;
    trustFallbackInterface = true;
    # Opt-in: fail over on a dead ISP while the cable stays linked.
    reachabilityCheck.enable = true;
    fallbackUsageAlertBytes = 5 * 1024 * 1024 * 1024; # usage alert cadence
    # The EXECUTABLE of a hook (not its package root), run as
    # `<hook> <event> <summary> <body>`; null disables every alert.
    alertCommand = "${alertHook}/bin/wifi-failover-alert";
  };
}
```

## Options

| Option                                   | Type                | Default                 | Notes                                                 |
| ---------------------------------------- | ------------------- | ----------------------- | ----------------------------------------------------- |
| `enable`                                 | bool                | false                   | inert until enabled                                   |
| `ethernetInterface`                      | str                 | `"eno1"`                | primary (static IP)                                   |
| `fallbackInterface`                      | str                 | `"wlan0"`               | NM-managed standby                                    |
| `gateway`                                | nullOr str          | null                    | null → derived from `networking.defaultGateway`       |
| `pollIntervalSeconds`                    | positive int        | 1                       | cable pull detected within one poll                   |
| `trustFallbackInterface`                 | bool                | true                    | adds fallback to `firewall.trustedInterfaces`         |
| `reachabilityCheck.enable`               | bool                | false                   | opt-in dead-ISP trigger (cable still linked)          |
| `reachabilityCheck.targets`              | nonEmptyListOf str  | `["1.1.1.1" "9.9.9.9"]` | anycast IPv4 targets; any answer = reachable          |
| `reachabilityCheck.intervalSeconds`      | positive int        | 5                       | seconds between reachability rounds                   |
| `reachabilityCheck.failoverAfterSeconds` | positive int        | 30                      | silence needed before demotion; >= 2 rounds asserted  |
| `reachabilityCheck.failbackAfterSeconds` | positive int        | 120                     | continuous answers before the promote                 |
| `reachabilityCheck.probeTimeoutSeconds`  | positive int        | 2                       | per-ping reply wait                                   |
| `reachabilityCheck.demoteMetric`         | positive int        | 10000                   | metric of the demoted primary route; >= 1000 asserted |
| `fallbackUsageAlertBytes`                | nullOr positive int | null                    | usage alert cadence; measurement only, no cap         |
| `alertCommand`                           | nullOr path         | null                    | `<cmd> <event> <summary> <body>` on fallback events   |

## Design notes

- CARRIER is the first trigger and fires within one poll. UPLINK
  REACHABILITY is opt-in and slow on purpose: every target silent through the
  primary for `failoverAfterSeconds` (at least two rounds, asserted) AND the
  fallback proven working in the same round. The primary route is then demoted
  (not deleted) so device-bound probes keep testing it, and promoted after
  `failbackAfterSeconds` of continuous answers. This replaces the original
  "never ISP-probe-based" stance: the retired dual-wan probe failed over on
  2x 2s blips, and the difference is sustained evidence plus a verified
  fallback. STANDBY model, never ECMP: the fallback is typically a metered
  phone hotspot (no packet splitting). Fallback traffic is measured, never
  capped.
- ONE evidence rule everywhere, shorter only at a daemon start: the first
  window after a start is two probe intervals (three silent rounds), because
  every deploy restarts the unit and a start must not black-hole the box for a
  whole window. One silent round never fails over. A cable flap during an
  outage resumes demoted and never re-pins the dead uplink. So does a daemon
  that starts into its own demotion (a crash or a restart while the uplink is
  dead): the demoted copy is the previous verdict, nothing is re-pinned and
  no failover is announced.
- Both probes need LOOSE reverse-path filtering on their interface, so
  enabling the check sets `rp_filter = 2` on exactly the primary and the
  fallback interface. Strict mode drops every probe reply that arrives on the
  interface that does not hold the best default route: the fallback could
  never be verified while the primary is pinned, nor the primary probed back
  while it is demoted. The kernel uses the larger of the `all` and the
  per-interface value, so a strict host stays strict on every other
  interface.
- When neither path works (ISP dead, hotspot off or itself internet-less)
  nothing is rerouted: the daemon writes a `HOLD:` journal line at most every
  five minutes and sends an `outage` alert (repeated every 30 minutes); the
  first answer through the primary ends it with `outage-over`.
- Journal markers (pinned by tests): `FAILOVER: carrier lost`,
  `FAILOVER: uplink unreachable`, `FAILOVER: pinned default route
  re-appeared`, `FAILOVER: demoted primary default route`,
  `RESTORE: carrier back`, `RESTORE: uplink reachable`, `HOLD:`,
  `FALLBACK ACTIVE:`, `FALLBACK USAGE:`.
- Alert events (`alertCommand`): `failover`, `usage`, `restore`,
  `fallback-lost`, `outage`, `outage-over`. A failing hook is logged and a
  hanging one is cut off after ten seconds; neither stops the daemon.
- An eval-time assertion rejects enabling this together with a
  `services.dual-wan` option when one is declared.
- Fleet integrations (service registry entries, monitoring) are deliberately
  NOT in this module: an `options ? services.<registry>` guard cannot survive
  the enclosing `mkIf cfg.enable` with `enable = true` (the undeclared-option
  assignment materializes and fails the eval) — layer them at the delegation
  site where the registry option is always declared.
- `DEBUG_POLL=1` in the unit environment emits per-poll carrier/last-state
  journal lines for diagnosis.

## Tests

- `checks.*.wifi-failover-state-machine` (about a minute, every system): the
  real `watch.sh` against mocked `ip` and `ping`; twelve scenarios assert every
  decision, journal marker and alert event, including the ones a VM cannot
  time (a one-second blip, a hanging hook). Start here.
- `checks.x86_64-linux.wifi-failover-vm` (minutes): the deployed binary in its
  hardened unit against a real kernel, under a strict-`rp_filter` host that
  also refuses unprivileged ICMP echo sockets: real demotion, real traffic
  through the fallback, the raw-socket capability (13 legs).
- `tests/negative/` group `wififailover`: every pin above with the mutation
  that must break it.
